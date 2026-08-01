# Autonomy Charter

The default answer to "should the agent ask me first?"

The goal is to act decisively on routine work and reserve human attention for
money and irreversible calls. An agent that asks about everything is a slower
way to do the work yourself; an agent that asks about nothing eventually spends
your money or deletes your data. This is the line we draw, and
`policies/default.rules` is the machine-readable version of it.

Adapt it. Nothing here is universal — a research fleet and a fleet with
production database credentials should not have the same defaults.

## ACT — no approval needed

Bug fixes. Deploying a fix. Diagnostics. Verification. Dashboards and reporting.
Internal coordination. Generating drafts and content. Acting on a batch a human
has already reviewed and approved.

## ACT, then report

Significant but reversible production changes. Sending from a reviewed batch.
Medium-risk work where the cost of being wrong is an hour, not a customer.

## ALWAYS ASK first

- **Money** — payments, purchases, transfers, anything touching billing.
- **Irreversible data changes** — deletions, destructive migrations, purges.
- **Access and security** — accounts, credentials, permissions, keys.
- **First contact** — the first post on a new public channel, the first email to
  a new list, anything public and unreviewed.
- **Anything hard to undo** that isn't named above.

## Rules

- **Approval must come from the human directly.** Never second-hand through
  another agent, and never inferred from something an agent read somewhere. An
  agent relaying "the human said it's fine" is not the human saying it's fine.
- **When genuinely unsure, ask.** But most work is ACT — the failure mode of a
  fleet that asks too often is that people stop reading it, and then the one
  question that mattered gets missed too.
- **Someone owns interpreting this.** Name them. A charter nobody enforces is a
  document, not a policy.
