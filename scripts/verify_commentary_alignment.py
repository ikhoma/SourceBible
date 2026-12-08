#!/usr/bin/env python3
"""Гейт вирівнювання коментарів (ADR-027 Інваріант 1, знахідка 2026-11-29).

Індекс `comment_verses` у `commentaries-en.db` лежить у координатах ОРИГІНАЛУ (org,
Macula). Читач бачить номер СВОГО перекладу, а він — не ключ: у LXX-нумерованих
перекладах (UBIO, RST, GRM) Пс N = євр. Пс N+1, а KJV/ASV/NASB вливають надпис псалма
у вірш 1. До 1.0.2 застосунок шукав коментар за сирим номером читача — Огієнко Пс 51:3
«Чого хвалишся злом» показував коментар на «Have mercy upon me» (1 535 віршів UBIO).

Правильний шлях — той самий, що `DatabaseService.commentaryAnchor` (Swift):
    вірш читача → verse_org (рядки `superscription` останні) → org → секція.
Скрипт перевіряє його на еталонах, на контролях, де зсуву бути НЕ може, і на
структурному інваріанті «кожна координата індексу досяжна з якогось перекладу».

Запуск (бази тільки для читання):
    python3 scripts/verify_commentary_alignment.py [sourcebible.db] [commentaries-en.db]

Ненульовий код виходу = не вирівняно. Друкує очікуване поруч з отриманим.
"""

from __future__ import annotations

import sqlite3
import sys

CORE_DEFAULT = "sourcebible.db"
COMMENTARY_DEFAULT = "SourceBible/Resources/commentaries-en.db"

# ── Еталони ───────────────────────────────────────────────────────────────────
# (переклад читача, книга, глава, вірш, джерело) → початок тексту секції | None.
# None = секції бути НЕ може (у вірша немає оригіналу / автор не коментує).
# Заміряно 2026-12-03 на бандл-базах 1.0.1.
ANCHORS: list[tuple[str, str, int, int, str, str | None]] = [
    # Псалтир у LXX-нумерації — зсув на ГЛАВУ (саме те, що бачив Іван).
    ("UBIO", "PSA", 51, 3, "Spurgeon-TOD", "Why boastest thou"),    # «Чого хвалишся злом»
    ("UBIO", "PSA", 51, 3, "Calvin", "Why boastest thou"),
    ("UBIO", "PSA", 22, 1, "Spurgeon-TOD", "The Lord is my shepherd"),
    ("RST", "PSA", 22, 1, "Spurgeon-TOD", "The Lord is my shepherd"),
    ("RST", "PSA", 50, 3, "Spurgeon-TOD", "Have mercy upon me"),    # «Помилуй меня, Боже»
    ("RST", "PSA", 50, 3, "Calvin", "Have mercy upon me"),
    # KJV-родина: надпис влитий у вірш 1 → якір = змістовий вірш (bug-058), не надпис.
    ("KJV", "PSA", 51, 1, "Spurgeon-TOD", "Have mercy upon me"),
    ("KJV", "PSA", 51, 1, "Calvin", "Have mercy upon me"),
    # ── Контролі протилежної помилки: тут зсуву БУТИ НЕ МОЖЕ ──
    ("KJV", "PSA", 23, 1, "Spurgeon-TOD", "The Lord is my shepherd"),
    ("KJV", "PSA", 23, 1, "Calvin", "Jehovah is my shepherd"),
    ("KJV", "GEN", 1, 1, "Calvin", "In the beginning"),
    ("KJV", "JHN", 3, 16, "Calvin", "For God so loved the world"),
    ("UBIO", "JHN", 3, 16, "Calvin", "For God so loved the world"),
    ("RST", "ROM", 5, 1, "Calvin", "Being then justified"),
]

# Координати індексу, до яких не веде жоден вірш жодного перекладу. Заміряно 2026-12-03:
# 5 — усі неіснуючі вірші з самих джерел (EPH 1:24, EPH 2:23, GEN 3:25, ISA 6:14, PHP 3:22).
# Більше = імпорт коментарів записав координати не в org (сира нумерація джерела).
UNREACHABLE_BASELINE = 5

SECTION_SQL = """
    SELECT c.text FROM c.comments c
    JOIN c.comment_verses cv ON cv.key = c.key
    WHERE cv.book_id = ? AND cv.chapter = ? AND cv.verse = ?
      AND c.source = ?
      AND c.start_verse != 0
      AND c.text IS NOT NULL
      AND TRIM(c.text, char(32) || char(9) || char(10) || char(13)) <> ''
    ORDER BY c.key
    LIMIT 1
"""

failures: list[str] = []


def fail(msg: str) -> None:
    failures.append(msg)
    print(f"  ✗ {msg}")


def load_anchors(db: sqlite3.Connection) -> dict:
    """(переклад, книга, глава, вірш) → org (книга, глава, вірш) | None.

    Той самий порядок, що `orgRef` (Swift): рядки надпису — останніми, тож якір =
    змістовий вірш. None = рядки є, але оригіналу немає (org NULL)."""
    anchors: dict = {}
    sql = """SELECT translation, book_id, chapter, verse, org_book_id, org_chapter, org_verse
             FROM verse_org
             ORDER BY translation, book_id, chapter, verse,
                      (source = 'superscription'), org_chapter, org_verse"""
    for t, b, ch, v, ob, oc, ov in db.execute(sql):
        key = (t, b, ch, v)
        if key not in anchors or anchors[key] is None:
            anchors[key] = (ob, oc, ov) if ob is not None else anchors.get(key)
    return anchors


def commentary_anchor(anchors: dict, t: str, b: str, ch: int, v: int):
    """Дзеркало `DatabaseService.commentaryAnchor`: немає рядків → identity; org NULL → None."""
    key = (t, b, ch, v)
    if key not in anchors:
        return (b, ch, v)
    return anchors[key]


def section_text(db: sqlite3.Connection, ref, source: str) -> str | None:
    if ref is None:
        return None
    row = db.execute(SECTION_SQL, (*ref, source)).fetchone()
    return None if row is None else " ".join(row[0].split())


def main() -> int:
    args = [a for a in sys.argv[1:] if not a.startswith("--")]
    core = args[0] if args else CORE_DEFAULT
    commentary = args[1] if len(args) > 1 else COMMENTARY_DEFAULT

    db = sqlite3.connect(f"file:{core}?mode=ro", uri=True)
    db.execute("ATTACH ? AS c", (f"file:{commentary}?mode=ro",))
    anchors = load_anchors(db)
    print(f"▸ {core} + {commentary}: {len(anchors)} віршів у verse_org")

    # ── 1. Еталони ────────────────────────────────────────────────────────────
    print("\n▸ Еталонні вірші (через verse_org)")
    ran = 0
    for t, b, ch, v, source, want in ANCHORS:
        ref = commentary_anchor(anchors, t, b, ch, v)
        got = section_text(db, ref, source)
        ok = (got is None) if want is None else (got is not None and got.startswith(want))
        line = (f"{t} {b} {ch}:{v} [{source}] → org {ref}: очікувано "
                f"«{want or 'секції немає'}», отримано «{(got or 'секції немає')[:40]}»")
        if ok:
            print(f"  ✓ {line}")
        else:
            fail(line)
        ran += 1
    # Гейт, що мовчки нічого не перевірив, звітує фальшиве «все добре».
    if ran != len(ANCHORS) or ran == 0:
        fail(f"перевірено {ran} еталонів із {len(ANCHORS)}")

    # ── 2. Контраст: зсунуті еталони за СИРИМ номером мусять давати ІНШЕ ─────
    # Якщо сирий номер дає той самий текст, еталон нічого не стереже (дані змінились).
    print("\n▸ Контраст із сирим номером (старий баг)")
    for t, b, ch, v, source, want in ANCHORS:
        ref = commentary_anchor(anchors, t, b, ch, v)
        if ref == (b, ch, v) or want is None:
            continue
        raw = section_text(db, (b, ch, v), source)
        if raw is not None and raw.startswith(want):
            fail(f"{t} {b} {ch}:{v} [{source}]: сирий номер теж дає «{want}» — еталон не стереже зсув")
        else:
            print(f"  ✓ {t} {b} {ch}:{v} [{source}]: сирий номер дав би «{(raw or 'нічого')[:30]}»")

    # ── 3. Інваріант: кожна координата індексу досяжна з якогось перекладу ────
    print("\n▸ Досяжність координат індексу")
    index = set(db.execute("SELECT DISTINCT book_id, chapter, verse FROM c.comment_verses"))
    orgs = set(db.execute("""SELECT DISTINCT org_book_id, org_chapter, org_verse
                             FROM verse_org WHERE org_book_id IS NOT NULL"""))
    unreachable = sorted(index - orgs)
    if len(unreachable) > UNREACHABLE_BASELINE:
        fail(f"{len(unreachable)} координат індексу недосяжні з жодного перекладу "
             f"(база {UNREACHABLE_BASELINE}) — імпорт писав не в org? перші: {unreachable[:8]}")
    else:
        print(f"  ✓ {len(index)} координат, недосяжних {len(unreachable)} "
              f"(≤ {UNREACHABLE_BASELINE}, неіснуючі вірші джерел): {unreachable}")

    print()
    if failures:
        print(f"✗ Провалів: {len(failures)}")
        return 1
    print("✓ Коментарі вирівняні через verse_org")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
