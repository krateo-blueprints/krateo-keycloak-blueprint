#!/usr/bin/env python3
"""Sign-in prober for hack/e2e/availability.sh. Runs INSIDE the cluster (python:3-alpine, standard library only).

  setup                create a realm `probe` with a public client `web` (direct grants on) and one user, from the admin credentials in the
                       environment (ADMIN_USER, ADMIN_PASSWORD); the user's password is generated and kept in /work/pw (mode 600), never printed
  loop                 once a second, until killed: one password-grant token request and one GET of the sign-in page; appends
                       "<epoch> <token http code> <page http code>" to /work/probe.log (0 = no answer within 2 seconds)
  report T0 T1 LABEL   from the log between two epochs: samples, failed token requests, seconds the sign-in page was down, the longest stretch
  start                open a sign-in page, keep its form and cookies in /work/signin.json (a sign-in IN PROGRESS)
  finish               post the user's password to that form now, and print what the person would see

The probe for the moment a pod closes (row r). One request a second is too few to see a gap of some 10 ms, so `burst` opens many connections:
  burst DIR LABEL KINDS [IP...]
                       until DIR/stop exists: BURST_RATE (20) NEW connections a second for each kind in KINDS (token, page, discovery), plus,
                       with the kind `kept`, clients that keep their connection as a gateway does. Appends one line per request to
                       DIR/LABEL.log: "<start, epoch ms> <duration ms> <kind> <result> <closing> <own address:port>"; result is the HTTP status or the exact
                       error; closing is 1 when the answer carries "Connection: close", which Keycloak sends only while it shuts down, so
                       it marks a connection that still reached a closing pod. Each IP is one pod's address: its port 8080 is tried every
                       50 ms and every change (open, refused, ...) is written as "<epoch ms> 0 port:<ip> <state> 0 -"
  watch FILE -- CMD    run CMD (a kubectl watch, one line per event) and write each line with the epoch ms it arrived; ends with SIGTERM
  watch-nat FILE -- CMD the same for `conntrack -E -e NEW` on a node: "<ms> <client address:port> <pod address the node chose>"
  analyse DIR LABEL    read DIR/LABEL.*.log and the two watches DIR/LABEL.pods and DIR/LABEL.slices: failures by kind and error, and for each
                       pod that was deleted the ms from its deletion mark to: out of the EndpointSlice, last new connection that still
                       reached it, port closed, first and last failure. Each failure is printed with the pod
                       address its node had chosen and when (DIR/*.nat): a node keeps that choice for a client's address and port, up to 120
                       s after an unanswered attempt, so a later connection from the same port goes to the old address. Exit status 1 when a request failed

Environment BASE is the internal URL of the Keycloak service (http://keycloak-service.<namespace>.svc:8080).
"""
import bisect, collections, concurrent.futures, errno, glob, http.client, json, os, random, re, secrets, select, signal, socket, subprocess, sys, threading, time
import urllib.error, urllib.parse, urllib.request

BASE = os.environ.get("BASE", "http://keycloak-service.keycloak-system.svc:8080").rstrip("/")
REALM, CLIENT, USER = "probe", "web", "probe-user"
REDIRECT = "https://app.example.test/callback"
WORK = "/work"
LOG = f"{WORK}/probe.log"
PW = f"{WORK}/pw"


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *a, **k):
        return None


OPENER = urllib.request.build_opener(NoRedirect)


def call(method, url, data=None, headers=None, timeout=3):
    """Returns (status, headers, body); status 0 when nothing answered."""
    req = urllib.request.Request(url, data=data, method=method, headers=headers or {})
    try:
        with OPENER.open(req, timeout=timeout) as r:
            return r.status, r.headers, r.read().decode("utf-8", "replace")
    except urllib.error.HTTPError as e:
        return e.code, e.headers, e.read().decode("utf-8", "replace")
    except Exception:
        return 0, {}, ""


def form(d):
    return urllib.parse.urlencode(d).encode()


def password():
    return open(PW).read().strip()


def admin_token():
    st, _, body = call("POST", f"{BASE}/realms/master/protocol/openid-connect/token",
                       form({"client_id": "admin-cli", "grant_type": "password", "username": os.environ["ADMIN_USER"],
                             "password": os.environ["ADMIN_PASSWORD"]}), {"Content-Type": "application/x-www-form-urlencoded"}, 10)
    if st != 200:
        sys.exit(f"admin token: HTTP {st}")
    return json.loads(body)["access_token"]


def setup():
    os.makedirs(WORK, exist_ok=True)
    tok = admin_token()
    h = {"Authorization": f"Bearer {tok}", "Content-Type": "application/json"}
    pw = secrets.token_hex(12)
    steps = [
        ("realm", "POST", f"{BASE}/admin/realms", {"realm": REALM, "enabled": True, "sslRequired": "none"}),
        ("client", "POST", f"{BASE}/admin/realms/{REALM}/clients",
         {"clientId": CLIENT, "publicClient": True, "directAccessGrantsEnabled": True, "standardFlowEnabled": True,
          "redirectUris": ["*"], "webOrigins": ["*"]}),
        ("user", "POST", f"{BASE}/admin/realms/{REALM}/users",
         {"username": USER, "enabled": True, "emailVerified": True, "firstName": "Probe", "lastName": "User", "email": "probe-user@example.test",
          "credentials": [{"type": "password", "value": pw, "temporary": False}]}),
    ]
    for name, m, url, body in steps:
        st, _, text = call(m, url, json.dumps(body).encode(), h, 15)
        print(f"setup {name}: HTTP {st}")
        if st not in (200, 201):
            sys.exit(f"setup {name} failed: {text[:200]}")
    open(PW, "w").write(pw)
    os.chmod(PW, 0o600)


def login_url():
    q = urllib.parse.urlencode({"client_id": CLIENT, "redirect_uri": REDIRECT, "response_type": "code", "scope": "openid"})
    return f"{BASE}/realms/{REALM}/protocol/openid-connect/auth?{q}"


def loop():
    while not os.path.exists(PW):
        time.sleep(1)
    pw = password()
    tok_url = f"{BASE}/realms/{REALM}/protocol/openid-connect/token"
    body = form({"client_id": CLIENT, "grant_type": "password", "username": USER, "password": pw, "scope": "openid"})
    while True:
        t = time.time()
        a, _, _ = call("POST", tok_url, body, {"Content-Type": "application/x-www-form-urlencoded"}, 2)
        b, _, _ = call("GET", login_url(), None, None, 2)
        with open(LOG, "a") as f:
            f.write(f"{int(t)} {a} {b}\n")
        time.sleep(max(0.0, 1.0 - (time.time() - t)))


def report(t0, t1, label):
    rows = [l.split() for l in open(LOG) if l.strip()]
    rows = [(int(a), int(b), int(c)) for a, b, c in rows if t0 <= int(a) <= t1]
    tok_fail = sum(1 for _, b, _ in rows if b != 200)
    down = [c != 200 for _, _, c in rows]
    longest = cur = 0
    for d in down:
        cur = cur + 1 if d else 0
        longest = max(longest, cur)
    print(f"ROW {label}: samples={len(rows)} token_failed={tok_fail} page_down_s={sum(down)} longest_stretch_s={longest}")


def cookies_from(headers):
    out = {}
    for c in headers.get_all("Set-Cookie") or []:
        k, _, v = c.split(";")[0].partition("=")
        out[k.strip()] = v.strip()
    return out


def start():
    st, hd, body = call("GET", login_url(), None, None, 10)
    m = re.search(r'<form[^>]*id="kc-form-login"[^>]*action="([^"]+)"', body) or re.search(r'action="([^"]+)"[^>]*id="kc-form-login"', body)
    if st != 200 or not m:
        print(f"START failed: HTTP {st}, no sign-in form"); sys.exit(1)
    action = m.group(1).replace("&amp;", "&")
    u = urllib.parse.urlparse(action)
    internal = f"{BASE}{u.path}?{u.query}"
    json.dump({"action": internal, "cookies": cookies_from(hd)}, open(f"{WORK}/signin.json", "w"))
    print(f"START ok: sign-in form shown; cookies {sorted(cookies_from(hd))}")


def finish():
    s = json.load(open(f"{WORK}/signin.json"))
    cookie = "; ".join(f"{k}={v}" for k, v in s["cookies"].items())
    st, hd, body = call("POST", s["action"], form({"username": USER, "password": password(), "credentialId": ""}),
                        {"Content-Type": "application/x-www-form-urlencoded", "Cookie": cookie}, 15)
    loc = hd.get("Location", "") if hd else ""
    if st == 302 and loc.startswith(REDIRECT) and "code=" in loc:
        print("RESULT SIGNED-IN (the sign-in in progress completed)")
        return
    title = re.search(r"<title>([^<]*)</title>", body)
    msg = re.search(r'class="[^"]*(?:alert|feedback)[^"]*"[^>]*>(?:\s*<[^>]+>)*\s*([^<]{3,200})', body)
    print(f"RESULT NOT-SIGNED-IN status={st} location={loc[:80]!r} title={title.group(1).strip() if title else ''!r} "
          f"message={msg.group(1).strip() if msg else ''!r}")


# ---- the probe for the moment a pod closes ---------------------------------------------------------------------------------------
BURST_RATE = int(os.environ.get("BURST_RATE", "20"))   # new connections a second, for each kind
BURST_TIMEOUT = 10                                     # seconds; a slow answer is not a failure here, its duration is in the log
FORM = {"Content-Type": "application/x-www-form-urlencoded"}


def now_ms():
    return time.time_ns() // 1_000_000


def what_failed(e, phase):
    """The exact error in one word, with the phase it happened in (connect, or answer once the request was sent)."""
    if isinstance(e, socket.gaierror):
        return "dns"
    if isinstance(e, (http.client.RemoteDisconnected, http.client.IncompleteRead)):   # closed without an answer, or in the middle of one
        return f"empty-{phase}" if isinstance(e, http.client.RemoteDisconnected) else "cut-answer"
    for cls, name in ((ConnectionRefusedError, "refused"), (ConnectionResetError, "reset"), (BrokenPipeError, "broken-pipe"), (TimeoutError, "timeout")):
        if isinstance(e, cls):
            return f"{name}-{phase}"
    return f"{errno.errorcode.get(getattr(e, 'errno', None), type(e).__name__)}-{phase}"


def burst(folder, label, kinds, ips):
    os.makedirs(folder, exist_ok=True)
    u = urllib.parse.urlparse(BASE)
    host, port, prefix = u.hostname, u.port or 80, u.path
    stop, lock = threading.Event(), threading.Lock()
    out = open(f"{folder}/{label}.log", "a", buffering=1)
    page = login_url()[len(f"{u.scheme}://{u.netloc}"):]
    req = {"page": ("GET", page, None, {}), "discovery": ("GET", f"{prefix}/realms/{REALM}/.well-known/openid-configuration", None, {})}
    if "token" in kinds:
        req["token"] = ("POST", f"{prefix}/realms/{REALM}/protocol/openid-connect/token",
                        form({"client_id": CLIENT, "grant_type": "password", "username": USER, "password": password(), "scope": "openid"}), FORM)

    def write(t, dur, kind, result, closing, own="-"):
        with lock:
            out.write(f"{t} {dur} {kind} {result} {closing} {own}\n")

    def connect(conn):
        """An ordinary connection (the system picks the port), whose own address is known also when it fails: conn.own."""
        family, _, _, _, addr = socket.getaddrinfo(host, port, type=socket.SOCK_STREAM)[0]
        s = conn.sock = socket.socket(family, socket.SOCK_STREAM)
        s.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        s.setblocking(False)
        s.connect_ex(addr)
        conn.own = "{}:{}".format(*s.getsockname()[:2])
        if not select.select([], [s], [], BURST_TIMEOUT)[1]:
            raise TimeoutError
        code = s.getsockopt(socket.SOL_SOCKET, socket.SO_ERROR)
        if code:
            raise OSError(code, os.strerror(code))
        s.settimeout(BURST_TIMEOUT)

    def client():
        conn = http.client.HTTPConnection(host, port)
        conn.own = "-"
        return conn

    def ask(conn, kind):
        """One request on a connected connection: (status, 1 when the server says it closes the connection)."""
        method, path, body, headers = req[kind]
        conn.request(method, path, body, headers)
        r = conn.getresponse()
        r.read()
        return r.status, int("close" in (r.getheader("Connection") or "").lower())

    def new_connection(kind):
        t, phase, closing = now_ms(), "connect", 0
        conn = client()
        try:
            connect(conn)
            phase = "answer"
            result, closing = ask(conn, kind)
        except Exception as e:
            result = what_failed(e, phase)
        finally:
            conn.close()
        write(t, now_ms() - t, kind, result, closing, conn.own)

    def every(seconds, work):
        due = time.monotonic()
        while not stop.is_set():
            work()
            due += seconds
            time.sleep(max(0.0, due - time.monotonic()))

    def kept(kind, pause):
        """A client that keeps its connection: it opens a new one when the server said "close" or has closed the idle one, as an HTTP client
        library does, and does NOT repeat a request that failed."""
        conn = None
        while not stop.is_set():
            if conn is not None and select.select([conn.sock], [], [], 0)[0]:   # closed by the server while idle
                conn.close()
                conn = None
            t, phase, closing = now_ms(), "answer", 0
            try:
                if conn is None:
                    phase = "connect"
                    conn = client()
                    connect(conn)
                    phase = "answer"
                result, closing = ask(conn, "discovery")
            except Exception as e:
                result, closing = what_failed(e, phase), 1
            write(t, now_ms() - t, kind, result, closing, conn.own)
            if closing:
                conn.close()
                conn = None
            time.sleep(pause())

    def watch_port(ip):
        last = None

        def once():
            nonlocal last
            t = now_ms()
            try:
                socket.create_connection((ip, 8080), timeout=1).close()
                state = "open"
            except Exception as e:
                state = what_failed(e, "connect")
            if state != last:
                write(t, 0, f"port:{ip}", state, 0)
                last = state
        every(0.05, once)

    pool = concurrent.futures.ThreadPoolExecutor(max_workers=400)
    threads = [threading.Thread(target=every, args=(1 / BURST_RATE, lambda k=k: pool.submit(new_connection, k))) for k in kinds if k != "kept"]
    if "kept" in kinds:
        threads += [threading.Thread(target=kept, args=("kept-busy", lambda: 0.1)) for _ in range(4)]
        threads += [threading.Thread(target=kept, args=("kept-idle", lambda: random.uniform(1, 3))) for _ in range(8)]
    threads += [threading.Thread(target=watch_port, args=(ip,)) for ip in ips]
    for t in threads:
        t.start()
    while not os.path.exists(f"{folder}/stop"):
        time.sleep(0.2)
    stop.set()
    for t in threads:
        t.join()
    pool.shutdown()
    print(f"burst {label} done")


NAT = re.compile(r"\[NEW\].*? src=(\S+) .*? sport=(\d+) .*? src=(\S+) ")


def watch(path, cmd, nat=False):
    child = subprocess.Popen(cmd, stdout=subprocess.PIPE, text=True)
    signal.signal(signal.SIGTERM, lambda *_: child.terminate())
    with open(path, "a", buffering=1) as f:
        for line in child.stdout:
            if nat:
                m = NAT.search(line)
                if not m:
                    continue
                line = f"{m[1]}:{m[2]} {m[3]}"
            f.write(f"{now_ms()} {line.rstrip()}\n")


def analyse(folder, label):
    """The watches write "<ms> <name>|<uid>|<ip>|<deletion mark>" per pod event and "<ms> <uid> <uid>|<ready> <ready>" per EndpointSlice event."""
    rows = []
    for path in glob.glob(f"{glob.escape(folder)}/{glob.escape(label)}.*.log"):
        rows += [(int(a), int(b), c, d, e == "1", own) for a, b, c, d, e, own in (l.split() for l in open(path) if l.strip())]
    asked = [r for r in rows if not r[2].startswith("port:")]
    failed = [r for r in asked if r[3] != "200"]
    new = [r for r in asked if not r[2].startswith("kept")]
    if not new:
        sys.exit(f"BURST {label}: no request in the logs")
    counts = lambda rs: ", ".join(f"{k} {n}" for k, n in sorted(collections.Counter(f"{r[2]}:{r[3]}" for r in rs).items())) or "none"
    seconds = (max(r[0] for r in new) - min(r[0] for r in new)) / 1000
    print(f"BURST {label}: new_connections={len(new)} per_second={len(new) / max(seconds, 1):.0f} failed_new={sum(r[3] != '200' for r in new)} "
          f"kept_requests={len(asked) - len(new)} failed_kept_busy={sum(r[2] == 'kept-busy' for r in failed)} failed_kept_idle={sum(r[2] == 'kept-idle' for r in failed)} "
          f"closing_answers={sum(r[4] for r in asked)} slowest_ms={max(r[1] for r in asked)}")
    print(f"BURST {label}: failures: {counts(failed)}")
    marks, ips, out = {}, {}, {}
    if os.path.exists(f"{folder}/{label}.pods"):
        for line in open(f"{folder}/{label}.pods"):
            t, rest = line.rstrip("\n").split(" ", 1)
            name, uid, ip, mark = rest.split("|")
            ips[uid] = (name, ip or ips.get(uid, ("", ""))[1])
            if mark:
                marks.setdefault(uid, int(t))
        for line in open(f"{folder}/{label}.slices"):
            t, rest = line.rstrip("\n").split(" ", 1)
            ready = dict(zip(*(part.split() for part in rest.split("|"))))
            for uid, mark in marks.items():
                if int(t) >= mark - 1000 and ready.get(uid) != "true":
                    out.setdefault(uid, int(t))
    order = sorted(marks.items(), key=lambda m: m[1])
    for i, (uid, mark) in enumerate(order):
        end = order[i + 1][1] if i + 1 < len(order) else mark + 10**9
        near = [r for r in asked if mark <= r[0] < end]
        name, ip = ips[uid]
        shut = [r[0] for r in rows if r[2] == f"port:{ip}" and r[3] != "open" and r[0] >= mark]
        still = [r[0] for r in near if r[4] and r[3] == "200" and not r[2].startswith("kept")]
        bad = [r for r in near if r[3] != "200"]
        ms = lambda t: f"+{t - mark}" if t is not None else "-"
        print(f"CLOSE {label} {name}: deletion_mark={mark} out_of_slice_ms={ms(out.get(uid))} last_new_connection_reached_it_ms={ms(max(still, default=None))} "
              f"port_closed_ms={ms(min(shut, default=None))} first_failure_ms={ms(min((r[0] for r in bad), default=None))} "
              f"last_failure_ms={ms(max((r[0] for r in bad), default=None))} failures={len(bad)}")
    chosen, wanted = collections.defaultdict(list), {r[5] for r in failed}
    for path in glob.glob(f"{glob.escape(folder)}/*.nat"):
        for line in open(path):
            t, own, pod = line.split()
            if own in wanted:
                chosen[own].append((int(t), pod))
    now, old, lines = {ip for _, ip in ips.values()}, 0, []
    for r in failed:
        entries = sorted(chosen[r[5]])
        i = bisect.bisect(entries, (r[0] + r[1] + 100, "~"))
        if i:
            t, pod = entries[i - 1]
            old += r[0] - t > 1000
            to = f"{pod}{'' if pod in now else ' (gone)'} chosen_ms_before={r[0] - t}"
        else:
            to = "unknown"
        lines.append(f"FAILED {label} at={r[0]} after_ms={r[1]} {r[2]} {r[3]} from={r[5]} sent_to={to}")
    print(f"BURST {label}: failures sent to an address chosen more than a second earlier: {old} of {len(failed)}")
    print("\n".join(lines[:80]))
    return 1 if failed else 0


if __name__ == "__main__":
    cmd = sys.argv[1] if len(sys.argv) > 1 else ""
    if cmd == "setup":
        setup()
    elif cmd == "loop":
        loop()
    elif cmd == "report":
        report(int(sys.argv[2]), int(sys.argv[3]), sys.argv[4])
    elif cmd == "start":
        start()
    elif cmd == "finish":
        finish()
    elif cmd == "burst":
        burst(sys.argv[2], sys.argv[3], sys.argv[4].split(","), sys.argv[5:])
    elif cmd == "watch":
        watch(sys.argv[2], sys.argv[4:])
    elif cmd == "watch-nat":
        watch(sys.argv[2], sys.argv[4:], nat=True)
    elif cmd == "analyse":
        sys.exit(analyse(sys.argv[2], sys.argv[3]))
    else:
        sys.exit(__doc__)
