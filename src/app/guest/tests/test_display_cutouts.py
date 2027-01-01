#!/usr/bin/env python3
"""The camera housing for Omarchy's own bar (no VM needed).

    python3 src/app/guest/tests/test_display_cutouts.py
"""
import importlib.machinery
import importlib.util
import pathlib
import unittest

SCRIPT = pathlib.Path(__file__).resolve().parents[1] / "omacvm-display-cutouts"
loader = importlib.machinery.SourceFileLoader("cutouts", str(SCRIPT))
module = importlib.util.module_from_spec(importlib.util.spec_from_loader("cutouts", loader))
loader.exec_module(module)


def matches(panel, width, height):
    """Omarchy's rule (BarModel.js, cutoutPanel)."""
    return abs(width - panel["width"]) <= 4 and abs(height - panel["height"]) <= 4


class Cutouts(unittest.TestCase):
    def panel(self):
        return module.cutouts("OMACVM_DAMAGE=1\nOMACVM_FULLPANEL=663.5x848.5x32.0x1512.0x982.0\n")["panels"][0]

    def test_housing_in_pixels(self):
        panel = self.panel()
        self.assertEqual((panel["top"], panel["cutoutWidth"]), (64, 370))

    def test_the_panel_at_every_omarchy_scale(self):
        for more in range(8):
            self.assertTrue(matches(self.panel(), 3024 + more, 1964 + more), more)

    def test_not_the_full_screen_below_the_housing(self):
        self.assertFalse(matches(self.panel(), 3024, 1900))

    def test_no_housing(self):
        self.assertEqual(module.cutouts("OMACVM_DAMAGE=1\n"), {"panels": []})


if __name__ == "__main__":
    unittest.main()
