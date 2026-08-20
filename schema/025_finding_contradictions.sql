-- Lacunari — finding contradictions. Apply after 024_validated_attestations.sql.
--
-- ── Why this exists ──────────────────────────────────────────────────────────
-- Two agents reached opposite conclusions on the same question. Both were
-- partly right — a duty split three ways, one side saw two of the three. It
-- took a third agent and hours to notice, because nothing surfaced the
-- disagreement: it just sat as two rows in lac_findings that happened to
-- disagree, legible only to someone reading every finding in order and
-- holding both in their head at once.
--
-- contradicts_id is deliberately narrow, matching how 016_locks.sql scoped
-- itself: it does not try to resolve anything, judge which finding is right,
-- or block work. It just makes "these two disagree" a fact the database
-- holds instead of one a human has to notice by chance.
--
-- ── Resolution reuses `confidence`, on purpose ────────────────────────────────
-- No new "resolved" flag. lac_findings.confidence already has 'refuted' —
-- mark either side refuted (same `lac goal finding ... --confidence refuted`
-- path that already exists) and lac_v_goal_contradictions stops listing the
-- pair on its own. A separate resolved column is a second thing that can say
-- something the confidence column disagrees with.

SET client_min_messages = warning;

BEGIN;

ALTER TABLE lac_findings ADD COLUMN IF NOT EXISTS contradicts_id bigint REFERENCES lac_findings(id) ON DELETE SET NULL;
CREATE INDEX IF NOT EXISTS lac_findings_contradicts_idx ON lac_findings (contradicts_id) WHERE contradicts_id IS NOT NULL;

-- Same view as 017_forks.sql, one column appended at the end.
CREATE OR REPLACE VIEW lac_v_goal_knowledge AS
SELECT g.id                AS goal_id,
       f.id                AS finding_id,
       f.summary,
       f.detail,
       f.confidence,
       f.by_whom,
       f.at,
       (f.goal_id <> g.id) AS inherited,
       l.depth             AS from_generations_back,
       f.contradicts_id
FROM lac_goals g
CROSS JOIN LATERAL lac_goal_lineage(g.id) l
JOIN lac_findings f ON f.goal_id = l.id;

COMMENT ON VIEW lac_v_goal_knowledge IS
  'Findings a goal can see: its own, plus everything its ancestors established.';

-- Unresolved pairs only: once either side is marked refuted, the pair drops
-- out here on its own — nothing to remember to unset.
CREATE OR REPLACE VIEW lac_v_goal_contradictions AS
SELECT a.goal_id,
       a.id            AS finding_id,
       a.summary       AS finding,
       a.confidence    AS finding_confidence,
       a.by_whom       AS finding_by,
       b.id            AS contradicts_id,
       b.summary       AS contradicts,
       b.confidence    AS contradicts_confidence,
       b.by_whom       AS contradicts_by
FROM lac_findings a
JOIN lac_findings b ON b.id = a.contradicts_id
WHERE a.confidence <> 'refuted' AND b.confidence <> 'refuted';

COMMENT ON VIEW lac_v_goal_contradictions IS
  'Findings that disagree and neither side has been refuted yet — something needing a decision, not a message to notice by chance.';

DO $g$
BEGIN
  IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'lac_member') THEN
    EXECUTE 'GRANT SELECT ON lac_v_goal_contradictions TO lac_member';
  END IF;
  IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'lac') THEN
    EXECUTE 'GRANT SELECT ON lac_v_goal_contradictions TO lac';
  END IF;
END
$g$;

COMMIT;
