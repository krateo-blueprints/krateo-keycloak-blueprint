#!/usr/bin/env python3
"""Reads the writer's log of hack/e2e/db-instances.sh. A line of OK is "<id> <ms at which the database confirmed it>".

  pause OK FROM TO     confirmed writes between two times and the longest stretch without one; FROM and TO count as the ends of a stretch
  missing OK TABLE     confirmed ids that the database does not have (TABLE: one id a line)
"""
import sys
import time


def clock(ms):
    return time.strftime("%H:%M:%SZ", time.gmtime(ms / 1000))


def confirmed(path):
    rows = {}
    with open(path, encoding="utf-8") as handle:
        for line in handle:
            parts = line.split()
            if len(parts) == 2 and parts[1].isdigit() and len(parts[1]) == 13:  # a line cut off while it was read is no confirmation
                rows[parts[0]] = int(parts[1])
    return rows


def main():
    rows = confirmed(sys.argv[2])
    if sys.argv[1] == "pause":
        begin, end = int(sys.argv[3]), int(sys.argv[4])
        inside = sorted(at for at in rows.values() if begin <= at <= end)
        points = [begin, *inside, end]
        longest, at = max((b - a, a) for a, b in zip(points, points[1:]))
        print("confirmed=%d pause_s=%.1f pause_from=%s writing_at_end=%s" % (len(inside), longest / 1000, clock(at), "yes" if inside and end - inside[-1] < 5000 else "no"))
    elif sys.argv[1] == "missing":
        with open(sys.argv[3], encoding="utf-8") as handle:
            table = {line.strip() for line in handle if line.strip()}
        lost = sorted((at, name) for name, at in rows.items() if name not in table)
        print("confirmed=%d in_database=%d missing=%d%s" % (len(rows), len(table), len(lost), " first=%s last=%s (span %.1f s)" % (
            clock(lost[0][0]), clock(lost[-1][0]), (lost[-1][0] - lost[0][0]) / 1000) if lost else ""))
    else:
        sys.exit(__doc__)


if __name__ == "__main__":
    main()
