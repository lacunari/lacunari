# Integrating with systems you already run

Small scripts that wire Lacunari to a system you already run. They are examples
as much as tools — each is a few lines around `lac ingest` or `lac hook`.

| Connector | Direction | What it does |
|---|---|---|
| `github-issues` | in | mirrors issues into the queue; closing upstream closes the task |
| `slack-notify` | out | registers a Slack hook and sends a test message |

## In: anything that can produce JSON

```bash
gh issue list --repo acme/api --json number,title,body,url,state \
  | lac ingest --source github --map gh --lane backend

curl -s "$JIRA/rest/api/2/search?jql=..." \
  | python3 -c 'import json,sys; print(json.dumps(json.load(sys.stdin)["issues"]))' \
  | lac ingest --source jira --map jira

lac ingest --source pagerduty --id "$INCIDENT_ID" --title "$SUMMARY" --lane ops
```

Built-in mappings: `gh`/`github`, `jira`, `linear`, and `generic` (which reads
`id`/`title`/`detail`/`url`/`state` under several common spellings). Anything
else: reshape it with three lines of `python3 -c` and use `generic`.

**Ingest is idempotent**, keyed on `(source, external_id)`. Re-running a sync,
receiving the same webhook twice, or having two receivers both deliver produces
one task. That is what makes it safe to put on a timer *and* on a webhook.

**The source can close a task; it cannot reopen one.** An upstream issue marked
closed will close the task here. An upstream issue that is still open will
*not* reopen work someone here already finished — an external sync must not
undo a decision made in the fleet.

## Out: task events to anywhere

```bash
lac hook add ci https://ci.internal/lacunari \
    --events task.done,task.blocked --secret "$SIGNING_KEY"
lac hook add slack "$SLACK_URL" --template slack --lanes ops,deploy
lac hook test ci
*/2 * * * *  lac hook drain
```

Events: `task.created`, `task.claimed`, `task.blocked`, `task.done`,
`task.reassigned`. Filter by event and by lane.

Delivery is an **outbox**: a transition writes a row and returns; the drain
sends it. A slow endpoint cannot hold up a claim, a broken one delays rather
than loses, and a delivery that exhausts its retries is *kept* so you can see it
in `lac hook pending` and re-queue it with `lac hook retry`.

### Verifying a signature

With `--secret`, each request carries `X-Lacunari-Signature: sha256=<hmac>` over the
exact body. In your receiver:

```python
import hmac, hashlib
expected = "sha256=" + hmac.new(SECRET.encode(), raw_body, hashlib.sha256).hexdigest()
if not hmac.compare_digest(expected, request.headers["X-Lacunari-Signature"]):
    abort(401)
```

Compare the raw bytes, before any JSON parsing — re-serialising changes them.

## Writing your own

An inbound connector is a pipeline: fetch → reshape to JSON → `lac ingest`.
An outbound one is a `lac hook add`. There is no plugin API to learn, and
nothing here needs to know it is talking to a fleet.
