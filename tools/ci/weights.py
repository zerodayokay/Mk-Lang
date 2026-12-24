# Why: jobs of equal length need the time each test takes, and that changes as
# tests and the compiler change.
#
# What: rewrites the weights file of a tier and system from the logs of a run:
#
#   gh run view <run> --log > run.log            # or one file per job
#   python tools/ci/weights.py fast-linux job.log...
#
# How: a test's own time is what `go test -v` prints for it, which leaves out
# the subtests that called t.Parallel: they ran after it, up to four at a time,
# and are added from their own lines. A test that called t.Parallel itself
# counts whole as parallel. A test in the logs of several runs gets the mean,
# which evens out the hosts' different speeds. Refresh the files when run.py's summary shows
# jobs that are far from the time it expected.
"""Refresh tools/ci/weights from the logs of a CI run."""

import os
import re
import sys

import jobs

# Shorter tests share one default weight.
LEAST = 0.5
STAMP = re.compile(r"^(?:[^\t]*\t[^\t]*\t)?\ufeff?\d{4}-\d\d-\d\dT[\d:.]+Z ?")
STATE = re.compile(r"^=== PAUSE +(\S+)")
RESULT = re.compile(r"^ *--- (PASS|FAIL|SKIP): (\S+) \(([\d.]+)s\)")
PACKAGE = re.compile(r"^(?:ok|FAIL)\s+(mk/\S+)\s")


def measured(lines):
    """Yield (package, test, serial, parallel, result) for every test."""
    paused, took, result = set(), {}, {}
    for line in lines:
        line = STAMP.sub("", line.rstrip("\r\n"))
        if m := STATE.match(line):
            paused.add(m[1])
        elif m := RESULT.match(line):
            took[m[2]], result[m[2]] = float(m[3]), m[1]
        elif m := PACKAGE.match(line):
            serial = {n: t for n, t in took.items() if "/" not in n}
            parallel = dict.fromkeys(serial, 0.0)
            for name, seconds in took.items():
                top = name.split("/", 1)[0]
                if "/" in name and name in paused and top in parallel:
                    parallel[top] += seconds
            for name, own in serial.items():
                extra = parallel[name]
                yield (m[1], name, 0.0 if name in paused else own,
                       extra + (own if name in paused else 0.0), result[name])
            paused, took, result = set(), {}, {}


def main():
    name, logs = sys.argv[1], sys.argv[2:]
    seen = {}
    for path in logs:
        with open(path, encoding="utf-8", errors="replace") as f:
            for package, test, serial, parallel, _ in measured(f):
                seen.setdefault((package, test), []).append((serial, parallel))
    if not seen:
        sys.exit("no test results in the logs")
    rows = {k: tuple(sum(part) / len(times) for part in zip(*times)) for k, times in seen.items()}
    path = os.path.join(jobs.HERE, "weights", name + ".txt")
    with open(path, "w", encoding="utf-8", newline="\n") as out:
        out.write(f"# Seconds the tests of the {name.replace('-', ' tier on ')} jobs took, written by\n"
                  "# tools/ci/weights.py: alone, in parallel, package, test. A test that is not\n"
                  "# listed is short or new; it still runs.\n")
        for (package, test), (serial, parallel) in sorted(rows.items(), key=lambda r: (r[0][0], -sum(r[1]), r[0][1])):
            if serial + parallel >= LEAST:
                out.write(f"{serial:.1f} {parallel:.1f} {package} {test}\n")
    print(f"{path}: {len(rows)} tests")


if __name__ == "__main__":
    main()
