"""Проверки развилок статического плана. Запуск: python -m unittest."""
import unittest

from main import diagnose, environment, validate_runbook


def plan_for(stage, *positive):
    answers = {"stage": stage, **{key: "yes" for key in positive}}
    for question in diagnose(answers)["questions"]:
        answers.setdefault(question["key"], "no")
    plan = diagnose(answers)["runbook"]
    validate_runbook(plan)
    return plan


class PlanningTests(unittest.TestCase):
    def test_catalog_coverage(self):
        env = environment()
        operations = {f["id"]: f for f in env.facts() if f.template.name == "operation"}
        causes = {f["cause"] for f in env.facts() if f.template.name == "recommendation"}
        covered = {cause for op in operations.values() for cause in op["covers"]}
        self.assertEqual(causes, covered)
        owners = {f["owner"] for f in env.facts() if f.template.name == "alternative"}
        self.assertEqual(owners, set(operations))
        groups = {f["name"] for f in env.facts() if f.template.name == "hint"}
        for op in operations.values():
            self.assertTrue(op["tips"])
            self.assertLessEqual(set(op["tips"]), groups)
            self.assertLessEqual(set(op["requires"]) | set(op["after"]), set(operations))

    def test_successful_retry_merges_checks(self):
        plan = plan_for("deploy", "irregular-failure", "rerun-fixes")
        self.assertEqual([s["id"] for s in plan],
                         ["compare-runs", "pipeline", "settings", "verify-live"])
        self.assertCountEqual(plan[0]["causes"], ["infrastructure-flaky", "transient-error"])

    def test_alternative_preserves_other_observed_problem(self):
        plan = plan_for("deploy", "manifest-missing", "quota-denied")
        self.assertEqual([s["id"] for s in plan[1:3]], ["image", "quota"])
        for branch in plan[1]["alternatives"]:
            self.assertEqual(branch["target"], plan[2]["number"])
        self.assertEqual(plan[2]["alternatives"][0]["target"], len(plan))

    def test_dependency_precedes_high_confidence_check(self):
        plan = plan_for("test", "irregular-failure", "resource-error")
        keys = [s["id"] for s in plan]
        self.assertLess(keys.index("limits"), keys.index("flaky"))
        self.assertLess(keys.index("environment"), keys.index("flaky"))

    def test_rollback_and_migrations(self):
        plan = plan_for("post-deploy", "app-responds", "errors-500", "has-migrations", "rollback-fixes")
        self.assertEqual([s["id"] for s in plan],
                         ["rollback", "release", "migration", "verify-rollback"])

    def test_unknown_stage_alone_does_not_trigger_repairs(self):
        for stage in ("unknown", "build"):
            with self.subTest(stage=stage):
                plan = plan_for(stage)
                self.assertEqual([s["id"] for s in plan[1:]], ["isolate", "report-incident"])
