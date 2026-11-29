"""Check the full-source geometry and contact clock in the Kimodo training environment."""
import importlib
import math
from pathlib import Path
import struct
import sys
import tempfile
import unittest

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "benches/iygtw"))
study = importlib.import_module("straight-study")


curriculum = importlib.import_module("walk-curriculum")
dagger = importlib.import_module("dagger-joystick")
tracking = importlib.import_module("tracking-first")
commands = importlib.import_module("command-response")


class StraightWalk(unittest.TestCase):
    def test_speed_and_wrapped_travel_direction_are_measured_separately(self):
        def velocity(speed, degrees):
            return (speed*math.sin(math.radians(degrees)), speed*math.cos(math.radians(degrees)))
        result = commands.settled(velocity(1.2, 359), [velocity(0.7, 1)]*30)
        self.assertAlmostEqual(result["speed_error"], 0.5)
        self.assertAlmostEqual(result["angle_error"], 2)
        self.assertIsNone(commands.settled((0, 0), [(0.1, 0)]*30)["angle_error"])
        self.assertIsNone(commands.settled((0, 1), [(0, 0)]*30)["angle_error"])

    def test_tracking_first_changes_only_the_order_of_the_paired_batches(self):
        interleaved, first = (tracking.schedule(a) for a in tracking.ARMS)
        for plan, counts in ((interleaved, [8]*4), (first, [16, 8, 5, 3])):
            self.assertEqual([b for b in plan if b < 32], tracking.schedule("reference-only"))
            self.assertEqual([b for b in plan if b >= 32], list(range(32, 64)))
            self.assertEqual([sum(b < 32 for b in plan[i:i+16]) for i in range(0, 64, 16)], counts)

    def test_stopping_early_cannot_hide_a_large_reference_miss(self):
        good = dict(fell=0, warmup_ticks=60, frames=150, pelvis_peak_m=0.1,
                    physical_ankle_peak_m=0.2, wrong_contacts=0)
        reference = tracking.reference_cost([good]*24)
        missed = tracking.reference_cost([good]*23+[dict(good, physical_ankle_peak_m=2.0, wrong_contacts=150)])
        fallen = tracking.reference_cost([good]*23+[dict(good, fell=1, frames=0, warmup_ticks=5,
                                                       pelvis_peak_m=0, physical_ankle_peak_m=0)])
        self.assertGreater(missed, reference)
        self.assertGreater(fallen, missed)

    def test_world_target_keeps_pelvis_sway_and_yaw(self):
        local = np.zeros((3, 3, 3))
        local[:, :, 1] = 0.9
        local[:, 1, 0], local[:, 2, 2] = 0.25, 0.40
        root = np.array([[3., 1., -2.], [2.9, 1., -1.], [3., 1., 0.]])
        yaw = np.array([0., np.pi/6, 0.])
        forward = np.column_stack((np.sin(yaw), np.zeros(3), np.cos(yaw)))
        world, distance = study.fixed_markers(local, root, forward)
        self.assertAlmostEqual(distance, 2.0)
        np.testing.assert_allclose(world[1, 0], [0.1, 0.9, 1.0])
        np.testing.assert_allclose(world[1, 1], [0.1 + 0.25*np.cos(yaw[1]), 0.9, 1.125])
        np.testing.assert_allclose(world[1, 2], [-0.1, 0.9, 1.0+0.4*np.cos(yaw[1])])

    def test_all_150_frames_survive_the_packed_windows(self):
        points = np.arange(150)[:, None, None]*np.ones((1, 17, 3))/1000
        data = study.windows(points, 13, 5.36)
        size = study.pack.RECORD_BYTES
        values = []
        for i in range(5):
            self.assertEqual(struct.unpack_from("<4H", data, i*size), (0, 13, 4967, 5360))
            values.extend(np.frombuffer(data[i*size+8:(i+1)*size], dtype="<i2").reshape(32,17,3)[:, 0, 0])
        self.assertEqual(values, list(range(150))+[149]*10)

    def test_toe_contact_resets_the_swing_age(self):
        labels = np.zeros((4, 6), dtype=bool)
        labels[1, 4] = True
        labels[[0, 2, 3], 0] = True
        sides = ((72, 40, 4), (67, 12, 1))
        raw = np.frombuffer(study.swing_age(labels, sides), dtype="u1").reshape(4,2)
        self.assertEqual(raw[:, 0].tolist(), [1, 0, 1, 2])
        self.assertEqual(raw[:, 1].tolist(), [0, 1, 0, 0])

    def test_fall_on_final_frame_and_missing_frames(self):
        row = dict(take="8", warmup_ticks="60", frames="150", fell="1", joint_peak_m="0.4")
        study.check_trial(row)
        with self.assertRaises(ValueError):
            study.check_trial(dict(row, frames="149", fell="0"))
        with self.assertRaises(ValueError):
            study.check_trial(dict(row, joint_peak_m="nan"))

    def test_contact_gap_counts_both_soles_airborne_together(self):
        ages = np.zeros((150, 2), dtype=np.uint8)
        ages[:7, 0] = 1
        ages[[1, 2, 4, 5, 6, 8], 1] = 1
        contact = bytes(study.CONTACT_BYTES + 2) + ages.tobytes()
        self.assertEqual(curriculum.contact_gap(contact, 1), (3, 5))

    def test_schedules_give_both_arms_the_same_batches(self):
        ids = list(range(768))
        plan = curriculum.batch_plan(ids, {i: (i, 0) for i in ids})
        staged, shuffled = (plan[k] for k in ("staged", "shuffled"))
        batches = plan["batches"]
        self.assertEqual(sorted(j for i in staged[:48] for j in batches[i]), ids)
        self.assertEqual(sorted(staged[:48]), sorted(shuffled[:48]))
        self.assertNotEqual(staged[:48], shuffled[:48])
        self.assertEqual(staged[48:], shuffled[48:])
        for i in range(48):
            self.assertEqual({j//256 for j in batches[i]}, {i//16})

    def test_joystick_training_draws_cover_every_synthetic_walk(self):
        def record(subject, take):
            return struct.pack("<2H", subject, take) + bytes(study.pack.RECORD_BYTES-4)
        real = b"".join(record(7, i) for i in range(16))
        synthetic = b"".join(record(0, i+1) for i in range(768))
        with tempfile.TemporaryDirectory() as tmp:
            folder = Path(tmp)
            (folder / "validation.bin").write_bytes(study.pack.packed_corpus(real+synthetic, record(8, 1)))
            dagger.game.training_banks(folder)
            visits = []
            for i in range(64):
                fit, _ = study.pack.corpus_splits((folder / f"batch-{i:02}.bin").read_bytes())
                ids = study.pack.recording_ids(fit)
                self.assertEqual([s for s, _ in ids], [7]*12+[0]*12)
                visits.extend(ids)
            self.assertEqual(sorted(t for s, t in visits if not s), list(range(1, 769)))
            self.assertEqual([visits.count((7, i)) for i in range(16)], [48]*16)

    def test_joystick_imitation_gradient_through_both_layers(self):
        rng = np.random.default_rng(23)
        w = rng.normal(0, 0.12, 436)
        samples = rng.normal(0, 0.5, (13, 27))
        samples[:, 22] = rng.uniform(0, 1, 13)
        direction = rng.normal(size=436)
        def loss(v):
            hidden = v[:368].reshape(16, 23)
            head = v[368:].reshape(4, 17)
            h = np.tanh(samples[:, :22] @ hidden[:, :-1].T + hidden[:, -1])
            action = np.tanh(h @ head[:, :-1].T + head[:, -1])
            return np.mean((action * samples[:, 22:23] - np.clip(samples[:, 23:], -1, 1))**2)
        slope = (loss(w + 1e-5*direction) - loss(w - 1e-5*direction))/2e-5
        self.assertAlmostEqual(dagger.imitation_gradient(w, samples) @ direction, slope, places=6)



if __name__ == "__main__":
    unittest.main()
