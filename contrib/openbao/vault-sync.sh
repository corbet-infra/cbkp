#!/usr/bin/env bash
# Bring the newest OpenBao snapshot and the unseal file into the nixvault container, and PROVE the vault copy
# (the deployment runs it as root after the nightly backup). The material reaches the vault the way all other
# vault material does: the export directory is a nixvault source (nixvault.sources.recoveryKeys), packed
# by nixvault-assemble and written into the already-open container by nixvault-update. This script only starts that
# machinery now instead of at midnight, then reads the container back.
#
# The proof is a comparison, not a log line: every file of the export must exist in $VAULT_DIR with identical content, the export
# must hold the newest local snapshot, and the stamp vault-copy is written only if all of that holds.
#
# Environment: STATE_DIR, VAULT_DIR (the export's place inside the mounted container), COMMIT_UNIT (default nixvault-commit.service).
set -euo pipefail
umask 077

: "${STATE_DIR:?}" "${VAULT_DIR:?}"
commit_unit=${COMMIT_UNIT:-nixvault-commit.service}
export_dir=$STATE_DIR/export
stamps=$STATE_DIR/stamps
mkdir -p "$stamps"

log() { echo "openbao-vault-sync: $*"; }

# The shared lock keeps backup.sh from publishing while the export is staged.
exec 9<"$STATE_DIR/export.lock"
flock -s 9
systemctl start "$commit_unit" || { log "FAILED: $commit_unit did not succeed"; exit 1; }

newest=$(cd "$STATE_DIR/snapshots" && ls -1 -- openbao-raft-*.snap 2>/dev/null | sort | tail -n 1)
[ -n "$newest" ] || { log "FAILED: no local snapshot"; exit 1; }
[ -s "$export_dir/$newest" ] || { log "FAILED: the export does not hold the newest snapshot $newest"; exit 1; }

n=0
for f in "$newest" "$newest.sha256" openbao-unseal.age openbao-unseal.age.sha256; do
  [ -s "$VAULT_DIR/$f" ] || { log "FAILED: $f is not in the vault"; exit 1; }
  cmp -s -- "$export_dir/$f" "$VAULT_DIR/$f" || { log "FAILED: $f differs between the export and the vault"; exit 1; }
  n=$((n + 1))
done
(cd "$VAULT_DIR" && sha256sum --check --status -- "$newest.sha256" openbao-unseal.age.sha256) || { log "FAILED: the vault copy fails its checksums"; exit 1; }
log "the vault holds $newest and the unseal file ($n files identical to the export, checksums verified)"
date +%s > "$stamps/.vault-copy.new"
mv -f "$stamps/.vault-copy.new" "$stamps/vault-copy"
