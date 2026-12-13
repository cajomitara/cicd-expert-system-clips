;;;======================================================
;;;   Экспертная система диагностики сбоев CI/CD-пайплайна
;;;======================================================

;; главный модуль
(defmodule MAIN (export ?ALL))

;;****************
;;* DEFFUNCTIONS *
;;****************

;; задает пользователю вопрос и читает ответ, пока он не окажется в списке допустимых
(deffunction MAIN::ask-question (?question ?allowed-values)
   (printout t ?question)
   (bind ?answer (read))
   (if (lexemep ?answer) then (bind ?answer (lowcase ?answer)))
   (while (not (member$ ?answer ?allowed-values)) do
      (printout t ?question)
      (bind ?answer (read))
      (if (lexemep ?answer) then (bind ?answer (lowcase ?answer))))
   ?answer)

;;*****************
;;* INITIAL STATE *
;;*****************

;; шаблон факта-свойства: имя, значение и уверенность в процентах
(deftemplate MAIN::attribute
   (slot name)
   (slot value)
   (slot certainty (default 100.0)))

(deftemplate MAIN::evidence
  (slot cause) (slot id) (slot weight) (slot input-cf) (slot contribution)
  (multislot premises))

;; стартовое правило с наивысшим приоритетом: задает порядок работы модулей
(defrule MAIN::start
  (declare (salience 10000))
  =>
  (set-fact-duplication TRUE)
  (focus QUESTIONS CHOOSE-CAUSES RECOMMENDATIONS PRINT-RESULTS))

;; если одна причина получена несколькими правилами, уверенности объединяются:
;; CF = CF1 + CF2 - CF1*CF2/100
(defrule MAIN::combine-certainties ""
  (declare (salience 100)
           (auto-focus TRUE))
  ?rem1 <- (attribute (name ?rel) (value ?val) (certainty ?per1))
  ?rem2 <- (attribute (name ?rel) (value ?val) (certainty ?per2))
  (test (neq ?rem1 ?rem2))
  =>
  (retract ?rem1)
  (modify ?rem2 (certainty (/ (- (* 100 (+ ?per1 ?per2)) (* ?per1 ?per2)) 100))))

;;******************
;;* QUESTION RULES *
;;******************

;; модуль вопросов: импортирует MAIN и сам экспортирует свои конструкции
(defmodule QUESTIONS (import MAIN ?ALL) (export ?ALL))

;; шаблон вопроса: к какому свойству относится, текст, допустимые ответы
;; и список предусловий (вопрос задается только после выполнения предусловий)
(deftemplate QUESTIONS::question
   (slot attribute (default ?NONE))
   (slot the-question (default ?NONE))
   (multislot valid-answers (default ?NONE))
   (slot already-asked (default FALSE))
   (multislot precursors (default ?DERIVE)))

;; задает вопрос, у которого не осталось предусловий, и сохраняет ответ как свойство
(defrule QUESTIONS::ask-a-question
   ?f <- (question (already-asked FALSE)
                   (precursors)
                   (the-question ?the-question)
                   (attribute ?the-attribute)
                   (valid-answers $?valid-answers))
   =>
   (modify ?f (already-asked TRUE))
   (assert (attribute (name ?the-attribute)
                      (value (ask-question ?the-question ?valid-answers)))))

;; убирает из предусловий вопроса выполненное условие вида "свойство is значение"
(defrule QUESTIONS::precursor-is-satisfied
   ?f <- (question (already-asked FALSE)
                   (precursors ?name is ?value $?rest))
         (attribute (name ?name) (value ?value))
   =>
   (if (eq (nth$ 1 ?rest) and)
    then (modify ?f (precursors (rest$ ?rest)))
    else (modify ?f (precursors ?rest))))

;; то же для условия вида "свойство is-not значение"
(defrule QUESTIONS::precursor-is-not-satisfied
   ?f <- (question (already-asked FALSE)
                   (precursors ?name is-not ?value $?rest))
         (attribute (name ?name) (value ~?value))
   =>
   (if (eq (nth$ 1 ?rest) and)
    then (modify ?f (precursors (rest$ ?rest)))
    else (modify ?f (precursors ?rest))))

;;*******************
;;* CICD QUESTIONS  *
;;*******************

(defmodule CICD-QUESTIONS (import QUESTIONS ?ALL))

;; список вопросов экспертной системы в виде фактов;
;; вопрос об этапе задается первым, остальные зависят от ответа на него
(deffacts CICD-QUESTIONS::question-attributes

  ; этап сбоя
  (question (attribute stage)
            (the-question "На каком этапе произошел сбой (checkout, build, test, deploy, post-deploy - деплой прошел, но приложение работает некорректно, unknown)? ")
            (valid-answers checkout build test deploy post-deploy unknown))

  ; этап checkout
  (question (attribute auth-error)
            (precursors stage is checkout)
            (the-question "В логе есть ошибка аутентификации (yes/no/unknown)? ")
            (valid-answers yes no unknown))
  (question (attribute permission-error)
            (precursors stage is checkout)
            (the-question "Ошибка связана с правами пользователя (yes/no/unknown)? ")
            (valid-answers yes no unknown))

  ; этап build
  (question (attribute local-build-ok)
            (precursors stage is build)
            (the-question "Локально сборка проходит успешно (yes/no/unknown)? ")
            (valid-answers yes no unknown))
  (question (attribute deps-changed)
            (precursors stage is build)
            (the-question "Недавно менялись зависимости или lock-файл (yes/no/unknown)? ")
            (valid-answers yes no unknown))
  (question (attribute compile-error)
            (precursors stage is build)
            (the-question "В логе есть ошибка компиляции (yes/no/unknown)? ")
            (valid-answers yes no unknown))
  (question (attribute artifacts-missing)
            (precursors stage is build)
            (the-question "Сборка завершается ошибкой загрузки артефактов или артефакты не найдены (yes/no/unknown)? ")
            (valid-answers yes no unknown))

  ; этап test
  (question (attribute fails-locally)
            (precursors stage is test)
            (the-question "Тесты падают и при локальном запуске (yes/no/unknown)? ")
            (valid-answers yes no unknown))

  ; этап deploy
  (question (attribute deploy-timeout)
            (precursors stage is deploy)
            (the-question "Операция деплоя завершилась по таймауту (yes/no/unknown)? ")
            (valid-answers yes no unknown))
  (question (attribute secrets-error)
            (precursors stage is deploy)
            (the-question "В логе ошибка прав или секретов (yes/no/unknown)? ")
            (valid-answers yes no unknown))

  ; после деплоя
  (question (attribute app-responds)
            (precursors stage is post-deploy)
            (the-question "Приложение отвечает на запросы (yes/no/unknown)? ")
            (valid-answers yes no unknown))
  (question (attribute errors-500)
            (precursors app-responds is yes)
            (the-question "Приложение возвращает ошибки 500 (yes/no/unknown)? ")
            (valid-answers yes no unknown))
  (question (attribute has-migrations)
            (precursors errors-500 is yes)
            (the-question "В релизе есть миграции базы данных (yes/no/unknown)? ")
            (valid-answers yes no unknown))

  ; общие вопросы: задаются только на тех этапах, где они имеют смысл
  (question (attribute resource-error)
            (precursors stage is-not checkout)
            (the-question "В логе есть ошибка нехватки памяти или процессорного времени (yes/no/unknown)? ")
            (valid-answers yes no unknown))
  (question (attribute rollback-fixes)
            (precursors stage is-not checkout and stage is-not build and stage is-not test)
            (the-question "Откат на предыдущую версию устраняет сбой (yes/no/unknown)? ")
            (valid-answers yes no unknown))
  (question (attribute queue-hangs)
            (precursors stage is unknown)
            (the-question "Пайплайн подолгу висит в очереди без запуска задач (yes/no/unknown)? ")
            (valid-answers yes no unknown))
  (question (attribute pipeline-config-changed)
            (precursors stage is-not post-deploy)
            (the-question "Сбой наблюдается сразу после изменения конфигурации пайплайна (yes/no/unknown)? ")
            (valid-answers yes no unknown))
  (question (attribute irregular-failure)
            (precursors stage is-not post-deploy)
            (the-question "Сбой происходит нерегулярно и не воспроизводится повторно (yes/no/unknown)? ")
            (valid-answers yes no unknown))
  (question (attribute rerun-fixes)
            (precursors irregular-failure is yes)
            (the-question "Сбой устраняется повторным запуском пайплайна без изменений кода (yes/no/unknown)? ")
            (valid-answers yes no unknown))
  (question (attribute ref-missing) (precursors stage is checkout)
    (the-question "Git сообщает, что запрошенная ветка или тег не найдены (yes/no/unknown)? ") (valid-answers yes no unknown))
  (question (attribute dns-error) (precursors stage is checkout)
    (the-question "Имя хоста репозитория не разрешается на раннере (yes/no/unknown)? ") (valid-answers yes no unknown))
  (question (attribute disk-full) (precursors stage is build)
    (the-question "Запись на диск завершается сообщением No space left on device (yes/no/unknown)? ") (valid-answers yes no unknown))
  (question (attribute lock-rejected) (precursors stage is build)
    (the-question "Менеджер пакетов явно сообщает о расхождении манифеста и lock-файла (yes/no/unknown)? ") (valid-answers yes no unknown))
  (question (attribute fixture-missing) (precursors stage is test)
    (the-question "Тест сообщает об отсутствии конкретного файла тестовых данных (yes/no/unknown)? ") (valid-answers yes no unknown))
  (question (attribute port-busy) (precursors stage is test)
    (the-question "Тестовый сервис при запуске сообщает address already in use (yes/no/unknown)? ") (valid-answers yes no unknown))
  (question (attribute manifest-missing) (precursors stage is deploy)
    (the-question "Реестр образов возвращает manifest unknown для версии релиза (yes/no/unknown)? ") (valid-answers yes no unknown))
  (question (attribute quota-denied) (precursors stage is deploy)
    (the-question "Платформа отклонила создание ресурса с сообщением exceeded quota (yes/no/unknown)? ") (valid-answers yes no unknown))
  (question (attribute db-login-denied) (precursors stage is post-deploy)
    (the-question "В журнале приложения есть отказ СУБД в аутентификации (yes/no/unknown)? ") (valid-answers yes no unknown))
  (question (attribute required-var-missing) (precursors stage is post-deploy)
    (the-question "Приложение при старте сообщает об отсутствии обязательной переменной (yes/no/unknown)? ") (valid-answers yes no unknown))
  (question (attribute tags-unmatched) (precursors queue-hangs is yes)
    (the-question "Задание ожидает запуска, и ни один доступный раннер не имеет всех требуемых меток (yes/no/unknown)? ") (valid-answers yes no unknown))
  (question (attribute runners-offline) (precursors queue-hangs is yes)
    (the-question "Все подходящие для задания раннеры отображаются как offline (yes/no/unknown)? ") (valid-answers yes no unknown)))

;;******************
;; The RULES module
;;******************

;; модуль-интерпретатор: умеет выполнять правила, записанные в виде фактов
(defmodule RULES (import MAIN ?ALL) (export ?ALL))

;; шаблон продукционного правила: уверенность, условия (if) и следствия (then)
(deftemplate RULES::rule
  (slot id)
  (multislot premises)
  (slot certainty (default 100.0))
  (multislot if)
  (multislot then))

;; убирает лишний "and" в начале условий
(defrule RULES::throw-away-ands-in-antecedent
  ?f <- (rule (if and $?rest))
  =>
  (modify ?f (if ?rest)))

;; убирает лишний "and" в начале следствий
(defrule RULES::throw-away-ands-in-consequent
  ?f <- (rule (then and $?rest))
  =>
  (modify ?f (then ?rest)))

;; если условие "свойство is значение" подтверждено, убирает его из правила
;; и берет минимальную уверенность из правила и свойства
(defrule RULES::remove-is-condition-when-satisfied
  ?f <- (rule (certainty ?c1)
              (if ?attribute&~best-cause is ?value $?rest))
  (attribute (name ?attribute)
             (value ?value)
             (certainty ?c2))
  =>
  (modify ?f (certainty (min ?c1 ?c2)) (if ?rest)))

(defrule RULES::use-derived-cause
  (declare (salience -10))
  ?f <- (rule (certainty ?c1)
              (if best-cause is ?value $?rest))
  (attribute (name best-cause)
             (value ?value)
             (certainty ?c2))
  =>
  (modify ?f (certainty (min ?c1 ?c2)) (if ?rest)))

;; то же для условия "свойство is-not значение"
(defrule RULES::remove-is-not-condition-when-satisfied
  ?f <- (rule (certainty ?c1)
              (if ?attribute is-not ?value $?rest))
  (attribute (name ?attribute) (value ~?value) (certainty ?c2))
  =>
  (modify ?f (certainty (min ?c1 ?c2)) (if ?rest)))

;; когда все условия выполнены, создает свойство из следствия
;; с уверенностью, умноженной на указанную после with certainty
(defrule RULES::perform-rule-consequent-with-certainty
  ?f <- (rule (id ?id) (premises $?premises) (certainty ?c1)
              (if)
              (then ?attribute is ?value with certainty ?c2 $?rest))
  =>
  (modify ?f (then ?rest))
  (assert (evidence (cause ?value) (id ?id) (premises ?premises)
    (input-cf ?c1) (weight ?c2) (contribution (/ (* ?c1 ?c2) 100))))
  (assert (attribute (name ?attribute)
                     (value ?value)
                     (certainty (/ (* ?c1 ?c2) 100)))))

;; то же для следствия без указания уверенности
(defrule RULES::perform-rule-consequent-without-certainty
  ?f <- (rule (certainty ?c1)
              (if)
              (then ?attribute is ?value $?rest))
  (test (or (eq (length$ ?rest) 0)
            (neq (nth$ 1 ?rest) with)))
  =>
  (modify ?f (then ?rest))
  (assert (attribute (name ?attribute) (value ?value) (certainty ?c1))))

;;*****************************
;;* CHOOSE CAUSES RULES       *
;;*****************************

(defmodule CHOOSE-CAUSES (import RULES ?ALL)
                         (import QUESTIONS ?ALL)
                         (import MAIN ?ALL))

;; передает управление модулю RULES, чтобы он обработал правила
(defrule CHOOSE-CAUSES::startit => (focus RULES))

;; База знаний: R01–R29 из лабораторной, R30–R41 для уточнения причин.
(deffacts the-cicd-rules

  ; правила для этапа checkout (1-4)

  (rule (id R01) (premises stage is checkout and
            auth-error is yes) (if stage is checkout and
            auth-error is yes)
        (then best-cause is authentication with certainty 90))

  (rule (id R02) (premises stage is checkout and
            permission-error is yes) (if stage is checkout and
            permission-error is yes)
        (then best-cause is permissions with certainty 85))

  (rule (id R03) (premises stage is checkout and
            auth-error is unknown) (if stage is checkout and
            auth-error is unknown)
        (then best-cause is authentication with certainty 40 and
              best-cause is permissions with certainty 30))

  (rule (id R04) (premises stage is checkout and
            auth-error is no and
            permission-error is no) (if stage is checkout and
            auth-error is no and
            permission-error is no)
        (then best-cause is pipeline-config with certainty 40 and
              best-cause is network with certainty 30))

  ; правила для этапа build (5-10)

  (rule (id R05) (premises stage is build and
            local-build-ok is yes) (if stage is build and
            local-build-ok is yes)
        (then best-cause is environment-mismatch with certainty 80))

  (rule (id R06) (premises stage is build and
            deps-changed is yes) (if stage is build and
            deps-changed is yes)
        (then best-cause is dependency-conflict with certainty 85))

  (rule (id R07) (premises stage is build and
            compile-error is yes and
            local-build-ok is yes) (if stage is build and
            compile-error is yes and
            local-build-ok is yes)
        (then best-cause is syntax-version with certainty 80))

  (rule (id R08) (premises stage is build and
            compile-error is yes and
            local-build-ok is no) (if stage is build and
            compile-error is yes and
            local-build-ok is no)
        (then best-cause is code-error with certainty 85))

  (rule (id R09) (premises stage is build and
            artifacts-missing is yes) (if stage is build and
            artifacts-missing is yes)
        (then best-cause is artifact-missing with certainty 70))

  (rule (id R10) (premises stage is build and
            local-build-ok is unknown) (if stage is build and
            local-build-ok is unknown)
        (then best-cause is environment-mismatch with certainty 30 and
              best-cause is dependency-conflict with certainty 30))

  ; правила для этапа test (11-14)

  (rule (id R11) (premises stage is test and
            fails-locally is yes) (if stage is test and
            fails-locally is yes)
        (then best-cause is code-error with certainty 85))

  (rule (id R12) (premises stage is test and
            fails-locally is no) (if stage is test and
            fails-locally is no)
        (then best-cause is flaky-tests with certainty 75 and
              best-cause is environment-mismatch with certainty 40))

  (rule (id R13) (premises stage is test and
            fails-locally is unknown) (if stage is test and
            fails-locally is unknown)
        (then best-cause is flaky-tests with certainty 30 and
              best-cause is code-error with certainty 30))

  (rule (id R14) (premises stage is test and
            irregular-failure is yes) (if stage is test and
            irregular-failure is yes)
        (then best-cause is flaky-tests with certainty 50))

  ; правила для этапа deploy (15-17)

  (rule (id R15) (premises stage is deploy and
            deploy-timeout is yes) (if stage is deploy and
            deploy-timeout is yes)
        (then best-cause is network with certainty 70 and
              best-cause is config with certainty 40))

  (rule (id R16) (premises stage is deploy and
            secrets-error is yes) (if stage is deploy and
            secrets-error is yes)
        (then best-cause is secrets with certainty 90))

  (rule (id R17) (premises stage is deploy and
            deploy-timeout is no and
            secrets-error is no) (if stage is deploy and
            deploy-timeout is no and
            secrets-error is no)
        (then best-cause is pipeline-config with certainty 40 and
              best-cause is config with certainty 30))

  ; правила для работы приложения после деплоя (18-20)

  (rule (id R18) (premises stage is post-deploy and
            app-responds is no) (if stage is post-deploy and
            app-responds is no)
        (then best-cause is config with certainty 85 and
              best-cause is resource-limits with certainty 30))

  (rule (id R19) (premises errors-500 is yes and
            has-migrations is yes) (if errors-500 is yes and
            has-migrations is yes)
        (then best-cause is db-migration with certainty 75))

  (rule (id R20) (premises errors-500 is yes and
            has-migrations is no) (if errors-500 is yes and
            has-migrations is no)
        (then best-cause is new-release-defect with certainty 60 and
              best-cause is config with certainty 40))

  ; общие правила (21-27)

  (rule (id R21) (premises resource-error is yes) (if resource-error is yes)
        (then best-cause is resource-limits with certainty 80))

  (rule (id R22) (premises rollback-fixes is yes) (if rollback-fixes is yes)
        (then best-cause is new-release-defect with certainty 90))

  (rule (id R23) (premises queue-hangs is yes) (if queue-hangs is yes)
        (then best-cause is runner-queue with certainty 75))

  (rule (id R24) (premises pipeline-config-changed is yes) (if pipeline-config-changed is yes)
        (then best-cause is pipeline-config with certainty 85))

  (rule (id R25) (premises irregular-failure is yes) (if irregular-failure is yes)
        (then best-cause is infrastructure-flaky with certainty 65))

  (rule (id R26) (premises rerun-fixes is yes) (if rerun-fixes is yes)
        (then best-cause is transient-error with certainty 60))

  (rule (id R27) (premises stage is unknown) (if stage is unknown)
        (then best-cause is pipeline-config with certainty 20 and
              best-cause is infrastructure-flaky with certainty 20 and
              best-cause is transient-error with certainty 20))

  ; уточняющие правила: используют уже выведенную причину (28-29)

  (rule (id R28) (premises best-cause is new-release-defect and
            has-migrations is yes) (if best-cause is new-release-defect and
            has-migrations is yes)
        (then best-cause is db-migration with certainty 60))

  (rule (id R29) (premises best-cause is resource-limits and
            stage is test) (if best-cause is resource-limits and
            stage is test)
        (then best-cause is flaky-tests with certainty 40))


  (rule (id R30) (premises stage is checkout and ref-missing is yes) (if stage is checkout and ref-missing is yes)
    (then best-cause is missing-ref with certainty 95))
  (rule (id R31) (premises stage is checkout and dns-error is yes) (if stage is checkout and dns-error is yes)
    (then best-cause is repository-dns with certainty 95))
  (rule (id R32) (premises stage is build and disk-full is yes) (if stage is build and disk-full is yes)
    (then best-cause is disk-capacity with certainty 95))
  (rule (id R33) (premises stage is build and lock-rejected is yes) (if stage is build and lock-rejected is yes)
    (then best-cause is lock-mismatch with certainty 95))
  (rule (id R34) (premises stage is test and fixture-missing is yes) (if stage is test and fixture-missing is yes)
    (then best-cause is missing-fixture with certainty 90))
  (rule (id R35) (premises stage is test and port-busy is yes) (if stage is test and port-busy is yes)
    (then best-cause is port-conflict with certainty 95))
  (rule (id R36) (premises stage is deploy and manifest-missing is yes) (if stage is deploy and manifest-missing is yes)
    (then best-cause is image-reference with certainty 95))
  (rule (id R37) (premises stage is deploy and quota-denied is yes) (if stage is deploy and quota-denied is yes)
    (then best-cause is deploy-quota with certainty 95))
  (rule (id R38) (premises stage is post-deploy and db-login-denied is yes) (if stage is post-deploy and db-login-denied is yes)
    (then best-cause is db-credentials with certainty 95))
  (rule (id R39) (premises stage is post-deploy and required-var-missing is yes) (if stage is post-deploy and required-var-missing is yes)
    (then best-cause is missing-variable with certainty 95))
  (rule (id R40) (premises stage is unknown and tags-unmatched is yes) (if stage is unknown and tags-unmatched is yes)
    (then best-cause is runner-tags with certainty 95))
  (rule (id R41) (premises stage is unknown and runners-offline is yes) (if stage is unknown and runners-offline is yes)
    (then best-cause is runner-offline with certainty 95)))

;;****************************
;;* RECOMMENDATION RULES     *
;;****************************

(defmodule RECOMMENDATIONS (import MAIN ?ALL) (export ?ALL))

;; шаблон рекомендации: название, причина, этап и конкретное действие
(deftemplate RECOMMENDATIONS::recommendation
  (slot name (default ?NONE))
  (slot cause (default ?NONE))
  (slot stage (default ?NONE))
  (slot action (default ?NONE)))

;; список рекомендаций: по одной на каждую причину
(deffacts RECOMMENDATIONS::the-recommendation-list
  (recommendation (name "Проверить доступ к репозиторию") (cause authentication) (stage "checkout")
                  (action "Обновить токен или SSH-ключ в настройках CI и проверить URL репозитория"))
  (recommendation (name "Проверить права пользователя") (cause permissions) (stage "checkout")
                  (action "Выдать сервисному пользователю CI права на чтение репозитория"))
  (recommendation (name "Выровнять окружения CI и локальной машины") (cause environment-mismatch) (stage "build, test")
                  (action "Зафиксировать версии инструментов и использовать одинаковый Docker-образ локально и в CI"))
  (recommendation (name "Разрешить конфликт версий зависимостей") (cause dependency-conflict) (stage "build")
                  (action "Пересобрать lock-файл и откатить последнее изменение зависимостей"))
  (recommendation (name "Проверить версию языка или компилятора") (cause syntax-version) (stage "build")
                  (action "Привести версию языка в CI в соответствие с требованиями проекта"))
  (recommendation (name "Проверить публикацию артефактов") (cause artifact-missing) (stage "build")
                  (action "Проверить пути артефактов, шаг upload и права на хранилище"))
  (recommendation (name "Стабилизировать тесты") (cause flaky-tests) (stage "test")
                  (action "Отключить параллелизм, изолировать тесты и перезапустить нестабильные"))
  (recommendation (name "Исправить ошибку в коде") (cause code-error) (stage "build, test")
                  (action "Воспроизвести ошибку локально и исправить код или тест"))
  (recommendation (name "Проверить сеть и доступность хоста") (cause network) (stage "любой")
                  (action "Проверить доступность репозитория или стенда, DNS и firewall, увеличить таймаут"))
  (recommendation (name "Проверить секреты и права сервисного аккаунта") (cause secrets) (stage "deploy")
                  (action "Обновить секреты в CI и проверить service account и RBAC"))
  (recommendation (name "Проверить конфигурацию приложения") (cause config) (stage "deploy, post-deploy")
                  (action "Проверить порты, переменные окружения, health-check и readiness-пробы"))
  (recommendation (name "Увеличить лимиты ресурсов") (cause resource-limits) (stage "любой")
                  (action "Увеличить лимиты памяти и CPU для раннера или контейнера"))
  (recommendation (name "Откатить релиз") (cause new-release-defect) (stage "deploy, post-deploy")
                  (action "Откатиться на предыдущую версию и разобрать изменения нового релиза"))
  (recommendation (name "Проверить миграции базы данных") (cause db-migration) (stage "post-deploy")
                  (action "Проверить применение миграций и совместимость схемы с кодом, при необходимости откатить их"))
  (recommendation (name "Проверить раннеры и очередь задач") (cause runner-queue) (stage "любой")
                  (action "Проверить статус раннеров, их количество и метки"))
  (recommendation (name "Исправить конфигурацию пайплайна") (cause pipeline-config) (stage "любой")
                  (action "Сравнить конфигурацию пайплайна с последней рабочей версией (ветка, URL, метки раннеров, скрипты)"))
  (recommendation (name "Проверить стабильность инфраструктуры") (cause infrastructure-flaky) (stage "любой")
                  (action "Собрать статистику сбоев и проверить логи раннеров и тестов"))
  (recommendation (name "Перезапустить пайплайн") (cause transient-error) (stage "любой")
                  (action "Перезапустить пайплайн и проверить статус внешних сервисов"))
  (recommendation (name "Проверить ссылку на ревизию") (cause missing-ref) (stage "checkout")
    (action "Сверить имя ветки или тега из задания с доступными ссылками удалённого репозитория."))
  (recommendation (name "Проверить DNS раннера") (cause repository-dns) (stage "checkout")
    (action "Проверить разрешение имени репозитория из окружения задания."))
  (recommendation (name "Проверить файловую систему сборки") (cause disk-capacity) (stage "build")
    (action "Проверить свободное место и число доступных inode на томе рабочего каталога."))
  (recommendation (name "Согласовать lock-файл и манифест") (cause lock-mismatch) (stage "build")
    (action "Сравнить изменения файлов зависимостей и воспроизвести установку в строгом режиме."))
  (recommendation (name "Проверить тестовые данные") (cause missing-fixture) (stage "test")
    (action "Проверить наличие указанного файла в checkout и путь относительно рабочего каталога теста."))
  (recommendation (name "Проверить конфликт портов") (cause port-conflict) (stage "test")
    (action "Найти процесс, занявший порт, и проверить изоляцию параллельных тестов."))
  (recommendation (name "Сверить образ релиза") (cause image-reference) (stage "deploy")
    (action "Сравнить путь и тег в манифесте деплоя с образом, опубликованным сборкой."))
  (recommendation (name "Проверить квоту окружения") (cause deploy-quota) (stage "deploy")
    (action "Сопоставить запрошенные ресурсы с остатком квоты целевого окружения."))
  (recommendation (name "Проверить учётные данные приложения") (cause db-credentials) (stage "post-deploy")
    (action "Сверить имя пользователя, целевую БД и версию подключённого секрета."))
  (recommendation (name "Проверить параметры запуска") (cause missing-variable) (stage "post-deploy")
    (action "Сверить имя переменной в сообщении с настройками окружения релиза."))
  (recommendation (name "Сверить метки задания и раннеров") (cause runner-tags) (stage "очередь")
    (action "Сравнить полный набор меток задания с метками каждого доступного проекту раннера."))
  (recommendation (name "Проверить связь раннера с CI") (cause runner-offline) (stage "очередь")
    (action "Проверить службу раннера и время его последнего подключения к координатору.")))

;; для каждой найденной причины (best-cause) создает свойство recommendation
;; с той же уверенностью
(defrule RECOMMENDATIONS::generate-recommendations
  (recommendation (cause ?c))
  (attribute (name best-cause) (value ?c) (certainty ?certainty))
  =>
  (assert (attribute (name recommendation) (value ?c)
                     (certainty ?certainty))))

;;*********************************
;;* PRINT RECOMMENDATIONS RULES   *
;;*********************************

(defmodule PRINT-RESULTS (import MAIN ?ALL) (import RECOMMENDATIONS ?ALL))

;; печатает заголовок таблицы результатов
(defrule PRINT-RESULTS::header ""
   (declare (salience 10))
   =>
   (printout t crlf)
   (printout t "        РЕКОМЕНДАЦИИ" crlf crlf)
   (printout t " ПРИЧИНА                 УВЕРЕННОСТЬ" crlf)
   (printout t " -------------------------------" crlf)
   (assert (phase print-recommendations)))

;; сообщает, что ни одно правило не сработало
(defrule PRINT-RESULTS::no-causes ""
   (declare (salience 5))
   (not (attribute (name best-cause) (certainty ?score&:(>= ?score 20))))
   =>
   (printout t " Недостаточно оснований для вывода с уверенностью от 20%." crlf)
   (printout t " Проверьте логи пайплайна вручную." crlf))

(deffunction PRINT-RESULTS::explain (?cause ?indent)
  (do-for-all-facts ((?e evidence)) (eq ?e:cause ?cause)
    (if (eq (nth$ 1 ?e:premises) best-cause) then
      (explain (nth$ 3 ?e:premises) (str-cat ?indent "  ")))
    (format t "%s%s: %s -> %s (%.1f x %d / 100 = %.1f)%n"
      ?indent ?e:id (implode$ ?e:premises) ?cause
      ?e:input-cf ?e:weight ?e:contribution)))

;; печатает рекомендацию с наибольшей уверенностью и удаляет ее из памяти,
;; поэтому следующие рекомендации выводятся по убыванию уверенности
(defrule PRINT-RESULTS::print-recommendation ""
  ?rem <- (attribute (name recommendation) (value ?c) (certainty ?per&:(>= ?per 20)))
  (not (attribute (name recommendation) (certainty ?per1&:(> ?per1 ?per))))
  (recommendation (cause ?c) (name ?n) (stage ?s) (action ?a))
  =>
  (retract ?rem)
  (format t " %-24s %.1f%%%n" ?c ?per)
  (printout t "   Рекомендация: " ?n crlf)
  (printout t "   Этап: " ?s crlf)
  (printout t "   Действие: " ?a crlf)
  (explain ?c "     "))

;; отбрасывает рекомендации с очень низкой уверенностью
(defrule PRINT-RESULTS::remove-poor-recommendations ""
  ?rem <- (attribute (name recommendation) (certainty ?per&:(< ?per 20)))
  =>
  (retract ?rem))

;; печатает пустую строку после вывода всех рекомендаций
(defrule PRINT-RESULTS::end-spaces ""
   (not (attribute (name recommendation)))
   =>
   (printout t crlf))