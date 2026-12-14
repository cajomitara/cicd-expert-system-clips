"""Локальный веб-интерфейс к базе знаний CLIPS."""
from collections import defaultdict
from hashlib import sha256
import json
from pathlib import Path
import re
from tempfile import NamedTemporaryFile
from threading import Lock, Timer
from time import time_ns
import webbrowser

import clips
from flask import Flask, jsonify, render_template, request, send_file

from runbook_pdf import make_pdf

ROOT = Path(__file__).resolve().parent
SAVED = ROOT / "saved"
LABELS = json.loads((ROOT / "labels.json").read_text(encoding="utf-8"))
storage_lock = Lock()
STAGE_NAMES = {
    "checkout": "Checkout", "build": "Build", "test": "Test", "deploy": "Deploy",
    "post-deploy": "Post-deploy", "unknown": "Неизвестно",
}
app = Flask(__name__)
app.config["MAX_CONTENT_LENGTH"] = 16384


def environment():
    env = clips.Environment()
    for filename in ("cicd_course.clp", "web.clp", "planner.clp", "actions.clp"):
        env.load(str(ROOT / filename))
    env.reset()
    return env


def question_catalog():
    env = environment()
    return {
        str(fact["attribute"]): {
            "text": fact["the-question"].strip().replace(" (yes/no/unknown)", ""),
            "options": list(map(str, fact["valid-answers"])),
            "specific": tuple(fact["precursors"][:2]) == ("stage", "is"),
        }
        for fact in env.facts() if fact.template.name == "question"
    }


QUESTIONS = question_catalog()


def recommendations(env):
    env.eval("(focus CHOOSE-CAUSES RECOMMENDATIONS)")
    env.run()
    evidence = defaultdict(list)
    actions = {}
    scores = {}
    for fact in env.facts():
        kind = fact.template.name
        if kind == "recommendation":
            actions[str(fact["cause"])] = {k: fact[k] for k in ("name", "stage", "action")}
        elif kind == "attribute" and fact["name"] == "recommendation":
            scores[str(fact["value"])] = fact["certainty"]
        elif kind == "evidence":
            cause = str(fact["cause"])
            premises = list(map(str, fact["premises"]))
            evidence[cause].append({
                "id": str(fact["id"]), "cause": cause, "conditions": " ".join(premises),
                "input": fact["input-cf"], "weight": fact["weight"],
                "contribution": fact["contribution"],
                "parents": [premises[i + 2] for i in range(0, len(premises), 4)
                            if premises[i] == "best-cause"],
            })

    def explain(cause):
        for rule in evidence[cause]:
            for parent in rule["parents"]:
                yield from explain(parent)
            yield rule

    return [
        dict(actions[cause], cause=cause, score=score, rules=list(explain(cause)))
        for cause, score in sorted(scores.items(), key=lambda item: -item[1])
        if score >= 20
    ]


def runbook(env):
    """Читаем порядок и переходы из фактов CLIPS, связываем их с текстами каталога."""
    env.eval("(focus PLAN)")
    env.run()
    operations = {}
    hints = defaultdict(list)
    paths = {}
    branches = defaultdict(list)
    steps = []
    for fact in env.facts():
        kind = fact.template.name
        if kind == "operation":
            operations[fact["id"]] = fact
        elif kind == "hint":
            hints[fact["name"]].append({k: fact[k] for k in ("system", "text", "url")})
        elif kind == "alternative":
            branches[fact["owner"]].append(fact)
        elif kind == "transition":
            paths[fact["source"], fact["branch"]] = fact["target"]
        elif kind == "step":
            steps.append(fact)

    steps.sort(key=lambda step: step["number"])
    if not steps or steps[-1]["role"] != "finish":
        raise ValueError("План не завершён. Проверьте зависимости действий в CLIPS.")
    selected = {step["id"]: step["number"] for step in steps}
    plan = []
    for step in steps:
        key = step["id"]
        op = operations[key]
        alternatives = []
        for branch in sorted(branches[key], key=lambda b: b["position"]):
            position = branch["position"]
            alternatives.append({
                "number": f'{step["number"]}.{position}',
                "condition": branch["condition"],
                "instruction": branch["instruction"],
                "expected": branch["expected"],
                "target": paths[key, position],
            })
        plan.append({
            "id": str(key), "number": step["number"], "role": str(step["role"]),
            "title": op["title"], "instruction": op["instruction"], "expected": op["expected"],
            "causes": list(map(str, step["causes"])),
            "after": sorted(selected[parent] for parent in (*op["requires"], *op["after"])
                            if parent in selected),
            "alternatives": alternatives,
            "tips": [tip for group in op["tips"] for tip in hints[group]],
        })
    return plan


def diagnose(answers):
    # Отдельная среда на запрос исключает перенос фактов между тестами.
    env = environment()
    template = env.find_template("QUESTIONS::web-answer")
    for key, value in answers.items():
        template.assert_fact(name=clips.Symbol(key), value=clips.Symbol(value))
    env.run()
    # CLIPS снимает выполненные предусловия. Первое оставшееся условие
    # либо ожидает ответа, либо уже опровергнуто подтверждённым ответом.
    blocked_by = {
        str(f["attribute"]): str(f["precursors"][0])
        for f in env.facts() if f.template.name == "question" and f["precursors"]
    }
    excluded = {key for key, parent in blocked_by.items() if parent in answers}
    # Если вопрос исключён, все зависящие от него уточнения тоже теряют силу.
    while True:
        children = {key for key, parent in blocked_by.items() if parent in excluded}
        if children <= excluded:
            break
        excluded.update(children)
    visible = QUESTIONS.keys() - blocked_by.keys() - {"stage"}
    ordered = [key for key in QUESTIONS if key in visible]
    ordered.sort(key=lambda key: not QUESTIONS[key]["specific"])
    results = recommendations(env) if visible.issubset(answers) else None
    return {
        "questions": [{"key": key, "text": QUESTIONS[key]["text"]} for key in ordered],
        "excluded": sorted(excluded),
        "results": results,
        "runbook": runbook(env) if results is not None else None,
    }


@app.get("/")
def index():
    return render_template("index.html", stages=QUESTIONS["stage"]["options"], labels=LABELS)


def valid_answers(answers):
    return isinstance(answers, dict) and "stage" in answers and all(
        key in QUESTIONS and value in QUESTIONS[key]["options"]
        for key, value in answers.items()
    )


def instruction_id(stage, results):
    # Как в версии 4, один и тот же вывод при разных ответах сохраняется один раз.
    outcomes = sorted((item["cause"], item["score"], item["action"]) for item in results)
    content = json.dumps(outcomes, ensure_ascii=False).encode("utf-8")
    return stage + "-" + sha256(content).hexdigest()


def valid_instruction_id(key):
    if not isinstance(key, str):
        return False
    stage, _, digest = key.rpartition("-")
    return stage in STAGE_NAMES and re.fullmatch("[a-f0-9]{64}", digest) is not None


def instruction_path(key):
    return SAVED / (key + ".json")


@app.post("/diagnose")
def consult():
    answers = request.get_json()
    if not valid_answers(answers):
        return jsonify(error="Проверьте этап и допустимые значения ответов."), 400
    data = diagnose(answers)
    if data["results"] is not None:
        key = instruction_id(answers["stage"], data["results"])
        data.update(id=key, saved=instruction_path(key).is_file())
    return jsonify(data)


def read_snapshot(path):
    data = json.loads(path.read_text(encoding="utf-8"))
    if (not valid_answers(data["answers"]) or not isinstance(data["savedAt"], int)
            or not isinstance(data["stageName"], str) or not isinstance(data["questions"], list)
            or not isinstance(data["results"], list)
            or instruction_id(data["answers"]["stage"], data["results"]) != path.stem):
        raise ValueError("Повреждённая запись")
    for question in data["questions"]:
        if question["key"] not in data["answers"] or not isinstance(question["text"], str):
            raise ValueError("Некорректный вопрос")
    for item in data["results"]:
        if not isinstance(item["rules"], list) or not all(k in item for k in ("name", "action")):
            raise ValueError("Некорректный результат")
        for rule in item["rules"]:
            if not isinstance(rule["conditions"], str) or not all(
                k in rule for k in ("id", "cause", "weight", "input", "contribution")
            ):
                raise ValueError("Некорректное правило")
    if "runbook" in data:
        validate_runbook(data["runbook"])
    return data


def validate_runbook(plan):
    if not isinstance(plan, list) or not plan or plan[-1]["role"] != "finish":
        raise ValueError("Отсутствует итоговая проверка")
    for number, step in enumerate(plan, 1):
        if step["number"] != number or not all(isinstance(step[key], list) for key in
                                              ("causes", "after", "alternatives", "tips")):
            raise ValueError("Нарушена структура ранбука")
        if not all(isinstance(step[key], str) for key in ("id", "title", "instruction", "expected", "role")):
            raise ValueError("Отсутствует текст шага")
        for branch in step["alternatives"]:
            if not all(isinstance(branch[key], str) for key in
                       ("number", "condition", "instruction", "expected")):
                raise ValueError("Некорректная альтернатива")
            if branch["target"] != 0 and not number < branch["target"] <= len(plan):
                raise ValueError("Некорректная ссылка на следующий шаг")
        for tip in step["tips"]:
            if not isinstance(tip["url"], str) or not tip["url"].startswith("https://"):
                raise ValueError("Некорректный адрес подсказки")


def displayed_snapshot(path):
    snapshot = read_snapshot(path)
    if "runbook" not in snapshot:
        snapshot["runbook"] = diagnose(snapshot["answers"])["runbook"]
        snapshot["rebuilt"] = True
    # Уточнение текста для сохранений v8 без перезаписи файлов пользователя.
    for step in snapshot["runbook"] or []:
        for branch in step["alternatives"]:
            branch["instruction"] = branch["instruction"].replace(
                "ссылку на запуск", "адрес страницы неудачного запуска пайплайна в системе CI/CD"
            )
    return snapshot


@app.get("/instructions")
def list_instructions():
    entries = []
    unreadable = False
    with storage_lock:
        for path in SAVED.glob("*.json"):
            try:
                if path.is_symlink():
                    continue
                snapshot = displayed_snapshot(path)
                entries.append(dict(snapshot, id=path.stem))
            except (OSError, ValueError, KeyError, TypeError):
                unreadable = True
    entries.sort(key=lambda entry: entry["savedAt"], reverse=True)
    return jsonify(entries=entries, unreadable=unreadable)


def confirmed_snapshot(body):
    if not isinstance(body, dict) or not valid_answers(body.get("answers")):
        return None, jsonify(error="Некорректные ответы."), 400
    answers = body["answers"]
    stage = answers["stage"]
    data = diagnose(answers)
    if data["results"] is None or len(answers) != len(data["questions"]) + 1:
        return None, jsonify(error="Завершите опрос перед сохранением."), 400
    key = instruction_id(stage, data["results"])
    if body.get("id", key) != key:
        return None, jsonify(error="Результат изменился. Пройдите опрос заново."), 409
    saved_at = body.get("savedAt", time_ns() // 1_000_000)
    if type(saved_at) is not int or not 0 < saved_at < 10**14:
        return None, jsonify(error="Некорректная дата сохранения."), 400
    snapshot = dict(questions=data["questions"], results=data["results"], answers=answers,
                    runbook=data["runbook"], stageName=STAGE_NAMES[stage], savedAt=saved_at)
    return snapshot, key, 200


@app.post("/instructions/pdf")
def export_pdf():
    body = request.get_json()
    if isinstance(body, dict) and "savedId" in body:
        key = body["savedId"]
        if not valid_instruction_id(key):
            return jsonify(error="Некорректное имя инструкции."), 400
        path = instruction_path(key)
        try:
            with storage_lock:
                if path.is_symlink() or not path.is_file():
                    return jsonify(error="Сохранённая инструкция не найдена."), 404
                snapshot = displayed_snapshot(path)
        except (OSError, ValueError, KeyError, TypeError):
            return jsonify(error="Не удалось прочитать сохранённую инструкцию."), 422
    else:
        snapshot, key, status = confirmed_snapshot(body)
        if snapshot is None:
            return key, status
    if not snapshot["runbook"]:
        return jsonify(error="Для этой записи нет плана восстановления."), 422
    filename = f'runbook-{snapshot["answers"]["stage"]}-{key[-8:]}.pdf'
    response = send_file(make_pdf(snapshot, LABELS), mimetype="application/pdf",
                         as_attachment=True, download_name=filename)
    response.cache_control.no_store = True
    return response


@app.post("/instructions")
def save_instruction():
    snapshot, key, status = confirmed_snapshot(request.get_json())
    if snapshot is None:
        return key, status
    path = instruction_path(key)
    try:
        with storage_lock:
            SAVED.mkdir(exist_ok=True)
            if path.is_symlink():
                return jsonify(error="Недопустимый путь записи."), 409
            if path.exists():
                read_snapshot(path)
                return jsonify(id=key, created=False)
            # Публикуем файл только после полной записи и закрытия, в том числе в Windows.
            with NamedTemporaryFile(dir=SAVED, suffix=".tmp", delete=False) as tmp:
                temp_path = Path(tmp.name)
            try:
                temp_path.write_text(json.dumps(snapshot, ensure_ascii=False, indent=2), encoding="utf-8")
                temp_path.replace(path)
            finally:
                temp_path.unlink(missing_ok=True)
    except (OSError, ValueError, KeyError, TypeError):
        return jsonify(error="Не удалось записать инструкцию. Проверьте папку saved и права доступа."), 500
    return jsonify(id=key, created=True), 201


@app.delete("/instructions/<key>")
def delete_instruction(key):
    if not valid_instruction_id(key):
        return jsonify(error="Некорректное имя инструкции."), 400
    path = instruction_path(key)
    try:
        with storage_lock:
            if path.is_symlink():
                return jsonify(error="Недопустимый путь записи."), 409
            if path.exists():
                read_snapshot(path)
                path.unlink()
    except (OSError, ValueError, KeyError, TypeError):
        return jsonify(error="Не удалось удалить инструкцию. Проверьте файл в папке saved."), 500
    return "", 204


if __name__ == "__main__":
    Timer(1, webbrowser.open, args=("http://127.0.0.1:5000/",)).start()
    app.run(host="127.0.0.1", port=5000, debug=False)
