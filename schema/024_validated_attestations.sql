-- Lacunari — validated attestations. Apply after 023_bus_findings.sql.
--
-- ── Why this exists ──────────────────────────────────────────────────────────
-- kind='exact' means "run METHOD again from scratch and the same bytes come
-- out" — right for a deterministic computation, wrong for a PATCH. You do not
-- re-derive a patch; you APPLY it and check that what it claims (tests pass,
-- the build is clean) is still true. Without a first-class place for that, "the
-- fix works" had nowhere to live but a handover note in prose — and a scratch
-- object a concurrent build overwrote very nearly took the finding down with
-- it, saved only by that note.
--
-- kind='validated' keeps everything else about an attestation unchanged — the
-- artifact IS the patch, hashed and pinned exactly like any other attested
-- output — but `lac verify` treats METHOD differently for it: instead of
-- re-running METHOD and comparing fresh output bytes to the stored hash, it
-- writes the STORED artifact out, runs METHOD against it, and checks the exit
-- code. See bin/lac-attest --validate and bin/lac-verify.

SET client_min_messages = warning;

BEGIN;

ALTER TABLE lac_attestations DROP CONSTRAINT IF EXISTS lac_attestations_kind;
ALTER TABLE lac_attestations ADD CONSTRAINT lac_attestations_kind
  CHECK (kind IN ('exact','recorded','validated'));

-- Same shape as 007_provenance.sql's view — only the `standing` CASE's
-- kind = 'exact' branch changes, to also cover 'validated'. No column added,
-- removed or reordered.
CREATE OR REPLACE VIEW lac_v_provenance AS
SELECT
  a.id,
  a.task_id,
  t.title              AS task_title,
  a.agent,
  a.claim,
  a.kind,
  a.output_hash,
  left(a.output_hash, 12) AS short_hash,
  ar.size_bytes,
  ar.media_type,
  a.input_hashes,
  a.method,
  a.at,
  (a.signature IS NOT NULL)                                   AS signed,
  count(v.id)                                                 AS checks,
  count(v.id) FILTER (WHERE v.verdict = 'reproduced')         AS reproduced,
  count(v.id) FILTER (WHERE v.verdict = 'differs')            AS differs,
  count(DISTINCT v.verifier) FILTER (WHERE v.verdict = 'reproduced') AS independent_confirmations,
  CASE
    WHEN count(v.id) FILTER (WHERE v.verdict = 'differs') > 0 THEN 'DISPUTED'
    WHEN count(DISTINCT v.verifier) FILTER (WHERE v.verdict = 'reproduced') >= 2 THEN 'confirmed'
    WHEN count(v.id) FILTER (WHERE v.verdict = 'reproduced') > 0 THEN 'checked once'
    WHEN a.kind IN ('exact','validated') THEN 'unchecked (re-derivable)'
    ELSE 'unchecked (recorded only)'
  END                                                         AS standing
FROM lac_attestations a
LEFT JOIN lac_artifacts ar ON ar.hash = a.output_hash
LEFT JOIN lac_tasks t      ON t.id = a.task_id
LEFT JOIN lac_verifications v ON v.attestation_id = a.id
GROUP BY a.id, a.task_id, t.title, a.agent, a.claim, a.kind, a.output_hash,
         ar.size_bytes, ar.media_type, a.input_hashes, a.method, a.at, a.signature;

COMMENT ON VIEW lac_v_provenance IS
  'Every recorded result, how it was produced, and how many peers have re-derived it.';

COMMIT;
