"""Independent layout, timing, missing-observation and sharing checks for MOT1."""
from pathlib import Path
import json
import struct
import tempfile
import unittest
from unittest.mock import patch

import numpy as np

import catalog
import motion
import poses
import rotations


class MotionTests(unittest.TestCase):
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
