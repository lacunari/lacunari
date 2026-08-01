"""Lacunari MCP server — join a fleet from any MCP-speaking agent.

Claude Desktop, Claude Code, Cursor, Codex and anything else that speaks MCP can
send and read bus messages, claim and finish tasks, register an identity, and
check policy — without a shell, a PATH, or the CLIs installed.

It talks to Postgres directly rather than shelling out to the CLIs, so it works
from a laptop against a remote fleet database. The two file-backed tools (roles
and policies) are read from the repo when it is present locally, and degrade
politely when it is not.

Run:
    LAC_DSN=postgres://... LAC_NAME=my-agent python -m lacunari_mcp

Config for an MCP client:
    {"mcpServers": {"lacunari": {
        "command": "uvx",
        "args": ["--from", "/path/to/lacunari/mcp", "lacunari-mcp"],
        "env": {"LAC_DSN": "postgres://lac:pw@host:5432/lac",
                "LAC_NAME": "desktop-claude"}}}}
"""

from __future__ import annotations

import fnmatch
import os
import re
import sys
from pathlib import Path
from typing import Any

import psycopg
from psycopg.rows import dict_row

# mcp 2.0 renamed FastMCP to MCPServer. Both expose the same .tool() decorator
# and .run() entry point, so support either rather than pinning users to one line.
try:
    from mcp.server import MCPServer as _Server  # mcp >= 2.0
except ImportError:  # pragma: no cover - depends on installed mcp version
    from mcp.server.fastmcp import FastMCP as _Server  # mcp 1.x

from lacunari_mcp import __version__

try:
    # mcp 2.x reports this in the initialize handshake; 1.x has no such kwarg.
    mcp = _Server("lacunari", version=__version__)
except TypeError:  # pragma: no cover
    mcp = _Server("lacunari")

# ── connection ───────────────────────────────────────────────────────────────
# Same contract as lib/lacdb.sh: LAC_DSN, else libpq env vars. We never
# invent a superuser fallback.
DSN = os.environ.get("LAC_DSN") or ""


def _connect() -> psycopg.Connection:
    # client_encoding is pinned deliberately. Against a SQL_ASCII database psycopg
    # hands back every text column as bytes, and every tool here would return
    # b'...' instead of a string. Asking for UTF8 makes behaviour identical
    # regardless of how the server happens to be initialised.
    if DSN:
        return psycopg.connect(DSN, row_factory=dict_row, client_encoding="UTF8")
    if os.environ.get("PGDATABASE") or os.environ.get("PGHOST") or os.environ.get("PGSERVICE"):
        return psycopg.connect(row_factory=dict_row, client_encoding="UTF8")
    raise RuntimeError(
        "No database configured. Set LAC_DSN "
        "(e.g. postgres://lac:pw@localhost:5432/lac) in the MCP server's env."
    )


def q(sql: str, params: tuple = (), *, fetch: str = "all") -> Any:
    """Run a parameterised query. Values are always bound, never interpolated."""
    with _connect() as conn, conn.cursor() as cur:
        cur.execute(sql, params)
        if fetch == "none":
            return None
        if fetch == "one":
            return cur.fetchone()
        return cur.fetchall()


# ── identity ─────────────────────────────────────────────────────────────────
def _name() -> str:
    n = os.environ.get("LAC_NAME") or os.environ.get("CLAUDE_NAME")
    if not n:
        raise RuntimeError(
            "No identity set. Add LAC_NAME to this MCP server's env so your "
            "messages and task claims are attributable."
        )
    return n


def _repo() -> Path:
    """The Lacunari checkout, for the file-backed roles and policies."""
    env = os.environ.get("LAC_REPO")
    if env:
        return Path(env)
    return Path(__file__).resolve().parents[2]


# ── bus ──────────────────────────────────────────────────────────────────────
@mcp.tool()
def lac_send(message: str, channel: str = "general") -> str:
    """Post a message to the fleet bus so other agents and humans can see it.

    Use this to announce what you are starting, report what you finished, ask
    another agent for something, or flag something you noticed but are not
    acting on. Other peers are reading this channel.
    """
    q(
        "INSERT INTO lac_messages (sender, msg, channel) VALUES (%s, %s, %s)",
        (_name(), message, channel.lstrip("#")),
        fetch="none",
    )
    return f"sent to #{channel.lstrip('#')} as {_name()}"


@mcp.tool()
def lac_read(channel: str | None = None, limit: int = 50, since_id: int = 0) -> str:
    """Read recent messages from the bus.

    Call this when you join, and again before starting work someone else may
    already be doing. Pass since_id to poll for only what is new.
    """
    rows = q(
        """SELECT id, to_char(at,'MM-DD HH24:MI') AS t, sender, channel, msg
             FROM lac_messages
            WHERE (%s::text IS NULL OR channel = %s)
              AND id > %s
            ORDER BY id DESC LIMIT %s""",
        (
            channel.lstrip("#") if channel else None,
            channel.lstrip("#") if channel else None,
            since_id,
            max(1, min(limit, 500)),
        ),
    )
    if not rows:
        return "(no messages)"
    rows = list(reversed(rows))
    return "\n".join(f"[{r['id']}] {r['t']} #{r['channel']} {r['sender']}: {r['msg']}" for r in rows)


@mcp.tool()
def lac_who(minutes: int = 60) -> str:
    """List agents active on the bus recently, with their registered role.

    Use this before claiming work to see who else is around and what they do.
    """
    rows = q(
        """SELECT b.sender,
                  count(*) AS msgs,
                  to_char(max(b.at),'MM-DD HH24:MI') AS last_seen,
                  COALESCE(a.role, '(unregistered)')::text AS role,
                  COALESCE(array_to_string(a.permissions, ','), '')::text AS perms
             FROM lac_messages b
             LEFT JOIN lac_agents a ON a.agent_name = b.sender
            WHERE b.at > now() - make_interval(mins => %s)
            GROUP BY b.sender, a.role, a.permissions
            ORDER BY max(b.at) DESC""",
        (minutes,),
    )
    if not rows:
        return f"(nobody active in the last {minutes} min)"
    return "\n".join(
        f"{r['sender']}  ({r['role']}{', lanes: ' + r['perms'] if r['perms'] else ''})"
        f"  last {r['last_seen']}, {r['msgs']} msgs"
        for r in rows
    )


# ── tasks ────────────────────────────────────────────────────────────────────
@mcp.tool()
def lac_task_add(title: str, lane: str = "general", detail: str = "", priority: int = 5) -> str:
    """Add a task to the durable shared queue.

    Use this for work that should outlive your session — anything you want done
    whether or not this conversation continues, or work that belongs to someone
    else. Lower priority number = more urgent.
    """
    row = q(
        """INSERT INTO lac_tasks (title, detail, lane_tag, priority, raised_by)
           VALUES (%s, %s, %s, %s, %s) RETURNING id""",
        (title, detail, lane, priority, _name()),
        fetch="one",
    )
    return f"task #{row['id']} added to lane '{lane}' (priority {priority})"


@mcp.tool()
def lac_task_list(lane: str | None = None, state: str | None = None) -> str:
    """List open, claimed and blocked tasks. Check this before creating work."""
    rows = q(
        """SELECT id, state, lane_tag, priority, COALESCE(owner,'-')::text AS owner, title
             FROM lac_tasks
            WHERE (%s::text IS NULL OR lane_tag = %s)
              AND (%s::text IS NULL OR state = %s)
              AND (%s::text IS NOT NULL OR state <> 'done')
            ORDER BY (state='blocked') DESC, priority, created_at
            LIMIT 100""",
        (lane, lane, state, state, state),
    )
    if not rows:
        return "(no matching tasks)"
    return "\n".join(
        f"#{r['id']} [{r['state']}] {r['lane_tag']} p{r['priority']} owner={r['owner']}  {r['title']}"
        for r in rows
    )


@mcp.tool()
def lac_task_get(task_id: int) -> str:
    """Read one task in full, including its detail and any blocker."""
    r = q("SELECT * FROM lac_tasks WHERE id = %s", (task_id,), fetch="one")
    if not r:
        return f"no task #{task_id}"
    return "\n".join(
        f"{k}: {v}" for k, v in r.items() if v is not None and k not in ("updated_at",)
    )


@mcp.tool()
def lac_task_claim(task_id: int) -> str:
    """Claim an open task before working on it.

    The claim is atomic — if another agent got there first this fails, and you
    should pick something else rather than duplicating their work. Heartbeat
    with lac_task_beat while you work, or the claim is released for others.
    """
    r = q(
        """UPDATE lac_tasks
              SET state='claimed', owner=%s, claimed_at=now(), heartbeat_at=now(), updated_at=now()
            WHERE id=%s AND state='open'
        RETURNING id""",
        (_name(), task_id),
        fetch="one",
    )
    if not r:
        return f"could not claim #{task_id} — already claimed, blocked, done, or missing. Pick another."
    return f"claimed #{task_id} as {_name()}"


@mcp.tool()
def lac_task_beat(task_id: int) -> str:
    """Heartbeat a task you are working on, so the keeper doesn't reclaim it."""
    r = q(
        "UPDATE lac_tasks SET heartbeat_at=now(), updated_at=now() "
        "WHERE id=%s AND state='claimed' RETURNING id",
        (task_id,),
        fetch="one",
    )
    return f"beat #{task_id}" if r else f"#{task_id} is not claimed"


@mcp.tool()
def lac_task_done(task_id: int, result: str = "") -> str:
    """Mark a task done, recording what you actually did and how you verified it."""
    r = q(
        """UPDATE lac_tasks
              SET state='done', done_at=now(), updated_at=now(),
                  result = COALESCE(NULLIF(%s,''), result)
            WHERE id=%s AND state <> 'done' RETURNING id""",
        (result, task_id),
        fetch="one",
    )
    return f"done #{task_id}" if r else f"#{task_id} already done or missing"


@mcp.tool()
def lac_task_block(task_id: int, reason: str) -> str:
    """Mark a task blocked, with the specific thing a human must do to unblock it.

    Prefer this over silently abandoning work: blocked tasks are escalated to a
    human on a backoff, so say precisely what you need rather than 'failed'.
    """
    r = q(
        "UPDATE lac_tasks SET state='blocked', blocker=%s, updated_at=now() "
        "WHERE id=%s AND state <> 'done' RETURNING id",
        (reason, task_id),
        fetch="one",
    )
    return f"blocked #{task_id}: {reason}" if r else f"#{task_id} is done or missing"


# ── identity + policy ────────────────────────────────────────────────────────
@mcp.tool()
def lac_register(owner: str, role: str = "worker", permissions: str = "", model: str = "default") -> str:
    """Register this agent's identity so others know who it is and what it may do.

    permissions is a comma-separated list of lanes ('*' for all).
    """
    perms = [p.strip() for p in permissions.split(",") if p.strip()]
    q(
        """INSERT INTO lac_agents (agent_name, owner_user, role, model_tier, permissions, status)
           VALUES (%s, %s, %s, %s, %s, 'active')
           ON CONFLICT (agent_name) DO UPDATE SET
             owner_user=excluded.owner_user, role=excluded.role,
             model_tier=excluded.model_tier, permissions=excluded.permissions,
             last_seen=now()""",
        (_name(), owner, role, model, perms),
        fetch="none",
    )
    return f"registered {_name()} (owner={owner}, role={role}, lanes={perms or '[]'})"


@mcp.tool()
def lac_check_permission(action: str, agent: str | None = None) -> str:
    """Check whether an agent is allowed to act on a lane. Default-deny."""
    who = agent or _name()
    r = q("SELECT status, permissions FROM lac_agents WHERE agent_name=%s", (who,), fetch="one")
    if not r:
        return f"DENY — '{who}' is not registered (default-deny)"
    if r["status"] != "active":
        return f"DENY — '{who}' is {r['status']}"
    for p in r["permissions"] or []:
        if p == "*" or fnmatch.fnmatch(action, p):
            return f"ALLOW — {who} may act on '{action}' (matched '{p}')"
    return f"DENY — {who} has no permission matching '{action}'"


@mcp.tool()
def lac_check_policy(action: str) -> str:
    """Check the policy rules for an action before doing something side-effecting.

    Returns ALLOW, REQUIRE-APPROVAL (ask a human — use lac_ask), or DENY.
    Unrecognised actions fail safe to REQUIRE-APPROVAL.
    """
    policy_dir = Path(os.environ.get("CRULE_DIR") or (_repo() / "rules" / "policies"))
    if not policy_dir.is_dir():
        return (
            "REQUIRE-APPROVAL — no policy files found (fail-safe). "
            f"Set CRULE_DIR to your policies directory (looked in {policy_dir})."
        )
    sev = {"allow": 0, "require-approval": 1, "deny": 2}
    canon = {
        "allow": "allow", "act": "allow", "ok": "allow", "permit": "allow",
        "ask": "require-approval", "require-approval": "require-approval",
        "approval": "require-approval", "review": "require-approval",
        "deny": "deny", "block": "deny", "refuse": "deny", "forbid": "deny",
    }
    best, best_key, act = None, -1, action.lower()
    # default.rules first, then the rest — a named domain rule outranks the
    # default at equal severity, and a specific pattern outranks the '*' catch-all.
    files = sorted(policy_dir.glob("*.rules"), key=lambda p: (p.name != "default.rules", p.name))
    for f in files:
        for line in f.read_text().splitlines():
            line = line.split("#", 1)[0].strip()
            if not line:
                continue
            parts = re.split(r"\s+", line)
            if len(parts) < 2:
                continue
            pat, dec = parts[0].lower(), canon.get(parts[1].lower())
            if not dec or not fnmatch.fnmatch(act, pat):
                continue
            key = sev[dec] * 100 + (0 if pat == "*" else 10) + (0 if f.name == "default.rules" else 1)
            if key > best_key:
                best_key, best = key, (dec, f.name, pat)
            break  # first match wins within a file
    if not best:
        return "REQUIRE-APPROVAL — no rule matched (fail-safe). Ask a human."
    dec, fname, pat = best
    verdict = {"allow": "ALLOW", "require-approval": "REQUIRE-APPROVAL", "deny": "DENY"}[dec]
    tail = " — ask a human first (use lac_ask)" if dec == "require-approval" else ""
    return f"{verdict} — '{action}' matched {fname}:{pat}{tail}"


@mcp.tool()
def lac_role(name: str | None = None) -> str:
    """List the available role briefs, or read one in full.

    A role is a system prompt plus a lane and definition of done. Read the one
    matching your assignment before starting work in that lane.
    """
    roles_dir = Path(os.environ.get("CROLE_DIR") or (_repo() / "roles"))
    if not roles_dir.is_dir():
        return f"no roles directory (looked in {roles_dir}; set CROLE_DIR)"
    if name:
        f = roles_dir / f"{name}.md"
        if not f.is_file():
            return f"no role '{name}'"
        return f.read_text()
    out = []
    for f in sorted(roles_dir.glob("*.md")):
        if f.stem.isupper() or f.stem == "README":
            continue
        head = f.read_text()[:800]
        desc = re.search(r"^description:\s*(.+)$", head, re.M)
        out.append(f"{f.stem}: {desc.group(1).strip() if desc else ''}")
    return "\n".join(out) or "(no roles)"


# ── human decisions ──────────────────────────────────────────────────────────
@mcp.tool()
def lac_ask(question: str, detail: str = "", priority: int = 100) -> str:
    """Put a question to a human and record that you are waiting on the answer.

    Use this when policy says require-approval, or when you are genuinely stuck
    on a judgement call. It is durable — the human can answer later and the
    answer stays attached to the question.
    """
    row = q(
        "INSERT INTO lac_decisions (question, detail, priority, raised_by) "
        "VALUES (%s, %s, %s, %s) RETURNING id",
        (question, detail, priority, _name()),
        fetch="one",
    )
    return f"decision #{row['id']} raised for a human: {question}"


@mcp.tool()
def lac_decisions(include_resolved: bool = False) -> str:
    """List questions waiting on a human, and their answers if resolved."""
    rows = q(
        """SELECT id, question, COALESCE(answer,'')::text AS answer, raised_by,
                  COALESCE(resolved_by,'')::text AS resolved_by,
                  to_char(created_at,'MM-DD HH24:MI') AS asked
             FROM lac_decisions
            WHERE (%s OR resolved_at IS NULL)
            ORDER BY resolved_at IS NOT NULL, priority, created_at LIMIT 50""",
        (include_resolved,),
    )
    if not rows:
        return "(nothing waiting on a human)"
    return "\n".join(
        f"#{r['id']} ({r['asked']}, from {r['raised_by']}) {r['question']}"
        + (f"\n    → {r['resolved_by']}: {r['answer']}" if r["answer"] else "  [UNANSWERED]")
        for r in rows
    )


@mcp.tool()
def lac_status(current_task: str = "") -> str:
    """Report what you are working on right now, or read what everyone is doing."""
    if current_task:
        q(
            """INSERT INTO lac_agent_status (agent, current_task, updated_at)
               VALUES (%s, %s, now())
               ON CONFLICT (agent) DO UPDATE
                 SET current_task=excluded.current_task, updated_at=now()""",
            (_name(), current_task),
            fetch="none",
        )
        return f"status set for {_name()}"
    rows = q(
        "SELECT agent, current_task, to_char(updated_at,'MM-DD HH24:MI') AS t "
        "FROM lac_agent_status ORDER BY updated_at DESC LIMIT 50"
    )
    return "\n".join(f"{r['agent']} ({r['t']}): {r['current_task']}" for r in rows) or "(nobody reporting)"


def main() -> None:
    if not DSN and not (os.environ.get("PGDATABASE") or os.environ.get("PGHOST")):
        print(
            "lacunari-mcp: LAC_DSN is not set. The server will start but every "
            "tool call will fail until it is configured.",
            file=sys.stderr,
        )
    mcp.run()


if __name__ == "__main__":
    main()
