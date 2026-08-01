# The library: knowing what you have

Everything else here tracks **what you are doing**. This tracks **what you
have** — and it is the half most groups get wrong, because the mess starts on
day one and nobody notices until month three.

A club installs this, three people upload documents, and within a week nobody
can answer: *do we already have this? who else holds a copy? which version is
right? what have we never actually read?*

```bash
lac doc add scans/*.pdf --source alice --subject "Operation Market Garden"
lac doc extract                      # make it searchable
lac doc search "arnhem bridge"
lac doc inventory                    # what do we have, and what have we not read
```

## Deduplication is structural, not a cleanup job

Documents are keyed by SHA-256 of their content. Three people uploading the same
scan under three different filenames produce **one document with three
contributions**:

```
  1e7c0ef822da  new           arnhem-report.txt        (alice)
  1e7c0ef822da  already held  arnhem_report_copy.txt   (bob)
  1e7c0ef822da  already held  AAR-1st-airborne.txt     (carol)
```

Nothing is deleted and nobody's attribution is lost — `lac doc duplicates`
shows that three members independently hold it, which is itself corroboration.
There is no nightly dedup job that might not have run.

## Near-duplicates: the same document, different bytes

A rescan, a different crop, a worse OCR. Trigram similarity over the extracted
text finds these:

```bash
$ lac doc similar acf20e31
     hash     | similarity |       title
--------------+------------+-------------------
 1e7c0ef822da |      0.911 | arnhem-report.txt
```

No filename comparison would catch that. Link them and move on:

```bash
lac doc link acf20e31 1e7c0ef8 version_of "poor OCR of the same report"
```

Requires `pg_trgm`. If your database will not allow the extension, exact
deduplication still works and `lac doc similar` says plainly that it cannot.

## Multiple sources of truth stay multiple

Two members' documents disagree — the aid post says 240 wounded, the corps
return says 310. The library does **not** pick a winner:

```bash
lac doc link e75e0404 16aee574 contradicts "240 vs 310 wounded"
lac doc link 16aee574 e75e0404 supersedes  "corps return is the later count"
```

Both documents stay. The disagreement is counted in the inventory and is
searchable. Surfacing conflict beats silently resolving it — the same principle
as a DISPUTED attestation.

Relations: `duplicate_of`, `version_of`, `supersedes`, `cites`, `translates`,
`contradicts`, `depicts_same`.

## Subjects emerge from what you hold

Not a taxonomy handed down before anyone has seen the material:

```bash
lac doc subject 8c42ce9e "John Frost" person
lac doc subject 16aee574 "Oosterbeek" place
lac doc subjects
#  Operation Market Garden | topic  | 3 docs
#  John Frost              | person | 2 docs
#  Oosterbeek              | place  | 2 docs
```

Kinds are `person`, `place`, `unit`, `event`, `topic`, `date` — and a subject
carries `aka` for alternate spellings and transliterations, which is what
makes a name searchable across sources that spell it differently.

## Extraction is pluggable and honest

`extractors/auto` handles text, PDF (`pdftotext` or `mutool`), images
(`tesseract`), and `.docx`. If the tool for a format is not installed it emits
**nothing** rather than an empty body, and `lac doc extract` reports the
document as still unread. A scan with no OCR available is not an error — it is a
document waiting for a tool you have not installed.

Extracted text lives in its own table, so re-extracting with a better OCR later
never risks the original bytes.

## Inventory: the question people actually ask

```
documents         | 5      duplicate_uploads | 2
contributions     | 7      unread            | 0
sources           | 4      unclassified      | 1
searchable        | 5      contradictions    | 1
```

`unread` and `unclassified` are the useful numbers. They are the parts of the
collection nobody has looked at — the gap between *having* material and
*knowing* it.

## Why Postgres full-text and not Solr

Postgres FTS handles hundreds of thousands of documents on a small box, ranks
title above body, supports quoted phrases and `OR` through
`websearch_to_tsquery`, and returns highlighted snippets. It is already running.

Adding Solr or Elasticsearch means a second datastore to run, back up and keep
in sync — for a club with 40,000 scans that is a bad trade. If you genuinely
outgrow it, `lac_doc_text` is the export point: everything a search engine
needs is already in one table.

## How this connects to the rest

The library and the queue are the same substrate:

- A document hash is an **artefact hash** — so a result can be attested as
  derived from specific documents, and `lac attest lineage` walks back to them.
- `lac doc list --unread` is a backlog. Turn it into work: `ctask add research
  "read and classify the Kew batch"`.
- A reconciliation policy can watch the collection — *"no document goes
  unclassified for more than 30 days"* — and raise work only when it drifts.
