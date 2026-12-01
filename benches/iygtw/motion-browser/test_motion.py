"""Independent layout, timing, missing-observation and sharing checks for MOT1."""
from pathlib import Path
import json
import struct
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

import numpy as np

import catalog
import motion
import poses
import policy
import rotations
from serve import Atlas


class MotionTests(unittest.TestCase):
    def test_policy_target_keeps_native_times_and_stops_at_gaps(self):
        names = list(policy.SITES)
        meta = dict(sites={name:i for i,name in enumerate(names)},fps=60)
        f = np.zeros(36,dtype=motion.frame_type(len(names),False,0,False))
        f['time'] = 2+np.arange(36)/60
        f['span'][20:] = 1
        for i in range(36):
            f['xyz'][i] = np.array([(0,.9,0),(0,1.3,0),(-.1,.85,0),(-.1,.45,.03),
                                    (-.1,.06,0),(-.1,0,.12),(.1,.85,0),(.1,.45,0),
                                    (.1,.06,0),(.1,0,.12)]) + [0,0,i*i/3600]
        clip = motion.Motion(meta,f)
        points,source,reason = policy.excerpt(clip,.1)
        self.assertAlmostEqual(source,2.1)
        self.assertIn('gap',reason)
        blob,ticks,turned = policy.planar_target(points)
        self.assertFalse(turned)
        self.assertEqual((blob[:4],ticks),(b'WPT1',6))
        v = np.frombuffer(blob,dtype='<f4',offset=8).reshape(-1,14)
        self.assertGreater(v[-1,0]-v[-2,0],v[1,0]-v[0,0])
        points[3:,[2,6]] = points[3:,[6,2]]
        self.assertEqual(policy.planar_target(points)[1:],(2,True))
        f['xyz'][6,1,:] = np.nan
        with self.assertRaisesRegex(ValueError,'missing sites'):
            policy.excerpt(clip,.1)

    def test_body_fits_in_completed_extra_archives(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            bank = root/'iygtw/motion-bank'
            extra = root/'DFaust/extracted/extra/DFaust46'
            extra.mkdir(parents=True)
            (root/'amass').mkdir()
            (root/'amass/DFaust').symlink_to(root/'DFaust',target_is_directory=True)
            np.savez(extra/'jump_poses.npz',poses=np.zeros((3,156)),mocap_framerate=60)
            self.assertFalse(catalog.build(bank))
            (extra/'.amass-extracted.json').write_text(json.dumps(dict(archive_sha256='a'*64)))
            entry, = catalog.build(bank).values()
            row = json.loads(entry.raw)
            self.assertEqual((row['fit'],row['frames'],row['use']),('extra/DFaust46',3,'research-only'))

    def test_only_bulk_preparation_publishes_a_motion(self):
        with tempfile.TemporaryDirectory() as folder:
            dataset = Path(folder)
            bank = dataset/'motion-bank'
            bank.mkdir()
            source = dataset/'project-references/kimodo_wide'
            source.mkdir(parents=True)
            raw = source/'turn.npz'
            np.savez_compressed(raw,positions=np.ones((3,17,3)),path=np.zeros((3,2)),
                                heading=np.zeros(3),contacts=np.zeros((3,2)))
            original = raw.read_bytes()
            row = dict(clip_id='turn',asset=raw.name,family='turn',fps=30,frames=3,duration_s=.1)
            (source/'inventory.jsonl').write_text(json.dumps(row)+'\n')
            store = dataset/'normalized-v1'
            atlas = Atlas(store)
            self.assertFalse(store.exists())
            self.assertFalse(atlas.db)
            cli = [sys.executable,'-B',str(Path(__file__).with_name('normalize.py'))]
            # A different source was prepared first. This take is known but pending.
            subprocess.run([*cli,'batch','--source','style','--dataset',folder],check=True,capture_output=True)
            atlas.refresh()
            uid, = atlas.inventory
            lookup = [*cli,'clip',uid,'--dataset',folder]
            self.assertEqual(atlas.options['count'],'0')
            self.assertEqual(atlas.options['inventoryCount'],'1')
            with self.assertRaises(FileNotFoundError):
                atlas.motion(uid,0)
            with self.assertRaises(FileNotFoundError):
                atlas.row(uid)
            pending = subprocess.run(lookup,capture_output=True,text=True)
            self.assertEqual(pending.returncode,1)
            self.assertIn('awaiting bulk preparation',pending.stderr)
            self.assertFalse(list(store.rglob('*.motion')))

            subprocess.run([*cli,'batch','--dataset',folder],check=True,capture_output=True)
            self.assertEqual(raw.read_bytes(),original)
            source.rename(dataset/'offline')  # Remove the source inventory as well as the native clip.
            atlas = Atlas(store)
            self.assertIn(uid,atlas.db)
            path = atlas.file(uid)
            self.assertEqual(atlas.options['count'],'1')
            self.assertEqual(Path(subprocess.check_output(lookup,text=True).strip()),path)
            self.assertEqual(atlas.motion(uid,0),motion.packet(motion.read(path),0))
            path.unlink()
            with self.assertRaises(FileNotFoundError):
                atlas.file(uid)
            atlas.refresh()
            self.assertNotIn(uid,atlas.db)

    def test_clip_index_lookup_and_rank_are_independent(self):
        entries = [catalog.Entry(uid,'style','Walk','accepted','Forward',1,rank,'{}','','catalog',False)
                   for rank,uid in enumerate(('bb','aa-release','aa','cc'))]
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder)/catalog.INDEX
            catalog.write_index(path,{})
            self.assertEqual(catalog.read_index(path),{})
            self.assertIsNone(catalog.lookup(path,'aa'))
            catalog.write_index(path,{e.uid:e for e in entries})
            self.assertEqual(list(catalog.read_index(path).values()),entries)
            for e in entries:
                self.assertEqual(catalog.lookup(path,e.uid),e)
            for uid in ('','aa-pending','zz'):
                self.assertIsNone(catalog.lookup(path,uid))
            path.write_bytes(path.read_bytes()[:-1])
            with self.assertRaisesRegex(ValueError,'offsets'):
                catalog.read_index(path)

    def test_native_rows_and_missing_observations(self):
        row = dict(clip_id='two spans',fps=60,valid_spans=[[7,9],[11,13]],
                   duration_s=4/60,release_split='train',whole_take_in_release=True)
        entry = catalog.Entry('example','style','Walk','accepted','Forward',4/60,0,json.dumps(row),'','catalog',True)
        xyz = np.arange(24,dtype=np.float32).reshape(4,2,3)
        xyz[1,1,1] = np.nan
        with tempfile.TemporaryDirectory() as root:
            with patch.object(poses,'pose',return_value=poses.Samples(xyz,['Hips','Head'],[-1,0])):
                path = motion.materialize(Path(root),root,entry)
            self.assertEqual(path,motion.path_for(root,entry._replace(uid='example-release',scope='release')))
            blob = path.read_bytes()
            magic,size = struct.unpack_from('<4sI',blob)
            self.assertEqual(magic,b'MOT1')
            header = json.loads(blob[8:8+size])
            self.assertEqual(header['source_record']['release_split'],'train')
            rows = list(struct.iter_unpack('<qId6f',blob[8+size:]))
            self.assertEqual([(n,s) for n,s,*_ in rows],[(7,0),(8,0),(11,1),(12,1)])
            self.assertAlmostEqual(rows[-1][2],12/60)
            clip = motion.read(path)
            samples,valid = clip.sites()
            head = motion.SITES.index('Head')
            self.assertEqual(valid[:,head].tolist(),[True,False,True,True])
            np.testing.assert_array_equal(samples[1,head],np.zeros(3))
            self.assertFalse(clip.sites('wxyz')[1].any())
            np.testing.assert_array_equal(np.frombuffer(motion.packet(clip,0),'<f4')[-2:],[0,1])
            path.write_bytes(blob[:-1])
            with self.assertRaisesRegex(ValueError,'payload length'):
                motion.read(path)

    def test_commanded_path_precedes_contact_flags(self):
        layout = motion.frame_type(1,False,2,True)
        self.assertEqual(layout.fields['goal'][1],32)
        self.assertEqual(layout.fields['contacts'][1],44)
        self.assertEqual(layout.itemsize,46)

    def test_world_rotations_at_half_turn(self):
        matrices = np.stack([np.eye(3),np.diag([1,-1,-1]),np.diag([-1,1,-1]),np.diag([-1,-1,1])])
        np.testing.assert_allclose(rotations.from_matrix(matrices),np.eye(4))
        half = np.sqrt(.5)
        local = np.array([[[half,0,0,half],[half,0,0,half]]])
        np.testing.assert_allclose(rotations.world(local,[-1,0])[0,1],[0,0,0,1],atol=1e-6)


if __name__=='__main__':
    unittest.main()
