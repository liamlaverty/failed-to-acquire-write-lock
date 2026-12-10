#!/usr/bin/env bash
# Scenario 3: "Sort children" of a large folder holds the content read lock while the alias cache reloads (no custom runtime code).
#   ./run.sh                  the issue run: editor A sorts the news folder's children by name while editor B saves elsewhere
#   ./run.sh control          the control:   editor B saves the same page with no sort running
#   INSTANCES=2 ./run.sh      a second server (site2) on the same database: after A's sort on site1 has returned,
#                             B keeps saving on site1; site2 reloads its caches when it processes the cache instruction
#   WRITE_TIMEOUT=20 ./run.sh the write-lock timeout in seconds (Umbraco's default is 5)
# Each run starts from a clean database and writes results/<timestamp>-<mode>/report.md, with screenshots.
# SEED_PAGES (default 3000) sets the number of children; DEMO_PROPERTIES (default 32) the properties per page.
# On a fast native SQL Server, try more pages.
# Set KEEP=1 to leave the containers running afterwards.
set -euo pipefail
cd "$(dirname "$0")"
MODE="${1:-issue}"; case "$MODE" in issue|control) ;; *) echo "usage: ./run.sh [control]"; exit 2;; esac
INSTANCES="${INSTANCES:-1}"; case "$INSTANCES" in 1|2) ;; *) echo "INSTANCES must be 1 or 2"; exit 2;; esac
WRITE_TIMEOUT="${WRITE_TIMEOUT:-5}"
export WRITE_LOCK_TIMEOUT="$(printf '%02d:%02d:%02d' $((WRITE_TIMEOUT/3600)) $((WRITE_TIMEOUT%3600/60)) $((WRITE_TIMEOUT%60)))"

# DEMO-ONLY accounts and passwords, for this local demonstration. NEVER use them, or this pattern, anywhere else.
# (The SQL Server "sa" password must mix upper case, lower case, digits and symbols, hence the shape.)
export SA_PASSWORD='DEMO_ONLY_Password_1!'
export ADMIN_EMAIL='demo-look-kit-write-lock-editor-a@etive-mor.com'
export ADMIN_PASSWORD='DEMO_ONLY_Password_1!'
export EDITOR_B_EMAIL='demo-look-kit-write-lock-editor-b@etive-mor.com'
export EDITOR_B_PASSWORD='DEMO_ONLY_Password_1!'
export READER_C_EMAIL='demo-look-kit-write-lock-reader-c@etive-mor.com'
export READER_C_PASSWORD='DEMO_ONLY_Password_1!'
rm -f .env
export SEED_PAGES="${SEED_PAGES:-3000}"
export DEMO_PROPERTIES="${DEMO_PROPERTIES:-32}"
TAG="$MODE"; [ "$INSTANCES" = 2 ] && TAG="${TAG}-2servers"; [ "$WRITE_TIMEOUT" != 5 ] && TAG="${TAG}-timeout${WRITE_TIMEOUT}s"
export RESULTS_DIR="./results/$(date +%Y%m%d-%H%M%S)-${TAG}"
mkdir -p "$RESULTS_DIR"; chmod 777 "$RESULTS_DIR"
DC="docker compose --profile runner --profile lb"
say() { echo "== $(date +%H:%M:%S) $*"; }
sql() { docker compose exec -T -e SQLCMDPASSWORD="$SA_PASSWORD" sql /opt/mssql-tools18/bin/sqlcmd -S localhost -U sa -C -l 10 -h -1 -W "$@"; }
# Every session holding or waiting for the umbracoLock row -333: its server (host), lock mode, transaction age and last statement.
LOCKS="SET NOCOUNT ON; SELECT CONCAT('host=',s.host_name,' session=',s.session_id,' status=',s.status,' open_tran=',s.open_transaction_count,
 ' tran_age_ms=',DATEDIFF(MILLISECOND,at.transaction_begin_time,SYSDATETIME()),' lock_on_-333=',l.request_mode,'/',l.request_status,
 ' waiters=',(SELECT COUNT(*) FROM sys.dm_exec_requests r WHERE r.blocking_session_id=s.session_id),
 ' last=\"',LEFT(REPLACE(REPLACE(ib.event_info,CHAR(13),' '),CHAR(10),' '),90),'\"')
 FROM sys.dm_tran_locks l JOIN sys.dm_exec_sessions s ON s.session_id=l.request_session_id
 LEFT JOIN sys.dm_tran_session_transactions st ON st.session_id=s.session_id
 LEFT JOIN sys.dm_tran_active_transactions at ON at.transaction_id=st.transaction_id
 OUTER APPLY sys.dm_exec_input_buffer(s.session_id, NULL) ib
 WHERE l.resource_database_id=DB_ID('WriteLockLookKitDemo') AND l.resource_type='KEY'
 AND l.resource_associated_entity_id IN (SELECT p.hobt_id FROM WriteLockLookKitDemo.sys.partitions p WHERE p.object_id=OBJECT_ID('WriteLockLookKitDemo.dbo.umbracoLock'))"
dmv() { { echo "== $(date +%H:%M:%S) $1"; sql -d WriteLockLookKitDemo -Q "$LOCKS" || true; } >> "$RESULTS_DIR/dmv.txt"; }
runner() { $DC run --rm -e STEP="$1" runner | grep -E '^\[|FAILED' || true; }
site_ready() { docker compose exec -T "$1" curl -s http://localhost:8080/umbraco/management/api/v1/server/status | grep -q '"Run"'; }

say "clean start (mode: $MODE, servers: $INSTANCES, write timeout: ${WRITE_TIMEOUT} s, pages: $SEED_PAGES, properties per page: $DEMO_PROPERTIES)"
$DC down -v --remove-orphans >/dev/null 2>&1 || true
say "building images (first run: several minutes)"
$DC build -q
docker compose up -d sql >/dev/null
say "waiting for SQL Server"
for i in $(seq 1 60); do sql -Q "SELECT 1" >/dev/null 2>&1 && break; sleep 5; done
sql -Q "IF DB_ID('WriteLockLookKitDemo') IS NULL CREATE DATABASE WriteLockLookKitDemo" >/dev/null
docker compose up -d site >/dev/null
say "waiting for the site to install and seed $SEED_PAGES pages (this can take 10 minutes or more under emulation)"
for i in $(seq 1 600); do
  docker compose exec -T site sh -c 'cat umbraco/Logs/UmbracoTraceLog.*.json 2>/dev/null' | grep -q 'WriteLockLookKit: seeded' && break
  sleep 5
done
site_ready site || { echo "site did not start"; exit 1; }
if [ "$INSTANCES" = 2 ]; then
  say "starting a second server (site2) on the same database"
  docker compose --profile lb up -d site2 >/dev/null
  for i in $(seq 1 120); do site_ready site2 && break; sleep 5; done
  site_ready site2 || { echo "site2 did not start"; exit 1; }
  sleep 15   # let both servers register and complete a sync
  { echo "== registered servers (umbracoServer)"; sql -d WriteLockLookKitDemo -Q "SET NOCOUNT ON; SELECT CONCAT(computerName,' active=',isActive,' schedulingPublisher=',isSchedulingPublisher) FROM umbracoServer" || true; } >> "$RESULTS_DIR/dmv.txt"
fi

STEP=sort; [ "$INSTANCES" = 2 ] && STEP=sort-lb
if [ "$MODE" = issue ]; then
  say "editor A sorts the children of \"WriteLockLookKit News\" by name; editor B saves an unrelated page"
  dmv "before"
  # Sample the lock about once a second from the moment A confirms the sort until the runner has finished.
  ( for i in $(seq 1 480); do [ -e "$RESULTS_DIR/a-saved" ] && break; sleep 0.5; done
    for i in $(seq 1 240); do [ -e "$RESULTS_DIR/runner-done" ] && break; dmv "during the sort (sample $i)"; sleep 0.5; done ) &
  runner "$STEP"; touch "$RESULTS_DIR/runner-done"; wait
else
  say "editor B saves the same page with no sort running"
  dmv "before"
  runner control
fi
dmv "at the end"

for s in site $([ "$INSTANCES" = 2 ] && echo site2); do
  docker compose exec -T "$s" sh -c 'cat umbraco/Logs/UmbracoTraceLog.*.json' \
    | grep -oE '(Failed to acquire write lock for id: -333\.|Lock request time out period exceeded)' | sed "s/^/$s: /" >> "$RESULTS_DIR/site-errors.txt" || true
done
touch "$RESULTS_DIR/site-errors.txt"

status() { grep "\"label\":\"$1\"" "$RESULTS_DIR/steps.jsonl" | grep -oE '"saveStatus":[0-9]+' | cut -d: -f2 || true; }
count() { grep "\"label\":\"$1" "$RESULTS_DIR/steps.jsonl" | grep -c "$2" || true; }
longest() { grep "\"label\":\"$1" "$RESULTS_DIR/steps.jsonl" | grep -oE '"elapsedMs":[0-9]+' | cut -d: -f2 | sort -n | tail -1 || true; }
if [ "$MODE" = issue ] && [ "$STEP" = sort ]; then
  FAILED=$(count during-sort- '"saveStatus":500'); TRIES=$(count during-sort- '"saveStatus"'); AFTER=$(status after-sort); LONGEST=$(longest during-sort-)
  S_BLOCKING=$(grep -E 'lock_on_-333=S/GRANT waiters=[1-9]' "$RESULTS_DIR/dmv.txt" | head -1 || true)
  if [ "$WRITE_TIMEOUT" != 5 ]; then
    VERDICT="WRITE TIMEOUT ${WRITE_TIMEOUT} s: $FAILED of editor B's $TRIES saves during the sort failed; the longest save took ${LONGEST:-?} ms; S holder with waiters seen: $([ -n "$S_BLOCKING" ] && echo yes || echo no). Readers: see below."
  elif [ "${FAILED:-0}" -gt 0 ] && grep -q -- '-333' "$RESULTS_DIR/site-errors.txt" && [ -n "$S_BLOCKING" ] && [ "$AFTER" = 200 ]; then
    VERDICT="REPRODUCED: while \"Sort children\" ran, $FAILED of editor B's $TRIES saves failed with \"Failed to acquire write lock for id: -333\", blocked by a session holding the READ lock (S) on -333; after the sort, B's save succeeded."
  else VERDICT="NOT REPRODUCED in this run (failed saves during the sort: ${FAILED:-0} of ${TRIES:-0}; S holder with waiters seen: $([ -n "$S_BLOCKING" ] && echo yes || echo no); after: ${AFTER:-?}). On faster hardware, raise SEED_PAGES."; fi
elif [ "$MODE" = issue ]; then
  FAILED=$(count after-sort- '"saveStatus":500'); TRIES=$(count after-sort- '"saveStatus"'); LONGEST=$(longest after-sort-)
  S2=$(grep -E '^host=site2 .*lock_on_-333=S/GRANT waiters=[1-9]' "$RESULTS_DIR/dmv.txt" | head -1 || true)
  if [ "${FAILED:-0}" -gt 0 ] && grep -q -- 'site: Failed to acquire write lock for id: -333' "$RESULTS_DIR/site-errors.txt" && [ -n "$S2" ]; then
    VERDICT="REPRODUCED ON A SECOND SERVER: after A's sort on site1 had returned, $FAILED of editor B's $TRIES saves on site1 failed with \"Failed to acquire write lock for id: -333\", blocked by site2 (where nobody did anything) holding the READ lock (S) on -333 while it processed the cache instruction."
  else VERDICT="NOT REPRODUCED ON A SECOND SERVER in this run (failed saves after the sort: ${FAILED:-0} of ${TRIES:-0}; longest ${LONGEST:-?} ms; site2 seen holding S with waiters: $([ -n "$S2" ] && echo yes || echo no))."; fi
else
  C=$(status no-sort-running)
  if [ "$C" = 200 ]; then VERDICT="CONTROL OK: with no sort running, editor B's save succeeded."; else VERDICT="CONTROL UNEXPECTED (${C:-?})."; fi
fi
rm -f "$RESULTS_DIR/runner-done"

{ echo "# Scenario 3: sort children ($TAG)"; echo; echo "**$VERDICT**"; echo
  echo "- Seeded child pages: $SEED_PAGES, with $DEMO_PROPERTIES properties each. Servers: $INSTANCES. Write-lock timeout: ${WRITE_TIMEOUT} s. Run at $(date -u +%Y-%m-%dT%H:%M:%SZ)."; echo
  echo "## Saves and actions (from the browser)"; echo; echo '```'; cat "$RESULTS_DIR/steps.jsonl"; echo '```'; echo
  if [ -e "$RESULTS_DIR/readers.md" ]; then
    echo "## Readers during the sort"; echo
    echo "Reader C (a second back-office session) and anonymous public requests (Delivery API), from probes.jsonl."; echo
    cat "$RESULTS_DIR/readers.md"; echo
  fi
  echo "## Who held the content lock (SQL Server DMVs)"; echo; echo '```'; cat "$RESULTS_DIR/dmv.txt"; echo '```'; echo
  echo "## Errors in the sites' logs"; echo; echo '```'; sort "$RESULTS_DIR/site-errors.txt" | uniq -c; echo '```'; echo
  echo "## Screenshots"; echo
  for f in "$RESULTS_DIR"/*.png; do [ -e "$f" ] && echo "![$(basename "$f")]($(basename "$f"))"; done
} > "$RESULTS_DIR/report.md"

say "$VERDICT"
echo "Report: $RESULTS_DIR/report.md"
[ "${KEEP:-0}" = 1 ] || { $DC down -v >/dev/null 2>&1; say "containers removed (KEEP=1 to keep them)"; }
