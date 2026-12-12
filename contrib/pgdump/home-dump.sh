#!/usr/bin/env bash
# The nightly logical dump of every pgEdge database, made on the receiving side from the live Spock copy (namespace PGNS), so nothing crosses
# the wide-area link. 3-2-1: this is the one current dump set on the local pool (<DIR>/current/), replaced file by file with an atomic rename
# once the new dump has been read back by pg_restore; history is the snapshots of the dataset. The globals file goes last and writes
# the stamp the monitor reads. A database that fails keeps its previous dump and fails the run (no stamp).
# Every step that goes through `kubectl exec` (the database list, each dump, the globals) is tried DUMP_TRIES times (default 3: the first try and two
# retries) with a growing pause (DUMP_BACKOFF s, default 30, times the attempt): once one exec stream reset by the API server
# ("read tcp 127.0.0.1:...->127.0.0.1:6443: connection reset by peer") failed one database and cost the whole night's stamp.
# A dump counts only when pg_restore reads ALL of it (-f /dev/null decompresses every data block): `--list` reads the table of contents alone,
# which a custom-format dump written to a pipe carries up front, so a stream cut in the data would pass it.
# Freshness guard: the copy can be stale without any error. Once every local slot was invalidated (wal_removed), the apply workers
# looped, `sub_show_status()` still said `replicating` for about half of them, and the dump went on stamping a copy days behind the
# source cluster, replacing the good files in current/. So before a database is dumped, its copy must prove it is current: every
# subscription of this node `replicating` (none at all is fine: the database is homed here) AND its heartbeat row ops.hb (written every 10 s by
# the pg_cron of the node that homes the database) at most DUMP_MAX_COPY_AGE seconds old (default 900). A database that fails either test is NOT dumped: one `STALE` line,
# its previous dump stays in current/, and the run ends without a stamp (exit 1), which the monitor reports after 26 h like any failed night.
# Environment: DBS_BACKUP_DIR (required), KUBECONFIG, PGPOD (the pod to exec into, required), PGNS (the namespace, default dbs), DUMP_TRIES, DUMP_BACKOFF, DUMP_MAX_COPY_AGE.
set -uo pipefail
umask 077
dir=${DBS_BACKUP_DIR:?DBS_BACKUP_DIR is not set}
pod=${PGPOD:?PGPOD is not set}; ns=${PGNS:-dbs}
cur=$dir/current
mkdir -p "$cur"
work=$(mktemp -d "$cur/.home.XXXXXX")
trap 'rm -rf -- "$work"' EXIT
ts=$(date -u +%Y%m%dT%H%M%SZ)
px() { kubectl exec -n "$ns" "$pod" -c postgres -- "$@"; }
fail=0
tries=${DUMP_TRIES:-3}; backoff=${DUMP_BACKOFF:-30}; maxage=${DUMP_MAX_COPY_AGE:-900}
case $tries$backoff$maxage in *[!0-9]*) echo "FAIL DUMP_TRIES, DUMP_BACKOFF and DUMP_MAX_COPY_AGE must be whole numbers" >&2; exit 1 ;; esac
[ "$tries" -ge 1 ] || tries=1

# retry WHAT CMD...: run CMD up to $tries times (each attempt writes its output file afresh), pausing backoff*attempt seconds in between
retry() {
  local what=$1 n=1; shift
  while :; do
    "$@" && return 0
    [ "$n" -ge "$tries" ] && return 1
    echo "retry $what: attempt $n of $tries failed, again in $((backoff * n)) s" >&2
    sleep "$((backoff * n))"; n=$((n + 1))
  done
}
list_dbs() { px psql -U postgres -Atc "select datname from pg_database where not datistemplate and datallowconn and datname not in ('postgres','app') order by 1" > "$work/dbs.txt" && [ -s "$work/dbs.txt" ]; }
dump_db() { px pg_dump -U postgres -Fc "$1" > "$2" && [ -s "$2" ] && pg_restore -f /dev/null "$2"; }
dump_globals() { px pg_dumpall -U postgres --globals-only > "$1" && [ -s "$1" ]; }
# the copy's state: <subscriptions>|<not replicating>|<heartbeat age in s, -1 without a row>; a database without spock or ops.hb fails the query
copy_sql="select (select count(*) from spock.sub_show_status()), (select count(*) from spock.sub_show_status() where status <> 'replicating'), coalesce((select extract(epoch from clock_timestamp() - ts)::bigint from ops.hb where id = 1), -1)"
copy_state() { px psql -U postgres -d "$1" -AtF'|' -c "$copy_sql" > "$2" && grep -Eq '^[0-9]+\|[0-9]+\|-?[0-9]+$' "$2"; }
# fresh DB: 0 when the copy is current, else 1 with the reason on stdout
fresh() {
  local s subs down age
  retry "the copy state of $1" copy_state "$1" "$work/state" || { echo "its copy state cannot be read (no spock or no ops.hb?)"; return 1; }
  s=$(cat "$work/state"); IFS='|' read -r subs down age <<< "$s"
  [ "$down" = 0 ] || { echo "$down of $subs subscriptions not replicating"; return 1; }
  [ "$age" -ge 0 ] || { echo "no heartbeat row in ops.hb"; return 1; }
  [ "$age" -le "$maxage" ] || { echo "heartbeat $age s old (limit $maxage s)"; return 1; }
}

retry "the database list" list_dbs || { echo "FAIL cannot list databases" >&2; exit 1; }
dbs=$(cat "$work/dbs.txt")

# replace <stem>-*.<ext> in current/ by the freshly verified file $1 (name pg-<stem>-<ts>.<ext>)
install_file() {
  local f=$1 name stem ext old
  name=$(basename "$f"); stem=${name%-[0-9]*T[0-9]*Z.*}; ext=${name##*.}
  (cd "$work" && sha256sum "$name" > "$name.sha256")
  mv -f -- "$work/$name" "$cur/$name"; mv -f -- "$work/$name.sha256" "$cur/$name.sha256"
  for old in "$cur/$stem"-[0-9]*T[0-9]*Z."$ext"; do
    [ "$old" != "$cur/$name" ] || continue
    [[ $(basename "$old") =~ ^${stem}-[0-9]{8}T[0-9]{6}Z\.${ext}$ ]] || continue
    rm -f -- "$old" "$old.sha256"
  done
}

for db in $dbs; do
  case $db in ''|-*|*[!a-z0-9_-]*) echo "FAIL database name not supported: $db" >&2; fail=1; continue ;; esac
  f=$work/pg-$db-$ts.dump
  if ! why=$(fresh "$db"); then echo "STALE $db: $why; not dumped, its previous dump stays" >&2; fail=1; continue; fi
  if retry "$db" dump_db "$db" "$f"; then install_file "$f"; echo "ok $db"
  else echo "FAIL $db" >&2; fail=1; rm -f -- "$f"; fi
done

g=$work/pg-globals-$ts.sql
if [ "$fail" = 0 ] && retry "the globals" dump_globals "$g"; then
  install_file "$g"; date +%s > "$dir/.stamp.new"; mv -f "$dir/.stamp.new" "$dir/stamp-complete"; echo "complete $ts"
else echo "FAIL run incomplete, no stamp" >&2; fail=1; fi
exit $fail
