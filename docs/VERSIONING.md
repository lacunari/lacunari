# Versioning: what git does, and what this does instead

This is the part of Lacunari that overlaps git. It exists because agents changed
the arithmetic: git's model is *optimistic* — everyone edits, reconcile later —
which is right for humans in different timezones and useless when eleven workers
can reach for the same file inside the same minute.

Everything here is **pessimistic**: claim it, one owner, collide never. That is a
different bet, not a smaller one.

## The map

| Job | Git | Here |
|---|---|---|
| what changed | line diffs between commits | every version content-addressed, `lac doc versions` / `lac doc diff` |
| who wrote it | blame, per line | every version, who contributed it, what *they* called it, when |
| a unit of change | a branch | `lac change` — N files land together or none |
| review before it lands | a pull request | `--review`, and editing withdraws the approval |
| stop two people colliding | merge conflict, *after* both did the work | `ctask paths` — the claim locks the files, *before* |
| long-lived variants | long-lived branches, cherry-pick archaeology | `lac line` + `drift` |
| reconciling real divergence | three-way merge | `lac merge` — three-way, using git's own algorithm |
| which change broke it | `git bisect` | the attestation names the task, the agent and the cost |

What git keeps: **short-lived topic branches you intend to merge back**, and the
plumbing around them. If your workflow is "everyone edits `main` freely and we
sort it out at review time", git is the better tool and you should keep using it
underneath this.

---

## Path is identity

```bash
lac doc versions core/auth.py
lac doc diff core/auth.py           # the two most recent versions
lac doc diff <hash-a> <hash-b>      # any two
```

A changed file is simply a new hash, and the old one never goes away — so the
history was always there and only needed asking for.

**The path, not the basename, is the identity.** This repository holds seven
different files called `README.md`; recording only the basename collapsed them
into one fake version history until that was fixed. For an archive a basename is
fine — a scan is a scan. For code, `src/auth.py` and `test/auth.py` are not the
same file.

Piped output is a clean unified diff, so `lac doc diff a b | git apply` works.

## Product lines, not branches

A **line** is a long-lived variant: Windows, Windows Server, Windows Embedded.
The base platform and the enterprise tier. Things that share most of their
ancestry, diverge on purpose, and are never reconciled.

```bash
lac line new main
lac line fork main enterprise-tier      # 0 bytes copied
lac line drift                          # we fixed that — did we fix it there?
```

```
line             | path          | parent_hash  | child_hash   | parent_moved
-----------------+---------------+--------------+--------------+-------------
 enterprise-tier | core/auth.py  | 4f2a1c8e9b03 | 8d71e0a5c2f4 | 07-29
```

**Forking costs pointers, not bytes** — both lines point at the same
content-addressed rows, so forking a 40 GB corpus costs the same as forking an
empty one. Only divergence costs anything.

Drift is reported as a **candidate, never an error**. A variant deliberately
holding an older file is a legitimate design choice, and a tool that calls that
a failure trains people to ignore the tool.

`lac line freeze` marks a shipped line that must not drift silently.

## Changesets: the useful half of a branch

```bash
lac change new "Harden auth" --line main --review
lac change stage 1 --from-task 42      # the paths its claim already locked
lac change stage 1 src/auth.py <hash>
lac change show 1
lac change land 1                      # all files, one transaction, or none
```

Landing is **all or nothing**. A changeset that applies three of five paths and
then hits a problem has left the line in a state nobody designed.

**Staging records what the line held at that moment** as `base_hash`. Three
things come out of that one column:

- **compare-and-swap on landing** — if anything moved under you, the *whole*
  change is refused rather than clobbering someone
- **a real common ancestor**, which is what three-way merge needs
- an honest answer to *"what was this based on"*, which a timestamp is not

Review is enforced, not trusted: **editing a staged change withdraws its
approval.** An approval that predates the last edit is not an approval of what
will land, and "who approved this" is the question an audit actually asks.

### A changeset cannot bypass a claim

`ctask paths` locks the files a task touches. Changesets write to those same
paths — and for one commit they did not consult the locks, so the guarantee could
be walked around by claiming nothing and landing a changeset instead.

A lock that only stops the honest path is the worst kind: one that makes people
believe they are protected. Landing now refuses when someone else holds a path,
and names them:

```
✗ src/auth.py is held by dana on task #12 — landing would move it under them
```

The exception that has to exist: a change **attached to that task** may land on
the paths that task holds. That is the normal case — the task declared the files,
its claim locked them, the work is done. Without the exception the correct
workflow would be the one thing forbidden.

## Merge, for the case locks cannot prevent

Locks mean two workers *on one board* cannot both hold a file. So a stale base
there is not a collision — it is evidence somebody landed while you were working.
You re-stage against the new base and see exactly what moved. **Nothing needs
merging because nothing was edited in parallel.**

That leaves the cases no lock could have stopped:

- two federated peers, who were never on the same board
- work done offline and brought back
- a product line that genuinely diverged and now wants to converge

```bash
lac merge pending                                    # what diverged, and is there a base
lac merge --line-a main --line-b enterprise src/auth.py
lac merge <ours> <theirs> --path src/auth.py --dry-run
lac merge log
```

**We do not reimplement the merge algorithm.** `git merge-file` when present,
`diff3 -m` otherwise. The algorithm was never what was wrong with git — the
workflow around it was. Writing a worse diff3 to avoid the dependency would be
pride, not engineering.

Three properties:

**A clean merge produces an ordinary document with two parents**, which is what
makes a row a merge in any DAG. Search, facets, diff and changesets all work on
it with no special case.

**A conflicted merge produces no document**, and a `CHECK` constraint enforces
that rather than trusting the code. Storing a file full of `<<<<<<<` as though it
were a version is how conflict markers end up shipped. The markers go to disk for
a human, labelled `ours` / `base` / `theirs`.

**No recorded common ancestor is reported as `unrelated` and refused.** That is a
real answer — it means merging would be a guess — and saying so beats producing a
plausible file.

## Where lineage comes from

A three-way merge needs an ancestor, and this project had none until changesets:
versions were a set ordered by time. Derivation is recorded **only where it is
actually known**:

- landing a changeset — the one moment the system is certain one version came
  from another
- a clean merge — two parents, marked `merged`

Nothing is inferred from timestamps. `lac_doc_base(a, b)` walks the graph for
the nearest common ancestor and returns NULL when there isn't one, which is why
`unrelated` is a possible outcome rather than a crash.

## The honest limits

- **This does not replace git for parallel text editing.** Two developers editing
  the same function still want a topic branch and a three-way merge at review
  time. Keep git; point this at the same tree.
- **Locks are declared, not inferred.** They cover what a task *says* it will
  touch. Nothing here can know what a program will actually open, and pretending
  otherwise would produce a lock that is wrong in both directions.
- **`lac doc diff` needs the bytes.** Documents stored by `uri` whose file has
  moved cannot be diffed or merged; it says so rather than guessing.
