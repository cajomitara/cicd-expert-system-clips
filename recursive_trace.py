import csv
import json
import sys
from collections import defaultdict
from graphlib import TopologicalSorter
from pathlib import Path
import clips
import main as app

OUT = Path(__file__).resolve().parent / "results"
OUT.mkdir(exist_ok=True)


def check(condition, message):
    if not condition:
        raise AssertionError(message)


def save(name, header, rows):
    with (OUT / name).open("w", encoding="utf-8-sig", newline="") as file:
        writer = csv.writer(file, delimiter=";")
        writer.writerow(header)
        writer.writerows(rows)


def walk(answers, values):
    data = app.diagnose(answers)
    if data["results"] is not None:
        yield answers, data
        return
    key = next(q["key"] for q in data["questions"] if q["key"] not in answers)
    for value in values:
        yield from walk({**answers, key: value}, values)


def audit():
    env = app.environment()
    ops = {str(f["id"]): f for f in env.facts() if f.template.name == "operation"}
    deps = {key: (set(map(str, f["requires"])), set(map(str, f["after"])))
            for key, f in ops.items()}
    graph = {k: a | b for k, (a,b) in deps.items()}
    check(set(TopologicalSorter(graph).static_order()) == set(ops), "Неизвестная операция")
    print("Граф без циклов:", len(graph), "операций,", sum(map(len,graph.values())), "связей")
    groups = defaultdict(list)
    hits = defaultdict(list)
    rows, summary = [], []
    rules = {f"R{i:02}" for i in range(1,42)}
    expected = [(96,64,3,8,0),(768,768,2,11,1),(96,96,3,9,0),
                (384,312,3,11,0),(64,63,3,7,1),(120,84,2,9,1)]
    for mode, values in [('B',('yes','no')),('U',('unknown',))]:
        for stage in app.STAGE_NAMES:
            seqs = []
            for answers, data in walk({"stage":stage}, values):
                plan = data["runbook"]
                app.validate_runbook(plan)
                ids = tuple(s["id"] for s in plan)
                check(len(ids)==len(set(ids)) and plan[0]["role"]=="start", ids)
                for i, op in enumerate(ids):
                    req, after = deps[op]
                    check((req | (after & set(ids))) <= set(ids[:i]), (answers, op, ids))
                key = mode + str(len(rows)+1).zfill(4)
                fired = sorted({r["id"] for h in data["results"] for r in h["rules"]})
                for rule in fired:
                    hits[rule].append(key)
                if mode == 'B':
                    groups[ids].append((stage,key))
                    seqs.append(ids)
                rows.append([key,stage,json.dumps(answers), " ".join(fired), " > ".join(ids)])
            if seqs:
                stats = (len(seqs), len(set(seqs)), min(map(len,seqs)), max(map(len,seqs)),
                         sum("isolate" in seq for seq in seqs))
                summary.append((stage,*stats))
                print(stage,*stats,flush=True)
        print(mode,"покрыто",len(hits),"из 41. Остались:",sorted(rules-set(hits)))
    check([r[1:] for r in summary]==expected,summary)
    check(len(groups)==1381 and len(rows)==1534 and set(hits)==rules,"Проверить итоги")
    summary.append(("Все этапы",sum(r[1] for r in summary),len(groups),min(map(len,groups)),
                    max(map(len,groups)),sum(r[-1] for r in summary)))
    save("table34.csv",["Этап","Опросы","Варианты","Мин","Макс","Сбор"],summary)
    header = ["ID","Этап","Ответы","Правила","Порядок операций"]
    save("routes.csv",header,rows[:1528])
    save("unknown.csv",header,rows[1528:])
    save("coverage.csv",["Правило","Двоичные","Не знаю","Пример","Все ID"],
         [(r,sum(k[0]=="B" for k in v),sum(k[0]=="U" for k in v),v[0]," ".join(v))
          for r,v in sorted(hits.items())])
    plans = [(" > ".join(ids),len(entries)," ".join(sorted({s for s,k in entries})),
              " ".join(k for s,k in entries)) for ids,entries in groups.items()]
    header = ["Порядок операций","Опросы","Этапы","ID опросов"]
    save("plans.csv",header,plans)
    save("overlap.csv",header,[row for row in plans if " " in row[2]])
    print("Сумма по этапам",sum(r[2] for r in summary[:-1]),"после объединения",len(groups))
    print("Проверены зависимости всех 1534 маршрутов. Результаты в results")


if __name__ == '__main__' and 'trace' not in sys.argv:
    audit()


class Watch(clips.Router):
    def __init__(self):
        super().__init__("capture", 40)
        self.lines = []

    def query(self, name):
        return name == "stdout"

    def write(self, name, message):
        self.lines.append(message)


def trace(cycle=False):
    answers = {"stage":"post-deploy"}
    while True:
        data = app.diagnose(answers)
        if data["results"] is not None:
            break
        q = next(q for q in data["questions"] if q["key"] not in answers)
        key = q["key"]
        value = ("yes" if key in ("app-responds","errors-500","has-migrations")
                 else "unknown" if key=="rollback-fixes" else "no")
        answers[key] = value
        if not cycle:
            print(q["text"],value)
    env = app.environment()
    template = env.find_template("QUESTIONS::web-answer")
    for k,v in answers.items():
        template.assert_fact(name=clips.Symbol(k),value=clips.Symbol(v))
    env.run()
    results = app.recommendations(env)
    print("Гипотезы:",[(r["cause"],r["score"]) for r in results])
    if cycle:
        # Изменение только в отдельной среде CLIPS. Файлы приложения не меняются.
        release = next(f for f in env.facts() if f.template.name=="operation" and f["id"]=="release")
        release.modify_slots(requires=(clips.Symbol("migration"),))
        print("Искусственный цикл: release <-> migration")
    capture = Watch()
    env.add_router(capture)
    env.eval("(watch rules)")
    env.eval("(watch facts)")
    try:
        plan = app.runbook(env)
    except ValueError as error:
        if not cycle or "План не завершён" not in str(error):
            raise
        print("Ожидаемая ошибка:",error)
        blocked = {str(f["id"]) for f in env.facts() if f.template.name=="pending"}
        print("Остались pending:",sorted(blocked))
        check({"release","migration"}<=blocked,blocked)
    else:
        check(not cycle,"Циклическая зависимость не заблокировала выдачу")
        check(plan==data["runbook"],"Расхождение с diagnose")
        ids = [s["id"] for s in plan]
        print("План:",ids)
        check(ids.index("release")<ids.index("migration"),ids)
        (OUT/"mixed.json").write_text(json.dumps({"answers":answers,**data},ensure_ascii=False,indent=2),encoding="utf8")
    raw = "".join(capture.lines)
    (OUT/("cycle.txt" if cycle else "trace.txt")).write_text(raw,encoding="utf8")
    for line in raw.splitlines():
        if any(term in line for term in ("require-prerequisite","mark-ready","append-step",
                                         "(step ","(request ","(ready ","(pending ")):
            print(line)
    if not cycle:
        check("require-prerequisite" in raw and "mark-ready" in raw, "Нет трассы")


if __name__ == '__main__' and 'trace' in sys.argv:
    trace()
    trace(True)
