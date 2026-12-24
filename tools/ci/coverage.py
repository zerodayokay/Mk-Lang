# Why: a test that no job runs is a test that does not exist, and a list of
# jobs written by hand loses tests without a sound.
#
# What: fails unless, for each tier on this system, the test jobs together run
# exactly the intended tests, each in one job. The checks jobs run it on Linux
# and on Windows.
#
# How: asks the test binaries for their tests (go test -list) and compares:
#   - with the names jobs.py reads from the source files, which must be equal;
#   - with the union of what jobs.assign gives the jobs of each tier. A package
#     is in full, or named in LEFT_OUT or NOT_HOSTED with its reason, which
#     this prints; and nothing in those lists may be stale.
# It also compares the LLVM programs the Go sources name with the ones
# llvm.sh keeps, since a test that finds a program missing may skip.
"""Prove that the test jobs of ci.yml leave no test out."""

import collections
import os
import re
import subprocess
import sys

import jobs

# Words that look like a program of LLVM in the Go sources and are none.
NOT_PROGRAMS = {"llvm-dev", "llvm-dir", "llvm-license", "llvm-release"}


def listed(packages):
    """The tests the binaries of the packages report, by package."""
    done = subprocess.run(["go", "test", "-vet=off", "-list", "."] + sorted(packages), cwd=jobs.ROOT,
                          stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    text = done.stdout.decode("utf-8", "replace").replace("\r\n", "\n")
    if done.returncode:
        sys.exit(text)
    out, names = {}, []
    for line in text.splitlines():
        if m := re.match(r"ok\s+(mk/\S+)", line):
            out[m[1]], names = sorted(names), []
        elif re.match(r"(Test|Fuzz|Example|Benchmark)\w*$", line):
            if not line.startswith("Benchmark"):
                names.append(line)
    return out


def check_jobs(tier, system, tests):
    """The problems in the division of a tier's tests, as lines."""
    bad = []
    want = {(p, n) for p, names in jobs.intended(tier, system, tests).items() for n in names}
    got = collections.Counter()
    for job in jobs.assign(tier, system, tests):
        for item in job:
            for name in [item.test] if item.test else tests[item.package]:
                got[item.package, name] += 1
    bad += [f"{p} {n} is in no job" for p, n in sorted(want - set(got))]
    bad += [f"{p} {n} is in a job but not intended" for p, n in sorted(set(got) - want)]
    bad += [f"{p} {n} is in {c} jobs" for (p, n), c in sorted(got.items()) if c > 1]
    for package, names in sorted(tests.items()):
        missing = len(names) - sum((package, n) in got for n in names)
        why = jobs.NOT_HOSTED.get(package) or jobs.LEFT_OUT.get((tier, system), {}).get(package)
        if missing and not why and not (tier == "fast" and system == "windows" and package == jobs.DRIVER):
            bad.append(f"{package}: {missing} tests in no job, and no reason given")
        if missing:
            print(f"  left out: {package}, {missing} of {len(names)} tests: {why or 'on Windows only native links, PDBs, DLLs and the console; the rest runs on Linux, or in the full tier if only Windows can run it'}")
    print(f"  {len(got)} tests in {jobs.JOBS[tier][system]} jobs")
    return bad


def check_lists(tests):
    """Entries of jobs.py that name nothing."""
    known = set(tests) | set(jobs.NOT_HOSTED)
    named = (set(jobs.SPLIT) | jobs.ALWAYS_SHORT | set(jobs.MEMORY) | jobs.HEAVY
             | {p for t in jobs.LEFT_OUT.values() for p in t})
    bad = [f"jobs.py names {p}, which has no tests" for p in sorted(named - known)]
    bad += [f"ALONE names {p} {n}, which is no test" for p, n in sorted(jobs.ALONE) if n not in tests.get(p, ())]
    for part in re.findall(r"[(|](Test[^|)]*)", jobs.WINDOWS_DRIVER.pattern):
        if not any(re.fullmatch(part, n) for n in tests[jobs.DRIVER]):
            bad.append(f"WINDOWS_DRIVER names {part}, which matches no test")
    corpus = tests["mk/internal/corpus"]
    return bad + [f"DOCUMENT_CORPUS names {n}, which is no test" for n in jobs.DOCUMENT_CORPUS if n not in corpus]


def check_programs():
    with open(os.path.join(jobs.HERE, "llvm.sh"), encoding="utf-8") as f:
        text = f.read()
    kept = set(re.search(r'^programs="([^"]*)"', text, re.M)[1].split())
    named = {}
    for top in ("cmd", "internal", "tools"):
        for directory, _, files in os.walk(os.path.join(jobs.ROOT, top)):
            for f in files:
                if f.endswith(".go"):
                    with open(os.path.join(directory, f), encoding="utf-8") as src:
                        for name in re.findall(r'"(llvm-[a-z]+|ld\.lld|ld64\.lld|lld-link|wasm-ld)(?:\.exe)?"', src.read()):
                            named.setdefault(name, f)
    return [f"{f} names {name}, which llvm.sh does not keep"
            for name, f in sorted(named.items()) if name not in kept | NOT_PROGRAMS]


def main():
    system = "windows" if os.name == "nt" else "linux"
    declared = jobs.packages()
    tests = listed(set(declared) - set(jobs.NOT_HOSTED))
    bad = []
    for package in sorted(set(tests) | set(declared) - set(jobs.NOT_HOSTED)):
        differ = set(tests.get(package, ())) ^ set(declared.get(package, ()))
        bad += [f"{package}: {n} is only in the test binary or only in the source" for n in sorted(differ)]
    if not bad:
        bad = check_lists(tests) + check_programs()
        for tier in ("fast", "full"):
            print(f"{tier} tier on {system}:")
            bad += check_jobs(tier, system, declared)
    for line in bad:
        print(f"::error::{line}")
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
