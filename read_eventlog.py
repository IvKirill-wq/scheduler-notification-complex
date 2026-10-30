#!/usr/bin/env python3
"""Чтение журнала запусков планировщика без установки sqlite3 —
модуль sqlite3 входит в стандартную библиотеку Python.

Запуск:
    python3 read_eventlog.py                      # найти базу самому
    python3 read_eventlog.py <путь к .db3> [N]    # явный путь, N строк
"""
import glob
import os
import sqlite3
import sys

CANDIDATES = [
    "taskscheduler/eventlog.db3",
    "/opt/schks-6.0.9/*/taskscheduler/eventlog.db3",
    "/opt/*/*/taskscheduler/eventlog.db3",
]


def find_db():
    found = []
    for pattern in CANDIDATES:
        found.extend(sorted(glob.glob(pattern)))
    return found


args = [a for a in sys.argv[1:]]
limit = 20
path = None

for a in args:
    if a.isdigit():
        limit = int(a)
    else:
        path = a

if path and not os.path.isfile(path):
    print(f"файла нет: {path}")
    path = None

if not path:
    found = find_db()
    if not found:
        print("журнал eventlog.db3 не найден. Укажите путь явно:")
        print("  python3 read_eventlog.py /opt/schks-6.0.9/schks_42001/taskscheduler/eventlog.db3")
        sys.exit(1)
    if len(found) > 1:
        print("найдено несколько журналов:")
        for f in found:
            print("   ", f)
        print("беру первый")
    path = found[0]

print(f"журнал: {path}  ({os.path.getsize(path)} байт)")
print()

con = sqlite3.connect(f"file:{path}?mode=ro", uri=True)
cur = con.cursor()

tables = [r[0] for r in cur.execute(
    "select name from sqlite_master where type='table' order by name")]
print("таблицы:", ", ".join(tables) or "нет")

for t in tables:
    cols = [r[1] for r in cur.execute(f'pragma table_info("{t}")')]
    count = cur.execute(f'select count(*) from "{t}"').fetchone()[0]
    print(f"\n=== {t} — {count} строк")
    print("колонки:", ", ".join(cols))
    if not count:
        continue
    order = ""
    for c in cols:
        if c.lower() in ("id", "rowid", "date", "datetime", "time", "created", "timestamp"):
            order = f' order by "{c}" desc'
            break
    for row in cur.execute(f'select * from "{t}"{order} limit {limit}'):
        print("  " + " | ".join(f"{c}={str(v)[:60]}" for c, v in zip(cols, row)))
con.close()
