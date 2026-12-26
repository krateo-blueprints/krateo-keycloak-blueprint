#!/usr/bin/env python3
"""Sign-in prober for hack/e2e/availability.sh. Runs INSIDE the cluster (python:3-alpine, standard library only).

  setup                create a realm `probe` with a public client `web` (direct grants on) and one user, from the admin credentials in the
                       environment (ADMIN_USER, ADMIN_PASSWORD); the user's password is generated and kept in /work/pw (mode 600), never printed
  loop                 once a second, until killed: one password-grant token request and one GET of the sign-in page; appends
                       "<epoch> <token http code> <page http code>" to /work/probe.log (0 = no answer within 2 seconds)
  report T0 T1 LABEL   from the log between two epochs: samples, failed token requests, seconds the sign-in page was down, the longest stretch
  start                open a sign-in page, keep its form and cookies in /work/signin.json (a sign-in IN PROGRESS)
  finish               post the user's password to that form now, and print what the person would see

Environment BASE is the internal URL of the Keycloak service (http://keycloak-service.<namespace>.svc:8080).
"""
import json, os, re, secrets, sys, time, urllib.error, urllib.parse, urllib.request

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
    else:
        sys.exit(__doc__)
