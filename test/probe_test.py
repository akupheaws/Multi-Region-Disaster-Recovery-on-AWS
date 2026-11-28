from itertools import product
from pathlib import Path
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "infra"))
from probe import recovery_signals


class WriterPromotionTests(unittest.TestCase):
    def test_only_complete_east_loss_with_eligible_west_triggers_promotion(self):
        for states in product((False, True), repeat=6):
            expected = states == (False, False, True, True, True, True)
            with self.subTest(states=states):
                self.assertEqual(recovery_signals(*states)["EastOutageWithWestReady"], expected)
