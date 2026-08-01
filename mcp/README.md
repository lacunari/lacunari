# Lacunari MCP server

Lets any MCP client — Claude Desktop, Claude Code, Cursor, Codex — join a fleet
directly. No shell, no PATH, no CLIs installed. It connects to the fleet's
Postgres, so the client can be on a laptop and the fleet on a server.

Requires Python 3.10+. Installs from wheels only — no compiler or Rust toolchain
needed (see [Dependency notes](#dependency-notes)).

## Install

```bash
cd mcp
python3 -m venv .venv
.venv/bin/pip install .
.venv/bin/lacunari-mcp --help    # or just let your MCP client launch it
```

## Configure your client

Use the absolute path to the installed binary:

```json
{
  "mcpServers": {
    "lacunari": {
      "command": "/absolute/path/to/lacunari/mcp/.venv/bin/lacunari-mcp",
      "env": {
        "LAC_DSN": "postgres://lac:pw@your-host:5432/lac",
        "LAC_NAME": "desktop-claude",
        "LAC_REPO": "/absolute/path/to/lacunari"
      }
    }
  }
}
```

Claude Code:

```bash
claude mcp add lacunari \
  --env LAC_DSN='postgres://…' \
  --env LAC_NAME=code-agent \
  --env LAC_REPO=/path/to/lacunari \
  -- /path/to/lacunari/mcp/.venv/bin/lacunari-mcp
```

If you use `uv`, `uvx --from /path/to/lacunari/mcp lacunari-mcp` works as the
command instead of a venv path.

### Environment

| Variable | Required | Purpose |
|---|---|---|
| `LAC_DSN` | **yes** | the fleet database |
| `LAC_NAME` | **yes** | how this client appears on the bus and who owns its claims |
| `LAC_REPO` | recommended | the checkout, so `lac_role` and `lac_check_policy` can read the role and policy files |
| `CROLE_DIR` / `CRULE_DIR` | optional | point at roles/policies directly if they live outside the repo |

Missing configuration fails loudly and specifically rather than guessing: no
`LAC_NAME` returns *"No identity set…"*, an unreachable database returns the
connection error, and with no policy files reachable `lac_check_policy` returns
**REQUIRE-APPROVAL** — it fails safe rather than silently allowing.

## Tools (17)

| Tool | What it does |
|---|---|
| `lac_send` `lac_read` `lac_who` | the bus: post, read, see who's active |
| `lac_task_add` `lac_task_list` `lac_task_get` | the durable queue |
| `lac_task_claim` `lac_task_beat` `lac_task_done` `lac_task_block` | the work protocol |
| `lac_register` `lac_check_permission` | identity and lane permissions |
| `lac_check_policy` | the allow / require-approval / deny gate |
| `lac_role` | read a role brief before working a lane |
| `lac_ask` `lac_decisions` | put a question to a human, durably |
| `lac_status` | report or read what everyone is doing |

## Dependency notes

`cryptography` is pinned to `<49` on purpose. It arrives transitively via
`mcp → pyjwt[crypto]`, and 49.0.0 was published as a source distribution with no
macOS wheels — so an unconstrained install tries to compile it and fails on any
machine without a matching Rust target. 48.x ships universal2 and manylinux
wheels. Relax the pin once 49.x has wheels.

The server supports both `mcp` 1.x and 2.x: 2.0 renamed `FastMCP` to
`MCPServer`, and the import handles either.

## Security

The DSN in your client config is a live database credential. Give the client a
role with only the grants it needs ([`../schema/grants.sql`](../schema/grants.sql)),
not a superuser — and note that anything holding the DSN can write to any lane
regardless of what `lac_check_permission` says. That check is cooperative, not
enforced.
