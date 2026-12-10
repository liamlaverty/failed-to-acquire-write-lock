#!/usr/bin/env bash
# Scenario 4: saving a document type that many pages use holds the content write lock (no custom runtime code).
#   ./run.sh                  the issue run: editor A turns on "Allow vary by culture" for the page type and saves it,
#                             while editor B saves a page of another type
#   ./run.sh control          the control: editor B saves the same page with no document type save running
#   DEFERRED=1 ./run.sh       the shipped mitigation: Umbraco:CMS:Cache:ContentTypeRebuildMode = Deferred
#   WRITE_TIMEOUT=20 ./run.sh the write-lock timeout in seconds (Umbraco's default is 5)
# Each run starts from a clean database and writes results/<timestamp>-<mode>/report.md, with screenshots.
# SEED_PAGES (default 12000) sets the number of pages of the type; DEMO_PROPERTIES (default 8) the properties per page.
# Set KEEP=1 to leave the containers running afterwards.
set -euo pipefail
cd "$(dirname "$0")"
MODE="${1:-issue}"; case "$MODE" in issue|control) ;; *) echo "usage: ./run.sh [control]"; exit 2;; esac
WRITE_TIMEOUT="${WRITE_TIMEOUT:-5}"
export WRITE_LOCK_TIMEOUT="$(printf '%02d:%02d:%02d' $((WRITE_TIMEOUT/3600)) $((WRITE_TIMEOUT%3600/60)) $((WRITE_TIMEOUT%60)))"
export REBUILD_MODE=Immediate; [ "${DEFERRED:-0}" = 1 ] && REBUILD_MODE=Deferred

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
export SEED_PAGES="${SEED_PAGES:-12000}"
export DEMO_PROPERTIES="${DEMO_PROPERTIES:-8}"
TAG="$MODE"; [ "$REBUILD_MODE" = Deferred ] && TAG="${TAG}-deferred"; [ "$WRITE_TIMEOUT" != 5 ] && TAG="${TAG}-timeout${WRITE_TIMEOUT}s"
export RESULTS_DIR="./results/$(date +%Y%m%d-%H%M%S)-${TAG}"
mkdir -p "$RESULTS_DIR"; chmod 777 "$RESULTS_DIR"
DC="docker compose --profile runner"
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

say "clean start (mode: $MODE, rebuild: $REBUILD_MODE, write timeout: ${WRITE_TIMEOUT} s, pages: $SEED_PAGES, properties per page: $DEMO_PROPERTIES)"
$DC down -v --remove-orphans >/dev/null 2>&1 || true
say "building images (first run: several minutes)"
$DC build -q
docker compose up -d sql >/dev/null
say "waiting for SQL Server"
for i in $(seq 1 60); do sql -Q "SELECT 1" >/dev/null 2>&1 && break; sleep 5; done
sql -Q "IF DB_ID('WriteLockLookKitDemo') IS NULL CREATE DATABASE WriteLockLookKitDemo" >/dev/null
docker compose up -d site >/dev/null
say "waiting for the site to install and seed $SEED_PAGES pages (this can take 10 minutes or more under emulation)"
for i in $(seq 1 720); do
  docker compose exec -T site sh -c 'cat umbraco/Logs/UmbracoTraceLog.*.json 2>/dev/null' | grep -q 'WriteLockLookKit: seeded' && break
  sleep 5
done
docker compose exec -T site curl -s http://localhost:8080/umbraco/management/api/v1/server/status | grep -q '"Run"' || { echo "site did not start"; exit 1; }

if [ "$MODE" = issue ]; then
  say "editor A turns on \"Allow vary by culture\" for \"WriteLockLookKit Page\" and saves; editor B saves a page of another type"
  dmv "before"
  ( for i in $(seq 1 480); do [ -e "$RESULTS_DIR/a-saved" ] && break; sleep 0.5; done
    for i in $(seq 1 600); do [ -e "$RESULTS_DIR/runner-done" ] && break; dmv "during the document type save (sample $i)"; sleep 0.5; done ) &
  runner doctype; touch "$RESULTS_DIR/runner-done"; wait
else
  say "editor B saves the same page with no document type save running"
  dmv "before"
  runner control
fi
dmv "at the end"

docker compose exec -T site sh -c 'cat umbraco/Logs/UmbracoTraceLog.*.json' \
  | grep -oE '(Failed to acquire write lock for id: -333\.|Lock request time out period exceeded)' > "$RESULTS_DIR/site-errors.txt" || true

status() { grep "\"label\":\"$1\"" "$RESULTS_DIR/steps.jsonl" | grep -oE '"saveStatus":[0-9]+' | cut -d: -f2 || true; }
count() { grep "\"label\":\"$1" "$RESULTS_DIR/steps.jsonl" | grep -c "$2" || true; }
longest() { grep "\"label\":\"$1" "$RESULTS_DIR/steps.jsonl" | grep -oE '"elapsedMs":[0-9]+' | cut -d: -f2 | sort -n | tail -1 || true; }
if [ "$MODE" = issue ]; then
  FAILED=$(count during-type-save- '"saveStatus":500'); TRIES=$(count during-type-save- '"saveStatus"'); AFTER=$(status after-type-save); LONGEST=$(longest during-type-save-)
  TYPE_MS=$(grep '"label":"document-type-save-returned"' "$RESULTS_DIR/steps.jsonl" | grep -oE '"elapsedMs":[0-9]+' | cut -d: -f2 || true)
  X_BLOCKING=$(grep -E 'lock_on_-333=X/GRANT waiters=[1-9]' "$RESULTS_DIR/dmv.txt" | head -1 || true)
  if [ "$REBUILD_MODE" = Deferred ] || [ "$WRITE_TIMEOUT" != 5 ]; then
    VERDICT="$([ "$REBUILD_MODE" = Deferred ] && echo 'DEFERRED REBUILD' || echo "WRITE TIMEOUT ${WRITE_TIMEOUT} s"): $FAILED of editor B's $TRIES saves during the document type save failed; the longest took ${LONGEST:-?} ms; A's save took ${TYPE_MS:-?} ms; X holder with waiters seen: $([ -n "$X_BLOCKING" ] && echo yes || echo no). Readers: see below."
  elif [ "${FAILED:-0}" -gt 0 ] && grep -q -- '-333' "$RESULTS_DIR/site-errors.txt" && [ -n "$X_BLOCKING" ] && [ "$AFTER" = 200 ]; then
    VERDICT="REPRODUCED: while the document type was saved (${TYPE_MS:-?} ms), $FAILED of editor B's $TRIES saves of a page of ANOTHER type failed with \"Failed to acquire write lock for id: -333\", blocked by the document type save holding the WRITE lock (X) on -333; afterwards, B's save succeeded."
  else VERDICT="NOT REPRODUCED in this run (failed saves during the document type save: ${FAILED:-0} of ${TRIES:-0}; A's save took ${TYPE_MS:-?} ms; X holder with waiters seen: $([ -n "$X_BLOCKING" ] && echo yes || echo no); after: ${AFTER:-?}). On faster hardware, raise SEED_PAGES."; fi
else
  C=$(status no-type-save-running)
  if [ "$C" = 200 ]; then VERDICT="CONTROL OK: with no document type save running, editor B's save succeeded."; else VERDICT="CONTROL UNEXPECTED (${C:-?})."; fi
fi
rm -f "$RESULTS_DIR/runner-done"

{ echo "# Scenario 4: document type save ($TAG)"; echo; echo "**$VERDICT**"; echo
  echo "- Seeded pages of the type: $SEED_PAGES, with $DEMO_PROPERTIES properties each. Rebuild mode: $REBUILD_MODE. Write-lock timeout: ${WRITE_TIMEOUT} s. Run at $(date -u +%Y-%m-%dT%H:%M:%SZ)."; echo
  echo "## Saves and actions (from the browser)"; echo; echo '```'; cat "$RESULTS_DIR/steps.jsonl"; echo '```'; echo
  if [ -e "$RESULTS_DIR/readers.md" ]; then
    echo "## Readers during the document type save"; echo
    echo "Reader C (a second back-office session) and anonymous public requests (Delivery API), from probes.jsonl. \"Inside\" pages are of the edited type."; echo
    cat "$RESULTS_DIR/readers.md"; echo
  fi
  echo "## Who held the content lock (SQL Server DMVs)"; echo; echo '```'; cat "$RESULTS_DIR/dmv.txt"; echo '```'; echo
  echo "## Errors in the site's log"; echo; echo '```'; sort "$RESULTS_DIR/site-errors.txt" | uniq -c; echo '```'; echo
  echo "## Screenshots"; echo
  for f in "$RESULTS_DIR"/*.png; do [ -e "$f" ] && echo "![$(basename "$f")]($(basename "$f"))"; done
} > "$RESULTS_DIR/report.md"

say "$VERDICT"
echo "Report: $RESULTS_DIR/report.md"
[ "${KEEP:-0}" = 1 ] || { $DC down -v >/dev/null 2>&1; say "containers removed (KEEP=1 to keep them)"; }
