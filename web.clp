;; Адаптер для браузера. Загружается после основной базы в отдельной среде.
;; Ответ попадает в рабочую память только при выполнении предусловий вопроса.
(deftemplate QUESTIONS::web-answer (slot name) (slot value))

(defrule QUESTIONS::ask-a-question
  ?q <- (question (attribute ?key) (precursors) (already-asked FALSE)
                  (valid-answers $?options))
  (web-answer (name ?key) (value ?answer))
  (test (member$ ?answer ?options))
  =>
  (modify ?q (already-asked TRUE))
  (assert (attribute (name ?key) (value ?answer))))

;; Сначала определяем доступные вопросы. Модуль вывода запускает приложение,
;; когда получены ответы на все доступные вопросы.
(defrule MAIN::start
  (declare (salience 10000))
  =>
  (set-fact-duplication TRUE)
  (focus QUESTIONS))
