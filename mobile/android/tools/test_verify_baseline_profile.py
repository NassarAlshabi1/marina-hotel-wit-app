#!/usr/bin/env python3
"""Unit tests for verify_baseline_profile.py (stdlib unittest).

Run: python3 -m unittest discover -s mobile/android/tools -v
"""

import tempfile
import unittest
from pathlib import Path

import verify_baseline_profile as verifier

MAIN_ACTIVITY = """package com.marina.marina

class MainActivity {
    fun onCreate() {}
}
"""

MARINA_APP = """package com.marina.marina

class MarinaApp {
    fun onCreate() {}
}
"""

SCREEN = """package com.marina.marina.navigation

sealed class Screen {
    object Login : Screen()
}
"""

LOGIN_SCREEN = """package com.marina.marina.presentation.login

fun LoginScreen() {}
"""

GOOD_PROFILE = """\
HSPLcom/marina/marina/MarinaApp;->onCreate()V
Lcom/marina/marina/Hilt_MarinaApp;
HSPLcom/marina/marina/MainActivity;->onCreate(Landroid/os/Bundle;)V
Lcom/marina/marina/navigation/Screen$Login;
Lcom/marina/marina/presentation/login/LoginScreenKt;
Landroidx/compose/runtime/Composer;
"""


class VerifyBaselineProfileTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        root = Path(self.tmp.name)
        self.src = root / "kotlin"
        files = {
            "com/marina/marina/MainActivity.kt": MAIN_ACTIVITY,
            "com/marina/marina/MarinaApp.kt": MARINA_APP,
            "com/marina/marina/navigation/Screen.kt": SCREEN,
            "com/marina/marina/presentation/login/LoginScreen.kt": LOGIN_SCREEN,
        }
        for rel, text in files.items():
            path = self.src / rel
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(text, encoding="utf-8")
        self.profile = root / "baseline-prof.txt"

    def tearDown(self):
        self.tmp.cleanup()

    def check(self, profile_text):
        self.profile.write_text(profile_text, encoding="utf-8")
        return verifier.verify(self.profile, self.src)

    def test_good_profile_passes(self):
        self.assertEqual([], self.check(GOOD_PROFILE))

    def test_renamed_class_is_caught(self):
        errors = self.check(GOOD_PROFILE + "Lcom/marina/marina/RenamedAway;\n")
        self.assertTrue(any("RenamedAway" in e for e in errors), errors)

    def test_renamed_method_is_caught(self):
        errors = self.check(
            GOOD_PROFILE + "HSPLcom/marina/marina/MainActivity;->gone()V\n"
        )
        self.assertTrue(any("gone" in e for e in errors), errors)

    def test_duplicate_and_malformed_are_caught(self):
        errors = self.check(GOOD_PROFILE + GOOD_PROFILE.splitlines()[0] + "\nnot a rule\n")
        self.assertTrue(any("duplicate" in e for e in errors), errors)
        self.assertTrue(any("malformed" in e for e in errors), errors)

    def test_missing_core_class_is_caught(self):
        errors = self.check("Lcom/marina/marina/MainActivity;\n")
        self.assertTrue(any("MarinaApp" in e for e in errors), errors)

    def test_empty_profile_is_caught(self):
        self.assertTrue(self.check("\n"))


if __name__ == "__main__":
    unittest.main()
