# Connecting two catalogues

Another group has been collecting the same period from a different angle. Both
of you want the overlap; neither wants to hand over your catalogue.

```bash
# they publish — hashes and metadata, not archives
lac peer export --with-text > /var/www/catalogue.json

# you connect
lac peer add kew https://kew.example/catalogue.json
lac peer pull kew
#   ✓ kew: 3 document(s) in their catalogue
#     2 they hold that we do not · 1 overlap
#     1 document(s) we both hold but title differently
```

## Why merging is easy here

Documents are content-addressed, so the same document has the same hash on both
servers. Merging two catalogues is a **union**, not a conflict resolution —
there is no "who wins" question about the bytes, and no identifier negotiation.
That is the whole reason this layer is small.

## The rule: a peer's catalogue is evidence, not authority

Pulling a peer **never overwrites your metadata**. Their title is recorded as
*their* title, in their row. If you both hold the same bytes under different
titles or dates, both readings are kept:

```bash
$ lac peer diff kew --conflicts

  SAME DOCUMENT, DIFFERENT READING  (neither is corrected)
  short_hash    | ours    | theirs                  | our_date | their_date
  c3728a7831b4  | aar.txt | after-action-report.txt | -        | -
```

A federation that silently normalises everyone's metadata into one row destroys
exactly what a second opinion was worth. Two catalogues disagreeing about a date
is a finding.

## Catalogue first, bytes on demand

A manifest carries hashes, metadata and — optionally — extracted text. A club on
a small box can therefore *know about and search* a 400 GB collection without
holding any of it:

```bash
$ lac peer search "radio contact divisional"
 held_by | short_hash   | title       | we_have
 kew     | f3fa79063ffc | signals.txt | no
```

Then fetch only what is worth having:

```bash
lac peer fetch kew f3fa7906
#   ✓ fetched f3fa79063ffc from kew — verified and added
```

## Fetches are verified

The bytes are hashed on arrival and compared to the hash the peer published. A
mismatch is refused and **nothing is stored**:

```
✗ the bytes do not match the hash they published.
  expected 906e2ae933465977…  got 2c027cb2442512c3…  — nothing was stored
```

This matters more in a mesh than in a single server: you are storing something a
stranger sent you under a name that asserts what it is. Content addressing makes
that checkable rather than a matter of trust.

## No new infrastructure

The manifest is JSON over HTTP(S) or a file on disk. Publish it with whatever
already serves files — nginx, S3, a GitHub raw URL, a USB stick handed over at a
meeting. **No database port is exposed and no daemon is added.** A club running
this on a small VPS does not have to become a service operator to take part.

```cron
0 4 * * *  lac peer export --with-text > /var/www/html/catalogue.json
30 4 * * * lac peer pull kew && lac peer pull imperial-war-museum
```

## What this does not do

- **No push.** You pull a peer's catalogue; nobody writes into your database.
  That is deliberate — the trust model is "read what they publish", not "let
  them into my library."
- **No automatic byte sync.** Fetching is per-document and on purpose. A group
  with 40,000 scans should not mirror another group's 400,000 by accident.
- **No global namespace.** There is no registry, no identity system, no central
  index. Two clubs who know each other exchange a URL. That is the whole
  protocol, and it is why it works without anyone's permission.
- **No transitive trust.** If kew lists a document they got from a third club,
  you see it as kew's listing. Provenance beyond one hop is something the
  attestation layer models, not this one.

## How it fits the rest

A peer document's hash is the same identifier used by the library and by
`lac attest`. So a result can be attested as derived from a document you
fetched from another club, and `lac attest lineage` walks back through it —
across servers, because the identifier was never local in the first place.
