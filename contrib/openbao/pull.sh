#!/usr/bin/env bash
# The laptop's pull of the OpenBao backup from the server (the deployment runs it as root from a timer; the
# laptop is not always reachable, which is normal). It keeps the newest COPIES copies of snapshot + unseal file, each in a
# directory of its own under $DEST/copies, all 0600/0700, on the encrypted root disk. The server end is serve.sh (forced command).
#
#   1. ask a reachable server address for `newest`; none answers: log it and end quietly (the server's monitor notices a laptop
#      that stays away too long: the pull stamp, written only by an ack)
#   2. if that snapshot is already stored: nothing to fetch; otherwise `bundle`, validate the stream (exactly four names of the
#      known shapes), extract into a scratch directory, check the checksums and that the snapshot is a gzip archive, then move
#      the copy into place and prune to COPIES
#   3. tell the server (`ack <sha256>`) so ITS monitor can see the laptop holds the newest copy
#
# Environment: SSH_KEY (decrypted private key), KNOWN_HOSTS, HOSTS (space separated server addresses, tried in order), SSH_USER,
# DEST (state directory, 0700), COPIES (default 5).
set -euo pipefail
umask 077

: "${SSH_KEY:?}" "${KNOWN_HOSTS:?}" "${HOSTS:?}" "${SSH_USER:?}" "${DEST:?}"
copies=${COPIES:-5}
dir_re='^[0-9]{8}T[0-9]{6}Z$'
sha_re='^[0-9a-f]{64}$'
snap_re='^openbao-raft-([0-9]{8}T[0-9]{6}Z)\.snap$'
mkdir -p "$DEST/copies" "$DEST/stamps"
scratch=$DEST/.incoming

log() { echo "openbao-pull: $*"; }

ssh_to() { # ssh_to <host> <command>
  ssh -F /dev/null -i "$SSH_KEY" -o IdentitiesOnly=yes -o BatchMode=yes -o StrictHostKeyChecking=yes -o UserKnownHostsFile="$KNOWN_HOSTS" \
    -o ConnectTimeout=8 -o ServerAliveInterval=10 -o ServerAliveCountMax=3 "$SSH_USER@$1" "$2"
}

clean_scratch() { # explicit names only
  local f
  for f in "$scratch"/*; do [ -e "$f" ] || [ -L "$f" ] && rm -f -- "$f"; done
  rmdir -- "$scratch" 2>/dev/null || true
  rm -f -- "$scratch.tar"
}
trap clean_scratch EXIT

prune() { # keep the newest $copies directories
  local d f
  for d in $(cd "$DEST/copies" && ls -1 | grep -E "$dir_re" | sort | head -n "-$copies"); do
    for f in "$DEST/copies/$d"/*; do [ -e "$f" ] && rm -f -- "$f"; done
    rmdir -- "$DEST/copies/$d"
    log "pruned $d"
  done
}

host= answer=
for h in $HOSTS; do
  if answer=$(ssh_to "$h" newest </dev/null 2>/dev/null); then host=$h; break; fi
done
if [ -z "$host" ]; then
  log "the server is not reachable now (or refuses): nothing to do, the next timer run tries again"
  exit 0
fi
read -r name sum extra <<<"$answer"
[[ -z ${extra:-} && $sum =~ $sha_re && $name =~ $snap_re ]] || { log "FAILED: unexpected answer to newest"; exit 1; }
[[ $name =~ $snap_re ]]
ts=${BASH_REMATCH[1]}

if [ -f "$DEST/copies/$ts/$name" ] && (cd "$DEST/copies/$ts" && sha256sum --check --status -- "$name.sha256" openbao-unseal.age.sha256 2>/dev/null); then
  log "$name is already stored"
else
  clean_scratch; mkdir -p "$scratch"
  ssh_to "$host" bundle </dev/null > "$scratch.tar" || { rm -f -- "$scratch.tar"; log "FAILED: bundle"; exit 1; }
  names=$(tar -tf "$scratch.tar" | sort | tr '\n' ' ')
  want="$name $name.sha256 openbao-unseal.age openbao-unseal.age.sha256 "
  if [ "$names" != "$(printf '%s\n' $want | sort | tr '\n' ' ')" ]; then
    rm -f -- "$scratch.tar"; log "FAILED: the stream holds unexpected names"; exit 1
  fi
  tar -C "$scratch" --no-same-owner --no-same-permissions -xf "$scratch.tar"
  rm -f -- "$scratch.tar"
  (cd "$scratch" && sha256sum --check --status -- "$name.sha256" openbao-unseal.age.sha256) || { log "FAILED: a checksum does not match"; exit 1; }
  [ "$(cut -d' ' -f1 < "$scratch/$name.sha256")" = "$sum" ] || { log "FAILED: the checksum differs from the one the server announced"; exit 1; }
  gzip -t -- "$scratch/$name" || { log "FAILED: the snapshot is not a gzip archive"; exit 1; }
  [ -s "$scratch/openbao-unseal.age" ] || { log "FAILED: the unseal file is empty"; exit 1; }
  mkdir -p "$DEST/copies/$ts"
  for f in "$name" "$name.sha256" openbao-unseal.age openbao-unseal.age.sha256; do
    chmod 0600 "$scratch/$f"
    mv -f -- "$scratch/$f" "$DEST/copies/$ts/$f"
  done
  log "stored $name"
  prune
fi

date +%s > "$DEST/stamps/.pull.new"; mv -f "$DEST/stamps/.pull.new" "$DEST/stamps/pull"
reply=$(ssh_to "$host" "ack $sum" </dev/null) || { log "the server did not ack: ${reply:-no answer}"; exit 1; }
log "$reply"
