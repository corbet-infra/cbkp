#!/usr/bin/env bash
# Tests of home-dump.sh (the nightly pgEdge dump) against stub kubectl and pg_restore: no cluster, no database.
#   bash contrib/pgdump/home-dump.test.sh
# Cases: a transient exec failure of one database is retried and the night completes (a stream reset seen once); a database that keeps
# failing keeps its previous dump and the run ends without a stamp; a failed database list is retried; a dump cut in its data (exit 0, but
# pg_restore cannot read it all) is not installed; a dump that only fails the read-back is retried as well; the freshness guard skips a copy whose
# heartbeat is old, whose subscription is not replicating, that has no heartbeat row or whose state cannot be read, and keeps its previous dump.
set -uo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
script=${1:-$here/home-dump.sh}
root=$(mktemp -d)
trap 'rm -rf -- "$root"' EXIT
fails=0
pass() { echo "ok - $1"; }
bad() { echo "not ok - $1" >&2; fails=$((fails + 1)); }

stubs=$root/bin
mkdir -p "$stubs"
# kubectl exec -n NS POD -c postgres -- CMD...: answers psql (the list), pg_dump (one database) and pg_dumpall (the globals).
# STUB_STATE: a directory; STUB_FAIL_<db> = how many first calls fail with the stream reset; STUB_CUT_<db> = how many first dumps come back cut
# (exit 0, unreadable); STUB_FAIL_LIST = how many first list calls fail.
cat > "$stubs/kubectl" <<'EOF'
#!/usr/bin/env bash
while [ "$1" != "--" ]; do shift; done; shift
count() { local f=$STUB_STATE/$1; local n; n=$(cat "$f" 2>/dev/null || echo 0); n=$((n + 1)); echo "$n" > "$f"; echo "$n"; }
case $1 in
  psql)
    if [ "${4:-}" = "-d" ]; then              # the copy state of one database: STUB_COPY_<db> = subs|down|age (default: 3 subscriptions replicating, heartbeat 5 s)
      db=$5; key=${db//-/_}; copy_var=STUB_COPY_$key; n=$(count "state-$db")
      [ "${!copy_var:-}" = error ] && { echo 'ERROR:  schema "ops" does not exist' >&2; exit 1; }
      echo "${!copy_var:-3|0|5}"; exit 0
    fi
    n=$(count list)
    if [ "$n" -le "${STUB_FAIL_LIST:-0}" ]; then echo 'error: error reading from error stream: next reader: read tcp 127.0.0.1:1->127.0.0.1:6443: read: connection reset by peer' >&2; exit 1; fi
    printf '%s\n' ${STUB_DBS} ;;
  pg_dump)
    db=${!#}; key=${db//-/_}; n=$(count "dump-$db")
    fail_var=STUB_FAIL_$key; cut_var=STUB_CUT_$key
    if [ "$n" -le "${!fail_var:-0}" ]; then printf 'PGDMP-partial'; echo 'error: error reading from error stream: next reader: read tcp 127.0.0.1:1->127.0.0.1:6443: read: connection reset by peer' >&2; exit 1; fi
    if [ "$n" -le "${!cut_var:-0}" ]; then printf 'PGDMP-cut %s' "$db"; exit 0; fi
    printf 'PGDMP-whole %s attempt %s' "$db" "$n" ;;
  pg_dumpall) echo "CREATE ROLE spock;" ;;
  *) echo "stub kubectl: unexpected command $*" >&2; exit 2 ;;
esac
EOF
# pg_restore -f /dev/null FILE: reads the whole archive; a cut one fails
cat > "$stubs/pg_restore" <<'EOF'
#!/usr/bin/env bash
[ "$1" = "-f" ] && [ "$2" = "/dev/null" ] || { echo "stub pg_restore: expected -f /dev/null FILE, got $*" >&2; exit 2; }
grep -q '^PGDMP-whole' "$3" || { echo "pg_restore: error: could not read input file: end of file" >&2; exit 1; }
EOF
chmod +x "$stubs/kubectl" "$stubs/pg_restore"

# run NAME [VAR=VALUE ...]: the case directory (a test may seed its backup/ first) with a fresh state, the script with the stubs first on PATH; sets rc, out, dir
run() {
  local name=$1; shift
  dir=$root/$name; mkdir -p "$dir/state"
  out=$(env PATH="$stubs:$PATH" PGPOD=pg-test-1 DBS_BACKUP_DIR="$dir/backup" STUB_STATE="$dir/state" STUB_DBS="alpha gamma-c" DUMP_BACKOFF=0 "$@" bash "$script" 2>&1)
  rc=$?
}

# 1. one stream reset on gamma-c: retried, the night completes
run transient STUB_FAIL_gamma_c=1
if [ "$rc" = 0 ] && [ -f "$dir/backup/stamp-complete" ] && ls "$dir/backup/current"/pg-gamma-c-*.dump > /dev/null 2>&1 \
   && grep -q '^retry gamma-c: attempt 1 of 3 failed' <<< "$out" && grep -q '^complete ' <<< "$out" \
   && grep -q 'attempt 2' "$dir/backup/current"/pg-gamma-c-*.dump && (cd "$dir/backup/current" && sha256sum -c --quiet pg-gamma-c-*.dump.sha256); then
  pass "a transient exec failure is retried and the run writes its stamp"
else bad "transient failure: rc=$rc out=$out"; fi

# 2. gamma-c fails on every try: its previous dump stays, the others are replaced, no new stamp, exit 1
mkdir -p "$root/persistent/backup/current"
printf 'PGDMP-whole old' > "$root/persistent/backup/current/pg-gamma-c-20201105T002000Z.dump"
echo 1700000000 > "$root/persistent/backup/stamp-complete"
run persistent STUB_FAIL_gamma_c=99
if [ "$rc" = 1 ] && [ "$(cat "$dir/backup/stamp-complete")" = 1700000000 ] && [ -f "$dir/backup/current/pg-gamma-c-20201105T002000Z.dump" ] \
   && ls "$dir/backup/current"/pg-alpha-*.dump > /dev/null 2>&1 && [ "$(cat "$dir/state/dump-gamma-c")" = 3 ] \
   && grep -q '^FAIL gamma-c$' <<< "$out" && grep -q '^FAIL run incomplete, no stamp$' <<< "$out" && grep -q 'attempt 2 of 3 failed' <<< "$out"; then
  pass "a database that keeps failing is tried 3 times, keeps its previous dump, and the run ends without a stamp"
else bad "persistent failure: rc=$rc out=$out"; fi

# 3. the database list fails once: retried
run list STUB_FAIL_LIST=1
if [ "$rc" = 0 ] && [ -f "$dir/backup/stamp-complete" ] && grep -q '^retry the database list: attempt 1 of 3 failed' <<< "$out"; then
  pass "a failed database list is retried"
else bad "list retry: rc=$rc out=$out"; fi

# 4. a dump cut in its data (exit 0) is never installed; cut on every try: FAIL, no stamp
run cut STUB_CUT_alpha=99
if [ "$rc" = 1 ] && ! ls "$dir/backup/current"/pg-alpha-*.dump > /dev/null 2>&1 && [ ! -f "$dir/backup/stamp-complete" ] && grep -q '^FAIL alpha$' <<< "$out"; then
  pass "a dump that pg_restore cannot read in full is not installed"
else bad "cut dump: rc=$rc out=$out"; fi

# 5. cut once, whole the second time: retried and installed
run cut-once STUB_CUT_alpha=1
if [ "$rc" = 0 ] && grep -q 'attempt 2' "$dir/backup/current"/pg-alpha-*.dump && grep -q '^retry alpha: attempt 1 of 3 failed' <<< "$out"; then
  pass "a dump that fails only the read-back is retried"
else bad "cut once: rc=$rc out=$out"; fi

# 6. DUMP_TRIES=1 turns the retries off
run once STUB_FAIL_gamma_c=1 DUMP_TRIES=1
if [ "$rc" = 1 ] && [ "$(cat "$dir/state/dump-gamma-c")" = 1 ] && ! grep -q '^retry' <<< "$out"; then
  pass "DUMP_TRIES=1 tries each step once"
else bad "tries=1: rc=$rc out=$out"; fi

# 7. freshness guard: alpha's heartbeat is an hour old (a case seen once: slots invalidated, workers looping): alpha is not dumped, its previous
#    dump stays untouched, gamma-c (fresh) is replaced, the run ends without a stamp
seed_alpha() { mkdir -p "$root/$1/backup/current"; printf 'PGDMP-whole old' > "$root/$1/backup/current/pg-alpha-20201117T002000Z.dump"; echo 1700000000 > "$root/$1/backup/stamp-complete"; }
seed_alpha stale-hb
run stale-hb 'STUB_COPY_alpha=3|0|3600'
if [ "$rc" = 1 ] && [ "$(cat "$dir/backup/current/pg-alpha-20201117T002000Z.dump")" = 'PGDMP-whole old' ] && [ "$(ls "$dir/backup/current"/pg-alpha-*.dump | wc -l)" = 1 ] \
   && [ ! -f "$dir/state/dump-alpha" ] && ls "$dir/backup/current"/pg-gamma-c-*.dump > /dev/null 2>&1 && [ "$(cat "$dir/backup/stamp-complete")" = 1700000000 ] \
   && grep -q '^STALE alpha: heartbeat 3600 s old (limit 900 s); not dumped, its previous dump stays$' <<< "$out" && grep -q '^ok gamma-c$' <<< "$out" \
   && grep -q '^FAIL run incomplete, no stamp$' <<< "$out"; then
  pass "a copy with an old heartbeat is not dumped, keeps its previous dump, and the run ends without a stamp"
else bad "stale heartbeat: rc=$rc out=$out"; fi

# 8. a subscription that is not replicating (heartbeat still fresh): not dumped either
seed_alpha sub-down
run sub-down 'STUB_COPY_alpha=3|1|4'
if [ "$rc" = 1 ] && [ "$(cat "$dir/backup/current/pg-alpha-20201117T002000Z.dump")" = 'PGDMP-whole old' ] && [ ! -f "$dir/state/dump-alpha" ] \
   && grep -q '^STALE alpha: 1 of 3 subscriptions not replicating; not dumped' <<< "$out"; then
  pass "a copy with a subscription that is not replicating is not dumped"
else bad "subscription down: rc=$rc out=$out"; fi

# 9. a database homed on this node (no subscription) with a fresh heartbeat is dumped; a missing heartbeat row or an unreadable state is stale
run home-here 'STUB_COPY_alpha=0|0|3'
if [ "$rc" = 0 ] && [ -f "$dir/backup/stamp-complete" ] && ls "$dir/backup/current"/pg-alpha-*.dump > /dev/null 2>&1 && grep -q '^ok alpha$' <<< "$out"; then
  pass "a database homed here (no subscription, fresh heartbeat) is dumped"
else bad "home here: rc=$rc out=$out"; fi
run no-hb 'STUB_COPY_alpha=3|0|-1'
if [ "$rc" = 1 ] && [ ! -f "$dir/state/dump-alpha" ] && grep -q '^STALE alpha: no heartbeat row in ops.hb' <<< "$out"; then
  pass "a copy without a heartbeat row is not dumped"
else bad "no heartbeat row: rc=$rc out=$out"; fi
run no-state STUB_COPY_alpha=error
if [ "$rc" = 1 ] && [ ! -f "$dir/state/dump-alpha" ] && [ "$(cat "$dir/state/state-alpha")" = 3 ] && grep -q '^STALE alpha: its copy state cannot be read' <<< "$out"; then
  pass "a copy whose state cannot be read is tried 3 times and not dumped"
else bad "no state: rc=$rc out=$out"; fi

# 10. DUMP_MAX_COPY_AGE moves the limit
run limit 'STUB_COPY_alpha=3|0|1200' DUMP_MAX_COPY_AGE=1800
if [ "$rc" = 0 ] && grep -q '^ok alpha$' <<< "$out"; then
  pass "DUMP_MAX_COPY_AGE moves the heartbeat limit"
else bad "limit: rc=$rc out=$out"; fi

[ "$fails" = 0 ] && echo "home-dump: all passed" || { echo "home-dump: $fails failed" >&2; exit 1; }
