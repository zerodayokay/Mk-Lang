# Why: main needs one check that means "this commit is fine" whatever jobs the
# plan chose, since GitHub takes a skipped job for a passed one.
#
# What: the CI job of ci.yml. Succeeds only when the plan job succeeded, every
# job the plan started succeeded and every other job was skipped, and prints
# what was left out and why. For the full tier it outputs full_passed, the
# commit that passed the full matrix, in this run or in the one it reuses;
# release.yml signs nothing else.
#
# How: reads needs, the results of all jobs, and the plan's outputs from the
# environment. A job missing from either is a failure.
"""Judge a run of ci.yml."""

import json
import os
import sys


def judge(needs):
    """(problems, lines to print, whether the full matrix has passed)."""
    if needs.get("plan", {}).get("result") != "success":
        return ["the plan job did not succeed"], [], False
    plan = needs["plan"]["outputs"]
    run, bad, lines = json.loads(plan["run"]), [], []
    for job in sorted(set(run) | set(needs) - {"plan"}):
        result = needs.get(job, {}).get("result", "missing")
        want = run.get(job, "the plan does not know it")
        if want is True:
            lines.append(f"`{job}`: {result}")
            if result != "success":
                bad.append(f"{job} ended with {result}")
        else:
            lines.append(f"`{job}`: left out, {want}")
            if result != "skipped" or job not in run:
                bad.append(f"{job} was to be left out but ended with {result}")
    if plan.get("reused"):
        lines.append(f"This commit passed in {plan['reused']}")
    elif not any(v is True for v in run.values()) and plan["mode"] == "full":
        bad.append("the full tier ran nothing and reuses no run")
    full = plan["mode"] == "full" and bool(plan.get("reused") or plan.get("passed"))
    return bad, lines, full and not bad


def main():
    bad, lines, full = judge(json.loads(os.environ["NEEDS"]))
    text = "\n".join(f"- {line}" for line in lines)
    print(text)
    with open(os.environ["GITHUB_STEP_SUMMARY"], "a", encoding="utf-8") as f:
        f.write("### Result\n\n" + text + "\n" + "".join(f"- **{line}**\n" for line in bad))
    for line in bad:
        print(f"::error::{line}")
    if full:
        with open(os.environ["GITHUB_OUTPUT"], "a", encoding="utf-8") as f:
            f.write(f"full_passed={os.environ['SHA']}\n")
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
