"""Наглядное сравнение реальных маршрутов из results/routes.csv."""
import csv
import json
from pathlib import Path
from main import diagnose

path = Path(__file__).resolve().parent / "results" / "routes.csv"
with path.open(encoding="utf-8-sig", newline="") as file:
    rows = {row[0]: row for row in csv.reader(file, delimiter=";")}


def reproduce(key):
    answers = json.loads(rows[key][2])
    data = diagnose(answers)
    ids = tuple(step["id"] for step in data["runbook"])
    if " > ".join(ids) != rows[key][-1]:
        raise ValueError("План отличается от выгрузки " + key)
    print(key, answers)
    print([(r["cause"],r["score"]) for r in data["results"]])
    print(" > ".join(ids))
    return ids


for left, right, expected in [("B1406","B1408",False), ("B0862","B1526",True)]:
    a, b = reproduce(left), reproduce(right)
    print("Совпадает набор операций:", set(a)==set(b))
    print("Совпадает порядок (критерий таблицы 3.4):", a==b, "\n")
    if set(a)!=set(b) or (a==b)!=expected:
        raise ValueError("Не совпало с ожидаемым результатом")
