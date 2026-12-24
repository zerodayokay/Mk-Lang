# Why: a Go build cache restored and saved again run after run keeps every
# entry it ever held, and grows until restoring it costs more than it saves.
#
# What: `age` before a job's work and `prune` after it leave in GOCACHE only
# what the job used.
#
# How: Go sets an entry's modification time when it uses one that is older
# than an hour. So age sets every time two days back, and prune deletes the
# entries that are still old.
"""Keep GOCACHE to what one job uses."""

import os
import sys
import time

DAY = 24 * 3600


def main():
    root, now, kept, dropped = os.environ["GOCACHE"], time.time(), 0, 0
    for directory, _, files in os.walk(root):
        for f in files:
            path = os.path.join(directory, f)
            if sys.argv[1] == "age":
                os.utime(path, (now - 2 * DAY, now - 2 * DAY))
            elif os.stat(path).st_mtime < now - DAY:
                dropped += os.path.getsize(path)
                os.remove(path)
            else:
                kept += os.path.getsize(path)
    print(f"{sys.argv[1]} {root}: kept {kept >> 20} MiB, dropped {dropped >> 20} MiB")


if __name__ == "__main__":
    main()
