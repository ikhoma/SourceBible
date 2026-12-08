"""Тести verify_commentary_alignment: правило якоря коментаря (дзеркало Swift
`DatabaseService.commentaryAnchor`) на РЕАЛЬНИХ рядках verse_org.

Рядки взято з бандл-бази 1.0.1 (заміряно 2026-12-03), форма — як у таблиці:
(translation, book_id, chapter, verse, org_book_id, org_chapter, org_verse, source).
Без мережі й без бази:  python3 -m unittest discover scripts/tests
"""
import sqlite3
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
import verify_commentary_alignment as V  # noqa: E402

ROWS = [
    # KJV Пс 51:1 — надпис влитий у вірш 1: три рядки, змістовий (51:3) — ubs.
    ("KJV", "PSA", 51, 1, "PSA", 51, 3, "ubs"),
    ("KJV", "PSA", 51, 1, "PSA", 51, 1, "superscription"),
    ("KJV", "PSA", 51, 1, "PSA", 51, 2, "superscription"),
    # Огієнко/Синодальний — LXX-нумерація, зсув на главу.
    ("UBIO", "PSA", 51, 3, "PSA", 52, 3, "ubs"),
    ("RST", "PSA", 22, 1, "PSA", 23, 1, "ubs"),
    # Контроль: identity.
    ("KJV", "PSA", 23, 1, "PSA", 23, 1, "identity"),
    # Рядок є, оригіналу немає.
    ("UBIO", "XYZ", 1, 1, None, None, None, "none"),
]


def make_db() -> sqlite3.Connection:
    db = sqlite3.connect(":memory:")
    db.execute("""CREATE TABLE verse_org (translation TEXT, book_id TEXT, chapter INTEGER,
                  verse INTEGER, org_book_id TEXT, org_chapter INTEGER, org_verse INTEGER,
                  source TEXT)""")
    db.executemany("INSERT INTO verse_org VALUES (?,?,?,?,?,?,?,?)", ROWS)
    return db


class CommentaryAnchorTests(unittest.TestCase):
    def setUp(self):
        self.anchors = V.load_anchors(make_db())

    def anchor(self, *key):
        return V.commentary_anchor(self.anchors, *key)

    def test_superscription_rows_sort_last(self):
        # Якір KJV Пс 51:1 — змістовий вірш 51:3, а не надпис 51:1, навіть якщо надпис
        # має менший номер (саме тут сирий номер давав «нічого»).
        self.assertEqual(self.anchor("KJV", "PSA", 51, 1), ("PSA", 51, 3))

    def test_lxx_numbering_hops_a_chapter(self):
        self.assertEqual(self.anchor("UBIO", "PSA", 51, 3), ("PSA", 52, 3))
        self.assertEqual(self.anchor("RST", "PSA", 22, 1), ("PSA", 23, 1))

    def test_identity_control_does_not_shift(self):
        # Протилежна помилка: правило, що зсуває все, впаде тут.
        self.assertEqual(self.anchor("KJV", "PSA", 23, 1), ("PSA", 23, 1))

    def test_no_rows_falls_back_to_identity(self):
        self.assertEqual(self.anchor("GRM", "PSA", 22, 1), ("PSA", 22, 1))

    def test_rows_without_original_give_none(self):
        # Не сусідній вірш за тим самим номером — порожньо.
        self.assertIsNone(self.anchor("UBIO", "XYZ", 1, 1))

    def test_baseline_anchors_cover_both_directions(self):
        # Еталони мусять мати і зсунуті випадки, і контролі — інакше гейт однобокий.
        shifted = [a for a in V.ANCHORS if a[0] in ("UBIO", "RST") and a[1] == "PSA"]
        controls = [a for a in V.ANCHORS if (a[1], a[2]) in (("GEN", 1), ("JHN", 3))]
        self.assertGreaterEqual(len(shifted), 4)
        self.assertGreaterEqual(len(controls), 2)


if __name__ == "__main__":
    unittest.main()
