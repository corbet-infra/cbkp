#!/usr/bin/env bash
# The WAL stream of a PostgreSQL cluster into the archive. Every WAL record the cluster writes arrives here as it is written: the
# open segment is <name>.partial and becomes <name> when it is full. Nothing is on a clock: the stream is the event, and a segment switch is the
# cluster's own (archive_timeout stays 0).
# The physical slot keeps the cluster's WAL while this process is away, up to the cluster's existing max_slot_wal_keep_size. Past that the slot is
# invalidated: the stream can never continue where the archive ends. That is a GAP: exit 3 (no restart), the WAL stamp ages and the monitor
# pages; a person starts a new range (the restore runbook, "a gap in the WAL"). Any other end (lost connection, a pod that moved) is a
# normal exit: systemd starts the unit again and prep.sh reads the pod address afresh (--no-loop leaves the retry to systemd).
# Environment: PITR_DIR (as this account sees it), PITR_SLOT, RUNTIME_DIRECTORY (conninfo from prep.sh).
set -uo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
bash "$here/guard.sh" slot || exit $?
err=${RUNTIME_DIRECTORY:?}/receivewal.err
pg_receivewal -D "${PITR_DIR:?}/wal" --slot="${PITR_SLOT:-pitr_walrecv}" --no-loop \
  -d "$(cat "$RUNTIME_DIRECTORY/conninfo")" 2> "$err"
rc=$?
cat "$err" >&2   # without --verbose pg_receivewal writes only when it ends, so the journal loses nothing by the delay
if grep -qE 'has already been removed|has been invalidated|can no longer get changes' "$err"; then
  echo "FAIL GAP: the slot cannot serve the WAL after the archive's end; start a new range (see the restore runbook)" >&2
  exit 3
fi
exit "$rc"
