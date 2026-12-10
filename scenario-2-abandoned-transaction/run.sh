#!/usr/bin/env bash
# Scenario 2: an abandoned transaction after out-of-order scope disposal.
#   ./run.sh            the issue run: the package-style handler is ON
#   ./run.sh control    the control:   the same site and steps, with the handler OFF
# Each run starts from a clean database and writes results/<timestamp>-<mode>/report.md, with screenshots.
# Set KEEP=1 to leave the containers running afterwards.
set -euo pipefail
cd "$(dirname "$0")"
MODE="${1:-issue}"; case "$MODE" in issue) FORK=on;; control) FORK=off;; *) echo "usage: ./run.sh [control]"; exit 2;; esac

# DEMO-ONLY accounts and passwords, for this local demonstration. NEVER use them, or this pattern, anywhere else.
# (The SQL Server "sa" password must mix upper case, lower case, digits and symbols, hence the shape.)
export SA_PASSWORD='DEMO_ONLY_Password_1!'
export ADMIN_EMAIL='demo-look-kit-write-lock-editor-a@etive-mor.com'
export ADMIN_PASSWORD='DEMO_ONLY_Password_1!'
export EDITOR_B_EMAIL='demo-look-kit-write-lock-editor-b@etive-mor.com'
export EDITOR_B_PASSWORD='DEMO_ONLY_Password_1!'
rm -f .env   # older versions wrote generated passwords here
export FORK_HANDLER="$FORK" SEED_PAGES="${SEED_PAGES:-100}"
export RESULTS_DIR="./results/$(date +%Y%m%d-%H%M%S)-${MODE}"
mkdir -p "$RESULTS_DIR"; chmod 777 "$RESULTS_DIR"
DC="docker compose --profile runner"
say() { echo "== $(date +%H:%M:%S) $*"; }
sql() { docker compose exec -T -e SQLCMDPASSWORD="$SA_PASSWORD" sql /opt/mssql-tools18/bin/sqlcmd -S localhost -U sa -C -l 10 -h -1 -W "$@"; }
LOCKS="SET NOCOUNT ON; SELECT CONCAT('session=',s.session_id,' status=',s.status,' open_tran=',s.open_transaction_count,
 ' tran_age_s=',DATEDIFF(SECOND,at.transaction_begin_time,SYSDATETIME()),' lock_on_-333=',l.request_mode,'/',l.request_status,
 ' waiters=',(SELECT COUNT(*) FROM sys.dm_exec_requests r WHERE r.blocking_session_id=s.session_id))
 FROM sys.dm_tran_locks l JOIN sys.dm_exec_sessions s ON s.session_id=l.request_session_id
 LEFT JOIN sys.dm_tran_session_transactions st ON st.session_id=s.session_id
 LEFT JOIN sys.dm_tran_active_transactions at ON at.transaction_id=st.transaction_id
 WHERE l.resource_database_id=DB_ID('WriteLockLookKitDemo') AND l.resource_type='KEY'
 AND l.resource_associated_entity_id IN (SELECT p.hobt_id FROM WriteLockLookKitDemo.sys.partitions p WHERE p.object_id=OBJECT_ID('WriteLockLookKitDemo.dbo.umbracoLock'))"
dmv() { { echo "== $(date +%H:%M:%S) $1"; sql -d WriteLockLookKitDemo -Q "$LOCKS" || true; } >> "$RESULTS_DIR/dmv.txt"; }
runner() { $DC run --rm -e STEP="$1" runner | grep -E '^\[|FAILED' || true; }

say "clean start (mode: $MODE, fork handler: $FORK)"
$DC down -v --remove-orphans >/dev/null 2>&1 || true
say "building images (first run: several minutes)"
$DC build -q
docker compose up -d sql >/dev/null
say "waiting for SQL Server"
for i in $(seq 1 60); do sql -Q "SELECT 1" >/dev/null 2>&1 && break; sleep 5; done
sql -Q "IF DB_ID('WriteLockLookKitDemo') IS NULL CREATE DATABASE WriteLockLookKitDemo" >/dev/null
docker compose up -d site >/dev/null
say "waiting for the site to install and seed its demo content"
for i in $(seq 1 120); do
  docker compose exec -T site sh -c 'cat umbraco/Logs/UmbracoTraceLog.*.json 2>/dev/null' | grep -q 'WriteLockLookKit: seeded' && break
  sleep 5
done
docker compose exec -T site curl -s http://localhost:8080/umbraco/management/api/v1/server/status | grep -q '"Run"' || { echo "site did not start"; exit 1; }

say "editors A and B: A saves a page in the demo site, then B saves an unrelated page"
dmv "before the editors save"
( for i in $(seq 1 240); do [ -e "$RESULTS_DIR/a-saved" ] && break; sleep 0.5; done; sleep 1.5; dmv "while editor B's save is waiting" ) &
runner pair; wait
dmv "after both saves"
BLOCKER=$(sql -d WriteLockLookKitDemo -Q "$LOCKS" | sed -nE 's/^session=([0-9]+) status=sleeping open_tran=[1-9].*/\1/p' | head -1)
if [ -n "$BLOCKER" ]; then
  say "KILL $BLOCKER (the sleeping session that still holds the content lock)"; echo "== $(date +%H:%M:%S) KILL $BLOCKER" >> "$RESULTS_DIR/dmv.txt"
  sql -Q "KILL $BLOCKER" >/dev/null
else
  echo "== $(date +%H:%M:%S) no sleeping session holding the content lock" >> "$RESULTS_DIR/dmv.txt"
fi
dmv "after the KILL step"
say "editor B saves again"
runner b-again
dmv "at the end"

# The site's log: the two errors that matter.
docker compose exec -T site sh -c 'cat umbraco/Logs/UmbracoTraceLog.*.json' \
  | grep -oE '(The Scope [0-9a-f-]+ being disposed is not the Ambient Scope|Failed to acquire write lock for id: -333\.)' > "$RESULTS_DIR/site-errors.txt" || true

B1=$(grep '"step":"pair"' "$RESULTS_DIR/steps.jsonl" | grep '"editor":"B"' | grep -oE '"saveStatus":[0-9]+' | cut -d: -f2 || true)
B2=$(grep '"step":"b-again"' "$RESULTS_DIR/steps.jsonl" | grep -oE '"saveStatus":[0-9]+' | cut -d: -f2 || true)
if [ "$MODE" = issue ]; then
  if [ "$B1" = 500 ] && grep -q -- '-333' "$RESULTS_DIR/site-errors.txt" && [ -n "$BLOCKER" ] && [ "$B2" = 200 ]; then
    VERDICT="REPRODUCED: editor B's save failed with \"Failed to acquire write lock for id: -333\" while a sleeping session held the lock; after KILL, it succeeded."
  else VERDICT="NOT REPRODUCED in this run (editor B: ${B1:-?}, after KILL: ${B2:-?}). See below."; fi
else
  if [ "$B1" = 200 ] && [ -z "$BLOCKER" ]; then VERDICT="CONTROL OK: with the handler off, every save succeeded and nothing held the lock."
  else VERDICT="CONTROL UNEXPECTED (editor B: ${B1:-?}). See below."; fi
fi

{ echo "# Scenario 2: abandoned transaction ($MODE)"; echo; echo "**$VERDICT**"; echo
  echo "- Fork handler: \`$FORK\`. Seeded pages: $SEED_PAGES. Run at $(date -u +%Y-%m-%dT%H:%M:%SZ)."; echo
  echo "## Saves (from the browser)"; echo; echo '```'; cat "$RESULTS_DIR/steps.jsonl"; echo '```'; echo
  echo "## Who held the content lock (SQL Server DMVs)"; echo; echo '```'; cat "$RESULTS_DIR/dmv.txt"; echo '```'; echo
  echo "## Errors in the site's log"; echo; echo '```'; sort "$RESULTS_DIR/site-errors.txt" | uniq -c; echo '```'; echo
  echo "## Screenshots"; echo
  for f in "$RESULTS_DIR"/*.png; do echo "![$(basename "$f")]($(basename "$f"))"; done
} > "$RESULTS_DIR/report.md"

say "$VERDICT"
echo "Report: $RESULTS_DIR/report.md"
[ "${KEEP:-0}" = 1 ] || { $DC down -v >/dev/null 2>&1; say "containers removed (KEEP=1 to keep them)"; }
