"""Check the full-source geometry and contact clock in the Kimodo training environment."""
import importlib
from pathlib import Path
import struct
import sys
import unittest

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "benches/iygtw"))
study = importlib.import_module("straight-study")


class StraightWalk(unittest.TestCase):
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


if __name__ == "__main__":
    unittest.main()
