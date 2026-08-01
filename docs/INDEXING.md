# Indexing everything

The library (`docs/LIBRARY.md`) holds documents and their text. That is enough to
find things that *mention* Arnhem. It is not enough to answer:

- which photographs were taken within 5 km of that bridge?
- which source files define `lac_claimable`, and which import it?
- what did we ingest that has no date on it at all?
- which PDFs came out of the same scanner in the same week?

Those are questions about **structure**, and the answers are already inside the
files: EXIF in a photograph, symbols and imports in a source file, keys in a
JSON document, the producer string in a PDF. Pull them out and a pile of files
becomes a collection you can interrogate.

This is the same machinery whether the collection is a research club's scans or
your own codebase. A repository is just a corpus that happens to compile.

## The shape of it

Every extracted fact is a **facet**: a `(document, key, value)` triple.

```
exif.camera_make   Leica
exif.gps_lat       51.9797
code.language      python
code.symbol        claim_task
code.import        hashlib
code.lines         463
pdf.producer       Canon DR-6030C
```

A document may carry many values for one key — several symbols, several authors,
several imports — so the value is part of the primary key, not a column to be
overwritten.

### Typed on write

Each facet keeps its value three ways: as text, and — when it parses — as a
number and as a timestamp. That is what makes

```sql
WHERE key = 'exif.taken_at' AND value_ts BETWEEN '1943-01-01' AND '1945-12-31'
WHERE key = 'code.lines'    AND value_num > 500
```

an index scan rather than a per-row cast that throws on the first value that
does not parse.

`jsonb` was the alternative. It is tidier to write and worse to query: range
predicates over `jsonb` need a cast per row, and one malformed value poisons the
whole query. Facets are read far more often than they are written, so the
parsing happens once, in a trigger, on the way in.

Dates are only attempted when the value *looks* like a date. Without that guard
the integer facet `12` becomes a spurious point in time and every `code.lines`
row lands in the year 12 AD.

## Using it

```bash
lac doc index .  --source my-repo     # catalogue a tree
lac doc extract                       # pull text and facets out of everything
lac doc facets                        # what kinds of thing do we now know?
```

Then ask questions:

```bash
lac doc symbol lac_claimable        # where is it defined, who imports it
lac doc find code.language=python
lac doc find code.lines ">" 500
lac doc find exif.taken_at ">" 1943-01-01
lac doc near 51.9797 5.9110 5         # within 5 km
lac doc gaps                          # what is still unread, undated, unclassified
```

`lac doc index` skips what nobody wants catalogued — `.git`, `node_modules`,
`__pycache__`, `dist`, build output — and files over `LAC_INDEX_MAX_MB` (20 by
default). Without those exclusions you index forty thousand vendored files and
learn nothing about your own.

## Geography without PostGIS

`lac_v_geo` is every document that knows where it was made, and `lac_km()` is
a great-circle distance in kilometres. Both are plain SQL, because most small
deployments will never install PostGIS and "within 5 km of the bridge" should not
require it. If you *do* have PostGIS, the facets are ordinary numerics and you
can build geometry from them.

EXIF stores coordinates as degrees/minutes/seconds plus a hemisphere letter. The
extractor converts to signed decimal degrees on the way in, for the same reason
dates are parsed on the way in.

## The gaps are the point

`lac doc gaps` reports what the collection is **missing**: documents with no
metadata at all, no date, no text, images with no EXIF, images with no OCR,
anything unclassified.

For a research group that is the to-do list — and it converts directly into work,
because the task queue is in the same database:

```bash
ctask add research "classify the 12 unclassified scans" "see lac doc gaps" 3
```

For a codebase it is a coverage report of a different kind: which files nothing
has ever read.

## Extractors

An extractor is any program that takes a file and writes facts. The contract is
deliberately small so that adding one needs no knowledge of the schema:

| | |
|---|---|
| `$1` | path to the file |
| `$2` | media type |
| stdout | plain text, indexed for full-text search |
| `$LAC_META_FILE` | `key<TAB>value` lines, one per facet |
| exit status | ignored — a file with no metadata is not an error |

`extractors/auto` dispatches on the filename extension first and the media type
second. Extension first matters: the pipeline hands extractors a `mktemp` copy,
and a temp file has no extension, so anything that sniffs only the path sees
`unknown` for every file. That bug made an entire self-index come out with no
languages at all.

Shipped: `code`, `exif`, `pdfmeta`, `text`.

### Debugging silence

Extractors are silent by design — one unreadable file must not fail a scan of
fifty thousand. That makes "nothing came out" very hard to diagnose from
outside, so set:

```bash
LAC_EXTRACT_DEBUG=1 ./extractors/exif photo.jpg image/jpeg
```

and the extractor will say which tool it chose, or why it gave up.

### A macOS trap worth knowing

`extractors/exif` prefers `exiftool`, then Pillow. It does not simply run
`python3`: it probes for an interpreter that can actually `import PIL`, and on
macOS it also tries `arch -arm64` and `arch -x86_64`.

The reason is unpleasant. `/usr/bin/python3` is a universal shim whose child
architecture follows the calling process, so the same path can be arm64 from
your shell and x86_64 from a script — and a wheel built for one will not load
under the other. "python3 exists" and "python3 can import Pillow" are different
claims. Probing for the capability rather than the binary is the only version
that holds up under Rosetta, and `uname -m` cannot be trusted to break the tie
because it reports the *translated* ABI.

If neither exiftool nor a working Pillow is present, photographs are catalogued
with their bytes and text and simply have no EXIF facets. `lac doc gaps` will
tell you so, under `images_without_exif`.
