#!/usr/bin/env bash
# Scenario 5: a server's start-up or catch-up work holds the content read lock while editors save.
#   ./run.sh deploy   two servers. Editor B saves on site 2 while site 1 is redeployed with one more URL segment provider
#                     (as a package would add): at start-up, site 1 rebuilds every document's URL segments under the
#                     content read lock.
#   ./run.sh deploy-control   the same redeployment of site 1, with no change to its URL segment providers.
#   ./run.sh join     editor B saves on site 1 while a second server (site 2) starts for the first time: it cold-boots and
#                     rebuilds its Examine indexes, reading pages of 10,000 documents under the content read lock.
#   ./run.sh cold     one server. Its Examine indexes are deleted and it restarts (as a new container or a cleared TEMP
#                     folder would); editor B saves on it while the indexes rebuild.
#   INDEX_BATCH_SIZE=2500 ./run.sh join   the configuration mitigation for join and cold (Umbraco's default is 10000)
# Each run starts from a clean database and writes results/<timestamp>-<mode>/report.md.
# SEED_PAGES (default 20000) sets the size of the site; DURATION_S (default 240) how long editor B keeps saving.
# Set KEEP=1 to leave the containers running afterwards.
set -euo pipefail
cd "$(dirname "$0")"
MODE="${1:-deploy}"; case "$MODE" in deploy|deploy-control|join|cold) ;; *) echo "usage: ./run.sh [deploy|deploy-control|join|cold]"; exit 2;; esac

# DEMO-ONLY accounts and passwords, for this local demonstration. NEVER use them, or this pattern, anywhere else.
# (The SQL Server "sa" password must mix upper case, lower case, digits and symbols, hence the shape.)
export SA_PASSWORD='DEMO_ONLY_Password_1!'
export ADMIN_EMAIL='demo-look-kit-write-lock-editor-a@etive-mor.com'
export ADMIN_PASSWORD='DEMO_ONLY_Password_1!'
export EDITOR_B_EMAIL='demo-look-kit-write-lock-editor-b@etive-mor.com'
export EDITOR_B_PASSWORD='DEMO_ONLY_Password_1!'
rm -f .env
export SEED_PAGES="${SEED_PAGES:-20000}"
export DEMO_PROPERTIES="${DEMO_PROPERTIES:-8}"
export INDEX_BATCH_SIZE="${INDEX_BATCH_SIZE:-10000}"
export DURATION_S="${DURATION_S:-240}"
export SITE1_URL_PROVIDER=off
TAG="$MODE"; [ "$INDEX_BATCH_SIZE" != 10000 ] && TAG="${TAG}-batch${INDEX_BATCH_SIZE}"
export RESULTS_DIR="./results/$(date +%Y%m%d-%H%M%S)-${TAG}"
mkdir -p "$RESULTS_DIR"; chmod 777 "$RESULTS_DIR"
DC="docker compose --profile runner --profile lb"
say() { echo "== $(date +%H:%M:%S) $*"; }
event() { say "$1"; echo "{\"step\":\"server\",\"at\":\"$(date -u +%Y-%m-%dT%H:%M:%S.000Z)\",\"label\":\"$2\",\"note\":\"$1\"}" >> "$RESULTS_DIR/steps.jsonl"; }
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
site_ready() { docker compose exec -T "$1" curl -s http://localhost:8080/umbraco/management/api/v1/server/status 2>/dev/null | grep -q '"Run"'; }
wait_ready() { for i in $(seq 1 180); do site_ready "$1" && return 0; sleep 2; done; echo "$1 did not start"; exit 1; }
# Wait until nothing has held the content lock for 20 consecutive seconds (for example, the first index build).
wait_quiet() { local q=0; for i in $(seq 1 450); do
    if [ -z "$(sql -d WriteLockLookKitDemo -Q "$LOCKS" 2>/dev/null | grep 'lock_on' || true)" ]; then q=$((q+1)); else q=0; fi
    [ $q -ge 10 ] && return 0; sleep 2; done; }
sampler() { ( for i in $(seq 1 2000); do [ -e "$RESULTS_DIR/runner-done" ] && break; dmv "sample $i"; sleep 0.5; done ) & }
runner() { RUNNER_SITE="$1" $DC run --rm -e STEP=saves runner | grep -E '^\[|FAILED' || true; touch "$RESULTS_DIR/runner-done"; }
wait_b() { for i in $(seq 1 240); do [ -e "$RESULTS_DIR/b-ready" ] && return 0; sleep 0.5; done; echo "editor B did not get ready"; exit 1; }

say "clean start (mode: $MODE, pages: $SEED_PAGES, index batch size: $INDEX_BATCH_SIZE, editor B saves for ${DURATION_S} s)"
$DC down -v --remove-orphans >/dev/null 2>&1 || true
say "building images (first run: several minutes)"
$DC build -q
docker compose up -d sql >/dev/null
for i in $(seq 1 60); do sql -Q "SELECT 1" >/dev/null 2>&1 && break; sleep 5; done
sql -Q "IF DB_ID('WriteLockLookKitDemo') IS NULL CREATE DATABASE WriteLockLookKitDemo" >/dev/null
docker compose up -d site >/dev/null
say "waiting for site 1 to install and seed $SEED_PAGES pages (about 15-20 minutes under emulation)"
for i in $(seq 1 900); do
  docker compose exec -T site sh -c 'cat umbraco/Logs/UmbracoTraceLog.*.json 2>/dev/null' | grep -q 'WriteLockLookKit: seeded' && break
  sleep 5
done
wait_ready site
say "waiting until nothing holds the content lock (the first index build after install)"
sleep 90; wait_quiet
# Restart once after the install and seeding, so that every mode starts from a server that has already been restarted.
event "settling: site 1 restarts once after the install" settle
docker compose restart site >/dev/null; wait_ready site; sleep 20; wait_quiet
dmv "before"

case "$MODE" in
  cold)
    event "site 1: Examine indexes deleted; restarting" restart
    docker compose exec -T site sh -c 'rm -rf umbraco/Data/TEMP/ExamineIndexes'
    docker compose restart site >/dev/null; wait_ready site
    event "site 1 is up again (its indexes rebuild in the background about a minute later)" up
    sampler; runner http://site:8080
    LOGS=site; HOLDER=site1 ;;
  join)
    sampler; runner http://site:8080 &
    wait_b; sleep 10
    event "site 2 starts for the first time on the same database" start
    docker compose --profile lb up -d site2 >/dev/null; wait_ready site2
    event "site 2 is up (a first start is a cold boot: its indexes rebuild about a minute later)" up
    wait
    LOGS=site; HOLDER=site2 ;;
  deploy|deploy-control)
    docker compose --profile lb up -d site2 >/dev/null; wait_ready site2; sleep 20; wait_quiet
    { echo "== registered servers (umbracoServer)"; sql -d WriteLockLookKitDemo -Q "SET NOCOUNT ON; SELECT CONCAT(computerName,' active=',isActive,' schedulingPublisher=',isSchedulingPublisher) FROM umbracoServer" || true; } >> "$RESULTS_DIR/dmv.txt"
    sampler; runner http://site2:8080 &
    wait_b; sleep 10
    if [ "$MODE" = deploy ]; then
      event "site 1 is redeployed with one more URL segment provider" deploy
      SITE1_URL_PROVIDER=on docker compose up -d --force-recreate site >/dev/null
    else
      event "site 1 is redeployed with no change to its URL segment providers" deploy
      docker compose up -d --force-recreate site >/dev/null
    fi
    wait_ready site
    event "site 1 is up again" up
    wait
    LOGS=site2; HOLDER=site1 ;;
esac
dmv "at the end"

docker compose exec -T "$LOGS" sh -c 'cat umbraco/Logs/UmbracoTraceLog.*.json' \
  | grep -oE '(Failed to acquire write lock for id: -333\.|Lock request time out period exceeded)' > "$RESULTS_DIR/site-errors.txt" || true
docker compose exec -T "$([ "$HOLDER" = site1 ] && echo site || echo site2)" sh -c 'cat umbraco/Logs/UmbracoTraceLog.*.json' \
  | grep -oE '"@mt":"(Rebuilding all document URLs\.|Starting async background thread for rebuilding index[^"]*)"' | sort | uniq -c > "$RESULTS_DIR/holder-log.txt" || true

TRIES=$(grep -c '"label":"save-' "$RESULTS_DIR/steps.jsonl" || true)
FAILED=$(grep '"label":"save-' "$RESULTS_DIR/steps.jsonl" | grep -c '"saveStatus":500' || true)
LONGEST=$(grep '"label":"save-' "$RESULTS_DIR/steps.jsonl" | grep -oE '"elapsedMs":[0-9]+' | cut -d: -f2 | sort -n | tail -1 || true)
HELD=$(grep -E "^host=${HOLDER} .*lock_on_-333=S/GRANT waiters=[1-9]" "$RESULTS_DIR/dmv.txt" | head -1 || true)
LONGEST_S=$(grep -E "^host=${HOLDER} .*lock_on_-333=S/GRANT" "$RESULTS_DIR/dmv.txt" | grep -oE 'tran_age_ms=[0-9]+' | cut -d= -f2 | sort -n | tail -1 || true)
case "$MODE" in
  cold) WHAT="site 1 rebuilt its Examine indexes after a restart with empty indexes" ;;
  join) WHAT="site 2 started for the first time and rebuilt its Examine indexes" ;;
  deploy) WHAT="site 1 started after a deployment that changed its URL segment providers" ;;
  deploy-control) WHAT="site 1 started after a deployment with no change to its URL segment providers" ;;
esac
REBUILT=$(grep -c 'Rebuilding all document URLs' "$RESULTS_DIR/holder-log.txt" || true)
[ "$MODE" = deploy ] || [ "$MODE" = deploy-control ] && WHAT="$WHAT ($([ "${REBUILT:-0}" -gt 0 ] && echo 'it rebuilt every document'"'"'s URL segments at start-up' || echo 'no URL rebuild at start-up'))"
if [ "$MODE" = deploy-control ]; then
  if [ "${FAILED:-0}" -eq 0 ] && [ "${REBUILT:-0}" -eq 0 ]; then VERDICT="CONTROL OK: $WHAT. All ${TRIES:-0} of editor B's saves succeeded (longest ${LONGEST:-?} ms)."
  else VERDICT="CONTROL UNEXPECTED: $WHAT. Failed saves: ${FAILED:-0} of ${TRIES:-0}; longest S hold on ${HOLDER}: ${LONGEST_S:-none} ms."; fi
elif [ "${FAILED:-0}" -gt 0 ] && grep -q -- '-333' "$RESULTS_DIR/site-errors.txt" && [ -n "$HELD" ]; then
  VERDICT="REPRODUCED: $WHAT. Meanwhile $FAILED of editor B's $TRIES saves failed with \"Failed to acquire write lock for id: -333\", blocked by ${HOLDER} holding the READ lock (S) on -333 (longest hold seen: ${LONGEST_S:-?} ms)."
else
  VERDICT="NOT REPRODUCED in this run: $WHAT. Failed saves: ${FAILED:-0} of ${TRIES:-0}; longest save ${LONGEST:-?} ms; ${HOLDER} seen holding S with waiters: $([ -n "$HELD" ] && echo yes || echo no); longest S hold seen on ${HOLDER}: ${LONGEST_S:-none} ms."
fi
rm -f "$RESULTS_DIR/runner-done" "$RESULTS_DIR/b-ready"

{ echo "# Scenario 5: start-up ($TAG)"; echo; echo "**$VERDICT**"; echo
  echo "- Seeded pages: $SEED_PAGES, with $DEMO_PROPERTIES properties each. Examine batch size: $INDEX_BATCH_SIZE. Run at $(date -u +%Y-%m-%dT%H:%M:%SZ)."; echo
  echo "## Server events and editor B's saves"; echo; echo '```'; cat "$RESULTS_DIR/steps.jsonl"; echo '```'; echo
  echo "## The holding server's start-up log (counts)"; echo; echo '```'; cat "$RESULTS_DIR/holder-log.txt"; echo '```'; echo
  echo "## Who held the content lock (SQL Server DMVs)"; echo; echo '```'; cat "$RESULTS_DIR/dmv.txt"; echo '```'; echo
  echo "## Errors in the log of editor B's server"; echo; echo '```'; sort "$RESULTS_DIR/site-errors.txt" | uniq -c; echo '```'; echo
  for f in "$RESULTS_DIR"/*.png; do [ -e "$f" ] && echo "![$(basename "$f")]($(basename "$f"))"; done
} > "$RESULTS_DIR/report.md"

say "$VERDICT"
echo "Report: $RESULTS_DIR/report.md"
[ "${KEEP:-0}" = 1 ] || { $DC down -v >/dev/null 2>&1; say "containers removed (KEEP=1 to keep them)"; }
