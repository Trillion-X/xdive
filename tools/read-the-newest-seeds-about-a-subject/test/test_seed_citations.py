"""Fixture tests for read-data/seed_citations.py. No database: every row here is a planted test fixture."""

import os
import sys
import unittest

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "read-data"))

import seed_citations as sc  # noqa: E402

OLD_DECISION = {
    "id": "fixture:decision-hooks-off",
    "words": "keep the hooks off until the seeds check is proven",
    "at": "2026-12-01T10:00:00-06:00",
    "came_from": {},
}
NEWER_CONTRADICTION_NAMES_NOTHING = {
    "id": "fixture:hooks-on-unnamed",
    "words": "turn the hooks on now",
    "at": "2026-12-10T10:00:00-06:00",
    "came_from": {},
}
NEWER_CONTRADICTION_NAMES_DECISION = {
    "id": "fixture:hooks-on-replaces",
    "words": "turn the hooks on now; this replaces the hooks-off decision",
    "at": "2026-12-15T10:00:00-06:00",
    "came_from": {"replaces": ["fixture:decision-hooks-off"]},
}
OTHER_SUBJECT = {
    "id": "fixture:voice-note",
    "words": "the voice plan step is V27",
    "at": "2026-12-16T10:00:00-06:00",
    "came_from": {},
}


class SubjectRows(unittest.TestCase):
    def test_subject_rows_are_newest_first_and_only_that_subject(self):
        rows = [OLD_DECISION, NEWER_CONTRADICTION_NAMES_NOTHING, OTHER_SUBJECT, NEWER_CONTRADICTION_NAMES_DECISION]
        got = [row["id"] for row in sc.subject_rows(rows, "hooks")]
        self.assertEqual(
            got,
            ["fixture:hooks-on-replaces", "fixture:hooks-on-unnamed", "fixture:decision-hooks-off"],
        )

    def test_his_words_counts_as_the_subject(self):
        row = {"id": "fixture:his", "words": "", "his_words": "Hooks matter", "at": "2026-12-02T09:00:00-06:00", "came_from": {}}
        self.assertEqual([r["id"] for r in sc.subject_rows([row], "hooks")], ["fixture:his"])


class StateAnswerCheck(unittest.TestCase):
    NOW = [
        NEWER_CONTRADICTION_NAMES_DECISION,
        NEWER_CONTRADICTION_NAMES_NOTHING,
        OLD_DECISION,
        OTHER_SUBJECT,
    ]

    def answer(self, ids):
        return {"subject": "hooks", "read_seed_ids": ids, "statement": "hooks are the subject"}

    def test_newest_first_subject_ids_pass(self):
        ok, reasons = sc.check_state_answer(
            self.answer(["fixture:hooks-on-replaces", "fixture:hooks-on-unnamed", "fixture:decision-hooks-off"]), self.NOW
        )
        self.assertTrue(ok, reasons)

    def test_no_ids_refuses(self):
        ok, reasons = sc.check_state_answer(self.answer([]), self.NOW)
        self.assertFalse(ok)
        self.assertIn("answer names no seed ids it read", reasons)

    def test_id_from_another_subject_refuses(self):
        ok, reasons = sc.check_state_answer(self.answer(["fixture:hooks-on-replaces", "fixture:voice-note"]), self.NOW)
        self.assertFalse(ok)
        self.assertTrue(any("not rows of this subject" in reason for reason in reasons))

    def test_out_of_order_ids_refuse(self):
        ok, reasons = sc.check_state_answer(
            self.answer(["fixture:hooks-on-replaces", "fixture:decision-hooks-off", "fixture:hooks-on-unnamed"]), self.NOW
        )
        self.assertFalse(ok)
        self.assertIn("cited ids are not in newest-first order", reasons)

    def test_skipping_the_newest_row_refuses(self):
        ok, reasons = sc.check_state_answer(self.answer(["fixture:hooks-on-unnamed"]), self.NOW)
        self.assertFalse(ok)
        self.assertTrue(any("not the newest row" in reason for reason in reasons))


if __name__ == "__main__":
    unittest.main()
