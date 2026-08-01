# Policies

`crule` answers one question: **is this kind of action allowed?**

```bash
crule check deploy-fix     && ./deploy.sh            # exit 0 → allow
crule check money-transfer || cask "approve this?"   # exit 2 → ask a human
```

| Exit | Verdict | Meaning |
|---|---|---|
| 0 | allow | go ahead |
| 2 | require-approval | route it to a human and wait |
| 1 | deny | refuse |
| 3 | usage error | |

## Writing rules

A policy file is `<action-glob>  <decision>`, one per line:

```
bug-fix*        allow
deploy-fix*     allow
money-*         require-approval
delete*         require-approval
drop-*          deny
*               require-approval     # fail-safe catch-all
```

Globs are shell-style and matching is case-insensitive. Within one file the
**first** match wins — so put specific rules above the catch-all.

Decisions accept synonyms: `allow`/`act`/`ok`/`permit`,
`require-approval`/`ask`/`review`, `deny`/`block`/`refuse`.

## Adding your own

Drop a `<name>.rules` file into `policies/`. That is the whole mechanism — no
code changes.

```
policies/
  default.rules       the Autonomy Charter as machine rules   (active)
  hipaa.rules         yours                                    (active)
  examples/
    medical.rules     a sample; inert until copied into policies/
```

Files in `examples/` are deliberately off the active path, so a sample policy can
ship without silently governing anything.

## How multiple files combine

All active files are evaluated and the **most restrictive verdict wins**:
`deny` beats `require-approval` beats `allow`. Your file can tighten the defaults
but never loosen them.

Two tie-breaks, in order, when severity is equal:

1. A **specific pattern** beats the `*` catch-all.
2. A **named policy** beats `default.rules` — so if your file explicitly names an
   action, it owns the verdict.

If nothing matches anywhere, the answer is `require-approval`. Unknown actions
get asked about, never assumed safe.

```bash
crule explain money-transfer   # show every file's match and which one won
crule policies                 # list the active files
crule path                     # where they live ($CRULE_DIR)
```

## The limit of this

`crule` is a gate that cooperating code calls. It intercepts nothing. An agent
that never calls it is entirely unconstrained, and an agent holding the database
credentials can write to any lane regardless of the verdict.

Use it to keep well-behaved agents inside the lines and to make intent auditable.
For an actual boundary, use database grants — see
[`../schema/grants.sql`](../schema/grants.sql).
