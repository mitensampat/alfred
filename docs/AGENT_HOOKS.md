# Agent hooks — Claude Duet and ChatGPT dots

Lets a cloud agent read Alfred: your agenda, to-do list, fronts and people. Off until you switch
it on.

## Why it is an MCP server

Claude Duet and ChatGPT dots both run in the vendor's cloud, and (as of December 2026) neither
takes a webhook, an inbound API call or an API key from a private server. What both accounts
take is a **custom remote MCP server**: streamable HTTP, a public HTTPS address on port 443,
signed in to with OAuth 2.1 + PKCE. Alfred now serves exactly that at `/mcp`, so one hook does
for both.

Two things this means:

- **The agent pulls; Alfred cannot push.** Duet checks connected apps every few hours and when
  you message it; a dot checks on a schedule you give it. There is no way for Alfred to wake
  either one.
- **Not confirmed by either vendor's pages:** that Duet and dots use *custom* connectors, as
  opposed to catalogue ones. Duet "carries over your … connected apps"; a dot uses "supported
  plugins installed and enabled for your account". The connector will work in Claude and
  ChatGPT themselves; whether the always-on agent picks it up is the first thing to check.

## What an agent can do

| Tool | What it returns |
|------|-----------------|
| `alfred_now` | What needs you now, today's agenda, a glance at your fronts |
| `alfred_agenda` | Today's agenda |
| `alfred_todos` | The to-do list: yours, waiting on others, suggested |
| `alfred_fronts`, `alfred_front` | Active fronts; one front in full |
| `alfred_people`, `alfred_person` | Who you are in the middle of something with; one person |
| `alfred_add_todo`, `alfred_complete_todo` | **Only when writing is on.** Add a to-do (marked "Added by <agent>"); tick one off |

Each read tool is the route the app itself calls. No tool sends a message, reads raw message
history, or reaches chat, memory, config or the passcode.

## What keeps it safe

1. **Off by default.** With hooks off, every path below is a 404.
2. **The public hostname reaches the hooks and nothing else.** A request whose `Host` is the
   public hostname gets `/mcp`, `/oauth/*` and `/.well-known/*`; the web app and all of `/api`
   answer 404. So the tunnel can point at port 8080 without publishing Alfred.
   **Give the hooks a hostname of their own** — not the one you open Alfred with.
3. **You let each agent in, once, with your passcode**, on a page that names the agent and
   where it answers. Five wrong passcodes lock the page for fifteen minutes.
4. **Tokens** last an hour, refresh for thirty days, rotate on every refresh, and are stored
   hashed in `~/.alfred/agent_hooks.json` (mode 600). Disconnecting an agent ends it at once.
5. **Reading is the default.** The write tools are not listed until `write on`.

What it does not protect against: the agent itself. Whatever a tool returns leaves your Mac and
is held by Anthropic or OpenAI under your account's terms.

## Set up

```bash
# 1. A public HTTPS hostname, of its own, that forwards to Alfred. For example a Cloudflare
#    named tunnel:  alfred-hooks.example.com  →  http://localhost:8080
cloudflared tunnel route dns alfred alfred-hooks.example.com
cloudflared tunnel run --url http://localhost:8080 alfred

# 2. Switch the hooks on, naming that hostname
scripts/agent-hooks.py on https://alfred-hooks.example.com

# 3. Prove the door works (signs in as a throwaway agent, calls alfred_now, signs out)
scripts/agent-hooks.py selftest

# 4. Check the lock: this must be a 404, not the app
curl -s -o /dev/null -w '%{http_code}\n' https://alfred-hooks.example.com/
```

Then add the connector, with the URL `https://alfred-hooks.example.com/mcp`:

- **Claude (for Duet):** Settings → Connectors → Add custom connector. Sign-in method: OAuth,
  automatic registration. You land on Alfred's passcode page; type the passcode.
- **ChatGPT (for a dot):** Plugins → Add custom MCP server. Same page, same passcode. Then let
  the dot use it in the dot's app settings.

Afterwards:

```bash
scripts/agent-hooks.py status          # who is connected, how many calls, when last
scripts/agent-hooks.py write on        # let agents add and tick off to-dos
scripts/agent-hooks.py revoke <id>     # disconnect one
scripts/agent-hooks.py off             # close the door; the public hostname goes dark
```

## Endpoints

- `GET /api/hooks/agents` — state and connected agents (Alfred sign-in; never on the public host)
- `POST /api/hooks/agents` `{enabled?, public_url?, write_enabled?}`
- `POST /api/hooks/agents/revoke` `{id}`
- `POST /mcp` — JSON-RPC: `initialize`, `ping`, `tools/list`, `tools/call`. Stateless, JSON replies
- `GET /.well-known/oauth-protected-resource`, `GET /.well-known/oauth-authorization-server`
- `POST /oauth/register`, `GET|POST /oauth/authorize`, `POST /oauth/token`

Code: `Sources/Services/AgentHooks.swift`. A new tool is one entry in `AgentHookTools.all`.
