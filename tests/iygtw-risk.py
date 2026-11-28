"""Boundary cases for the walking benchmark's tail and fall accounting."""
import runpy
import sys
import unittest
from pathlib import Path

bench = Path(__file__).resolve().parents[1] / "benches/iygtw"
sys.path.insert(0, str(bench))
risk = runpy.run_path(str(bench / "tail-risk.py"))


class WalkingRisk(unittest.TestCase):
    def test_fractional_upper_tail_and_ties(self):
        worst = risk["worst_percent"]
        self.assertAlmostEqual(worst(range(1, 24), 10), (23 + 22 + 0.3*21) / 2.3)
        self.assertEqual(worst([3, 3, 1], 50), 3)
        self.assertEqual(worst([5, 1], 0.5), 5)
        self.assertEqual(worst([5, 1], 100), 3)

    def test_fall_cannot_hide_the_rest_of_the_horizon(self):
        for length, fell in ((1, True), (240, True), (240, False)):
            trace = [dict(tick=i, velocity_x=0, velocity_z=0, command_x=0, command_z=0,
                          marker_RMS_m=0, upright="1") for i in range(1, length + 1)]
            trace[-1]["upright"] = "0" if fell else "1"
            missing = 240 - length
            expected = {"velocity_error_m/s": 1.6*missing/240, "peak_velocity_m/s": 0,
                        "peak_marker_m": 0, "marker_RMS_m": 0, "velocity_tick": 1, "marker_tick": 1,
                        "fell": int(fell), "loss": (1 + (missing + 1)/240) if fell else 0}
            risk["verify_trace"](trace, expected)

    def test_constraints_and_candidate_ties(self):
        published = dict(id=0, legacy=1, tail_return=1, mean_loss=1, cvar=1, falls=1,
                         fallen_ticks=5, tail_marker=.2, max_peak=4, tail_peak=3)
        eligible = dict(published, id=2, max_peak=3, tail_peak=2)
        censored = dict(eligible, id=3, fallen_ticks=6, max_peak=1, tail_peak=1)
        poses = dict(eligible, id=4, tail_marker=.3, max_peak=.5, tail_peak=.5)
        order = risk["ranks"]([poses, censored, eligible, dict(eligible, id=1), published])
        for method in ("minimax", "tail-peak"):
            self.assertEqual([r["id"] for r in order[method]], [1, 2, 0])


if __name__ == "__main__":
    unittest.main()
