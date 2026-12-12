#!/usr/bin/env bash
# Tests of basebackup.sh, walrecv.sh and guard.sh against stub psql / pg_basebackup / pg_verifybackup / pg_archivecleanup /
# pg_receivewal: no cluster, no database.
#   bash contrib/pitr/pitr.test.sh      (needs bash, GNU tar, zstd, coreutils, findutils)
# Cases: a verified backup is kept and stamped; a failed backup or a failed verification keeps nothing new, writes no stamp and removes nothing;
# retention keeps the last 7 days plus the newest older backup and cleans WAL before the oldest kept backup's start file; a kept backup without a
# readable backup_label stops the retention; a crashed run's .partial is removed, foreign names are never touched.
set -uo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
script=$here/basebackup.sh
root=$(mktemp -d)
trap 'rm -rf -- "$root"' EXIT
fails=0
pass() { echo "ok - $1"; }
bad() { echo "not ok - $1" >&2; fails=$((fails + 1)); }

stubs=$root/bin; mkdir -p "$stubs"
# pg_basebackup -d CONN -D DIR ...: writes base.tar.zst (with a backup_label naming STUB_START) and backup_manifest; STUB_BB_FAIL=1 fails
cat > "$stubs/pg_basebackup" <<'EOF'
#!/usr/bin/env bash
[ "${STUB_BB_FAIL:-0}" = 1 ] && { echo "stub: connection refused" >&2; exit 1; }
while [ $# -gt 0 ]; do [ "$1" = -D ] && d=$2; shift; done
t=$(mktemp -d); printf 'START WAL LOCATION: 0/5000028 (file %s)\nLABEL: stub\n' "$STUB_START" > "$t/backup_label"
tar --zstd -cf "$d/base.tar.zst" -C "$t" backup_label; echo '{}' > "$d/backup_manifest"; rm -rf "$t"
EOF
cat > "$stubs/pg_verifybackup" <<'EOF'
#!/usr/bin/env bash
[ "${STUB_VERIFY_FAIL:-0}" = 1 ] && { echo "stub: checksum mismatch" >&2; exit 1; }
exit 0
EOF
# pg_archivecleanup DIR FILE: removes WAL names that sort before FILE (the real tool compares logically; names of one timeline sort the same)
cat > "$stubs/pg_archivecleanup" <<'EOF'
#!/usr/bin/env bash
for f in "$1"/*; do n=$(basename "$f"); [[ $n =~ ^[0-9A-F]{24}$ && $n < $2 ]] && rm -f "$f"; done; exit 0
EOF
# psql "... replication=true" -c IDENTIFY_SYSTEM: STUB_SYSID (default 7400000000000000001)
cat > "$stubs/psql" <<'EOF'
#!/usr/bin/env bash
echo "${STUB_SYSID:-7400000000000000001}|1|0/5000000|"
EOF
chmod +x "$stubs"/*
export PATH=$stubs:$PATH

day=86400
now=$(date -d '2020-12-10 01:20:00 UTC' +%s)
seg() { printf '00000001000000000000%04X' "$1"; }
# a kept backup as basebackup.sh leaves it, with its start file
mkbase() { local d=$1/base/$2 t; mkdir -p "$d"; t=$(mktemp -d); printf 'START WAL LOCATION: 0/1 (file %s)\n' "$3" > "$t/backup_label"; tar --zstd -cf "$d/base.tar.zst" -C "$t" backup_label; rm -rf "$t"; }
fresh() {
  local d=$root/case-$1; rm -rf "$d"; mkdir -p "$d/wal" "$d/base" "$d/run"; echo "host=stub" > "$d/run/conninfo"
  for i in $(seq 1 40); do : > "$d/wal/$(seg "$i")"; done; echo 7400000000000000001 > "$d/system-identifier"; echo "$d"
}
run() { PITR_DIR=$1 RUNTIME_DIRECTORY=$1/run PITR_NOW=$now STUB_START=$(seg 40) bash "$script" > "$1/out" 2>&1; }

# 1. first night: one backup, kept, stamped; WAL before its start removed
d=$(fresh first)
if run "$d" && [ -f "$d/base/20201210T012000Z/base.tar.zst" ] && [ "$(cat "$d/stamp-base")" = "$now" ] && [ ! -e "$d/wal/$(seg 39)" ] && [ -e "$d/wal/$(seg 40)" ]; then pass "first backup kept, stamped, older WAL cleaned"; else bad "first backup"; cat "$d/out" >&2; fi

# 2. retention: backups at -10, -9, -8, -3, -1 days; keep -8 (newest older than 7 d), -3, -1 and the new one; WAL from -8's start
d=$(fresh retention)
mkbase "$d" "$(date -u -d "@$((now - 10 * day))" +%Y%m%dT%H%M%SZ)" "$(seg 2)"
mkbase "$d" "$(date -u -d "@$((now - 9 * day))" +%Y%m%dT%H%M%SZ)" "$(seg 5)"
mkbase "$d" "$(date -u -d "@$((now - 8 * day))" +%Y%m%dT%H%M%SZ)" "$(seg 10)"
mkbase "$d" "$(date -u -d "@$((now - 3 * day))" +%Y%m%dT%H%M%SZ)" "$(seg 20)"
mkbase "$d" "$(date -u -d "@$((now - 1 * day))" +%Y%m%dT%H%M%SZ)" "$(seg 30)"
mkdir -p "$d/base/keep-me-foreign"
run "$d"; n=$(find "$d/base" -mindepth 1 -maxdepth 1 -type d -name '2020*' | wc -l)
if [ "$n" = 4 ] && [ ! -e "$d/base/$(date -u -d "@$((now - 10 * day))" +%Y%m%dT%H%M%SZ)" ] && [ -e "$d/base/$(date -u -d "@$((now - 8 * day))" +%Y%m%dT%H%M%SZ)" ] \
   && [ ! -e "$d/wal/$(seg 9)" ] && [ -e "$d/wal/$(seg 10)" ] && [ -d "$d/base/keep-me-foreign" ]; then pass "retention: 7 days + the newest older one; WAL from its start; foreign dir untouched"
else bad "retention (kept $n)"; ls "$d/base" "$d/wal" >&2; cat "$d/out" >&2; fi

# 3. pg_basebackup fails: nothing new, no stamp, nothing removed
d=$(fresh bbfail); mkbase "$d" "$(date -u -d "@$((now - 9 * day))" +%Y%m%dT%H%M%SZ)" "$(seg 5)"
if ! PITR_DIR=$d RUNTIME_DIRECTORY=$d/run PITR_NOW=$now STUB_START=$(seg 40) STUB_BB_FAIL=1 bash "$script" > "$d/out" 2>&1 \
   && [ ! -e "$d/stamp-base" ] && [ -z "$(find "$d/base" -name '*.partial')" ] && [ -e "$d/wal/$(seg 1)" ] && [ "$(ls "$d/base" | wc -l)" = 1 ]; then pass "failed backup: no stamp, no partial, nothing removed"; else bad "failed backup"; cat "$d/out" >&2; fi

# 4. verification fails: the backup is not kept
d=$(fresh vfail)
if ! PITR_DIR=$d RUNTIME_DIRECTORY=$d/run PITR_NOW=$now STUB_START=$(seg 40) STUB_VERIFY_FAIL=1 bash "$script" > "$d/out" 2>&1 \
   && [ ! -e "$d/stamp-base" ] && [ -z "$(ls "$d/base")" ] && [ -e "$d/wal/$(seg 1)" ]; then pass "failed verification: backup dropped, nothing removed"; else bad "failed verification"; cat "$d/out" >&2; fi

# 5. the oldest kept backup has no readable backup_label: no WAL and no backup removed
d=$(fresh nolabel); old=$(date -u -d "@$((now - 9 * day))" +%Y%m%dT%H%M%SZ); mkdir -p "$d/base/$old"; : > "$d/base/$old/base.tar.zst"
mkbase "$d" "$(date -u -d "@$((now - 20 * day))" +%Y%m%dT%H%M%SZ)" "$(seg 1)"
if ! run "$d" && [ -e "$d/wal/$(seg 1)" ] && [ "$(ls "$d/base" | wc -l)" = 3 ]; then pass "unreadable label: retention stops"; else bad "unreadable label"; cat "$d/out" >&2; fi

# 7. an archive of another system: exit 3, nothing written, nothing removed
d=$(fresh sysid); echo 7399999999999999999 > "$d/system-identifier"
PITR_DIR=$d RUNTIME_DIRECTORY=$d/run PITR_NOW=$now STUB_START=$(seg 40) bash "$script" > "$d/out" 2>&1; rc=$?
if [ "$rc" = 3 ] && [ -z "$(ls "$d/base")" ] && [ -e "$d/wal/$(seg 1)" ] && [ ! -e "$d/stamp-base" ]; then pass "foreign system: exit 3, untouched"; else bad "foreign system (rc $rc)"; cat "$d/out" >&2; fi

# 8. first run on an empty archive binds it; an unbound archive with WAL in it is refused
d=$(fresh bind); rm -f "$d"/wal/* "$d/system-identifier"
if run "$d" && [ "$(cat "$d/system-identifier")" = 7400000000000000001 ]; then pass "empty archive bound to the system"; else bad "binding"; cat "$d/out" >&2; fi
d=$(fresh unbound); rm -f "$d/system-identifier"
PITR_DIR=$d RUNTIME_DIRECTORY=$d/run PITR_NOW=$now STUB_START=$(seg 40) bash "$script" > "$d/out" 2>&1; rc=$?
if [ "$rc" = 3 ] && [ ! -e "$d/system-identifier" ]; then pass "unbound archive with WAL refused"; else bad "unbound archive (rc $rc)"; cat "$d/out" >&2; fi

# 6. a crashed run's .partial goes, a foreign .partial-looking name stays
d=$(fresh partial); mkdir -p "$d/base/20201201T012000Z.partial" "$d/base/notes.partial"
if run "$d" && [ ! -e "$d/base/20201201T012000Z.partial" ] && [ -e "$d/base/notes.partial" ]; then pass "stale .partial removed, foreign name kept"; else bad "partial cleanup"; cat "$d/out" >&2; fi

# 9. walrecv.sh: a slot that lost the WAL after the archive's end is a GAP (exit 3, no restart); a lost connection is an ordinary failure
cat > "$stubs/pg_receivewal" <<'EOF'
#!/usr/bin/env bash
case " $* " in *" --create-slot "*) exit 0 ;; esac
case ${STUB_RECV:-ok} in
  gap) echo 'pg_receivewal: error: could not send replication command "START_REPLICATION": ERROR:  requested WAL segment 000000010000000000000003 has already been removed' >&2; exit 1 ;;
  lost) echo 'pg_receivewal: error: could not receive data from WAL stream: server closed the connection unexpectedly' >&2; exit 1 ;;
esac
exit 0
EOF
chmod +x "$stubs/pg_receivewal"
recv=$here/walrecv.sh
d=$(fresh gap); PITR_DIR=$d RUNTIME_DIRECTORY=$d/run STUB_RECV=gap bash "$recv" > "$d/out" 2>&1; rc=$?
if [ "$rc" = 3 ] && grep -q 'FAIL GAP' "$d/out"; then pass "walrecv: lost slot range is a gap, exit 3"; else bad "walrecv gap (rc $rc)"; cat "$d/out" >&2; fi
d=$(fresh lost); PITR_DIR=$d RUNTIME_DIRECTORY=$d/run STUB_RECV=lost bash "$recv" > "$d/out" 2>&1; rc=$?
if [ "$rc" = 1 ] && ! grep -q 'FAIL GAP' "$d/out"; then pass "walrecv: lost connection is an ordinary failure (restart)"; else bad "walrecv lost (rc $rc)"; cat "$d/out" >&2; fi
d=$(fresh foreign); echo 7399999999999999999 > "$d/system-identifier"; PITR_DIR=$d RUNTIME_DIRECTORY=$d/run bash "$recv" > "$d/out" 2>&1; rc=$?
if [ "$rc" = 3 ]; then pass "walrecv: archive of another system, exit 3 before streaming"; else bad "walrecv foreign (rc $rc)"; cat "$d/out" >&2; fi

[ "$fails" = 0 ] && echo "all passed" || { echo "$fails failed" >&2; exit 1; }
