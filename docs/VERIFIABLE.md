# Results anyone can check

A task's `result` is prose. *"Scored the three candidate windows"* tells you an
agent said something happened. It does not let anyone else check.

For software that is usually fine — the code is the artefact and CI is the
check. For research it is not. The whole value of a shared queue is that ten
people can build on each other's results, and that only works if a result can be
**examined** rather than believed.

```bash
# alice does the work and pins the output
lac attest 41 --output scores.csv \
  --claim  "signal-to-noise ranking of the 3 windows" \
  --method "./score.py" --inputs candidates.csv,score.py --exact

# bob, who has never seen her output, re-derives it
lac verify --all
#   ✓ #1  alice  reproduced  signal-to-noise ranking of the 3 windows

# carol does the same, independently
lac verify status
#   id  hash          kind   agent  claim                 checks  peers  standing
#    1  d14f1ff52de5  exact  alice  signal-to-noise…           2      2  confirmed
```

## What a hash proves, and what it does not

A SHA-256 proves **integrity**: these bytes are unchanged since they were
recorded. It does not prove **correctness**, and it does not prove the method
was followed.

Only re-derivation by someone else does that. So the number worth looking at is
not "is it hashed" but **how many independent peers have reproduced it**.

## exact vs validated vs recorded — the distinction that keeps this honest

| | means | `lac verify` |
|---|---|---|
| `--exact` | the method is deterministic; re-run it and you get the same bytes | re-runs from scratch and compares the hash |
| `--validate` | the artefact isn't re-derived, it's applied and checked — a patch, a config, a migration | writes the stored bytes out, runs the method against them, checks the exit code |
| *(default)* `recorded` | the output is pinned and unalterable, but nobody claims a re-run or a re-application confirms it | reports `unverifiable` |

Ask a model to summarise a paper twice and you get two different hashes. That is
not fraud, it is what a sampler does. Marking such an output `--exact` would make
verification fail for an honest reason — worse than not claiming it at all. So
the default is the modest one, and `--exact` without a `--method` is refused
outright: without a method there is nothing for anyone to re-run.

`--run` collapses `--output`/`--stdin`, `--method` and `--exact` into one step —
it executes the command itself, hashes stdout, and records that same command as
the method:

```bash
lac attest 41 --run "./score.py" --inputs candidates.csv,score.py \
  --claim "signal-to-noise ranking of the 3 windows"
```

`--validate` is for a patch, not a computation — the fix lives in the artefact,
and "does it work" means applying it, not re-generating it:

```bash
lac attest 52 --output getv-fix.patch \
  --validate "cd repo && git apply - && ./run-tests.sh" \
  --claim "fixes the double-swap on concurrent regen"

lac verify 52
#   ✓ #52  alice  validated   fixes the double-swap on concurrent regen
```

A scratch build directory a concurrent run overwrote is not a hazard for the
patch itself once it is attested — the bytes are pinned in `lac_artifacts`
regardless of what happens to the file on disk.

## Three verdicts, all recorded

| Verdict | Meaning |
|---|---|
| `reproduced` | same bytes — the claim gains an independent confirmation |
| `differs` | different bytes — the attestation is marked **DISPUTED** |
| `unverifiable` | could not run it. Never counted for or against |

`differs` is information, not an accusation. A method can be non-deterministic,
environment-dependent, or simply wrong, and the disagreement itself is the useful
artefact. It is recorded permanently and visible in `lac verify status`.

`unverifiable` matters just as much: a missing input or a method that will not
run must never look like either agreement or fraud.

## Attestations are append-only

You cannot edit or delete one — the database refuses. A correction is a **new**
attestation, and both stay visible. A claim you can revise after the fact is not
a claim.

Set `LAC_ATTEST_KEY` and each attestation is signed (HMAC-SHA256 over task,
agent, output hash, inputs and method), so it cannot be altered later without
detection.

## Lineage

Inputs are recorded as hashes, not filenames — filenames change, bytes do not.
So you can walk backwards from any result to everything it was built on:

```bash
lac attest lineage c5b0a32b5ac3
#  depth  hash          agent  claim
#      0  c5b0a32b5ac3  alice  prose summary of the ranking
#      1  d14f1ff52de5  alice  signal-to-noise ranking of the 3 windows
```

If someone later disputes the ranking, everything derived from it is one query
away.

## Large outputs

Artefacts under 1 MiB are stored inline. Larger ones live wherever you already
keep blobs, and the row carries the hash plus a `--uri`. Putting a 4 GB dataset
in Postgres to obtain a hash would be a poor trade; the hash is the point, not
the storage.

## The security note that matters

**`lac verify` runs the recorded method as a shell command.** Only verify
attestations from peers you would let run code on that machine. In an open
fleet, run verification in a sandbox — a container, a VM, a throwaway runner.

This is the same trade as any CI system that runs a contributor's build script,
and it deserves the same care.

## Why this is the interesting half

Git gave us content-addressed, verifiable *artefacts* with provenance. What it
never had was a live coordination plane — who is doing what, right now, and who
to wake when it is stuck.

The interesting system is both: **verifiable results, coordinated work.** A task
whose output is a hash; a claim you can independently re-derive; a path from
question to answer that a stranger can walk. That combination is what makes a
shared queue usable by people who have no particular reason to trust each other.
