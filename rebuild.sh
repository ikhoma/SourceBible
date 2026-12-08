#!/bin/zsh
set -e

cd "$(dirname "$0")"

# ── Python version floor ──────────────────────────────────────────────────────
# build_db.py uses 3.10+ syntax (dict[str, int] at :1844), so a 3.9 interpreter
# dies ~10 minutes in, after the Macula import. Fail here instead, in a second,
# and print WHICH python3 was picked up — /usr/bin/python3 is Apple's 3.9.6 and
# sits second in PATH, so a broken PATH is the likely cause, not a missing build.
python3 - <<'PY'
import sys
need = (3, 10)
got = sys.version.split()[0]
if sys.version_info < need:
    sys.stderr.write(
        "\n✗ python3 is %s at %s\n"
        "  this build needs >= %d.%d (build_db.py uses 3.10+ syntax)\n"
        "  /usr/bin/python3 is Apple's 3.9 — put a newer python3 first in PATH\n\n"
        % (got, sys.executable, need[0], need[1]))
    raise SystemExit(1)
print("▸ python3 %s at %s" % (got, sys.executable))
PY

# ADR-041: build_word_rendering.py (наприкінці) лематизує RST через pymorphy3.
# Перевіряємо ТУТ, а не через 10 хвилин білду.
python3 -c "import pymorphy3" 2>/dev/null || {
  echo "\n✗ pymorphy3 не встановлено: python3 -m pip install --user --break-system-packages -r requirements-build.txt\n"; exit 1; }

echo "\n▸ Building ASV module from OpenBible ASV Interlinear (ADR-042)..."
# data/obi-asv (закріплений коміт, маніфест data/asv/obi-asv.SHA256SUMS) → data/ASV.SQLite3 +
# ASV.commentaries.SQLite3 + ASV.alignment.tsv. Еталони (Бут 22:8, Мт 26:26 …) і гейти кількості
# зашиті в скрипт; провал = ненульовий код, `set -e` спиняє білд ДО build_db.py.
python3 scripts/build_asv_module.py

echo "\n▸ Building database..."
python3 scripts/build_db.py

echo "\n▸ Verifying ASV ↔ Macula (ADR-042: head token = slot head, word bounds, unmatched)..."
python3 scripts/verify_asv_alignment.py sourcebible.db

echo "\n▸ Building verse_org (versification: Original tab + cross-references, ADR-028)..."
# Curated + O2-verified mapping of each translation verse → Macula (Hebrew/Greek).
# Exits non-zero on an unresolved CONFLICT; `set -e` then aborts BEFORE the cp
# below, so a bad mapping never reaches the app bundle.
# NOTE: the old verse_map build step (build_verse_map.py) is gone — cross-refs and
# concordance display now resolve through verse_org (ADR-028 phase 2).
python3 scripts/build_versification.py sourcebible.db

echo "\n▸ Indexing verse_org reverse hop (original → translation)..."
# Used by cross-refs and concordance display; kept out of the frozen
# build_versification.py on purpose (additive, no row data touched).
sqlite3 sourcebible.db "CREATE INDEX IF NOT EXISTS idx_verse_org_rev ON verse_org(translation, org_book_id, org_chapter, org_verse);"

echo "\n▸ Verifying parallel-translation alignment (ADR-028, bug-036)..."
# Панель «Переклади» читає вірш ІНШОГО перекладу, тож мусить іти через verse_org, а не
# через той самий номер. Гейт перевіряє еталони (Пісн 1:15, Пс 51, Еккл 5:1, Дан 4:1,
# Ос 13:16, 2Кор 11:33, 1Хр 5:27), контролі, де зсуву бути НЕ може, покриття мапінгу
# і матрицю розходжень проти замороженої базової. `set -e` спиняє білд ДО cp у бандл.
python3 scripts/verify_parallel_alignment.py sourcebible.db

echo "\n▸ Verifying commentary alignment (ADR-027 Інваріант 1)..."
# Індекс коментарів — в org-координатах; читач бачить номер СВОГО перекладу. Гейт
# перевіряє той самий хоп, що DatabaseService.commentaryAnchor: еталони (UBIO Пс 51:3,
# RST Пс 22:1, KJV Пс 51:1 з надписом), контролі без зсуву і досяжність усіх координат
# індексу. Модуль коментарів будується окремо (build_commentary_db.py) — тут читається
# бандл-копія, тож гейт ловить і ребілд ядра, що зламав би вже наявний модуль.
python3 scripts/verify_commentary_alignment.py sourcebible.db SourceBible/Resources/commentaries-en.db

# Коментарі НЕ імпортуються в sourcebible.db: з ADR-027 вони живуть лише в
# commentaries-en.db (scripts/build_commentary_db.py, той бере парсери з
# import_commentaries.py як модуль). Старий виклик import_commentaries.py тут
# щоразу дописував мертві comments/comment_verses (~101 МБ) у бандл — 2026-11-05.

echo "\n▸ Synthesizing glosses..."
python3 scripts/process_glosses.py sourcebible.db

echo "\n▸ Checking gloss coverage (bug-051)..."
# Рахує ДИСПЛЕЙНІ СЛОВА, не токени: склейка слотів гасить 91% порожніх токенів,
# тож токенна метрика показала б регресію там, де користувач нічого не бачить.
# Плюс пастка на H853: суфіксне אֹתָם мусить лишатись «them», а не «— them».
python3 scripts/check_gloss_coverage.py sourcebible.db

echo "\n▸ Regenerating Strong's merge map (bug-045)..."
# StrongsMergeMap.swift виведений із word.lemma / word.gloss, тобто з ЦІЄЇ бази.
# Без перегенерації він описував би стан, якого вже немає, і конкорданс мовчки
# зливав би не те. Скрипт читає базу в mode=ro (нічого в неї не пише) і містить
# еталони: H835/H835a мусять злитись, а H2617/H2617a (hesed I «вірна любов» проти
# hesed II «ганьба»), H871/H871a і Єремія — ні. Розходження = ненульовий код виходу,
# і `set -e` спиняє білд ДО cp у бандл.
python3 scripts/build_strongs_merge_map.py sourcebible.db

echo "\n▸ Building word renderings — «Translated as» (ADR-041)..."
# Як переклад читанки передає кожне слово оригіналу: рядок на кожне входження
# (KJV/ASV/RST; NASB свідомо пропущено). Порт VerseParser + verseWordSegmentPairs.
# Після merge map — ключ групи Strong's той самий, що в Usage (bug-045).
# Потрібен pymorphy3 (лематизація RST): pip install -r requirements-build.txt
# Еталони hesed (KJV 245 «mercy», ASV 237 «lovingkindness», H2617a окремо) —
# розходження = ненульовий код, і `set -e` спиняє білд ДО cp у бандл.
python3 scripts/build_word_rendering.py sourcebible.db

echo "\n▸ Finalizing bundle copy (drops what the app never reads)..."
# Повна sourcebible.db у корені лишається недоторканою — її читають скрипти й
# дослідження. У бандл іде копія без word.lemma/language, з обнуленими
# word.gloss/gloss_macula (колонки лишаються: Swift читає їх у COALESCE) і без
# idx_word_verse. Скрипт перевіряє, що показана глоса не змінилась.
python3 scripts/finalize_bundle_db.py --kind core sourcebible.db sourcebible.bundle.db

echo "\n▸ Checking bundle DB composition and size..."
# Будь-яка таблиця поза allow-list, недочищені колонки/індекси, база > ліміту або
# побічні файли в SourceBible/ = ненульовий код, і `set -e` спиняє білд ДО копіювання
# в бандл. Нова таблиця = додати її в allow-list тим самим комітом, що й код, який її читає.
python3 scripts/check_bundle_db.py --kind core sourcebible.bundle.db --app-dir SourceBible

echo "\n▸ Copying to app bundle..."
mv sourcebible.bundle.db SourceBible/Resources/sourcebible.db

echo "\n✓ Done. Open Xcode and do ⇧⌘K → Run."
