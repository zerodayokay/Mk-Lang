# Why: a run should do the work its commit needs and no more: not the tests
# this very commit has passed already, and not the compiler's tests for a
# change of a text no test reads. But a doubt must end in running everything.
#
# What: the plan job of ci.yml. It chooses the tier (fast or full), whether an
# earlier run can stand for this one, and the scope of the change, and writes
# the outputs the other jobs start from:
#   mode      fast or full
#   run       {job: true, or the reason the job is left out}
#   checks    the checks job's matrix
#   tests     the tests job's matrix, the longest system first
#   documents the documents job's matrix
#   hosts     the hosts job's matrix
#   passed    the name of the job that marks this run as a complete pass of
#             its tier, or "" when it is none
#   reused    the address of the run that stands for this one, or ""
# The reasons go to the log and the run's summary.
#
# How: reuse asks GitHub for the runs of exactly this commit in this
# repository, and takes one whose marker job (MARKERS) succeeded: that job runs
# only when every job of the tier ran and passed. A pull request's run never
# counts, since it tests the merge with main, and a pull request never looks
# for one. Nor does a run with a job older than MAX_AGE, since the runner
# images and Go's patch release move; a job's own time counts, because running
# a part of a run again keeps the results of the rest. Scope compares the
# changed paths with KINDS; a path no entry names means everything. A pull
# request is compared by the merge GitHub made for it, with the commit of main
# that merge adds to: a comparison of the two branches starts at one common
# ancestor, and where there are several it can hide what the merge changes.
# Only a pull request into the default branch is narrowed: one based on another
# branch can be pointed at main later, and its check would then vouch for the
# other branch's changes too. On main the comparison starts at the last commit
# whose run succeeded, not at the previous push, whose run a newer push may have
# cancelled. Any error on the way means everything runs.
"""Decide what a run of ci.yml does."""

import datetime
import json
import os
import re
import sys
import urllib.parse
import urllib.request

import jobs

WORKFLOW = ".github/workflows/ci.yml"
# The workflows that contain ci.yml's jobs, and the events whose runs test the
# commit itself.
SOURCES = {WORKFLOW, ".github/workflows/nightly.yml", ".github/workflows/release.yml"}
EVENTS = {"push", "schedule", "workflow_dispatch"}

# The marker jobs, from the least to the most tested. Each stands for those
# before it.
MARKERS = ["Fast tier passed", "Full matrix passed", "Full matrix passed on every host"]
# The marker of a full run that left the matrix out, because an earlier run had
# passed it. Alone it says nothing about the matrix.
OTHER_HOSTS = "Other hosts passed"
MAX_AGE = datetime.timedelta(days=7)

# What a changed path can break, first match wins; None is everything.
KINDS = [
    (r"doc/.+\.md", "documents"),
    (r"[^/]+\.md", "documents"),
    # Not every file: the compiler's tests read any Go file and any pkg.mk.
    (r"website/.+\.(md|css|json|ts|mts|vue|svg|png|webp)", "website"),
    (r"editors/.+\.(md|json|js|lua|vim|scm|svg|png|ps1|sh)", "editors"),
    (r"editors/[^.]+", "editors"),
    (r"\.github/ISSUE_TEMPLATE/.+", "nothing"),
    (r"\.github/runners/.+", "nothing"),
]
JOBS = ["checks", "tests", "documents", "editors", "hosts"]


def kinds(paths):
    """The kinds of the paths, or the first path that means everything."""
    found = set()
    for path in paths:
        for pattern, kind in KINDS:
            if re.fullmatch(pattern, path):
                found.add(kind)
                break
        else:
            return None, path
    return found, None


class GitHub:
    def __init__(self, repository, token):
        self.repository, self.token = repository, token

    def get(self, path, **query):
        url = f"https://api.github.com/repos/{self.repository}/{path}"
        if query:
            url += "?" + urllib.parse.urlencode(query)
        request = urllib.request.Request(url, headers={
            "Accept": "application/vnd.github+json", "Authorization": f"Bearer {self.token}"})
        with urllib.request.urlopen(request, timeout=30) as answer:
            return json.load(answer)

    def own(self, run):
        """Whether the run is of this repository and not of a fork."""
        return all((run.get(k) or {}).get("full_name") == self.repository
                   for k in ("repository", "head_repository"))

    def passed(self, sha, markers, this_run):
        """The address of a run in which this commit earned one of the markers."""
        runs = self.get("actions/runs", head_sha=sha, per_page=100)["workflow_runs"]
        oldest = datetime.datetime.now(datetime.timezone.utc) - MAX_AGE
        for run in runs:
            if (run["head_sha"] != sha or run["path"].split("@")[0] not in SOURCES
                    or run["event"] not in EVENTS or not self.own(run) or str(run["id"]) == this_run):
                continue
            passed, whole = [], False
            for page in range(1, 6):
                found = self.get(f"actions/runs/{run['id']}/jobs", filter="latest", per_page=100, page=page)["jobs"]
                passed += [job for job in found if job["conclusion"] == "success" and job["head_sha"] == sha]
                whole = len(found) < 100
                if whole:
                    break
            # A called workflow's job is named "<caller> / <job>".
            if (whole and any(job["name"].rsplit(" / ", 1)[-1] in markers for job in passed)
                    and all(datetime.datetime.fromisoformat(job["started_at"].replace("Z", "+00:00")) >= oldest
                            for job in passed)):
                return run["html_url"]
        return ""

    def merged_into(self, sha):
        """The commit that the merge commit sha adds a pull request to."""
        parents = self.get(f"commits/{sha}")["parents"]
        return parents[0]["sha"] if len(parents) == 2 else ""

    def changed(self, base, head):
        """The paths that differ between two commits, or None if unsure."""
        diff = self.get(f"compare/{base}...{head}")
        files = diff.get("files") or []
        # GitHub lists 300 files at most.
        if len(files) >= 300:
            return diff["status"], None
        return diff["status"], [p for f in files for p in (f["filename"], f.get("previous_filename")) if p]

    def last_passed_on_main(self, sha):
        """The newest commit of main before sha whose run succeeded."""
        runs = self.get("actions/workflows/ci.yml/runs", branch="main", event="push", status="success", per_page=20)
        for run in runs["workflow_runs"]:
            if self.own(run) and run["head_branch"] == "main" and run["head_sha"] != sha:
                return run["head_sha"]
        return ""


def scope(github, event, payload, sha):
    """The kinds of the change, or None for everything, and the reason."""
    if event == "pull_request":
        pull = payload["pull_request"]
        if pull["base"]["ref"] != payload["repository"]["default_branch"]:
            return None, "the pull request is not into the default branch, but may be later"
        base = github.merged_into(sha)
        if not base:
            return None, "this is not the merge of the pull request into the default branch"
    elif event == "push":
        base = github.last_passed_on_main(sha)
        if not base:
            return None, "no earlier commit of main has a successful run to compare with"
    else:
        return None, f"a run started by {event} tests everything"
    status, paths = github.changed(base, sha)
    if status != "ahead":
        return None, f"{base[:9]}, the commit to compare with, is not an ancestor of this one"
    if paths is None:
        return None, f"more files changed since {base[:9]} than GitHub lists"
    found, path = kinds(paths)
    if found is None:
        return None, f"{path} changed since {base[:9]}, and the compiler's tests may depend on it"
    if not paths:
        return None, f"no file differs from {base[:9]}"
    return found, f"since {base[:9]} only these kinds of file changed: {', '.join(sorted(found))}"


def decide(env, payload, github):
    """The outputs of the plan job and the reasons for them."""
    event, sha, why = env["EVENT"], env["SHA"], []
    mode = env.get("MODE") or "fast"
    if mode not in ("fast", "full"):
        raise SystemExit(f"unknown CI mode {mode!r}")
    systems = json.loads(env.get("SYSTEMS") or "null") or list(jobs.DEFAULT_SYSTEMS)
    if not set(systems) <= set(jobs.RUNNERS):
        raise SystemExit(f"unknown systems {systems}")
    hosts = mode == "full" and env.get("EXTRA_HOSTS") == "true"
    forced = env.get("FORCE") == "true"
    only = env.get("ONLY") or ""
    if only and only not in [h["os"] for h in jobs.HOSTS] + ["documents", "editors"]:
        raise SystemExit(f"unknown host or job {only!r}")
    level = (2 if hosts else 1) if mode == "full" else 0
    why.append(f"Tier: {mode}" + (", with macOS and AArch64 Linux." if hosts else "."))

    reused, matrix, found, reason = "", "", None, "a complete run was asked for"
    if not forced and not only:
        if event != "pull_request":
            try:
                reused = github.passed(sha, MARKERS[level:], env.get("RUN_ID", ""))
                if hosts and not reused:
                    matrix = github.passed(sha, MARKERS[1:], env.get("RUN_ID", ""))
                    others = matrix and github.passed(sha, [OTHER_HOSTS], env.get("RUN_ID", ""))
                    if others:
                        reused = f"{matrix} and {others}"
            except Exception as e:  # pylint: disable=broad-except
                why.append(f"Asking for earlier runs of this commit failed ({e}), so none is reused.")
        if mode == "full":
            reason = "the full tier always tests everything"
        elif not reused:
            try:
                found, reason = scope(github, event, payload, sha)
            except Exception as e:  # pylint: disable=broad-except
                found, reason = None, f"finding the changed files failed ({e})"

    run = dict.fromkeys(JOBS, True)
    if only:
        why.append(f"Only {only} was asked for, so this run is no evidence that the commit passes.")
        run = dict.fromkeys(JOBS, f"only {only} was asked for")
        run[only if only in run else "hosts"] = True
    elif reused:
        why.append(f"Nothing runs again: exactly this commit passed this tier or a higher one in {reused}")
        run = dict.fromkeys(JOBS, "this commit passed already")
    elif found is not None:
        why.append(f"Scope: {reason}.")
        run["checks"] = run["tests"] = "no file of the compiler, std or their tests changed"
        if "documents" not in found:
            run["documents"] = "no document changed"
        if "editors" not in found:
            run["editors"] = "no file of an editor extension changed"
    else:
        why.append(f"Scope: everything, because {reason}.")
        run["documents"] = "the checks and tests jobs cover it"
    if matrix and not reused:
        why.append(f"Only the other hosts run: this commit passed the full matrix in {matrix}")
        run = dict.fromkeys(JOBS, "this commit passed already")
        run["hosts"] = True
    if not reused and not hosts and not only:
        run["hosts"] = "only a full run with every host has it"

    if "website" in (found or ()):
        why.append("The Docs workflow builds and checks the website.")

    tests = []
    for system in systems:
        count = jobs.JOBS[mode][system]
        tests += [{"system": system, "os": jobs.RUNNERS[system], "index": i, "number": i + 1, "count": count}
                  for i in range(count)]
    complete = (event != "pull_request" and not reused and not only and found is None
                and set(systems) == set(jobs.DEFAULT_SYSTEMS))
    return {
        "mode": mode,
        "run": run,
        "checks": [{"system": s, "os": jobs.RUNNERS[s]} for s in systems],
        "tests": tests,
        "documents": [{"index": i, "number": i + 1} for i in range(jobs.JOBS["docs"]["linux"])],
        "hosts": [{"part": part, **host} for part in jobs.HOST_PARTS for host in jobs.HOSTS
                  if only == host["os"] or only not in [h["os"] for h in jobs.HOSTS]],
        "passed": (OTHER_HOSTS if matrix else MARKERS[level]) if complete else "",
        "reused": reused,
    }, why


def main():
    env = os.environ
    with open(env["GITHUB_EVENT_PATH"], encoding="utf-8") as f:
        payload = json.load(f)
    out, why = decide(env, payload, GitHub(env["REPOSITORY"], env["TOKEN"]))
    for job, value in out["run"].items():
        why.append(f"`{job}`: " + ("runs" if value is True else f"left out, {value}"))
    text = "\n".join(f"- {line}" for line in why)
    print(text)
    with open(env["GITHUB_STEP_SUMMARY"], "a", encoding="utf-8") as f:
        f.write("### Plan\n\n" + text + "\n")
    with open(env["GITHUB_OUTPUT"], "a", encoding="utf-8") as f:
        for key, value in out.items():
            f.write(f"{key}={value if isinstance(value, str) else json.dumps(value, separators=(',', ':'))}\n")


if __name__ == "__main__":
    sys.exit(main())
