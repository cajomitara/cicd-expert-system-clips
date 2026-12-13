const byId = id => document.getElementById(id);
const stages = byId("stages");
const scenario = byId("scenario");
const results = byId("results");
const promptTitle = byId("prompt");
const options = byId("options");

// Для каждого примера перечислены только положительные признаки.
// Остальные доступные вопросы примера получают ответ «Нет».
const examples = [
  {label: "Checkout · Ошибка доступа", stage: "checkout", yes: ["auth-error"]},
  {label: "Build · Недостаточно места", stage: "build", yes: ["disk-full"]},
  {label: "Test · Нестабильные тесты", stage: "test", yes: ["irregular-failure"]},
  {label: "Deploy · Повторный запуск", stage: "deploy", yes: ["irregular-failure", "rerun-fixes"]},
  {label: "Post-deploy · Ошибка 500", stage: "post-deploy",
   yes: ["app-responds", "errors-500", "has-migrations", "rollback-fixes"]},
  {label: "Очередь · Метки раннера", stage: "unknown", yes: ["queue-hangs", "tags-unmatched"]}
];
for (const example of examples) {
  scenario.add(new Option(example.label, example.stage));
}

const stageNext = byId("stage-next");
const nextButton = byId("next");
let selections = {};
let answers = {};
let currentKey = null;
let questionOrder = [];
let pending = null;

function reset() {
  mode = "manual";
  closeSavedList();
  byId("back").hidden = false;
  pending?.abort();
  pending = null;
  answers = {};
  currentKey = null;
  questionOrder = [];
  scenario.value = "";
  selections = {};
  clearReport();
  showStart();
}

const causes = {
  authentication: "Ошибка аутентификации в репозитории",
  permissions: "Недостаточно прав на репозиторий",
  "environment-mismatch": "Различия между окружениями CI и локальной машины",
  "dependency-conflict": "Конфликт версий зависимостей",
  "syntax-version": "Несовместимая версия языка или компилятора",
  "artifact-missing": "Отсутствуют артефакты сборки",
  "flaky-tests": "Нестабильные тесты",
  "code-error": "Ошибка в коде приложения или теста",
  network: "Проблема с сетевым доступом",
  secrets: "Ошибка доступа или настройки секретов",
  config: "Ошибка конфигурации приложения",
  "resource-limits": "Нехватка вычислительных ресурсов",
  "new-release-defect": "Дефект новой версии",
  "db-migration": "Ошибка миграции базы данных",
  "runner-queue": "Задержка в очереди заданий",
  "pipeline-config": "Ошибка конфигурации пайплайна",
  "infrastructure-flaky": "Нестабильность инфраструктуры",
  "transient-error": "Временный сбой",
  "missing-ref": "Ветка или тег не найдены",
  "repository-dns": "Ошибка DNS при обращении к репозиторию",
  "disk-capacity": "Недостаточно места или свободных inode",
  "lock-mismatch": "Расхождение манифеста и lock-файла",
  "missing-fixture": "Отсутствуют тестовые данные",
  "port-conflict": "Конфликт портов",
  "image-reference": "Образ релиза не найден в реестре",
  "deploy-quota": "Превышена квота окружения",
  "db-credentials": "Ошибка аутентификации в СУБД",
  "missing-variable": "Отсутствует обязательная переменная окружения",
  "runner-tags": "Метки раннеров не соответствуют заданию",
  "runner-offline": "Подходящие раннеры недоступны"
};

const answerLabels = {yes: "Да", no: "Нет", unknown: "Не знаю"};
const report = byId("report");
const answerList = byId("answer-list");

const saveButton = byId("save");
const savedToggle = byId("saved-toggle");
const savedList = byId("saved-list");
const saveStatus = byId("save-status");
const changes = typeof BroadcastChannel === "function" ? new BroadcastChannel("cicd-saved") : null;
let mode = "manual";
let currentReport = null;
let listRequest = 0;

function setStatus(message) {
  saveStatus.textContent = message;
  saveStatus.hidden = !message;
}

function refreshSaveButton() {
  saveButton.hidden = mode !== "manual" || !currentReport;
  if (saveButton.hidden) return;
  saveButton.disabled = currentReport.saved;
  saveButton.textContent = currentReport.saved ? "Сохранено" : "Сохранить";
  saveButton.title = currentReport.saved ? "Такая инструкция уже есть в списке" : "";
}

async function writeInstruction(body) {
  const response = await fetch("/instructions", {
    method: "POST",
    headers: {"Content-Type": "application/json"},
    body: JSON.stringify(body)
  });
  const data = await response.json();
  if (!response.ok) throw new Error(data.error);
  return data;
}

// Переносим записи v4 один раз. Если сервер недоступен, повторяем при следующем запуске.
async function importPreviousVersion() {
  const prefix = "cicd:instruction:v1:";
  let failed = false;
  let keys;
  try {
    keys = Object.keys(localStorage).filter(key => key.startsWith(prefix));
  } catch {
    return false;
  }
  for (const key of keys) {
    try {
      const raw = localStorage.getItem(key);
      if (raw === null) continue;
      const record = JSON.parse(raw);
      if (record.migrated) continue;
      const outcomes = record.results.map(item => [item.cause, item.score, item.action]);
      outcomes.sort(([left], [right]) => left.localeCompare(right));
      if (prefix + JSON.stringify([record.answers.stage, outcomes]) !== key) {
        failed = true;
        continue;
      }
      const result = await writeInstruction({answers: record.answers, savedAt: record.savedAt});
      if (localStorage.getItem(key) === raw) {
        localStorage.setItem(key, JSON.stringify({...record, migrated: result.id}));
      }
    } catch {
      failed = true;
    }
  }
  return failed;
}

const importFinished = importPreviousVersion();

saveButton.onclick = async () => {
  if (mode !== "manual" || pending || !currentReport || saveButton.disabled) return;
  const snapshot = currentReport;
  saveButton.disabled = true;
  try {
    const result = await writeInstruction({answers: snapshot.answers, id: snapshot.id});
    changes?.postMessage({id: result.id, saved: true});
    if (currentReport !== snapshot) return;
    snapshot.saved = true;
    setStatus(result.created ? "Инструкция сохранена в папке saved." : "Такая инструкция уже сохранена.");
    if (!savedList.hidden) renderSavedList();
  } catch (error) {
    if (currentReport === snapshot) setStatus("Ошибка сохранения. " + error.message);
  } finally {
    if (currentReport === snapshot) refreshSaveButton();
  }
};

function closeSavedList() {
  listRequest++;
  savedList.hidden = true;
  savedToggle.setAttribute("aria-expanded", "false");
  savedList.replaceChildren();
}

function openSaved(snapshot) {
  reset();
  mode = "saved";
  answers = {...snapshot.answers};
  currentReport = snapshot;
  stages.hidden = true;
  byId("session").hidden = false;
  byId("back").hidden = true;
  byId("context").textContent = "Сохранено · " + formatDate(snapshot.savedAt);
  const records = showHistory(snapshot.questions, snapshot.stageName);
  showResults(snapshot.results, records);
  promptTitle.focus();
}

function formatDate(timestamp) {
  return new Date(timestamp).toLocaleString("ru-RU", {
    dateStyle: "short", timeStyle: "medium"
  });
}

function syncInstruction({id, saved}) {
  if (currentReport?.id === id) {
    if (mode === "saved" && !saved) return reset();
    currentReport.saved = saved;
    setStatus("");
    refreshSaveButton();
  }
  if (!savedList.hidden) renderSavedList();
}

if (changes) changes.onmessage = event => syncInstruction(event.data);

async function removeSaved(id, title) {
  if (!window.confirm("Удалить инструкцию «" + title + "»?")) return;
  try {
    const response = await fetch("/instructions/" + encodeURIComponent(id), {method: "DELETE"});
    if (!response.ok) throw new Error();
    changes?.postMessage({id, saved: false});
    syncInstruction({id, saved: false});
    if (!savedList.hidden) savedToggle.focus();
  } catch {
    if (!savedList.hidden) addText(savedList, "p", "Не удалось удалить инструкцию.");
  }
}

async function renderSavedList() {
  const request = ++listRequest;
  savedList.textContent = "Загрузка…";
  const importFailed = await importFinished;
  let data;
  try {
    const response = await fetch("/instructions", {cache: "no-store"});
    if (!response.ok) throw new Error();
    data = await response.json();
  } catch {
    if (request === listRequest) savedList.textContent = "Не удалось открыть папку saved.";
    return;
  }
  if (request !== listRequest) return;
  savedList.replaceChildren();
  if (importFailed) addText(savedList, "p", "Часть старых записей не удалось перенести. Они остались в браузере.");
  if (data.unreadable) addText(savedList, "p", "Часть файлов в папке saved не удалось прочитать.");
  if (!data.entries.length && !data.unreadable) addText(savedList, "p", "Сохранённых инструкций пока нет.");
  for (const snapshot of data.entries) {
    const row = byId("saved-entry").content.firstElementChild.cloneNode(true);
    const top = snapshot.results[0];
    const title = top ? (causes[top.cause] ?? top.cause) : "Недостаточно данных";
    const label = snapshot.stageName + " · " + title;
    const date = formatDate(snapshot.savedAt);
    row.querySelector("b").textContent = label;
    const scores = snapshot.results.map(item => number(item.score) + "%");
    row.querySelector("small").textContent = [date, scores.join(", ")].filter(Boolean).join(" · ");
    row.querySelector(".open-entry").onclick = () => openSaved(snapshot);
    const remove = row.querySelector(".delete-entry");
    remove.setAttribute("aria-label", "Удалить " + label + ", " + date);
    remove.onclick = () => removeSaved(snapshot.id, label + ", " + date);
    savedList.append(row);
  }
}

savedToggle.onclick = () => {
  if (!savedList.hidden) return closeSavedList();
  renderSavedList();
  savedList.hidden = false;
  savedToggle.setAttribute("aria-expanded", "true");
};
document.addEventListener("click", event => {
  if (!savedList.hidden && !event.composedPath().includes(savedToggle.parentElement)) closeSavedList();
});
document.addEventListener("keydown", event => {
  if (event.key === "Escape" && !savedList.hidden) {
    closeSavedList();
    savedToggle.focus();
  }
});
function clearReport() {
  currentReport = null;
  setStatus("");
  refreshSaveButton();
  if (location.hash.startsWith("#answer-")) history.replaceState(null, "", location.pathname + location.search);
  document.querySelector("main").classList.remove("complete");
  report.hidden = true;
  byId("history-title").textContent = "";
  answerList.replaceChildren();
  results.replaceChildren();
}

function addText(parent, tag, text) {
  const child = document.createElement(tag);
  child.textContent = text;
  parent.append(child);
  return child;
}

function showHistory(questions, stageName) {
  document.querySelector("main").classList.add("complete");
  report.hidden = false;
  byId("history-title").textContent = mode === "example" ? "Ответы сценария" : "Ваши ответы";
  const records = new Map();
  records.set("stage", {label: "Этап сбоя", value: stageName});
  questions.forEach(({key, text}, index) => {
    records.set(key, {label: (index + 1) + ". " + text, value: answerLabels[answers[key]]});
  });
  for (const [key, record] of records) {
    const row = document.createElement("div");
    row.id = "answer-" + key;
    addText(row, "dt", record.label);
    addText(row, "dd", record.value);
    answerList.append(row);
  }
  return records;
}

function number(value) {
  return value.toLocaleString("ru-RU", {maximumFractionDigits: 3});
}

function explainRule(container, rule, records) {
  const block = document.createElement("div");
  block.className = "rule";
  addText(block, "b", rule.id + " · " + (causes[rule.cause] ?? rule.cause));
  for (const condition of rule.conditions.split(" and ")) {
    const [key, , value] = condition.split(" ");
    if (key === "best-cause") {
      addText(block, "p", "Предыдущий вывод – «" + (causes[value] ?? value) + "».");
    } else if (records.has(key)) {
      const record = records.get(key);
      const link = addText(block, "a", record.label + " – " + record.value);
      link.href = "#answer-" + key;
    } else {
      addText(block, "p", condition);
    }
  }
  if (rule.input === 100) {
    addText(block, "p", "Для этой причины в правиле задан вес " + number(rule.weight) + "%.");
  } else {
    addText(block, "p", "Уверенность в исходных условиях – " + number(rule.input) +
      "%. Вес правила – " + number(rule.weight) + "%.");
    addText(block, "code", number(rule.input) + " × " + number(rule.weight) +
      " / 100 = " + number(rule.contribution) + "%");
  }
  container.append(block);
}

function explainTotal(container, item) {
  // Промежуточные выводы уже учтены в весе следствия и не суммируются повторно.
  const direct = item.rules.filter(rule => rule.cause === item.cause);
  if (direct.length < 2) return;
  addText(container, "b", "Как получена итоговая оценка");
  addText(container, "p", "Каждое следующее правило добавляет свой вклад к оставшейся до 100% части.");
  let combined = direct[0].contribution;
  for (const rule of direct.slice(1)) {
    const next = combined + (100 - combined) * rule.contribution / 100;
    addText(container, "code", number(combined) + " + (100 − " + number(combined) +
      ") × " + number(rule.contribution) + " / 100 = " + number(next) + "%");
    combined = next;
  }
}

function showResults(items, records) {
  promptTitle.textContent = "Возможные причины";
  if (!items.length) {
    results.textContent = "Нет гипотез с уверенностью от 20%. Проверьте журнал задания и уточните ответы.";
    return;
  }
  addText(results, "p", "Проценты показывают уверенность системы по правилам CLIPS. Каждая причина оценивается отдельно.").className = "caption";
  for (const item of items) {
    const card = byId("result").content.firstElementChild.cloneNode(true);
    card.querySelector("h3").textContent = causes[item.cause] ?? item.cause;
    card.querySelector("code").textContent = item.cause;
    card.querySelector("strong").textContent = number(item.score) + "%";
    card.querySelector(".bar div").style.width = item.score + "%";
    card.querySelector("h4").textContent = item.name;
    card.querySelector("p").textContent = item.action;
    const ids = item.rules.map(rule => rule.id).join(", ");
    card.querySelector("summary").textContent = "Почему такой вывод? · " + ids;
    const rules = card.querySelector(".rules");
    for (const rule of item.rules) explainRule(rules, rule, records);
    explainTotal(rules, item);
    results.append(card);
  }
}

async function diagnose(controller) {
  await importFinished;
  const response = await fetch("/diagnose", {
    method: "POST",
    headers: {"Content-Type": "application/json"},
    body: JSON.stringify(answers),
    signal: controller.signal
  });
  if (!response.ok) throw new Error(response.status);
  return response.json();
}

async function update() {
  pending?.abort();
  const controller = new AbortController();
  pending = controller;
  byId("error").hidden = true;
  stages.hidden = true;
  byId("session").hidden = false;
  byId("back").hidden = mode !== "manual";
  byId("back").disabled = true;
  options.hidden = true;
  nextButton.hidden = true;
  clearReport();
  currentKey = null;
  const stageName = stages.querySelector('button[value="' + answers.stage + '"] b').textContent;
  byId("context").textContent = "Этап · " + stageName;
  promptTitle.textContent = "Загрузка…";
  try {
    let data = await diagnose(controller);
    if (controller.signal.aborted) return;
    if (mode === "example" && data.results === null) {
      for (const question of data.questions) answers[question.key] ??= "no";
      data = await diagnose(controller);
      if (controller.signal.aborted) return;
    }
    // При возврате назад часть вопросов лишь ожидает подтверждения.
    // Очищаем только ветки, исключённые уже подтверждёнными ответами.
    for (const key of data.excluded) {
      delete selections[key];
      delete answers[key];
    }
    questionOrder = data.questions.map(question => question.key);
    const next = data.questions.find(question => !(question.key in answers));
    if (next) {
      currentKey = next.key;
      byId("context").textContent = stageName + " · Вопрос " + (questionOrder.indexOf(currentKey) + 1);
      promptTitle.textContent = next.text;
      highlight(options, selections[currentKey], nextButton);
      options.hidden = false;
      nextButton.hidden = false;
    } else {
      const records = showHistory(data.questions, stageName);
      showResults(data.results, records);
      if (mode === "manual") {
        currentReport = {id: data.id, saved: data.saved, answers: {...answers}};
        refreshSaveButton();
      }
    }
    promptTitle.focus();
  } catch (error) {
    if (controller.signal.aborted) return;
    promptTitle.textContent = "";
    byId("error").hidden = false;
  } finally {
    if (controller === pending) {
      pending = null;
      byId("back").disabled = false;
    }
  }
}

function highlight(container, value, nextButton) {
  for (const button of container.querySelectorAll("button[value]")) {
    button.setAttribute("aria-pressed", String(button.value === value));
  }
  nextButton.disabled = !value;
}

function showStart() {
  stages.hidden = false;
  byId("session").hidden = true;
  byId("context").textContent = "";
  byId("error").hidden = true;
  promptTitle.textContent = "";
  options.hidden = true;
  nextButton.hidden = true;
  highlight(options, null, nextButton);
  highlight(stages, selections.stage, stageNext);
  byId("start-title").focus();
}

stages.querySelector(".choices").onclick = event => {
  const button = event.target.closest("button");
  if (!button || stages.hidden) return;
  if (selections.stage !== button.value) selections = {stage: button.value};
  highlight(stages, selections.stage, stageNext);
};

stageNext.onclick = () => {
  if (stages.hidden || !selections.stage || pending) return;
  answers = {stage: selections.stage};
  update();
};

options.onclick = event => {
  if (mode !== "manual" || !currentKey || pending || event.target.tagName !== "BUTTON") return;
  selections[currentKey] = event.target.value;
  highlight(options, selections[currentKey], nextButton);
};

nextButton.onclick = () => {
  if (mode !== "manual" || pending || !currentKey || !selections[currentKey]) return;
  answers[currentKey] = selections[currentKey];
  update();
};

byId("back").onclick = () => {
  if (mode !== "manual" || pending) return;
  const previous = questionOrder.findLast(key => key in answers);
  if (!previous) {
    answers = {};
    currentKey = null;
    questionOrder = [];
    clearReport();
    showStart();
    return;
  }
  // В CLIPS уходит только подтверждённая часть опроса, выбор для подсветки остаётся.
  delete answers[previous];
  update();
};

scenario.onchange = () => {
  const example = examples.find(item => item.stage === scenario.value);
  if (!example) return reset();
  mode = "example";
  answers = {stage: example.stage};
  selections = {};
  questionOrder = [];
  for (const key of example.yes) answers[key] = "yes";
  update();
};

byId("retry").onclick = () => {
  if (!byId("error").hidden) update();
};
byId("reset").onclick = reset;
document.querySelector(".brand").onclick = event => {
  event.preventDefault();
  reset();
  window.scrollTo(0, 0);
};
scenario.value = "";
