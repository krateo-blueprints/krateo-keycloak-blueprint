#!/usr/bin/env python3
"""Second-by-second probe of hack/e2e/cnpg-downgrade.sh.

  loop URL USERFILE PASSWORDFILE LOG    one token request (a NEW connection, a database write) every second, until killed
  once URL USERFILE PASSWORDFILE        one request, prints the status code
  why URL USERFILE PASSWORDFILE         one request, prints the status code and OAuth's error word ("-" without one), nothing else of the answer
  gaps LOG FROM_MS TO_MS                failures between two times: count, longest span, every span

A log line is "<start in ms> <status code or error> <duration in ms>". A request is started every second whether or not the earlier ones
have been answered, so a slow answer hides nothing. Lines with the code "unk" (the instrument itself failed) are counted apart.
Neither the credentials nor the token are printed or logged.
"""
import json
import re
import sys
import threading
import time
import urllib.error
import urllib.parse
import urllib.request

TIMEOUT = 10


def request(url, user, password):
    data = urllib.parse.urlencode({"grant_type": "password", "client_id": "admin-cli", "username": user, "password": password}).encode()
    start = time.time()
    try:
        with urllib.request.urlopen(urllib.request.Request(url, data=data), timeout=TIMEOUT) as answer:
            answer.read()
            code = str(answer.status)
    except urllib.error.HTTPError as err:
        code = str(err.code)
    except Exception as err:  # refused, reset, timeout: the class name is enough
        code = type(getattr(err, "reason", None) or err).__name__
    return int(start * 1000), code, int((time.time() - start) * 1000)


def why(url, user, password):
    data = urllib.parse.urlencode({"grant_type": "password", "client_id": "admin-cli", "username": user, "password": password}).encode()
    try:
        with urllib.request.urlopen(urllib.request.Request(url, data=data), timeout=TIMEOUT) as answer:
            answer.read()
            return "%d -" % answer.status
    except urllib.error.HTTPError as err:
        try:
            word = json.loads(err.read()).get("error")
        except (ValueError, AttributeError):
            word = None
        return "%d %s" % (err.code, word if isinstance(word, str) and re.fullmatch(r"[a-z_]{1,40}", word) else "-")
    except Exception as err:  # refused, reset, timeout: the class name is enough
        return type(getattr(err, "reason", None) or err).__name__


def read(path):
    with open(path, encoding="utf-8") as handle:
        return handle.read().strip()


def loop(url, user, password, log):
    lock = threading.Lock()

    def one():
        line = "%d %s %d\n" % request(url, user, password)
        with lock, open(log, "a", encoding="utf-8") as handle:
            handle.write(line)

    following = time.time()
    while True:
        threading.Thread(target=one, daemon=True).start()
        following += 1
        time.sleep(max(0, following - time.time()))


def gaps(log, begin, end):
    rows = []
    with open(log, encoding="utf-8") as handle:
        for line in handle:
            parts = line.split()
            if len(parts) == 3 and begin <= int(parts[0]) <= end:
                rows.append((int(parts[0]), parts[1], int(parts[2])))
    rows.sort()
    unknown = sum(1 for row in rows if row[1] == "unk")
    rows = [row for row in rows if row[1] != "unk"]
    spans, first, codes = [], None, {}
    for at, code, _ in rows:
        if code == "200":
            if first is not None:
                spans.append((first, at))
                first = None
        else:
            codes[code] = codes.get(code, 0) + 1
            first = at if first is None else first
    is_open = first is not None
    if is_open:
        spans.append((first, rows[-1][0]))
    longest = max([(b - a) / 1000 for a, b in spans] or [0])
    text = ",".join("%s+%ds" % (time.strftime("%H:%M:%SZ", time.gmtime(a / 1000)), round((b - a) / 1000)) for a, b in spans)
    good = [row[2] for row in rows if row[1] == "200"]
    print("samples=%d failed=%d longest_s=%d slowest_ok_ms=%d unknown=%d still_failing=%s codes=%s spans=[%s]" % (
        len(rows), sum(codes.values()), round(longest), max(good or [0]), unknown, "yes" if is_open else "no",
        ",".join("%s:%d" % item for item in sorted(codes.items())) or "none", text))


if __name__ == "__main__":
    if sys.argv[1] == "loop":
        loop(sys.argv[2], read(sys.argv[3]), read(sys.argv[4]), sys.argv[5])
    elif sys.argv[1] == "once":
        print(request(sys.argv[2], read(sys.argv[3]), read(sys.argv[4]))[1])
    elif sys.argv[1] == "why":
        print(why(sys.argv[2], read(sys.argv[3]), read(sys.argv[4])))
    elif sys.argv[1] == "gaps":
        gaps(sys.argv[2], int(sys.argv[3]), int(sys.argv[4]))
    else:
        sys.exit(__doc__)
