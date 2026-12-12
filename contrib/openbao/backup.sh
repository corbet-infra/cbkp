#!/usr/bin/env bash
# The OpenBao backup of one host (the deployment runs it as the user openbao-backup).
#
# Where the backup material lives: on this host, in the nixvault container of the deployment, and on a laptop, which PULLS it
# (serve.sh, pull.sh). This script never pushes anywhere: no copy of the snapshot or of the unseal file leaves this host on
# its own initiative.
#
#   backup   take a raft snapshot while OpenBao is unsealed (a sealed or uninitialised OpenBao is SKIPPED with a log line), keep
#            KEEP copies here, then PUBLISH the newest snapshot, its checksum and the copy of the unseal file into $STATE_DIR/export,
#            the one directory the vault (nixvault.sources.recoveryKeys) and the laptop pull (serve.sh) read from.
#   verify   check every local copy and the export against their checksum files.
#
# What the monitor (nixbackup.monitor) sees are STAMP FILES: a file holding the epoch of the last time something
# was proven. A stamp is written only after the proof, never before and never by a failed step:
#   snapshot-local  the snapshot is on this host and matches its checksum file
#   export          the export holds that snapshot and the unseal file, each matching its checksum file
#   verify-local    every local copy re-read against its checksum
#   verify-export   the export re-read against its checksums
# The stamps vault-copy (vault-sync.sh) and the pull stamp (serve.sh) belong to the other two copies. If a step does not run
# (sealed, laptop away) its stamp ages and the monitor goes red after its limit.
#
# Environment (set by the unit): BAO_ADDR, BAO_BIN, ROLE_ID, STATE_DIR, KEEP,
# CREDENTIALS_DIRECTORY with: secret-id, unseal (the last one for the backup step only).
set -euo pipefail
umask 077

: "${BAO_ADDR:?}" "${BAO_BIN:?}" "${ROLE_ID:?}" "${STATE_DIR:?}" "${KEEP:?}"
cred=${CREDENTIALS_DIRECTORY:-} # verify runs without credentials; backup needs them (checked below)
export BAO_ADDR
snaps=$STATE_DIR/snapshots
stamps=$STATE_DIR/stamps
export_dir=$STATE_DIR/export
lock=$STATE_DIR/export.lock
mkdir -p "$snaps" "$stamps"

unseal_name=openbao-unseal.age

log() { echo "openbao-backup: $*"; }

stamp() { # stamp <name>: now, written atomically
  date +%s > "$stamps/.$1.new"
  mv -f "$stamps/.$1.new" "$stamps/$1"
}

# publish <snapshot name>: the export holds exactly the newest snapshot (+ .sha256) and the unseal file (+ .sha256), group-readable
# (the laptop pull user is in our group). Writers hold the lock exclusively, the pull and the vault sync hold it shared.
publish() {
  local name=$1 f old sum
  [ -s "$cred/unseal" ] || { log "FAILED: the unseal file is missing or empty; the export is not refreshed"; return 1; }
  exec 9>"$lock"
  flock -x 9
  (
    umask 027
    mkdir -p "$export_dir"
    cp -- "$snaps/$name" "$export_dir/.new.$name"
    cp -- "$snaps/$name.sha256" "$export_dir/.new.$name.sha256"
    cp -- "$cred/unseal" "$export_dir/.new.$unseal_name"
    sum=$(sha256sum < "$cred/unseal"); printf '%s  %s\n' "${sum%% *}" "$unseal_name" > "$export_dir/.new.$unseal_name.sha256"
    for f in "$name" "$name.sha256" "$unseal_name" "$unseal_name.sha256"; do
      chmod 0640 -- "$export_dir/.new.$f" # cp keeps the source mode (0600 snapshots, 0440 credential): the pull user reads through the group
      mv -f -- "$export_dir/.new.$f" "$export_dir/$f"
    done
  ) || { log "FAILED: the export could not be written"; return 1; }
  for old in "$export_dir"/openbao-raft-*; do
    [ -e "$old" ] || break
    case "${old##*/}" in "$name" | "$name.sha256") ;; *) rm -f -- "$old" ;; esac
  done
  check_export || return 1
  log "export holds $name and the unseal file"
  stamp export
}

check_export() { # the export against its checksum files, and the snapshot is a valid gzip archive
  local sums=0 f
  for f in "$export_dir"/*.sha256; do
    [ -e "$f" ] || break
    sums=$((sums + 1))
    (cd "$export_dir" && sha256sum --check --status -- "${f##*/}") || { log "FAILED: ${f##*/} does not match its file in the export"; return 1; }
  done
  [ "$sums" -eq 2 ] || { log "FAILED: the export should hold two checksum files, it holds $sums"; return 1; }
  for f in "$export_dir"/openbao-raft-*.snap; do gzip -t -- "$f" || { log "FAILED: the exported snapshot is not a valid gzip archive"; return 1; }; done
}

snapshot() {
  local status name tmp token
  # `bao status` exits 2 for a sealed OpenBao and still prints; the JSON is what counts
  status=$("$BAO_BIN" status -format=json || true)
  [ -n "$status" ] || { log "FAILED: OpenBao does not answer at $BAO_ADDR"; return 1; }
  if [ "$(jq -r 'if .initialized == true then "yes" else "no" end' <<<"$status")" != yes ]; then
    log "SKIPPED: OpenBao is not initialised; no snapshot taken. The monitor turns red when the last one is too old."
    return 0
  fi
  if [ "$(jq -r 'if .sealed == false then "open" else "sealed" end' <<<"$status")" != open ]; then
    log "SKIPPED: OpenBao is sealed; no snapshot taken. Unseal it. The monitor turns red when the last snapshot is too old."
    return 0
  fi

  name=openbao-raft-$(date -u +%Y%m%dT%H%M%SZ).snap
  tmp=$snaps/.incoming.$name
  rm -f -- "$snaps"/.incoming.*
  # Every step carries its own `|| return 1`: this function runs inside `||` (see the end), where `set -e` does not apply.
  token=$("$BAO_BIN" write -field=token auth/approle/login role_id="$ROLE_ID" secret_id=@"$cred/secret-id") \
    || { log "FAILED: the AppRole login did not work"; return 1; }
  BAO_TOKEN=$token "$BAO_BIN" operator raft snapshot save "$tmp" \
    || { log "FAILED: the snapshot could not be taken"; rm -f -- "$tmp"; return 1; }
  [ -s "$tmp" ] || { log "FAILED: the snapshot is empty"; rm -f -- "$tmp"; return 1; }
  gzip -t "$tmp" || { log "FAILED: the snapshot is not a valid gzip archive"; rm -f -- "$tmp"; return 1; }
  mv -- "$tmp" "$snaps/$name" || return 1
  (cd "$snaps" && sha256sum -- "$name" > "$name.sha256" && sha256sum --check --status -- "$name.sha256") \
    || { log "FAILED: $name does not match its checksum file"; return 1; }
  log "snapshot $name written, $(stat -c %s "$snaps/$name") bytes"
  stamp snapshot-local || return 1

  # local retention: the newest KEEP
  local old
  for old in $(cd "$snaps" && ls -1 -- openbao-raft-*.snap | sort | head -n "-$KEEP"); do
    rm -f -- "$snaps/$old" "$snaps/$old.sha256"
    log "pruned $old"
  done

  publish "$name"
}

verify() {
  local bad=0 f n=0
  for f in "$snaps"/openbao-raft-*.snap; do
    [ -e "$f" ] || break
    n=$((n + 1))
    if ! (cd "$snaps" && sha256sum --check --status -- "$(basename "$f").sha256"); then
      log "FAILED: $f does not match its checksum file"; bad=1
    fi
  done
  [ "$n" -ge 1 ] || { log "FAILED: no local snapshot"; bad=1; }
  if [ "$bad" = 0 ]; then log "$n local snapshot(s) verified"; stamp verify-local || return 1; fi
  if check_export; then
    log "export verified"; stamp verify-export || return 1
  else
    bad=1
  fi
  return "$bad"
}

case "${1:-}" in
  backup)
    : "${CREDENTIALS_DIRECTORY:?}"
    rc=0
    snapshot || rc=1
    exit "$rc" ;;
  verify)
    verify ;;
  *)
    echo "usage: backup.sh backup|verify" >&2; exit 64 ;;
esac
