#!/usr/bin/env bash
# tests/integrate.sh — ingest from other systems, and events back out.
set -u
REPO="${REPO:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
. "$REPO/tests/lib.sh"

DSN="$(lac_test_db lac_test_int)" || { echo "✗ could not create the test database" >&2; exit 1; }
psql "$DSN" -q -f "$REPO/schema/006_integrate.sql" >/dev/null 2>&1 || { echo "✗ integrate schema failed" >&2; exit 1; }
psql "$DSN" -q -f "$REPO/schema/views.sql" >/dev/null 2>&1 || true
export LAC_DSN="$DSN" LAC_NAME="ops"
export PATH="$REPO/bin:$REPO/tasks:$PATH"
q() { psql "$DSN" -tAqc "$1"; }

# A throwaway receiver on a free port, so a stray service cannot make this pass.
SRVDIR="$(mktemp -d)"; PORT=0
for p in $(seq 8920 8990); do
  (exec 3<>"/dev/tcp/127.0.0.1/$p") 2>/dev/null && { exec 3<&- 3>&-; continue; }
  PORT=$p; break
done
cat > "$SRVDIR/srv.py" <<PYEOF
import http.server, json
LOG = "$SRVDIR/got.log"
class H(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        n = int(self.headers.get('Content-Length', 0))
        body = self.rfile.read(n).decode()
        with open(LOG, 'a') as f:
            f.write(json.dumps({"path": self.path,
                                "sig": self.headers.get('X-Lacunari-Signature',''),
                                "body": json.loads(body)}) + "\n")
        self.send_response(500 if self.path == '/flaky' else 200)
        self.end_headers(); self.wfile.write(b'ok')
    def log_message(self, *a): pass
http.server.HTTPServer(('127.0.0.1', $PORT), H).serve_forever()
PYEOF
python3 "$SRVDIR/srv.py" >/dev/null 2>&1 &
SRVPID=$!
trap 'kill -9 "$SRVPID" 2>/dev/null; rm -rf "$SRVDIR"' EXIT
for _ in $(seq 1 20); do
  curl -s -o /dev/null -m 1 -X POST -d '{}' -H 'Content-Type: application/json' \
    "http://127.0.0.1:$PORT/ping" && break
  sleep 0.3
done

GH='[{"number":42,"title":"Rate limiting 500s","body":"repro","url":"https://gh/42","state":"OPEN","repository":{"nameWithOwner":"acme/api"}},
     {"number":43,"title":"Document the retry header","body":"","url":"https://gh/43","state":"OPEN","repository":{"nameWithOwner":"acme/api"}}]'

suite "INGEST"
ok "ingest a github list" bash -c "printf '%s' '$GH' | lac ingest --source github --map gh --lane backend"
eq "two tasks created" "2" "$(q "SELECT count(*) FROM lac_tasks WHERE source='github';")"
eq "keyed on repo#number" "acme/api#42" "$(q "SELECT external_id FROM lac_tasks WHERE title LIKE 'Rate limiting%';")"
eq "the url is kept"  "https://gh/42" "$(q "SELECT external_url FROM lac_tasks WHERE external_id='acme/api#42';")"
eq "lane honoured"    "backend" "$(q "SELECT lane_tag FROM lac_tasks WHERE external_id='acme/api#42';")"

# The property that makes it safe on a timer AND on a webhook.
printf '%s' "$GH" | lac ingest --source github --map gh --lane backend >/dev/null
printf '%s' "$GH" | lac ingest --source github --map gh --lane backend >/dev/null
eq "re-ingesting never duplicates" "2" "$(q "SELECT count(*) FROM lac_tasks WHERE source='github';")"
contains "and reports them as updates" "0 new, 2 updated" \
  "$(printf '%s' "$GH" | lac ingest --source github --map gh --lane backend)"

# Upstream owns closure; it does not own reopening.
printf '%s' '[{"number":42,"title":"Rate limiting 500s","url":"https://gh/42","state":"CLOSED","repository":{"nameWithOwner":"acme/api"}}]' \
  | lac ingest --source github --map gh >/dev/null
eq "closing upstream closes the task" "done" "$(q "SELECT state FROM lac_tasks WHERE external_id='acme/api#42';")"
ctask claim "$(q "SELECT id FROM lac_tasks WHERE external_id='acme/api#43';")" >/dev/null
ctask "done" "$(q "SELECT id FROM lac_tasks WHERE external_id='acme/api#43';")" "finished here" >/dev/null
printf '%s' '[{"number":43,"title":"Document the retry header","url":"https://gh/43","state":"OPEN","repository":{"nameWithOwner":"acme/api"}}]' \
  | lac ingest --source github --map gh >/dev/null
eq "upstream cannot reopen finished work" "done" "$(q "SELECT state FROM lac_tasks WHERE external_id='acme/api#43';")"
eq "and the local result survives" "finished here" "$(q "SELECT result FROM lac_tasks WHERE external_id='acme/api#43';")"

ok "jira shape" bash -c "echo '{\"key\":\"OPS-77\",\"fields\":{\"summary\":\"Renew cert\",\"status\":{\"name\":\"To Do\"}}}' | lac ingest --source jira --map jira"
eq "jira key used"  "OPS-77" "$(q "SELECT external_id FROM lac_tasks WHERE source='jira';")"
ok "linear shape" bash -c "echo '{\"identifier\":\"ENG-12\",\"title\":\"Flaky test\",\"state\":{\"type\":\"started\"}}' | lac ingest --source linear --map linear"
ok "generic shape" bash -c "echo '{\"id\":\"pd-1\",\"title\":\"disk full\",\"priority\":1}' | lac ingest --source pd --lane ops"
eq "generic priority honoured" "1" "$(q "SELECT priority FROM lac_tasks WHERE source='pd';")"
ok "one-off form" lac ingest --source manual --id m-1 --title "typed in by hand"
deny "an item with no id is refused"    bash -c "echo '{\"title\":\"no id\"}' | lac ingest --source x"
deny "an item with no title is refused" bash -c "echo '{\"id\":\"1\"}' | lac ingest --source x"
deny "ingest needs a source"            bash -c "echo '{\"id\":\"1\",\"title\":\"t\"}' | lac ingest"
contains "dry run changes nothing" "dry run" \
  "$(printf '%s' '[{"id":"z-1","title":"never stored"}]' | lac ingest --source z --dry-run)"
eq "really nothing" "0" "$(q "SELECT count(*) FROM lac_tasks WHERE source='z';")"
ok "ndjson works" bash -c "printf '%s\n%s\n' '{\"id\":\"n1\",\"title\":\"one\"}' '{\"id\":\"n2\",\"title\":\"two\"}' | lac ingest --source nd"
eq "both ingested" "2" "$(q "SELECT count(*) FROM lac_tasks WHERE source='nd';")"

suite "OUTBOUND HOOKS"
q "DELETE FROM lac_hook_deliveries; DELETE FROM lac_hooks;" >/dev/null
rm -f "$SRVDIR/got.log"
ok "register a signed hook" lac hook add ci "http://127.0.0.1:$PORT/events" --events task.blocked --secret s3cret
ok "register a slack hook"  lac hook add chat "http://127.0.0.1:$PORT/slack" --template slack
deny "a non-http url is refused" lac hook add bad "ftp://nope/x"
TID="$(q "INSERT INTO lac_tasks(title,lane_tag,raised_by) VALUES ('hook subject','ops','ops') RETURNING id;")"
ctask claim "$TID" >/dev/null
ctask block "$TID" "needs a credential" >/dev/null
ok "drain delivers" lac hook drain
eq "every delivery succeeded" "0" "$(q "SELECT count(*) FROM lac_hook_deliveries WHERE delivered_at IS NULL;")"
# 'ci' subscribed to task.blocked only; 'chat' to everything.
eq "event filter respected" "1" "$(q "SELECT count(*) FROM lac_hook_deliveries d JOIN lac_hooks h ON h.id=d.hook_id WHERE h.name='ci';")"
shell_ok "the receiver got a signature" "grep -q 'sha256=' '$SRVDIR/got.log'"
shell_ok "slack payload is templated"   "grep -q '\"text\"' '$SRVDIR/got.log'"
shell_ok "slack text carries the blocker" "grep -q 'needs a credential' '$SRVDIR/got.log'"
shell_ok "heartbeats are not events" \
  "before=\$(psql '$DSN' -tAqc 'SELECT count(*) FROM lac_hook_deliveries;'); \
   psql '$DSN' -qc \"UPDATE lac_tasks SET heartbeat_at=now() WHERE id=$TID;\" >/dev/null; \
   after=\$(psql '$DSN' -tAqc 'SELECT count(*) FROM lac_hook_deliveries;'); [ \"\$before\" = \"\$after\" ]"

suite "HOOK RETRY"
q "DELETE FROM lac_hook_deliveries; DELETE FROM lac_hooks;" >/dev/null
lac hook add dead "http://127.0.0.1:1/gone" >/dev/null 2>&1
q "INSERT INTO lac_tasks(title,lane_tag,raised_by) VALUES ('retry subject','ops','ops');" >/dev/null
lac hook drain >/dev/null 2>&1
eq "a failure is retained, not lost" "1" "$(q "SELECT count(*) FROM lac_hook_deliveries WHERE delivered_at IS NULL;")"
shell_ok "and backed off into the future" \
  "[ \"\$(psql '$DSN' -tAqc 'SELECT (next_try_at > now())::int FROM lac_hook_deliveries LIMIT 1;')\" = 1 ]"
contains "an immediate re-drain does nothing" "nothing to deliver" "$(lac hook drain)"
for _ in $(seq 1 9); do
  q "UPDATE lac_hook_deliveries SET next_try_at=now() WHERE delivered_at IS NULL;" >/dev/null
  lac hook drain >/dev/null 2>&1
done
contains "exhausted deliveries are visible" "gave up" "$(lac hook pending)"
eq "and still on record" "1" "$(q "SELECT count(*) FROM lac_hook_deliveries WHERE delivered_at IS NULL;")"
q "UPDATE lac_hooks SET url='http://127.0.0.1:$PORT/events' WHERE name='dead';" >/dev/null
ok "re-queue after a fix" lac hook retry
ok "and it delivers"      lac hook drain
eq "nothing left pending" "0" "$(q "SELECT count(*) FROM lac_hook_deliveries WHERE delivered_at IS NULL;")"

report
