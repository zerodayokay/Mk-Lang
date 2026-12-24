# Why: plan.py and gate.py decide what is not tested and what may be released;
# a mistake in them shows as a green check, not as a failure.
#
# What: their decisions for each trigger, for the kinds of changed files, for
# earlier runs that may and may not stand for this one, and for failures, and
# jobs.py's division when it meets tests it has never seen.
#
# How: python tools/ci/ci_test.py, with a stand-in for GitHub's answers.
"""Tests of the scripts of ci.yml."""

import datetime
import json
import unittest

import gate
import jobs
import plan
import run

REPO, SHA, OLD = "owner/mk", "a" * 40, "b" * 40


def a_run(**change):
    base = {"id": 1, "head_sha": SHA, "path": plan.WORKFLOW, "event": "push", "head_branch": "main",
            "repository": {"full_name": REPO}, "head_repository": {"full_name": REPO}, "html_url": "run 1"}
    return {**base, **change}


def started_days_ago(days):
    at = datetime.datetime.now(datetime.timezone.utc) - datetime.timedelta(days=days)
    return at.strftime("%Y-%m-%dT%H:%M:%SZ")


class Stub(plan.GitHub):
    def __init__(self, runs=(), names=(), files=(), status="ahead", conclusion="success", broken="",
                 days=(1,), parents=(OLD, "c" * 40)):
        super().__init__(REPO, "")
        self.runs, self.names, self.files = list(runs), names, files
        self.days, self.parents = days, parents
        self.status, self.conclusion, self.broken = status, conclusion, broken

    def get(self, path, **query):
        if self.broken and self.broken in path:
            raise OSError("no answer")
        if path == "actions/runs":
            return {"workflow_runs": self.runs}
        if path.endswith("/jobs"):
            names = self.names if not isinstance(self.names, dict) else self.names[path.split("/")[2]]
            return {"jobs": [{"name": n, "conclusion": self.conclusion, "head_sha": SHA, "started_at": started_days_ago(d)}
                             for n in ["tests (linux, 1 of 8)", *names] for d in self.days]}
        if path.endswith("ci.yml/runs"):
            return {"workflow_runs": [a_run(head_sha=OLD)]}
        if path == "commits/" + SHA:
            return {"parents": [{"sha": p} for p in self.parents]}
        if path.startswith("compare/"):
            if path != f"compare/{OLD}...{SHA}":
                raise AssertionError(path)
            return {"status": self.status, "files": [f if isinstance(f, dict) else {"filename": f} for f in self.files]}
        raise AssertionError(path)


def decide(github, event="push", into="main", **env):
    payload = {"repository": {"default_branch": "main"},
               "pull_request": {"base": {"sha": "d" * 40, "ref": into}, "head": {"sha": "c" * 40}}}
    return plan.decide({"EVENT": event, "SHA": SHA, "RUN_ID": "9", **env}, payload, github)[0]


def started(out):
    return sorted(j for j, v in out["run"].items() if v is True)


EVERYTHING = ["checks", "editors", "tests"]
FAST, FULL, HOSTS = plan.MARKERS


class Reuse(unittest.TestCase):
    def test_same_commit(self):
        for event in ("push", "workflow_dispatch"):
            out = decide(Stub([a_run(event="workflow_dispatch")], [FAST]), event)
            self.assertEqual((started(out), out["reused"], out["passed"]), ([], "run 1", ""))

    def test_higher_tier_and_called_workflow(self):
        out = decide(Stub([a_run(path=".github/workflows/nightly.yml", event="schedule")], ["full-ci / " + HOSTS]),
                     MODE="full")
        self.assertEqual(out["reused"], "run 1")

    def test_not_enough(self):
        cases = {
            "lower tier": (Stub([a_run()], [FAST]), {"MODE": "full"}),
            "no marker": (Stub([a_run()], ["CI"]), {}),
            "marker failed": (Stub([a_run()], [FAST], conclusion="failure"), {}),
            "marker skipped": (Stub([a_run()], [FAST], conclusion="skipped"), {}),
            "a fork's run": (Stub([a_run(head_repository={"full_name": "x/mk"})], [FAST]), {}),
            "a deleted fork's run": (Stub([a_run(head_repository=None)], [FAST]), {}),
            "a pull request's run": (Stub([a_run(event="pull_request")], [FAST]), {}),
            "another workflow": (Stub([a_run(path=".github/workflows/x.yml")], [FAST]), {}),
            "another commit": (Stub([a_run(head_sha=OLD)], [FAST]), {}),
            "this run": (Stub([a_run(id=9)], [FAST]), {}),
            "an old run": (Stub([a_run()], [FAST], days=[8]), {}),
            "an old run with a part run again": (Stub([a_run()], [FAST], days=[8, 1]), {}),
            "only the other hosts": (Stub([a_run()], [plan.OTHER_HOSTS]), {"MODE": "full"}),
            "forced": (Stub([a_run()], [FAST]), {"FORCE": "true"}),
            "no answer": (Stub([a_run()], [FAST], broken="actions/runs"), {}),
            "no jobs": (Stub([a_run()], [FAST], broken="/jobs"), {}),
        }
        for name, (github, env) in cases.items():
            with self.subTest(name):
                out = decide(github, **env)
                self.assertEqual((started(out), out["reused"]), (EVERYTHING, ""))
                self.assertEqual(out["passed"], FULL if env.get("MODE") else FAST)

    def test_pull_request_never_reuses(self):
        self.assertEqual(started(decide(Stub([a_run()], [FAST], ["std/io/x.mk"]), "pull_request")), EVERYTHING)

    def test_every_host(self):
        env = {"MODE": "full", "EXTRA_HOSTS": "true"}
        out = decide(Stub(), "schedule", **env)
        self.assertEqual((started(out), out["passed"]), (sorted(EVERYTHING + ["hosts"]), HOSTS))
        out = decide(Stub([a_run()], [FULL]), "schedule", **env)
        self.assertEqual((started(out), out["passed"], out["reused"]), (["hosts"], plan.OTHER_HOSTS, ""))
        both = Stub([a_run(), a_run(id=2, html_url="run 2")], {"1": [FULL], "2": [plan.OTHER_HOSTS]})
        out = decide(both, "schedule", **env)
        self.assertEqual((started(out), out["passed"], out["reused"]), ([], "", "run 1 and run 2"))
        out = decide(Stub([a_run()], [plan.OTHER_HOSTS]), "schedule", **env)
        self.assertEqual((started(out), out["reused"]), (sorted(EVERYTHING + ["hosts"]), ""))

    def test_one_host_is_no_evidence(self):
        for mode in ("fast", "full"):
            out = decide(Stub([a_run()], [HOSTS]), "workflow_dispatch", MODE=mode, ONLY="macos-15-intel")
            self.assertEqual((started(out), out["passed"], out["reused"]), (["hosts"], "", ""))
            self.assertEqual({h["os"] for h in out["hosts"]}, {"macos-15-intel"})

    def test_one_job_is_no_evidence(self):
        for job in ("documents", "editors"):
            out = decide(Stub([a_run()], [HOSTS]), "workflow_dispatch", ONLY=job)
            self.assertEqual((started(out), out["passed"], out["reused"]), ([job], "", ""))


class Scope(unittest.TestCase):
    def scope(self, *files, event="pull_request", **stub):
        out = decide(Stub(files=files, **stub), event)
        self.assertEqual(bool(out["passed"]), event != "pull_request" and "tests" in started(out))
        return started(out)

    def test_known_kinds(self):
        self.assertEqual(self.scope("doc/tools.md", "CHANGELOG.md"), ["documents"])
        self.assertEqual(self.scope("website/index.md", "website/logo.png"), [])
        self.assertEqual(self.scope("editors/vscode/extension.js"), ["editors"])
        self.assertEqual(self.scope("editors/nvim/x.lua", "doc/a/b.md"), ["documents", "editors"])
        self.assertEqual(self.scope("doc/tools.md", event="push"), ["documents"])

    def test_everything(self):
        for path in ("internal/ast/ast.go", "std/io/x.mk", "go.mod", ".github/workflows/ci.yml", "tools/ci/jobs.py",
                     "kits/x/README.md", "new/file.md", "doc/x.go", "editors/x.c", "LICENSE", "tests/x.md",
                     "website/x.go", "website/a/b.go", "website/a/pkg.mk"):
            with self.subTest(path):
                self.assertEqual(self.scope("doc/tools.md", path), EVERYTHING)

    def test_rename_out_of_the_compiler(self):
        self.assertEqual(self.scope({"filename": "doc/x.md", "previous_filename": "internal/x.md"}), EVERYTHING)

    def test_pull_request_into_another_branch(self):
        out = decide(Stub(files=["doc/x.md"]), "pull_request", into="feature")
        self.assertEqual(started(out), EVERYTHING)

    def test_pull_request_is_compared_by_its_merge(self):
        for parents in ([OLD], [], [OLD, SHA, SHA]):
            self.assertEqual(self.scope("doc/x.md", parents=parents), EVERYTHING)
        self.assertEqual(self.scope("doc/x.md", broken="commits/"), EVERYTHING)
        self.assertEqual(self.scope("doc/x.md", status="diverged"), EVERYTHING)

    def test_doubt(self):
        self.assertEqual(self.scope(), EVERYTHING)
        self.assertEqual(self.scope(*["doc/x.md"] * 300), EVERYTHING)
        self.assertEqual(self.scope("doc/x.md", broken="compare"), EVERYTHING)
        self.assertEqual(self.scope("doc/x.md", event="push", status="diverged"), EVERYTHING)
        self.assertEqual(self.scope("doc/x.md", event="push", broken="ci.yml/runs"), EVERYTHING)
        self.assertEqual(self.scope("doc/x.md", event="workflow_dispatch"), EVERYTHING)


class Gate(unittest.TestCase):
    def judge(self, out, **results):
        needs = {"plan": {"result": "success", "outputs": {
            k: v if isinstance(v, str) else json.dumps(v) for k, v in out.items()}}}
        for job, value in out["run"].items():
            needs[job] = {"result": "success" if value is True else "skipped"}
        needs.update({j.replace("_", "-"): {"result": r} for j, r in results.items()})
        bad, _, full = gate.judge(needs)
        return not bad, full

    def test_tiers(self):
        self.assertEqual(self.judge(decide(Stub())), (True, False))
        self.assertEqual(self.judge(decide(Stub(), MODE="full")), (True, True))
        self.assertEqual(self.judge(decide(Stub([a_run()], [FAST]))), (True, False))
        self.assertEqual(self.judge(decide(Stub([a_run()], [FULL]), MODE="full")), (True, True))
        self.assertEqual(self.judge(decide(Stub([a_run()], [FULL]), MODE="full", EXTRA_HOSTS="true")), (True, True))
        self.assertEqual(self.judge(decide(Stub(), MODE="full", ONLY="macos-15")), (True, False))
        self.assertEqual(self.judge(decide(Stub(), MODE="full", SYSTEMS='["linux"]')), (True, False))

    def test_failures(self):
        out = decide(Stub(), MODE="full")
        for result in ("failure", "cancelled", "skipped", "missing"):
            with self.subTest(result):
                self.assertEqual(self.judge(out, tests=result), (False, False))
        self.assertEqual(self.judge(out, hosts="success"), (False, False))
        self.assertEqual(self.judge(out, stranger="success"), (False, False))
        for result in ("failure", "cancelled", "skipped"):
            self.assertEqual(gate.judge({"plan": {"result": result}})[0:1], (["the plan job did not succeed"],))


class Division(unittest.TestCase):
    def test_unknown_tests_run_once(self):
        tests = {"mk/internal/driver": ["TestNewA", "TestNewB"], "mk/internal/brandnew": ["TestX"],
                 "mk/internal/corpus": ["TestNewC"], "mk/std": ["TestY"]}
        for count in (1, 3):
            got = [(i.package, i.test) for job in jobs.assign("full", "linux", tests, count) for i in job]
            self.assertEqual(sorted(got, key=str), sorted([
                ("mk/internal/driver", "TestNewA"), ("mk/internal/driver", "TestNewB"),
                ("mk/internal/corpus", "TestNewC"), ("mk/internal/brandnew", None)], key=str))


class Documents(unittest.TestCase):
    def names(self, text):
        return {name: '"doc"' in full for name, _, full in jobs.declarations(text)}

    def test_a_brace_in_a_string_ends_nothing(self):
        text = 'func TestA(t *testing.T) {\n\tx := `F() {\n}\nfunc no() {\n}\n`\n\tread("doc")\n}\n\nfunc b() { c("}") }\n'
        self.assertEqual(self.names(text), {"TestA": True, "b": False})

    def test_comments_and_values(self):
        text = ('// func no() {\n/* a\n}\n*/\nvar dir = root("doc")\n\nvar list = []string{\n\t"doc",\n}\n\n'
                'const (\n\ta = 1\n\tb = "doc"\n)\n\nfunc c() {\n\t// "doc"\n\td()\n}\n')
        self.assertEqual(self.names(text), {"dir": True, "list": True, "a": True, "b": True, "c": False})


class Commands(unittest.TestCase):
    def test_every_tier(self):
        items = [jobs.Item("mk/a", None, 1, 0), jobs.Item("mk/tools/bench", None, 1, 0),
                 jobs.Item("mk/b", "TestS", 2, 1), jobs.Item("mk/b", "TestP", 1, 2)]
        for tier in jobs.JOBS:
            with self.subTest(tier):
                todo = run.commands(items, tier)
                self.assertEqual(sorted((i for c in todo for i in c.items), key=str), sorted(items, key=str))
                self.assertEqual([i.package for c in todo if "-short" not in c.args for i in c.items if tier != "full"], [])


    def test_what_runs_together(self):
        driver = [run.Command(n, [jobs.Item("mk/internal/driver", "Test" + n, 1, 0)], "full") for n in "AB"]
        light = run.Command("C", [jobs.Item("mk/internal/lower", "TestC", 1, 0)], "full")
        lone = run.Command("D", [jobs.Item("mk/internal/stdtest", "TestStdMkTests", 9, 0)], "full")
        self.assertIn("-parallel", driver[0].args)
        self.assertNotIn("-parallel", light.args)
        self.assertIs(run.startable([driver[1], light], [driver[0]]), light)
        self.assertIsNone(run.startable([driver[1]], [driver[0]]))
        self.assertIsNone(run.startable([lone], [light]))
        self.assertIsNone(run.startable([light], [lone]))
        self.assertIs(run.startable([lone, light], []), lone)
        self.assertIs(run.startable(driver, [light]), driver[0])


if __name__ == "__main__":
    unittest.main()
