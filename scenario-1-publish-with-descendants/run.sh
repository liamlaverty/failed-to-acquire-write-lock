#!/usr/bin/env bash
# Scenario 1: "Publish with descendants" holds the content lock for the whole branch (no custom runtime code).
#   ./run.sh            the issue run: editor A publishes the demo site with descendants while editor B saves elsewhere
#   ./run.sh control    the control:   editor B saves the same page with no publish running
#   WRITE_TIMEOUT=20 ./run.sh   the write-lock timeout in seconds (Umbraco's default is 5)
# Each run starts from a clean database and writes results/<timestamp>-<mode>/report.md, with screenshots.
# SEED_PAGES (default 600) sets the size of the branch; on a fast native SQL Server, try 2000 or more.
# Set KEEP=1 to leave the containers running afterwards.
set -euo pipefail
cd "$(dirname "$0")"
MODE="${1:-issue}"; case "$MODE" in issue|control) ;; *) echo "usage: ./run.sh [control]"; exit 2;; esac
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
rm -f .env   # older versions wrote generated passwords here
export SEED_PAGES="${SEED_PAGES:-600}"
TAG="$MODE"; [ "$WRITE_TIMEOUT" != 5 ] && TAG="${TAG}-timeout${WRITE_TIMEOUT}s"
export RESULTS_DIR="./results/$(date +%Y%m%d-%H%M%S)-${TAG}"
mkdir -p "$RESULTS_DIR"; chmod 777 "$RESULTS_DIR"
DC="docker compose --profile runner"
say() { echo "== $(date +%H:%M:%S) $*"; }
sql() { docker compose exec -T -e SQLCMDPASSWORD="$SA_PASSWORD" sql /opt/mssql-tools18/bin/sqlcmd -S localhost -U sa -C -l 10 -h -1 -W "$@"; }
LOCKS="SET NOCOUNT ON; SELECT CONCAT('host=',s.host_name,' session=',s.session_id,' status=',s.status,' open_tran=',s.open_transaction_count,
 ' tran_age_s=',DATEDIFF(SECOND,at.transaction_begin_time,SYSDATETIME()),' lock_on_-333=',l.request_mode,'/',l.request_status,
 ' waiters=',(SELECT COUNT(*) FROM sys.dm_exec_requests r WHERE r.blocking_session_id=s.session_id))
 FROM sys.dm_tran_locks l JOIN sys.dm_exec_sessions s ON s.session_id=l.request_session_id
 LEFT JOIN sys.dm_tran_session_transactions st ON st.session_id=s.session_id
 LEFT JOIN sys.dm_tran_active_transactions at ON at.transaction_id=st.transaction_id
 WHERE l.resource_database_id=DB_ID('WriteLockLookKitDemo') AND l.resource_type='KEY'
 AND l.resource_associated_entity_id IN (SELECT p.hobt_id FROM WriteLockLookKitDemo.sys.partitions p WHERE p.object_id=OBJECT_ID('WriteLockLookKitDemo.dbo.umbracoLock'))"
dmv() { { echo "== $(date +%H:%M:%S) $1"; sql -d WriteLockLookKitDemo -Q "$LOCKS" || true; } >> "$RESULTS_DIR/dmv.txt"; }
runner() { $DC run --rm -e STEP="$1" runner | grep -E '^\[|FAILED' || true; }

say "clean start (mode: $MODE, write timeout: ${WRITE_TIMEOUT} s, pages: $SEED_PAGES)"
$DC down -v --remove-orphans >/dev/null 2>&1 || true
say "building images (first run: several minutes)"
$DC build -q
docker compose up -d sql >/dev/null
say "waiting for SQL Server"
for i in $(seq 1 60); do sql -Q "SELECT 1" >/dev/null 2>&1 && break; sleep 5; done
sql -Q "IF DB_ID('WriteLockLookKitDemo') IS NULL CREATE DATABASE WriteLockLookKitDemo" >/dev/null
docker compose up -d site >/dev/null
say "waiting for the site to install and seed $SEED_PAGES pages with pending edits"
for i in $(seq 1 240); do
  docker compose exec -T site sh -c 'cat umbraco/Logs/UmbracoTraceLog.*.json 2>/dev/null' | grep -q 'WriteLockLookKit: seeded' && break
  sleep 5
done
docker compose exec -T site curl -s http://localhost:8080/umbraco/management/api/v1/server/status | grep -q '"Run"' || { echo "site did not start"; exit 1; }

if [ "$MODE" = issue ]; then
  say "editor A publishes the demo site with descendants; editor B saves an unrelated page meanwhile"
  dmv "before"
  ( for i in $(seq 1 240); do [ -e "$RESULTS_DIR/a-saved" ] && break; sleep 0.5; done; sleep 2.5; dmv "while editor B's save is waiting" ) &
  runner branch; wait
else
  say "editor B saves the same page with no publish running"
  dmv "before"
  runner control
fi
dmv "at the end"

docker compose exec -T site sh -c 'cat umbraco/Logs/UmbracoTraceLog.*.json' \
  | grep -oE '(Failed to acquire write lock for id: -333\.|Lock request time out period exceeded)' > "$RESULTS_DIR/site-errors.txt" || true

status() { grep "\"label\":\"$1\"" "$RESULTS_DIR/steps.jsonl" | grep -oE '"saveStatus":[0-9]+' | cut -d: -f2 || true; }
if [ "$MODE" = issue ]; then
  DURING=$(status during-publish); AFTER=$(status after-publish)
  DURING_MS=$(grep '"label":"during-publish"' "$RESULTS_DIR/steps.jsonl" | grep -oE '"elapsedMs":[0-9]+' | cut -d: -f2 || true)
  if [ "$WRITE_TIMEOUT" != 5 ]; then
    VERDICT="WRITE TIMEOUT ${WRITE_TIMEOUT} s: during the publish, editor B's save returned HTTP ${DURING:-?} after ${DURING_MS:-?} ms; after it, HTTP ${AFTER:-?}. Readers: see below."
  elif [ "$DURING" = 500 ] && grep -q -- '-333' "$RESULTS_DIR/site-errors.txt" && [ "$AFTER" = 200 ]; then
    VERDICT="REPRODUCED: while \"Publish with descendants\" ran, editor B's save failed with \"Failed to acquire write lock for id: -333\"; after the publish, it succeeded."
  else VERDICT="NOT REPRODUCED in this run (during the publish: ${DURING:-?}, after: ${AFTER:-?}). On faster hardware, raise SEED_PAGES."; fi
else
  C=$(status no-publish-running)
  if [ "$C" = 200 ]; then VERDICT="CONTROL OK: with no publish running, editor B's save succeeded."; else VERDICT="CONTROL UNEXPECTED (${C:-?})."; fi
fi

{ echo "# Scenario 1: publish with descendants ($TAG)"; echo; echo "**$VERDICT**"; echo
  echo "- Seeded pages (each with a pending edit): $SEED_PAGES. Write-lock timeout: ${WRITE_TIMEOUT} s. Run at $(date -u +%Y-%m-%dT%H:%M:%SZ)."; echo
  echo "## Saves and actions (from the browser)"; echo; echo '```'; cat "$RESULTS_DIR/steps.jsonl"; echo '```'; echo
  if [ -e "$RESULTS_DIR/readers.md" ]; then
    echo "## Readers during the publish"; echo
    echo "Reader C (a second back-office session) and anonymous public requests (Delivery API), from probes.jsonl."; echo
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
