#!/usr/bin/env bash
# The archive's guard, run by walrecv.sh and basebackup.sh before they touch it.
# The archive belongs to ONE PostgreSQL system: its identifier is recorded in <PITR_DIR>/system-identifier at the first start. A different
# identifier (the cluster made anew by initdb) ends with exit 3 and a FAIL line instead of mixing two clusters' WAL under the same file names;
# a person moves the old archive aside (the restore runbook, "a new cluster"). Exit 3 is the units' "needs a person" status:
# systemd does not restart on it (RestartPreventExitStatus), the monitor pages when the stamps age.
# With the argument `slot` it also creates the physical slot of the stream once (--if-not-exists).
# Environment: PITR_DIR, PITR_SLOT, RUNTIME_DIRECTORY (conninfo from prep.sh).
set -uo pipefail
umask 077
dir=${PITR_DIR:?PITR_DIR is not set}; slot=${PITR_SLOT:-pitr_walrecv}
conn=$(cat "${RUNTIME_DIRECTORY:?}/conninfo") || exit 1
# IDENTIFY_SYSTEM over the replication connection: systemid|timeline|xlogpos|dbname
sysid=$(psql "$conn replication=true" -XAt -F'|' -c IDENTIFY_SYSTEM | cut -d'|' -f1)
case $sysid in ''|*[!0-9]*) echo "FAIL cannot read the system identifier" >&2; exit 1 ;; esac
mkdir -p -m 0700 "$dir/wal" "$dir/base" || exit 1
if [ -s "$dir/system-identifier" ]; then
  known=$(cat "$dir/system-identifier")
  [ "$known" = "$sysid" ] || { echo "FAIL the cluster is system $sysid, this archive belongs to $known: not mixed; move wal/ and base/ aside (see the restore runbook)" >&2; exit 3; }
else
  if [ -n "$(ls -A "$dir/wal")" ]; then echo "FAIL wal/ holds files but there is no system-identifier: not touched" >&2; exit 3; fi
  echo "$sysid" > "$dir/system-identifier" || exit 1
  echo "archive bound to system $sysid"
fi
if [ "${1:-}" = slot ]; then
  pg_receivewal -d "$conn" --slot="$slot" --create-slot --if-not-exists || exit 1
fi
exit 0
