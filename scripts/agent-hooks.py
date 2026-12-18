#!/usr/bin/env python3
"""Agent hooks: switch them on and off, see which agents are connected, and prove the door works.

    scripts/agent-hooks.py status
    scripts/agent-hooks.py on https://alfred-hooks.example.com   # the public hostname, see docs/AGENT_HOOKS.md
    scripts/agent-hooks.py off
    scripts/agent-hooks.py write on|off                          # may agents add and tick off to-dos
    scripts/agent-hooks.py revoke <agent id>
    scripts/agent-hooks.py selftest                              # signs in as a throwaway agent, calls a tool, signs out

Talks to the Alfred on this Mac only. Reads the port and passcode from ~/.config/alfred/config.json
(or ALFRED_PORT / ALFRED_PASSCODE).
"""
import base64, hashlib, json, os, secrets, sys, urllib.error, urllib.parse, urllib.request


def settings():
    port, passcode = os.environ.get("ALFRED_PORT"), os.environ.get("ALFRED_PASSCODE")
    if not (port and passcode):
        with open(os.path.expanduser("~/.config/alfred/config.json")) as f:
            api = json.load(f).get("api", {})
        port, passcode = port or api.get("port", 8080), passcode or api.get("passcode", "")
    return f"http://127.0.0.1:{port}", passcode


BASE, PASSCODE = settings()


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        return None


OPENER = urllib.request.build_opener(NoRedirect)


def call(method, path, body=None, form=None, headers=None):
    """Returns (status, headers, parsed JSON or text)."""
    data, hdrs = None, dict(headers or {})
    if body is not None:
        data, hdrs["Content-Type"] = json.dumps(body).encode(), "application/json"
    if form is not None:
        data, hdrs["Content-Type"] = urllib.parse.urlencode(form).encode(), "application/x-www-form-urlencoded"
    req = urllib.request.Request(BASE + path, data=data, method=method, headers=hdrs)
    try:
        resp = OPENER.open(req, timeout=120)
    except urllib.error.HTTPError as e:
        resp = e
    raw = resp.read().decode("utf-8", "replace")
    try:
        return resp.status, resp.headers, json.loads(raw)
    except ValueError:
        return resp.status, resp.headers, raw


def admin(method, path="", body=None):
    status, _, out = call(method, "/api/hooks/agents" + path, body=body, headers={"X-API-Key": PASSCODE})
    if status != 200:
        sys.exit(f"Alfred said {status}: {out}")
    return out


def show(state):
    print(f"hooks:      {'on' if state['enabled'] else 'off'}")
    print(f"connector:  {state['connector_url'] or '(no public url set)'}")
    print(f"writing:    {'on' if state['write_enabled'] else 'off'}")
    print(f"tools:      {', '.join(state['tools'])}")
    agents = state["agents"]
    print(f"agents:     {len(agents)}")
    for a in agents:
        mark = "connected" if a["authorised"] else "never let in"
        print(f"  {a['id']}  {a['name']}  ({mark}, {a['calls']} calls, last {a['last_used_at'] or 'never'})")


def selftest():
    passed = 0

    def check(name, ok, detail=""):
        nonlocal passed
        print(f"{'ok  ' if ok else 'FAIL'}  {name}" + (f"  — {detail}" if detail and not ok else ""))
        if not ok:
            sys.exit(1)
        passed += 1

    state = admin("GET")
    check("hooks are on", state["enabled"], "run: scripts/agent-hooks.py on <public url>")

    status, _, meta = call("GET", "/.well-known/oauth-authorization-server")
    check("metadata is served", status == 200 and "S256" in meta.get("code_challenge_methods_supported", []), str(meta))

    status, hdrs, _ = call("POST", "/mcp", body={"jsonrpc": "2.0", "id": 1, "method": "tools/list"})
    check("no token, no entry", status == 401 and "resource_metadata" in (hdrs.get("WWW-Authenticate") or ""), str(status))

    redirect = "http://localhost:9/callback"
    status, _, client = call("POST", "/oauth/register", body={"client_name": "Alfred selftest", "redirect_uris": [redirect]})
    check("an agent can introduce itself", status == 201 and client.get("client_id"), str(client))
    cid = client["client_id"]

    try:
        verifier = secrets.token_urlsafe(48)
        challenge = base64.urlsafe_b64encode(hashlib.sha256(verifier.encode()).digest()).decode().rstrip("=")
        ask = {"client_id": cid, "redirect_uri": redirect, "response_type": "code", "state": "s1",
               "code_challenge": challenge, "code_challenge_method": "S256"}

        status, _, page = call("GET", "/oauth/authorize?" + urllib.parse.urlencode(ask))
        check("the passcode page shows", status == 200 and "Alfred selftest" in page, str(status))

        status, _, _ = call("GET", "/oauth/authorize?" + urllib.parse.urlencode({**ask, "redirect_uri": "https://elsewhere.example/cb"}))
        check("a return address it never registered is refused", status == 400, str(status))

        status, _, page = call("POST", "/oauth/authorize", form={**ask, "passcode": "definitely-not-it"})
        check("a wrong passcode gets no code", status == 200 and "not right" in page, str(status))

        status, hdrs, _ = call("POST", "/oauth/authorize", form={**ask, "passcode": PASSCODE})
        target = urllib.parse.urlparse(hdrs.get("Location") or "")
        got = urllib.parse.parse_qs(target.query)
        check("the right passcode gets one", status == 302 and got.get("state") == ["s1"] and "code" in got, f"{status} {hdrs.get('Location')}")
        code = got["code"][0]

        status, _, out = call("POST", "/oauth/token", form={"grant_type": "authorization_code", "code": code, "code_verifier": "wrong" * 10, "client_id": cid})
        check("the wrong PKCE verifier is refused", status == 400, str(out))

        status, _, out = call("POST", "/oauth/token", form={"grant_type": "authorization_code", "code": code, "code_verifier": verifier, "client_id": cid})
        check("a code is good once", status == 400, str(out))

        # That attempt burnt the code, as it should. Take a fresh one for the rest.
        _, hdrs, _ = call("POST", "/oauth/authorize", form={**ask, "passcode": PASSCODE})
        code = urllib.parse.parse_qs(urllib.parse.urlparse(hdrs.get("Location") or "").query)["code"][0]
        status, _, tok = call("POST", "/oauth/token", form={"grant_type": "authorization_code", "code": code, "code_verifier": verifier, "client_id": cid, "redirect_uri": redirect})
        check("code + verifier become a token", status == 200 and tok.get("access_token") and tok.get("refresh_token"), str(tok))

        status, _, tok2 = call("POST", "/oauth/token", form={"grant_type": "refresh_token", "refresh_token": tok["refresh_token"], "client_id": cid})
        check("the token refreshes", status == 200 and tok2.get("access_token") not in (None, tok["access_token"]), str(tok2))
        bearer = {"Authorization": "Bearer " + tok2["access_token"]}

        status, _, _ = call("POST", "/mcp", body={"jsonrpc": "2.0", "id": 1, "method": "ping"}, headers={"Authorization": "Bearer " + tok["access_token"]})
        check("the old token stopped working", status == 401, str(status))

        status, _, out = call("POST", "/mcp", headers=bearer, body={"jsonrpc": "2.0", "id": 1, "method": "initialize",
                              "params": {"protocolVersion": "2025-06-18", "capabilities": {}, "clientInfo": {"name": "selftest", "version": "0"}}})
        check("initialize", status == 200 and out.get("result", {}).get("serverInfo", {}).get("name") == "alfred", str(out))

        status, _, _ = call("POST", "/mcp", headers=bearer, body={"jsonrpc": "2.0", "method": "notifications/initialized"})
        check("a notification is accepted", status == 202, str(status))

        status, _, out = call("POST", "/mcp", headers=bearer, body={"jsonrpc": "2.0", "id": 2, "method": "tools/list"})
        names = [t["name"] for t in out.get("result", {}).get("tools", [])]
        writers = {"alfred_add_todo", "alfred_complete_todo"}
        check("tools are listed", "alfred_now" in names, str(out))
        check("write tools show only when writing is on", bool(writers & set(names)) == state["write_enabled"], str(names))

        status, _, out = call("POST", "/mcp", headers=bearer, body={"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {"name": "alfred_now", "arguments": {}}})
        result = out.get("result", {})
        text = (result.get("content") or [{}])[0].get("text", "")
        check("alfred_now answers", status == 200 and result.get("isError") is False and "agenda" in json.loads(text), str(out)[:400])
        print("      " + text[:300].replace("\n", " ") + (" …" if len(text) > 300 else ""))

        if not state["write_enabled"]:
            status, _, out = call("POST", "/mcp", headers=bearer, body={"jsonrpc": "2.0", "id": 4, "method": "tools/call", "params": {"name": "alfred_add_todo", "arguments": {"title": "selftest"}}})
            check("a write tool cannot be called while writing is off", "error" in out, str(out))

        admin("POST", "/revoke", {"id": cid})
        status, _, _ = call("POST", "/mcp", headers=bearer, body={"jsonrpc": "2.0", "id": 5, "method": "ping"})
        check("a disconnected agent is out at once", status == 401, str(status))
    finally:
        admin("POST", "/revoke", {"id": cid})

    print(f"\n{passed} checks passed")


def main():
    args = sys.argv[1:]
    cmd = args[0] if args else "status"
    if cmd == "status":
        show(admin("GET"))
    elif cmd == "on" and len(args) == 2:
        show(admin("POST", body={"enabled": True, "public_url": args[1]}))
    elif cmd == "on" and len(args) == 1:
        show(admin("POST", body={"enabled": True}))
    elif cmd == "off":
        show(admin("POST", body={"enabled": False}))
    elif cmd == "write" and len(args) == 2 and args[1] in ("on", "off"):
        show(admin("POST", body={"write_enabled": args[1] == "on"}))
    elif cmd == "revoke" and len(args) == 2:
        print(admin("POST", "/revoke", {"id": args[1]}))
    elif cmd == "selftest":
        selftest()
    else:
        sys.exit(__doc__)


if __name__ == "__main__":
    main()
