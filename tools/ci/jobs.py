# Why: what a CI run tests has to be written once. The planner that makes the
# matrix, the runner inside each job and the proof that nothing is left out
# all read this file, so they cannot disagree.
#
# What: the two tiers and their test jobs (JOBS), the packages a tier leaves
# out on a system and why (LEFT_OUT), the driver tests the fast tier runs on
# Windows (WINDOWS_DRIVER), the tests a change of documents can break
# (document_tests), and assign, which gives every test of a tier and system to
# exactly one job.
#
# How: a package in SPLIT is divided test by test; any other package is one
# item. Each item has a measured cost (weights/<tier>-<system>.txt, written by
# weights.py), and the longest are placed first, each in the job with the
# least work so far. The test names come from the _test.go files `go list`
# names for the system, so a job builds only what it runs; coverage.py checks
# those names against the test binaries themselves.
"""The test jobs of ci.yml and what each one runs."""

import collections
import json
import os
import re
import subprocess

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(os.path.dirname(HERE))

RUNNERS = {"linux": "ubuntu-24.04", "windows": "windows-2025"}
DEFAULT_SYSTEMS = ("windows", "linux")

# How many test jobs a tier has on each system. More jobs than about 18 at
# once would only wait: GitHub runs 20 of the repository's jobs at a time.
# docs is the part of the fast tier that reads documents; it runs alone when a
# change touches nothing else.
JOBS = {
    "fast": {"linux": 14, "windows": 3},
    "full": {"linux": 8, "windows": 10},
    "docs": {"linux": 2},
}

# The other hosts of a full run, each with the programs of
# tools/ci/programs.sh it cannot run. coderegion runs x86-64 machine code and
# needs std.vm's code regions; linuxsyscall uses x86_64's system-call numbers;
# sandboxlinux is Linux-only. The section retention and sandboxlinear programs
# stay on macOS, to test Mach-O code, data and kits/sandbox there.
HOSTS = [
    {"os": "macos-15", "target": "aarch64-macos", "skip": "coderegion linuxsyscall sandboxlinux"},
    {"os": "macos-15-intel", "target": "x86_64-macos", "skip": "coderegion linuxsyscall sandboxlinux"},
    {"os": "ubuntu-24.04-arm", "target": "aarch64-linux", "skip": "coderegion linuxsyscall"},
]
HOST_PARTS = ["checks", "std", "programs"]

# Packages with tests that no hosted job runs.
NOT_HOSTED = {
    "mk/std": "its tests take hours; the nightly gate runs them (nightly.yml)",
}

FULL_ONLY = "only in the full tier"
LEFT_OUT = {
    ("fast", "linux"): {
        "mk/internal/corpus": FULL_ONLY + "; the checks job runs mk corpus over the same documents",
        "mk/internal/stdtest": FULL_ONLY,
        "mk/tools/bench": FULL_ONLY,
    },
    ("fast", "windows"): {
        "mk/internal/corpus": FULL_ONLY + "; the checks job runs mk corpus over the same documents",
        "mk/internal/stdtest": FULL_ONLY,
        "mk/tools/bench": FULL_ONLY,
        "mk/internal/lsp": FULL_ONLY + "; the fast tier runs it on Linux",
    },
    ("full", "linux"): {},
    ("full", "windows"): {},
}

# The fast tier runs internal/driver on Linux, and on Windows only the tests
# that need Windows: native links, PDBs, DLLs and the console.
DRIVER = "mk/internal/driver"
WINDOWS_DRIVER = re.compile(
    r"^(TestBuildFizzWindows|TestBecome_PreserveNone.*|TestBecome_EmitsMustTail"
    r"|TestBecome_Chains|TestCImport_EndToEndWindows|TestDebugPlacesPDB"
    r"|TestDebugReuseCopiesPDB|TestDep_DiamondWorkspaceWindows|TestFFI_Entry"
    r"|TestFFI_Wins|TestLibGate_Windows|TestLibHost_Windows"
    r"|TestMutCaptureNativeRun|TestNativeWorkDirUnderCache"
    r"|TestOmittedSubsystemAndWindowsLinksGUI|TestSliceCallerAgreesNative"
    r"|TestWire_DeadlinesNative)$")

# Packages whose tests are divided between jobs: one of them alone takes
# longer than a job should.
SPLIT = {
    "mk/cmd/mk",
    "mk/internal/codegen",
    "mk/internal/corpus",
    "mk/internal/driver",
    "mk/internal/lower",
    "mk/internal/lsp",
    "mk/internal/resolve",
    "mk/internal/stdtest",
    "mk/internal/syntax",
    "mk/tools/dogfood",
    "mk/tools/release",
}

# tools/bench's full tests build cells with whatever C, Rust and MSVC
# toolchains the machine has, which a hosted image does not match.
ALWAYS_SHORT = {"mk/tools/bench"}

# GOMEMLIMIT of a package's tests in the full tier. internal/driver must
# have none: mk's own memory budget for a check is off when it is set.
MEMORY = {"mk/internal/corpus": "10GiB", "mk/internal/lsp": "10GiB"}

# Packages whose tests check and build whole programs. One such test needs up
# to 4 GiB with the compilers it starts, and a hosted machine that runs out of
# its 16 GiB is shut down. So run.py never starts a second such process beside
# the first, and HEAVY_TESTS is how many tests of one run at once: Go would
# start one per processor.
HEAVY = {"mk/cmd/mk", "mk/internal/corpus", "mk/internal/driver", "mk/internal/lsp", "mk/internal/stdtest", "mk/tools/release"}
HEAVY_TESTS = 3

# Tests that nothing else runs beside: std's own tests hold real time limits.
ALONE = {("mk/internal/stdtest", "TestStdMkTests")}

# The cost of a test the weights file does not list: a new one, or one too
# short to be worth a line.
UNLISTED = 0.3
# A test that does not call t.Parallel has the process to itself but keeps
# only part of the four processors busy; a job runs two processes at once, so
# the rest is used. The parallel ones share all four, and were timed while they
# waited for them. The shares are fitted to the times whole jobs took.
SERIAL_SHARE = 0.5
PARALLEL_SHARE = 0.17

Item = collections.namedtuple("Item", "package test serial parallel")


def cost(item):
    if (item.package, item.test) in ALONE:
        return item.serial
    return item.serial * SERIAL_SHARE + item.parallel * PARALLEL_SHARE


def weights(tier, system):
    """Map (package, test) to its measured (serial, parallel) seconds."""
    out = {}
    with open(os.path.join(HERE, "weights", f"{tier}-{system}.txt"), encoding="utf-8") as f:
        for line in f:
            field = line.split("#", 1)[0].split()
            if field:
                out[field[2], field[3]] = (float(field[0]), float(field[1]))
    return out


DECLARED = re.compile(
    r"^func ((?:Test|Fuzz)(?:[^a-z\s(][^\s(]*)?)\(\w+ \*testing\.[TF]\) *\{", re.M)


def packages():
    """Map each package to the test names its files declare for this system.

    `go list` applies the build constraints of the system it runs on, or of
    GOOS when that is set.
    """
    text = subprocess.run(
        ["go", "list", "-json=ImportPath,Dir,TestGoFiles,XTestGoFiles", "./..."],
        cwd=ROOT, check=True, stdout=subprocess.PIPE).stdout.decode("utf-8")
    decoder, at, out = json.JSONDecoder(), 0, {}
    while at < len(text.rstrip()):
        p, at = decoder.raw_decode(text, at)
        while at < len(text) and text[at].isspace():
            at += 1
        names = []
        for f in (p.get("TestGoFiles") or []) + (p.get("XTestGoFiles") or []):
            with open(os.path.join(p["Dir"], f), encoding="utf-8") as src:
                names += DECLARED.findall(src.read())
        if p.get("TestGoFiles") or p.get("XTestGoFiles"):
            out[p["ImportPath"]] = sorted(names)
    return out


# A Go expression that names the repository's doc directory, not one a test
# makes for itself.
DOCUMENTS = re.compile(
    r'filepath\.Join\((?:"\.\.", "\.\."|root|repo|h\.root|root\(t\)|repoRoot\(t\)), "doc"'
    r'|"(?:\.\./)+doc[/"]')
FUNCTION = re.compile(r"^func (?:\([^)]*\) )?(\w+)(?:\[[^\]]*\])?\((?:[^\n]*\}$|.*?^\})", re.S | re.M)
# A package-level variable or constant. The names of a group all stand for all
# of its values.
VALUES = re.compile(r"^(?:var|const) (?:\((.*?)^\)|(\w+)(?:[^\n]*[{(]$.*?^[)}]|[^\n]*))", re.S | re.M)
# What may hold a brace, a name or a line start that is not code.
STRING = re.compile(r"`[^`]*`|\"(?:\\.|[^\"\\\n])*\"|'(?:\\.|[^'\\\n])*'")
TEXT = re.compile(r"//[^\n]*|/\*.*?\*/|" + STRING.pattern, re.S)


def blank(text, strings):
    """The text without comments, and without what strings hold unless kept.

    Every character keeps its place, so a match in one form is a slice of the
    other. A raw string's lines are joined, so none of them starts a line.
    """
    def one(m):
        if m[0][0] in "\"'`" and strings:
            return m[0]
        return re.sub(r".", " ", m[0], flags=re.S) if m[0][0] == "`" else re.sub(r"[^\n]", " ", m[0])
    return TEXT.sub(one, text)


def declarations(text):
    """The functions and package-level values of a Go file.

    Yields for each its name, the code without strings, and the same with them.
    """
    code, full = blank(text, False), blank(text, True)
    for m in FUNCTION.finditer(code):
        yield m[1], m[0], full[m.start():m.end()]
    for m in VALUES.finditer(code):
        names = [m[2]] if m[2] else re.findall(r"^\t(\w+)", m[1], re.M)
        for name in names:
            yield name, m[0], full[m.start():m.end()]


# internal/corpus is left out of the fast tier, but these judge the documents.
DOCUMENT_CORPUS = ["TestCorpusThroughTypes", "TestDocCorpusWellFormed", "TestDocumentsAreAllDocFiles"]


def document_tests(tests):
    """The part of tests that reads the repository's documents.

    A test counts when its function names the doc directory or uses something
    declared in the module that does, through any number of steps. Uses are
    matched by name alone, so the answer can hold a test too many.
    """
    source = {}
    for package in tests:
        directory = os.path.join(ROOT, *package.split("/")[1:])
        for f in sorted(os.listdir(directory)):
            if f.endswith(".go"):
                with open(os.path.join(directory, f), encoding="utf-8") as src:
                    for name, code, full in declarations(src.read()):
                        had = source.get((package, name), ("", ""))
                        source[package, name] = had[0] + code, had[1] + full
    last = {}
    for package in tests:
        last.setdefault(package.rsplit("/", 1)[1], []).append(package)
    users = collections.defaultdict(set)
    for (package, name), (code, _) in source.items():
        # A name on its own, or a call, which may be of a method.
        for used in set(re.findall(r"(?<![\w.])\w+|\w+(?=\()", code)):
            users[package, used].add((package, name))
        for other, used in set(re.findall(r"\b(\w+)\.([A-Z]\w*)", code)):
            for p in last.get(other, ()):
                users[p, used].add((package, name))
    reads = {k for k, (_, full) in source.items() if DOCUMENTS.search(full)}
    left = list(reads)
    while left:
        for k in users[left.pop()] - reads:
            reads.add(k)
            left.append(k)
    out = {}
    for package, names in tests.items():
        if found := [n for n in names if (package, n) in reads]:
            out[package] = found
    return out


def intended(tier, system, tests):
    """The part of tests (package to names) the tier runs on the system."""
    if tier == "docs":
        out = document_tests(intended("fast", system, tests))
        out["mk/internal/corpus"] = DOCUMENT_CORPUS
        return out
    out = {}
    for package, names in tests.items():
        if package in NOT_HOSTED or package in LEFT_OUT[tier, system]:
            continue
        if tier == "fast" and system == "windows" and package == DRIVER:
            names = [n for n in names if WINDOWS_DRIVER.match(n)]
        out[package] = sorted(names)
    return out


def assign(tier, system, tests, count=None):
    """Divide the tier's tests on the system into jobs of about equal length.

    tests maps each package to its test names. Returns one list of Items per
    job; an Item with test None is the whole package.
    """
    count = count or JOBS[tier][system]
    known = weights(tier, system)
    default = (UNLISTED, 0.0)
    items = []
    for package, names in intended(tier, system, tests).items():
        if package in SPLIT or tier == "docs":
            items += [Item(package, n, *known.get((package, n), default)) for n in names]
        elif names:
            both = [known.get((package, n), default) for n in names]
            items.append(Item(package, None, sum(b[0] for b in both), sum(b[1] for b in both)))
    items.sort(key=lambda i: (-cost(i), i.package, i.test or ""))
    jobs, load = [[] for _ in range(count)], [0.0] * count
    for item in items:
        least = load.index(min(load))
        jobs[least].append(item)
        load[least] += cost(item)
    return jobs
