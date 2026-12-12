#!/usr/bin/env bash
# The base backup of a PostgreSQL cluster for point-in-time recovery, once a night before the dataset's snapshot.
# A base backup is the starting point of a recovery: restore one, then replay the WAL archive (walrecv.sh) up to the chosen moment.
#   1. pg_basebackup over the replication connection of prep.sh, tar format, zstd on this side, WAL of the backup included (-X stream), so each
#      backup restores on its own even if the archive has a gap; SHA256 manifest. Written to base/<stamp>.partial.
#   2. pg_verifybackup checks every file against the manifest (tar format, WAL parsing off: the WAL is inside a compressed tar).
#   3. Only a verified backup is renamed to base/<stamp>; then the stamp `stamp-base` (epoch) is written for the monitor.
#   4. Retention, by need: keep every backup of the last PITR_KEEP_DAYS days (default 7) plus the newest one older than that, so the window is
#      never shorter than the days; remove the older ones and the archived WAL before the oldest kept backup's start (pg_archivecleanup).
#      The dataset's own snapshots keep what is removed here for their own span.
#   A failed run removes its .partial and leaves everything else as it was: no retention step runs without a new verified backup.
#   guard.sh runs first: an archive of another system is not touched (exit 3).
# Environment: PITR_DIR (as this account sees it), RUNTIME_DIRECTORY (conninfo from prep.sh), PITR_KEEP_DAYS, PITR_NOW (tests only: epoch).
set -uo pipefail
umask 077
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
dir=${PITR_DIR:?PITR_DIR is not set}; base=$dir/base; wal=$dir/wal
keep=${PITR_KEEP_DAYS:-7}; now=${PITR_NOW:-$(date +%s)}
case $keep$now in *[!0-9]*) echo "FAIL PITR_KEEP_DAYS and PITR_NOW must be whole numbers" >&2; exit 1 ;; esac
conn=$(cat "${RUNTIME_DIRECTORY:?}/conninfo") || exit 1
bash "$here/guard.sh" || exit $?
stamp=$(date -u -d "@$now" +%Y%m%dT%H%M%SZ)
new=$base/$stamp.partial

# leftovers of a crashed run: only our own .partial names
for p in "$base"/*.partial; do
  [ -e "$p" ] || continue
  [[ $(basename "$p") =~ ^[0-9]{8}T[0-9]{6}Z\.partial$ ]] && rm -rf -- "$p"
done

mkdir -m 0700 -- "$new" || exit 1
if ! pg_basebackup -d "$conn" -D "$new" -Ft --compress=zstd -X stream --checkpoint=fast --manifest-checksums=SHA256 --label="pitr-$stamp"; then
  echo "FAIL pg_basebackup" >&2; rm -rf -- "$new"; exit 1
fi
if ! pg_verifybackup --format=tar --no-parse-wal "$new"; then
  echo "FAIL pg_verifybackup: the backup is not kept" >&2; rm -rf -- "$new"; exit 1
fi
mv -- "$new" "$base/$stamp" || exit 1
echo "$now" > "$dir/.stamp-base.new" && mv -f -- "$dir/.stamp-base.new" "$dir/stamp-base"
echo "base backup $stamp verified"

# retention: names sort by time; cutoff in the same format
cutoff=$(date -u -d "@$((now - keep * 86400))" +%Y%m%dT%H%M%SZ)
mapfile -t all < <(find "$base" -mindepth 1 -maxdepth 1 -type d -regextype posix-extended -regex '.*/[0-9]{8}T[0-9]{6}Z' -printf '%f\n' | sort)
older=(); kept=()
for b in "${all[@]}"; do if [[ $b < $cutoff ]]; then older+=("$b"); else kept+=("$b"); fi; done
# the newest backup older than the cutoff stays, so the window reaches back the full number of days
if [ "${#older[@]}" -gt 0 ]; then kept=("${older[-1]}" "${kept[@]}"); unset 'older[-1]'; fi
oldest=${kept[0]}
# the first WAL file the oldest kept backup needs, from its backup_label (inside base.tar.zst)
first=$(tar --zstd -xOf "$base/$oldest/base.tar.zst" backup_label 2>/dev/null | sed -n 's/^START WAL LOCATION: .* (file \([0-9A-F]\{24\}\))$/\1/p')
if [[ ! $first =~ ^[0-9A-F]{24}$ ]]; then
  echo "FAIL no START WAL LOCATION in $oldest/backup_label: nothing is removed" >&2; exit 1
fi
for b in "${older[@]}"; do rm -rf -- "${base:?}/$b" && echo "removed base backup $b (older than $keep days, not the newest such)"; done
pg_archivecleanup "$wal" "$first" && echo "WAL before $first removed (needed from $oldest on)"
