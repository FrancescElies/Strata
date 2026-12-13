"""The line `strata-models.py` prints after a Qwen4 download, against the flag table that decides it.

It read "no server mode yet" from 0.2.27 until 0.2.29 - long after `STRATA_BUILD_FLAG_READY["serve"]`
was flipped to True and `setup.py`, `serve/qwen4_kind.py` and both `--serve` tests agreed the engine
serves.  Nothing tied the printed sentence to the table, so it stayed wrong.  This ties them.
"""
import importlib.util
import os
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "terminal"))
from strata_control import qwen4_family as Q  # noqa: E402


def load_models():
    spec = importlib.util.spec_from_file_location("strata_models", ROOT / "strata-models.py")
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


class EngineNote(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.m = load_models()

    def note(self, serves):
        real = Q.strata_serve_ready
        Q.strata_serve_ready = lambda: serves
        try:
            return self.m.engine_note()
        finally:
            Q.strata_serve_ready = real

    def test_the_table_says_the_engine_serves(self):
        self.assertTrue(Q.STRATA_BUILD_FLAG_READY["serve"])       # flipped in 0.2.29 (SHIP); the note follows it
        self.assertTrue(Q.strata_serve_ready())

    def test_the_note_follows_the_table(self):
        self.assertIn("server mode in this build", self.note(True))
        self.assertNotIn("no server mode yet", self.note(True))
        self.assertIn("no server mode yet", self.note(False))     # a checkout with an older engine still says so

    def test_the_command_it_names_is_one_launch_takes(self):
        note = self.note(True)
        self.assertIn(f"--family {Q.FAMILY} --model {self.m.recommended_build()[0]}", note)


if __name__ == "__main__":
    unittest.main()
