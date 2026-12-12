#!/usr/bin/env bash
# The FORCED COMMAND of the one ssh key the laptop pulls the OpenBao backup with (user
# openbao-pull on the server). Whatever the client asks for (SSH_ORIGINAL_COMMAND), only these verbs run, all read-only apart
# from the one stamp:
#
#   newest        prints "<snapshot name> <sha256>" of the exported snapshot: lets the client skip a transfer it does not need.
#   bundle        a tar stream of the export and nothing else: the newest snapshot, its checksum file, the unseal file (age-encrypted
#                 already) and its checksum file. Nothing outside the export directory is reachable.
#   ack <sha256>  the client verified its copy of the snapshot with that checksum. If it is the exported one, the stamp
#                 STAMP_NAME is written (the monitor's proof that the laptop holds the newest copy); otherwise "stale".
#
# Environment: EXPORT_DIR, LOCK (the export lock of backup.sh), STAMPS_DIR (writable stamp directory of this user), STAMP_NAME
# (the file name of the pull stamp in STAMPS_DIR).
set -euo pipefail
umask 027

dir=${EXPORT_DIR:?}
lock=${LOCK:?}
stamps=${STAMPS_DIR:?}
stamp=${STAMP_NAME:?}
cmd=${SSH_ORIGINAL_COMMAND:-}
verb=${cmd%% *}
arg=
[ "$cmd" = "$verb" ] || arg=${cmd#* }

snap_re='^openbao-raft-[0-9]{8}T[0-9]{6}Z\.snap$'
sha_re='^[0-9a-f]{64}$'

die() { echo "refused: $*" >&2; exit "${2:-2}"; }

# One shared lock for the whole call: backup.sh publishes under the exclusive one, so a reader never sees half a publication.
exec 9<"$lock" || die "no lock file"
flock -s 9

snapshot_name() { # the one exported snapshot, or nothing
  local f n=0 found=
  for f in "$dir"/openbao-raft-*.snap; do
    [ -e "$f" ] || break
    f=${f##*/}
    [[ $f =~ $snap_re ]] || die "unexpected file $f in the export" 3
    n=$((n + 1)); found=$f
  done
  [ "$n" -eq 1 ] || die "the export holds $n snapshots, not one" 3
  printf '%s' "$found"
}

snapshot_sum() { # snapshot_sum <name>: from the checksum file, checked against the file itself
  local name=$1 sum
  sum=$(cut -d' ' -f1 < "$dir/$name.sha256")
  [[ $sum =~ $sha_re ]] || die "the checksum file of $name is malformed" 3
  [ "$(sha256sum < "$dir/$name" | cut -d' ' -f1)" = "$sum" ] || die "$name does not match its checksum file" 3
  printf '%s' "$sum"
}

case "$verb" in
  newest | bundle) [ -z "$arg" ] || die "$verb takes no argument" ;;
esac

case "$verb" in
  newest)
    name=$(snapshot_name); sum=$(snapshot_sum "$name")
    echo "$name $sum" ;;
  bundle)
    name=$(snapshot_name); snapshot_sum "$name" >/dev/null
    for f in openbao-unseal.age openbao-unseal.age.sha256; do [ -s "$dir/$f" ] || die "the export lacks $f" 3; done
    exec tar -C "$dir" --owner=0 --group=0 --numeric-owner -cf - -- "$name" "$name.sha256" openbao-unseal.age openbao-unseal.age.sha256 ;;
  ack)
    [[ $arg =~ $sha_re ]] || die "ack needs a sha256"
    name=$(snapshot_name); sum=$(snapshot_sum "$name")
    if [ "$arg" = "$sum" ]; then
      date +%s > "$stamps/.$stamp.new"
      mv -f "$stamps/.$stamp.new" "$stamps/$stamp"
      echo "acked $name"
    else
      echo "stale: the newest snapshot is $name"; exit 4
    fi ;;
  *)
    die "unknown verb" ;;
esac
