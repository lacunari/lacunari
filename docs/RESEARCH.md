# The web: what you are looking at, and what you are missing

Ingestion gives you documents, text and facets. You can find things. You still
cannot answer the questions a research group actually has:

- **What are we looking at?** Who and what is in this archive, and which of them matter?
- **What are we missing?** Where does the record break?
- **How is this connected to that?** Trace a route through the evidence.
- **Where should we look next?** Turn the shape of the archive into a to-do list.

Those are questions about **relationships**. This layer builds them.

## Offline, and deliberately so

Every query here is set-based SQL over data you already hold. No model, no API
key, no network. That is not an ideological position — it is what ownership
means. A group that can only reason about its own archive while somebody's card
works does not own its archive.

An LLM on top of this web is strictly better than an LLM without one, because
the web is what grounds it. But the web has to stand on its own first, and it
does.

## The pipeline

```bash
lac doc index ./scans --source our-club   # catalogue
lac doc extract                           # text, EXIF, entities
lac web build                             # subjects, mentions, edges
lac web hotspots                          # what are we looking at
lac web gaps                              # what are we missing
lac web suggest --dispatch                # what to do next → the task queue
```

`lac web build` is idempotent. Run it after every ingest.

## What it produces

**Subjects** are people, places, units, works and events. They are the same
`lac_subjects` table the library already had — entity extraction just fills it
automatically instead of waiting for someone to type `lac doc subject`.

**Edges** are co-occurrence: two subjects named in the same document. An edge is
an *observation*, not a claim — "these two are named in 7 of the same documents"
is a fact about the archive; whether they knew each other is a question for a
researcher. That is why the evidence count and the documents behind it stay
attached to every edge.

**Dates** come from three places, in order of trust: what a human recorded, what
the camera said, what the text claimed. `lac_v_doc_when` reports which. A
document with no date is a gap, and the view will not invent one.

## The questions

```bash
lac web profile "Portrait of a Young Man"
```

```
name      | Portrait of a Young Man
kind      | work
documents | 3

── documents ───────────────────────────────────────────────
 dd5dbca8c256 | 1941-05-04 | text | 1941-goudstikker.txt | rijksmuseum
 5f339d12d6f8 | 1942-07-03 | text | 1942-transfer.txt    | rijksmuseum
 372cb5fe79c4 | 1944-08-12 | text | 1944-altaussee.txt   | rijksmuseum

── connected to ────────────────────────────────────────────
 Hermann Goering                    | person |  2 | co_occurs
 Rose Valland                       | person |  2 | co_occurs
 Einsatzstab Reichsleiter Rosenberg | unit   |  1 | co_occurs
 …

  missing: 1943
```

```bash
lac web path "Jacques Goudstikker" "Altaussee"
```

```
 hops | route
------+-------------------------------------------------------------
    2 | Jacques Goudstikker  →  Portrait of a Young Man  →  Altaussee
    2 | Jacques Goudstikker  →  Rose Valland  →  Altaussee
```

Every hop is a document you can go and read. That is the difference between a
search engine and a research tool.

## Gaps are the product

`lac web timeline` marks the hole rather than leaving you to notice it:

```
 year | documents |    bar
------+-----------+-----------
 1941 |         1 | █
 1942 |         1 | █
 1943 |         0 | ◻ MISSING
 1944 |         1 | █
```

A gap is only reported **inside a span the archive otherwise covers**. Nothing
before the first document or after the last is a gap; that is just the edge of
what you hold. And gaps are per subject: a person seen in 1941 and 1944 is
legitimately missing both 1942 and 1943.

`lac web gaps` adds two more shapes:

- **resting on a single source** — a claim nobody has corroborated. Corroboration
  is the entire reason to federate, so this is a research lead, not a warning.
- **connected to nothing** — named once and never placed. Either a dead end or
  the loose thread nobody pulled.

## Suggestions become work

This is where the research layer meets the rest of the system. `lac_v_suggestions`
turns the shape of the archive into rows that are *designed* to be tasks — each
carries a priority and a ready-made title:

```bash
lac web suggest              # look at them
lac web suggest --dispatch   # file them into the queue
```

Dispatched suggestions are ordinary tasks. `cboard` shows them, `lac work`
claims them, budgets apply to them, the keeper reaps them if a worker dies. No
new machinery — the roadmap and the execution engine were already the same
database.

A suggestion that is already open as a task is **skipped**, so a nightly
`lac web suggest --dispatch` does not bury the board. This is the reconciler's
rule: emit work on drift, not on a schedule.

### …and withdrawn when it stops being true

Emitting is only half of it. A suggestion is a statement about the *current*
shape of the corpus — "no document covers 1943", "this file is in no `.md`". The
moment someone ingests the 1943 register or writes the doc, the statement stops
being true. The task does not notice.

This was a real incident, not a hypothetical. The research planner was fixed so
it stopped proposing *"Corroborate Model Tier from a second source"* against a
codebase, and six such tasks sat on the live board afterwards: **correcting a
generator does not retract what it has already emitted.** They were withdrawn by
hand.

So every suggestion now carries a stable key, every task filed from one records
it, and `--dispatch` withdraws before it emits:

```
withdrew 1 task(s) that are no longer suggested
filed 1 task(s) — already-open suggestions were skipped
```

Withdrawal is deliberately narrow. Only a task that is **still open, still
unclaimed, and was filed by the suggester** is ever touched:

- once somebody has claimed it, it is theirs — a queue that yanks work out from
  under a worker because a view changed is worse than a stale row
- a task a human filed has no suggestion key and is never eligible
- a withdrawn task is marked `done` with a reason, never deleted, so the board
  can say why work vanished

The key also fixes a subtler bug: dedup used to be by title, so two files with
the same name produced one suggestion and the second file was silently never
proposed.

## Resolution is a decision

`Goering` and `Göring` and `Goring` are one man. The software will **propose**
that and will never act on it:

```bash
lac web duplicates                                  # proposals
lac web merge "Hermann Goering" "Hermann Goring"    # your decision
```

An archive that silently decides two similar names are one person has destroyed
evidence, and you find out when it matters. Only exact matches on the normalised
name are ever applied automatically.

Merging is a **redirect, never a delete**. The losing record survives pointing at
the survivor, so every citation that ever referred to it still resolves — and the
merge can be undone when the next document says it was two people after all. The
old spelling is kept in `aka`.

Normalisation folds accents, punctuation and spacing. It does **not** transliterate:
`Göring` folds to `goring`, not `goering`. Those stay separate records and meet
again as merge candidates, which is the honest outcome.

## Entity extraction

`extractors/entities` runs offline in two tiers:

| tier | needs | quality |
|---|---|---|
| spaCy | `pip install spacy && python -m spacy download en_core_web_sm` | statistical NER |
| patterns | nothing but Python | capitalised runs, dates, quoted titles |

The pattern tier is deliberately conservative. An archive polluted with thousands
of junk entities is *worse* than one with fewer real ones, because every junk
entity becomes a spurious edge, a spurious hotspot and a spurious suggestion —
and the suggestion list is the product.

Teach it your own subject matter without touching code:

```bash
export LAC_GAZETTEER=~/club/gazetteer.tsv    # kind<TAB>name per line
```

```
work	Portrait of a Young Man
org	Einsatzstab Reichsleiter Rosenberg
place	Altaussee
```

### Code is not prose

Source files go to `extractors/code` and stop there. Running entity extraction
over a program finds `Engine`, `Postgres` and every capitalised identifier and
calls them people — which poisons the web for a codebase, where the real
entities are symbols and those are already facets (see `docs/INDEXING.md`).

`.txt` and `.md` are treated as prose that happens to live in a repo: they get
both language facets *and* entity extraction.

## Federation

Everything here composes with `docs/FEDERATION.md`. Two clubs that connect
catalogues get one web across both, because content addressing already made the
same document the same document on both servers. The `single_source` suggestion
is what tells you which of your claims the other club has not corroborated.

## What this is not

It is not a knowledge graph with inferred semantics. An edge means "named in the
same document" and nothing more. It does not decide that a transfer happened, who
owned what, or what a gap means — it tells you the gap is there and files a task
to go and look.

That restraint is the point. Everything above is a fact about the archive that
you could check yourself in SQL. The moment the software starts asserting
conclusions, a research group can no longer tell its evidence from its guesses.
