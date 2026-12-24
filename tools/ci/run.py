# Why: internal/driver, internal/corpus and a few other packages take most of
# a CI run when each runs in one piece, and a job that runs one test at a time
# leaves most of its processors idle.
#
# What: runs one test job of ci.yml: the packages and tests jobs.assign gives
# job INDEX of the tier on this system.
#
#   python tools/ci/run.py fast 0          run job 0 of the fast tier
#   python tools/ci/run.py fast 0 --list   print its tests and stop
#
# How: a package's tests that call t.Parallel and those that do not run as two
# processes, and STREAMS processes run at once, the longest first. Only one of
# them is of a package in jobs.HEAVY, with at most HEAVY_TESTS tests at once,
# which leaves the other for the packages that need little memory, and a test
# of jobs.ALONE has the machine to itself.
# Every `go test` has -count=1: a result never comes from a cache. It has
# -vet=off because the checks job runs all of go vet on both systems. Each log
# is printed whole when its process ends, in the form weights.py reads, and a
# test that was given to the job and reported nothing fails it. The summary says
# what ran when the least memory was free, which is what a change of those two
# lists needs to know. Each new low under LOW is printed at once as well, since
# a machine that runs out of memory is gone before the summary.
"""Run one test job of ci.yml."""

import argparse
import ctypes
import os
import re
import subprocess
import sys
import threading
import time

import jobs

STREAMS = 2
LOW = 2.0  # GiB
RESULT = re.compile(r"^--- (PASS|FAIL|SKIP): (\S+) \(")
TIMEOUT = {"docs": "20m", "fast": "45m", "full": "75m"}


class Command:
    def __init__(self, name, items, tier):
        self.name, self.items = name, items
        self.cost = sum(jobs.cost(i) for i in items)
        packages = sorted({i.package for i in items})
        self.heavy = any(p in jobs.HEAVY for p in packages)
        self.alone = any((i.package, i.test) in jobs.ALONE for i in items)
        self.args = ["go", "test", "-count=1", "-vet=off", "-v", "-timeout", TIMEOUT[tier]]
        if tier != "full" or set(packages) <= jobs.ALWAYS_SHORT:
            self.args.append("-short")
        if self.heavy:
            self.args += ["-parallel", str(jobs.HEAVY_TESTS)]
        if items[0].test:
            names = "|".join(sorted(i.test for i in items))
            self.args += ["-run", f"^({names})$"]
        else:
            self.args += ["-p", "2"]
        self.args += packages
        self.env = dict(os.environ)
        limit = jobs.MEMORY.get(packages[0]) if tier == "full" else None
        if limit:
            self.env["GOMEMLIMIT"] = limit
        self.code, self.seconds, self.output = None, 0.0, ""

    def run(self):
        started = time.time()
        done = subprocess.run(self.args, cwd=jobs.ROOT, env=self.env,
                              stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        self.code, self.seconds = done.returncode, time.time() - started
        self.output = done.stdout.decode("utf-8", "replace").replace("\r\n", "\n")

    def silent(self):
        """The tests this command was given that reported no result."""
        seen = {m[2] for m in map(RESULT.match, self.output.splitlines()) if m}
        return sorted(i.test for i in self.items if i.test and i.test not in seen)


def commands(items, tier):
    split, whole, short = {}, [], []
    for i in items:
        if i.test:
            kind = "parallel" if i.parallel > i.serial else "serial"
            if (i.package, i.test) in jobs.ALONE:
                kind = "lone"
            split.setdefault((i.package, kind), []).append(i)
        elif i.package in jobs.ALWAYS_SHORT and tier == "full":
            short.append(i)
        else:
            whole.append(i)
    out = [Command(f"{p} ({kind} tests)", part, tier) for (p, kind), part in split.items()]
    out += [Command(name, part, tier) for name, part in (("whole packages", whole), ("whole packages, short", short)) if part]
    return sorted(out, key=lambda c: (not c.alone, -c.cost))


def startable(queue, running):
    """The first command of the queue that may run beside the running ones."""
    for c in queue:
        if not running or not (c.alone or any(r.alone or (r.heavy and c.heavy) for r in running)):
            return c
    return None


class MemoryStatus(ctypes.Structure):
    """Windows' MEMORYSTATUSEX."""
    _fields_ = [("length", ctypes.c_ulong), ("load", ctypes.c_ulong)] + [
        (name, ctypes.c_ulonglong) for name in
        ("total", "available", "page_total", "page_available", "virtual_total", "virtual_available", "extended")]


class Machine(threading.Thread):
    """Samples how busy the processors are and the least free memory."""

    def __init__(self, running):
        super().__init__(daemon=True)
        self.running, self.started = running, time.time()
        self.first, self.free, self.then = self.times(), None, ""
        self.told, self.swap = LOW, 0.0

    def times(self):
        """(idle, total) processor time since the machine started."""
        if os.name == "nt":
            idle, kernel, user = (ctypes.c_ulonglong() for _ in range(3))
            ctypes.windll.kernel32.GetSystemTimes(*map(ctypes.byref, (idle, kernel, user)))
            return idle.value, kernel.value + user.value
        try:
            with open("/proc/stat", encoding="ascii") as f:
                t = [int(x) for x in f.readline().split()[1:9]]
            return t[3] + t[4], sum(t)
        except OSError:
            return 0, 0

    def available(self):
        """GiB of memory free, or None where it cannot be told."""
        if os.name == "nt":
            status = MemoryStatus(length=ctypes.sizeof(MemoryStatus))
            ok = ctypes.windll.kernel32.GlobalMemoryStatusEx(ctypes.byref(status))
            return status.available / (1 << 30) if ok else None
        try:
            with open("/proc/meminfo", encoding="ascii") as f:
                kib = dict(re.findall(r"(\w+): *(\d+)", f.read()))
        except OSError:
            return None
        self.swap = max(self.swap, (int(kib["SwapTotal"]) - int(kib["SwapFree"])) / 1048576)
        return int(kib["MemAvailable"]) / 1048576

    def run(self):
        while True:
            free = self.available()
            if free is not None and (self.free is None or free < self.free):
                names = " and ".join(c.name for c in list(self.running)) or "nothing"
                self.free, self.then = free, f"at {time.time() - self.started:.0f} s beside {names}"
                if free < self.told - 0.25:
                    self.told = free
                    print(f"[{time.time() - self.started:4.0f}s] {free:.1f} GiB of memory free, {self.swap:.1f} GiB swapped", flush=True)
            time.sleep(2)

    def report(self):
        idle, total = (b - a for a, b in zip(self.first, self.times()))
        line = f"processors {100 * (1 - idle / total):.0f}% busy" if total else ""
        if self.free is not None:
            line += f", at least {self.free:.1f} GiB of memory free, {self.then}"
        return line + (f", at most {self.swap:.1f} GiB swapped" if self.swap else "")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("tier", choices=sorted(jobs.JOBS))
    ap.add_argument("index", type=int)
    ap.add_argument("--list", action="store_true")
    a = ap.parse_args()
    # A hosted Windows job writes the system's code page, and a test's log can
    # hold any character.
    sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    system = "windows" if os.name == "nt" else "linux"
    items = jobs.assign(a.tier, system, jobs.packages())[a.index]
    todo = commands(items, a.tier)
    for c in todo:
        print(f"{c.name}: {len(c.items)}, about {c.cost:.0f} s")
        if a.list:
            print("".join(f"  {i.package} {i.test or '(whole)'}\n" for i in sorted(c.items)), end="")
    if a.list:
        return 0
    sys.stdout.flush()

    queue, running = list(todo), []
    machine, started, changed = Machine(running), time.time(), threading.Condition()
    machine.start()

    def stream():
        while True:
            with changed:
                while queue and not (c := startable(queue, running)):
                    changed.wait()
                if not queue:
                    return
                queue.remove(c)
                running.append(c)
                print(f"[{time.time() - started:4.0f}s] start {c.name}", flush=True)
            try:
                c.run()
            finally:
                with changed:
                    running.remove(c)
                    changed.notify_all()
            with changed:
                print(f"::group::[{time.time() - started:4.0f}s] {c.name}: exit {c.code} after {c.seconds:.0f} s")
                print(c.output, end="")
                print("::endgroup::", flush=True)

    streams = [threading.Thread(target=stream) for _ in range(STREAMS)]
    for s in streams:
        s.start()
    for s in streams:
        s.join()

    status = 0
    print(f"== summary: {time.time() - started:.0f} s, {machine.report()}")
    for c in todo:
        silent = c.silent() if c.code == 0 else []
        print(f"{c.name}: exit {c.code} after {c.seconds:.0f} s (expected about {c.cost:.0f})")
        for name in silent:
            print(f"::error::{c.name}: {name} was given to this job but reported no result")
        if c.code != 0 or silent:
            status = 1
            for line in c.output.splitlines():
                if re.match(r" *--- FAIL|FAIL|panic:|fatal error:", line):
                    print("  " + line)
    return status


if __name__ == "__main__":
    sys.exit(main())
