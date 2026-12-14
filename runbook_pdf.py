"""Экспорт полного плана в автономный PDF с кириллицей и ссылками."""
from io import BytesIO
from pathlib import Path
from xml.sax.saxutils import escape, quoteattr

from reportlab.lib.colors import HexColor
from reportlab.lib.enums import TA_RIGHT
from reportlab.lib.pagesizes import A4
from reportlab.lib.styles import ParagraphStyle
from reportlab.pdfbase import pdfmetrics
from reportlab.pdfbase.ttfonts import TTFont
from reportlab.platypus import (
    CondPageBreak, KeepTogether, Paragraph, SimpleDocTemplate, Spacer, Table, TableStyle,
)

FONTS = Path(__file__).parent / "fonts"
pdfmetrics.registerFont(TTFont("DV", str(FONTS / "DejaVuSans.ttf")))
pdfmetrics.registerFont(TTFont("DV-B", str(FONTS / "DejaVuSans-Bold.ttf")))
pdfmetrics.registerFontFamily("DV", normal="DV", bold="DV-B")

INK = "#202942"
MUTED = "#495776"
PURPLE = "#4C3FBC"
GREEN = "#135F50"


def style(name, size, leading, color=INK, bold=False, **options):
    return ParagraphStyle(name, fontName="DV-B" if bold else "DV", fontSize=size,
                          leading=leading, textColor=HexColor(color), spaceAfter=5, **options)


TITLE = style("title", 21, 26, bold=True, keepWithNext=True)
HEADING = style("heading", 13, 17, bold=True, spaceBefore=9, keepWithNext=True)
BODY = style("body", 10, 14)
NOTE = style("note", 9, 12.5, MUTED)
OUTCOME = style("outcome", 9.5, 13.5, GREEN, backColor=HexColor("#EFF8F5"),
                borderPadding=6, leftIndent=6, rightIndent=6, spaceBefore=6)
BRANCH = style("branch", 10, 14, PURPLE, True, leftIndent=15, spaceBefore=6)
INDENT = style("indent", 9.5, 13.5, leftIndent=15)
TIP = style("tip", 9, 12.6, MUTED, leftIndent=15, spaceBefore=2)
ANSWER = style("answer", 9, 12, PURPLE, True, alignment=TA_RIGHT)


def fmt(value):
    return f"{value:.3f}".rstrip("0").rstrip(".").replace(".", ",")


def jump(target):
    if not target:
        return ""
    return f' <a href="#step-{target}" color="{PURPLE}"><b>К шагу {target} →</b></a>'


def step_content(step, total, causes, tip_locations):
    n = step["number"]
    head = f'<a name="step-{n}"/><font color="{PURPLE}">{n}.</font> {escape(step["title"])}'
    lines = [Paragraph(head, HEADING)]
    basis = [causes.get(c, c) for c in step["causes"] if c != "insufficient"]
    if step["after"]:
        prefix = "После шага " if len(step["after"]) == 1 else "После шагов "
        basis.insert(0, prefix + ", ".join(map(str, step["after"])))
    if basis:
        lines.append(Paragraph(escape(" / ".join(basis)), NOTE))
    lines.append(Paragraph(escape(step["instruction"]), BODY))
    success = jump(n + 1) if n < total else ""
    lines.append(Paragraph("<b>Ожидаемый результат.</b> " + escape(step["expected"]) + success, OUTCOME))
    yield KeepTogether(lines)
    for alt in step["alternatives"]:
        yield KeepTogether([
            Paragraph(escape(alt["number"] + "  " + alt["condition"]), BRANCH),
            Paragraph(escape(alt["instruction"]), INDENT),
            Paragraph("<b>Результат.</b> " + escape(alt["expected"]) + jump(alt["target"]), INDENT),
        ])
    if step["tips"]:
        tips = []
        references = set()
        for tip in step["tips"]:
            key = (tip["system"], tip["text"], tip["url"])
            if key in tip_locations:
                references.add(tip_locations[key])
                continue
            tip_locations[key] = n
            name = escape(tip["system"])
            url = quoteattr(tip["url"])
            link = f'<a href={url} color="{PURPLE}"><u><b>{name}</b></u></a>'
            tips.append(Paragraph(link + " – " + escape(tip["text"]), TIP))
        if references:
            links = ", ".join(f'<a href="#step-{i}" color="{PURPLE}"><u>шаг {i}</u></a>'
                              for i in sorted(references))
            tips.append(Paragraph("Подсказки по инструментам приведены ранее – см. " + links + ".", TIP))
        yield KeepTogether(tips)
    yield Spacer(1, 7)


def evidence_text(rule, records, causes):
    conditions = []
    for expression in rule["conditions"].split(" and "):
        key, _, value = expression.partition(" is ")
        if key == "best-cause":
            conditions.append("предыдущий вывод «" + causes.get(value, value) + "»")
        else:
            conditions.append(records.get(key, expression))
    calculation = f'{fmt(rule["input"])} × {fmt(rule["weight"])} / 100 = {fmt(rule["contribution"])}%'
    return f'{rule["id"]} – {", ".join(conditions)}. Вклад в оценку «{causes.get(rule["cause"], rule["cause"])}» – {calculation}.'


def diagnostic_content(data, labels):
    causes = labels["causes"]
    records = {"stage": "этап " + data["stageName"]}
    rows = []
    for index, question in enumerate(data["questions"], 1):
        key = question["key"]
        answer = labels["answers"][data["answers"][key]]
        records[key] = f'вопрос {index} – «{answer}»'
        rows.append([Paragraph(str(index), NOTE), Paragraph(escape(question["text"]), NOTE),
                     Paragraph(escape(answer), ANSWER)])
    yield CondPageBreak(170)
    yield Paragraph("Ответы на вопросы", HEADING)
    table = Table(rows, colWidths=[25, 402, 72], hAlign="LEFT")
    table.setStyle(TableStyle([
        ("VALIGN", (0, 0), (-1, -1), "TOP"),
        ("ROWBACKGROUNDS", (0, 0), (-1, -1), [HexColor("#F3F4FC"), HexColor("#FFFFFF")]),
        ("TOPPADDING", (0, 0), (-1, -1), 5),
        ("BOTTOMPADDING", (0, 0), (-1, -1), 5),
    ]))
    yield table
    yield CondPageBreak(110)
    yield Paragraph("Возможные причины и обоснования", HEADING)
    if not data["results"]:
        yield Paragraph("Нет гипотез с уверенностью от 20%. План поможет уточнить место сбоя.", BODY)
        return
    yield Paragraph("Уверенность рассчитывается отдельно для каждой причины. Номера вопросов указаны в таблице ответов.", NOTE)
    for item in data["results"]:
        title = causes.get(item["cause"], item["cause"]) + " – " + fmt(item["score"]) + "%"
        lines = [Paragraph("<b>" + escape(title) + "</b>", BODY)]
        if all(rule["id"] == "R27" for rule in item["rules"]):
            lines.append(Paragraph("Этап неизвестен. Базовая оценка сама по себе не добавляет действий в план.", NOTE))
        for rule in item["rules"]:
            lines.append(Paragraph(escape(evidence_text(rule, records, causes)), NOTE))
        direct = [r["contribution"] for r in item["rules"] if r["cause"] == item["cause"]]
        if len(direct) > 1:
            combined = direct[0]
            for value in direct[1:]:
                result = combined + (100 - combined) * value / 100
                lines.append(Paragraph(f"Объединение – {fmt(combined)} + (100 − {fmt(combined)}) × {fmt(value)} / 100 = {fmt(result)}%.", NOTE))
                combined = result
        yield KeepTogether(lines + [Spacer(1, 5)])


def make_pdf(data, labels):
    buffer = BytesIO()
    stage = data["stageName"]
    plan = data["runbook"]
    doc = SimpleDocTemplate(buffer, pagesize=A4, leftMargin=42, rightMargin=42,
                            topMargin=54, bottomMargin=46, pageCompression=1,
                            title="План восстановления CI/CD – " + stage, author="Диагностика CI/CD")

    def page_frame(canvas, document):
        width, height = A4
        canvas.saveState()
        canvas.setFont("DV-B", 9)
        canvas.setFillColor(HexColor(PURPLE))
        canvas.drawString(48, height - 35, "ДИАГНОСТИКА CI/CD")
        canvas.setFillColor(HexColor(MUTED))
        canvas.drawRightString(width - 48, height - 35, "Этап сбоя – " + stage)
        canvas.setStrokeColor(HexColor("#DDE1EE"))
        canvas.line(48, height - 44, width - 48, height - 44)
        canvas.line(48, 37, width - 48, 37)
        canvas.setFont("DV", 8.5)
        canvas.drawString(48, 23, "План восстановления CI/CD")
        canvas.drawRightString(width - 48, 23, f"Стр. {document.page}")
        canvas.restoreState()

    story = [
        Paragraph("План восстановления", TITLE),
        Paragraph("При успехе переходите к следующему шагу. При отклонении выполните подходящий подпункт. Названия инструментов ведут к документации.", NOTE)
    ]
    tip_locations = {}
    for step in plan:
        story.extend(step_content(step, len(plan), labels["causes"], tip_locations))
    story.append(KeepTogether([Paragraph("Если нужна помощь", HEADING),
                               Paragraph(escape(labels["handoff"]), BODY)]))
    story.extend(diagnostic_content(data, labels))
    doc.build(story, onFirstPage=page_frame, onLaterPages=page_frame)
    buffer.seek(0)
    return buffer
