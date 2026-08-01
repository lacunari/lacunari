# Lacunari Verification Standard

Every role inherits this standard. Verification proves a change works in production via the path production actually uses — never a side-channel or a private build path. This standard exists because real agents failed today by testing the wrong artifact, running the wrong code, checking the wrong consumers, and misreading metrics.

## The Rule: Verify Production Behavior, Not Your Own Artifact

Never verify your own artifact. Verify the behavior in production, via the path production actually uses.

### The Four Failure Modes (Real Incidents)

#### 1. Grepping for your own text (False positive)

An agent fixed CSS by adding a style rule, then verified by grepping the built HTML for their exact string. The grep PASSED — the string was there. The site rendered broken because the template variable never interpolated (literal ${t.ink} showed as CSS). The agent had proven only that their edit existed in the source, not that it compiled correctly.

**The test:** If your verification would pass on a broken build, it is not verification.

**How to verify:** Fetch the rendered HTML from the live/staging server. Inspect computed styles in a browser. Did the CSS actually apply? Take a screenshot.

---

#### 2. Testing a path production never runs (False negative)

An agent added a daily cap to engine.py, then reported success by running the command manually and watching it refuse to run twice. But in production, the wrapper is called (racket.py or expat_gen.py), not engine.py directly. The agent had proven a command nobody calls refuses to run.

**The test:** Read the cron/entrypoint. Run what IT runs, not a variant.

**How to verify:** 
- Cron job: grep /etc/cron.d and run exactly that command.
- Entrypoint: read docker-compose.yml or systemd configs. Run exactly that.
- Consumer: grep for all call sites. Test each one.

---

#### 3. Changing a producer without checking all consumers (Silent data loss)

An agent renamed a JSON key from created_at to modified_at and reported success (tests pass, code looks right). Eleven Astro templates still read created_at. The change would have erased every date on three sites and broken RSS and schema.org fields. The agent never checked consumers.

**The test:** Before changing anything, grep every consumer. State all affected places. Show you checked them.

**How to verify:**
- Changed a function? Grep callers. Test them.
- Changed a JSON key or database column? Grep readers. Test them.
- Changed a filename? Grep references.
- Changed an API field? Check all client code.

---

#### 4. Reading a metric without understanding it (Misdiagnosis)

The CTO saw 38 rows with today's timestamp and escalated: "INCIDENT: 38 spam articles." The number was real, but the column re-stamps on every refresh — only 7 rows were new. A second metric returned indexed:0 and looked broken; that field is deprecated and always returns 0.

**The test:** State what a field measures. Verify against a baseline or manual ground truth.

**How to verify:**
- New metric? Check schema/docs. Query a known baseline (e.g., "yesterday should be N rows; am I getting N?").
- Surprising number? Spot-check manually. Do the aggregates add up?

---

## The Positive Standard

Verification is ACTION — routine, non-destructive, evidence over assumption. Every role has this as DoD.

### Four Commitments

#### 1. Go look at the artifact a human would use.

- **Page/UI?** Fetch and open it in a browser. Screenshot. Click. Read it.
- **API?** Call it with curl. Right data? Right schema?
- **Job?** Trigger it, check logs, confirm side effects (rows, emails, files).
- **Data?** Query directly. Rows there? Right values? Check both producer and consumers.

Do not assume it works because code looks right.

#### 2. A green check that cannot fail is not a check.

State what result would have proven you WRONG. Show you ran that.

- "Endpoint returns 200" — did you test bad input? Invalid auth? Timeout?
- "Tests pass" — did you run the tests exercising your change? Add new tests?
- "CSS compiles" — did you inspect in a real browser or just check exit code?

Include a negative case: "limit=-1 returns 400 (correct); limit=1000000 returns 400 (correct); limit=10 returns 10 rows (correct)."

State the falsifiable prediction. Run it. Show evidence.

#### 3. HTTP 200 does not equal correct.

Every failure today returned 200: broken CSS, 288 dead links, invisible buttons, re-indexed articles, dead feeds. Liveness is not correctness.

When you see 200 or "success," ask: "did it actually DO the right thing?"

- HTML 200? Read the content or screenshot.
- API 200? Inspect JSON. Expected data? Right types?
- Job 200? Check side effects. Rows there? Email sent?

---

#### 4. Report honestly.

"I couldn't verify X" is worth more than a false "done." A wrong done costs more than the work — the bug reaches users.

If you cannot verify something, say so and why. Do not guess.

**Bonus:** Push back with evidence. If an instruction contradicts what you observed in production, say so. Compliance with a wrong instruction is not obedience, it is a bug.

---

## How This Fits Into Definition of Done

Every role's DoD includes: "Verified live — the artifact demonstrates expected behavior, observed via the path production uses, with reproducible evidence."

This standard operationalizes "verified live." Before ctask done, before commit:

1. Identify the artifact (page, API, database, job)
2. Identify the path production uses (URL, cron command, invocation, consumer code)
3. Go look at it (fetch, call, check, screenshot). Is it correct?
4. State what would prove you wrong. Did you test that? Show it failed as expected.
5. Provide evidence (command + output, screenshot, log line).

---

## Appendix: Role-Specific Guidance

### Backend Engineer

- Endpoint changed? Curl it. Real request, real response. Status, headers, JSON schema. Test error paths.
- Database schema? Query directly. Migrations applied? Rows appear?
- Job changed? Trigger it. Inspect logs. Side effects (rows, emails, files)?
- API contract? Frontend consumes it? Check consumer still works. Field names right? Types?

### Frontend Engineer

- Component/page? Open in browser. Look right? Respond to interaction? Test on target devices/browsers.
- State management? Interact as user would. State flow right? UI update?
- CSS/styling? Screenshot. Match design? Responsive mobile? Accessible contrast?
- Accessibility? Tab through with keyboard. Screen reader if applicable. Reduced motion, high contrast?

### QA Verifier

- Your entire job is verification. No shortcuts. Document test plan. Happy path, error paths, edge cases. Run against real build.

### Code Reviewer

- Cannot verify intent from code. Understand what the change is for. Hunt for where it breaks. Trace/run the path if feasible.
- Does the change affect other components? Note them. Do not assume the author checked.

### DevOps

- Deploy? Run against staging. Observe logs, metrics, app behavior. Start? Healthy? Endpoints respond?
- IaC change? Plan it, review diff, apply to test environment first. Resources come up? Tests happy?
- Incident fix? Verify behavior correct in real environment, not just logs.

---

## Commit Message Reference

Example:

  [lane:backend] Fix: cap engine.py to once-daily execution
  
  Prevents duplicate ingestion on job retries. Verified by:
  - Cron entrypoint: /home/ubuntu/cron-entry-point.sh (runs racket.py)
  - Cron test: invoked wrapper twice in 60s, second call blocked
  - Consumer check: grep found racket.py to engine.py; both paths respect cap
  - Evidence: [attach cron log or screenshot]
  
  Fixes: task #42

---

## Reference

- docs/ARCHITECTURE.md — the shared substrate
- Autonomy Charter — the governance model
- Role files — each role's specific DoD

This standard applies to every role in the registry. No exceptions.
