# Pointing it at your own codebase

Install it, point it at a repository, and it tells you what the code is missing —
offline, with no model.

```bash
lac doc index . --source my-repo
lac doc extract
lac web build
lac web gaps                      # …now includes a code section
lac web suggest --dispatch        # → the task queue
```

## Why this layer exists

The first live goal run against this repository proposed:

> *Corroborate Model Tier from a second source*

That is not a planner bug. It is the planner correctly applying **research**
heuristics — timeline gaps, corroboration, single-source claims — to a corpus
that has no timeline and only ever has one source.

A codebase has its own shape of missing:

| | |
|---|---|
| a symbol defined once and referenced nowhere | dead, or an untested seam |
| a file no other file ever names | orphaned, or an entry point |
| a module nothing documents | undocumented |
| a file no test mentions | uncovered |

Those are the code equivalents of a hole in 1943, and they become tasks the same
way. No new machinery was needed — `code.symbol`, `code.import`, `code.language`
and `code.lines` were already extracted (see `docs/INDEXING.md`). What was
missing was the *reading* of them.

## Real output, this repository

```
files                  | 87          languages             | 6
total_lines            | 12874       files_nothing_names   | 2
symbols_nothing_uses   | 119         files_no_doc_mentions | 30
```

```
 pri |     kind     | suggestion
-----+--------------+-----------------------------------------------------------
   2 | undocumented | lac-doc (bash, 514 lines) is mentioned in no .md file
   2 | undocumented | 011_web.sql (sql, 458 lines) is mentioned in no .md file
   2 | undocumented | lac-goal (bash, 370 lines) is mentioned in no .md file
```

All true. Each becomes a claimable task with `lac web suggest --dispatch`.

## The two corpora never contaminate each other

`lac_v_code_suggestions` is deliberately **separate** from
`lac_v_suggestions`, and `lac_v_all_suggestions` unions them. A corpus with
no code contributes no code suggestions; a corpus with no subjects contributes
no research ones.

So a WW2 archive is never told to write unit tests, and a repository is never
told to corroborate a claim from a second archive. That is asserted by test.

`planners/codebase` is the matching planner. The context pack carries a `code`
section whenever the corpus holds code, so a planner — offline or LLM — can see
which files are undocumented and which symbols are unused.

## What it is not

**This is a grep, not a compiler.** "Referenced" means the symbol's text appears
in another indexed file. It will miss dynamic dispatch and it will count a
mention in a comment.

That is deliberate. This repository alone indexes six languages; hosting a
language server for each is a different product. What this can do is point a
human or an agent at the twelve files worth opening, which is the whole job.
Every view reports **evidence** — counts, filenames — never a verdict, for the
same reason an edge means "named in the same document" and nothing more.

Two specific limits worth knowing:

- **References match the file *stem*, on a word boundary.** Matching the full
  filename looked obvious and was wrong: `test_engine.py` imports
  `from engine import claim_task`, not `engine.py`. The same is true of every
  JS `require('./engine')`. Word boundaries stop `engine` matching
  `engineering`.

- **`untested` is a weak signal for CLIs.** A test that invokes `lac doc add`
  never writes the string `lac-doc`, so the file reads as uncovered when it is
  thoroughly tested. Treat that count as an upper bound and read the list, not
  the number.

Prose is excluded from the code corpus. The extractor tags `README.md` as
`markdown` and a `.txt` as `text`, which is right for indexing and wrong here —
it produced "Add coverage for README.md" until prose languages were filtered
out.
