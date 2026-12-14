;; Статический ранбук. Модуль запускается после RECOMMENDATIONS.
(defmodule PLAN (import MAIN ?ALL) (export ?ALL))

;; requires добавляет обязательные проверки, after уточняет порядок уже выбранных.
(deftemplate PLAN::operation
  (slot id (type SYMBOL))
  (multislot covers) (multislot requires) (multislot after)
  (slot title (type STRING)) (slot instruction (type STRING)) (slot expected (type STRING))
  (multislot tips))
(deftemplate PLAN::alternative
  (slot owner) (slot position (type INTEGER) (default 1))
  (slot condition (type STRING)) (slot instruction (type STRING)) (slot expected (type STRING))
  (slot route (allowed-symbols next verify stop) (default verify)))
(deftemplate PLAN::hint
  (slot name) (slot system (type STRING)) (slot text (type STRING)) (slot url (type STRING)))
(deftemplate PLAN::profile
  (slot stage) (slot first) (slot last))
(deftemplate PLAN::context
  (slot first) (slot last))
(deftemplate PLAN::request
  (slot id) (slot cause) (slot score))
(deftemplate PLAN::pending
  (slot id) (slot score))
(deftemplate PLAN::ready
  (slot id) (slot score))
(deftemplate PLAN::step
  (slot id) (slot number) (slot role) (slot score (default 0)) (multislot causes))
(deftemplate PLAN::cursor (slot number))

;; Контекст определяет, с чего начать и как проверить восстановление.
(deffacts PLAN::profiles
  (profile (stage checkout) (first trace) (last verify-checkout))
  (profile (stage build) (first trace) (last verify-build))
  (profile (stage test) (first trace) (last verify-test))
  (profile (stage deploy) (first trace) (last verify-deploy))
  (profile (stage post-deploy) (first symptom) (last verify-service))
  (profile (stage unknown) (first locate) (last verify-job)))

(defrule PLAN::queued
  (declare (salience 100))
  (attribute (name queue-hangs) (value yes))
  =>
  (assert (context (first queue) (last verify-queue))))

(defrule PLAN::rolled-back
  (declare (salience 95))
  (attribute (name rollback-fixes) (value yes))
  (not (context))
  =>
  (assert (context (first rollback) (last verify-rollback))))

(defrule PLAN::recovered-on-retry
  (declare (salience 90))
  (attribute (name rerun-fixes) (value yes))
  (attribute (name stage) (value ?stage))
  (not (context))
  =>
  (assert (context (first compare-runs)
                   (last (if (eq ?stage deploy) then verify-live else verify-retry)))))

(defrule PLAN::standard-context
  (declare (salience 85))
  (attribute (name stage) (value ?stage))
  (profile (stage ?stage) (first ?first) (last ?last))
  (not (context))
  =>
  (assert (context (first ?first) (last ?last))))

;; R27 отражает только неизвестный этап. Для назначения проверки нужен признак.
(defrule PLAN::select-check
  (declare (salience 80))
  (attribute (name recommendation) (value ?cause) (certainty ?cf&:(>= ?cf 20)))
  (evidence (cause ?cause) (id ~R27))
  (operation (id ?id) (covers $? ?cause $?))
  (not (request (id ?id) (cause ?cause)))
  (not (request (id compare-runs) (cause ?cause)))
  =>
  (assert (request (id ?id) (cause ?cause) (score ?cf))))

;; Для уже восстановленного запуска используем сравнение вместо нового запуска.
(defrule PLAN::reuse-comparison
  (declare (salience 75))
  (context (first compare-runs))
  ?q <- (request (id stability) (cause ?cause) (score ?score))
  =>
  (modify ?q (id compare-runs)))

;; При отсутствии предметной гипотезы собираем недостающие сведения.
(defrule PLAN::insufficient-data
  (declare (salience 70))
  ?ctx <- (context)
  (not (request))
  =>
  (modify ?ctx (last report-incident))
  (assert (request (id isolate) (cause insufficient) (score 0))))

;; Транзитивное замыкание обязательных зависимостей с сохранением оснований.
(defrule PLAN::require-prerequisite
  (declare (salience 60))
  (request (id ?id) (cause ?cause) (score ?score))
  (operation (id ?id) (requires $? ?parent $?))
  (not (request (id ?parent) (cause ?cause)))
  =>
  (assert (request (id ?parent) (cause ?cause) (score ?score))))

(deffunction PLAN::later-name (?a ?b) (> (str-compare ?a ?b) 0))
(deffunction PLAN::origins (?id)
  (bind ?causes (create$))
  (do-for-all-facts ((?r request)) (eq ?r:id ?id)
    (bind ?causes (create$ ?causes ?r:cause)))
  (return (sort later-name ?causes)))

(defrule PLAN::begin
  (declare (salience 55))
  (context (first ?id))
  =>
  (assert (step (id ?id) (number 1) (role start) (causes (origins ?id))))
  (assert (cursor (number 2))))

;; Один шаг на операцию. Приоритет равен максимальной оценке её оснований.
(defrule PLAN::merge-requests
  (declare (salience 50))
  (request (id ?id) (score ?score))
  (not (request (id ?id) (score ?higher&:(> ?higher ?score))))
  (not (pending (id ?id)))
  (not (step (id ?id)))
  =>
  (assert (pending (id ?id) (score ?score))))

;; Сначала разрешаем зависимости, затем выбираем подходящий шаг по уверенности.
(defrule PLAN::mark-ready
  (declare (salience 30))
  (pending (id ?id) (score ?score))
  (operation (id ?id) (requires $?required) (after $?prior))
  (not (pending (id ?other&:(member$ ?other (create$ ?required ?prior)))))
  (not (ready (id ?id)))
  =>
  (assert (ready (id ?id) (score ?score))))

(defrule PLAN::append-step
  (declare (salience 20))
  ?cursor <- (cursor (number ?n))
  ?r <- (ready (id ?id) (score ?score))
  ?p <- (pending (id ?id))
  (not (ready (score ?higher&:(> ?higher ?score))))
  (not (ready (score ?score) (id ?other&:(< (str-compare ?other ?id) 0))))
  =>
  (assert (step (id ?id) (number ?n) (role check) (score ?score) (causes (origins ?id))))
  (retract ?r ?p)
  (modify ?cursor (number (+ ?n 1))))

(defrule PLAN::finish
  (context (last ?id))
  ?cursor <- (cursor (number ?n))
  (not (pending))
  =>
  (assert (step (id ?id) (number ?n) (role finish)))
  (retract ?cursor))

;; Переходы вычисляются после нумерации. Номера не зависят от порядка фактов.
(deftemplate PLAN::transition (slot source) (slot branch) (slot target))
(defrule PLAN::resolve-destination
  (step (id ?id) (number ?n))
  (step (role finish) (number ?last))
  (alternative (owner ?id) (position ?branch) (route ?route))
  =>
  (bind ?to (switch ?route
    (case next then (+ ?n 1))
    (case verify then ?last)
    (default 0)))
  (assert (transition (source ?id) (branch ?branch) (target ?to))))

;; Исправив одну неисправность, нельзя пропускать другие подтверждённые
;; признаки. Уточнения с одними лишь отрицательными ответами можно пропустить.
(defrule PLAN::keep-confirmed-checks
  (declare (salience -10))
  (step (id ?id) (number ?n))
  (step (role finish) (number ?last))
  ?link <- (transition (source ?id) (target ?last))
  (step (role check) (number ?later&:(> ?later ?n)) (causes $? ?cause $?))
  (evidence (cause ?cause) (premises $? is yes $?))
  =>
  (modify ?link (target (+ ?n 1))))
