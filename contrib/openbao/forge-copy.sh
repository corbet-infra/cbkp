#!/usr/bin/env bash
# The ONLINE copy of the OpenBao backup (3-2-1): the newest raft snapshot of the export directory,
# sops-encrypted to the recipients of the secrets checkout's .sops.yaml (its creation rule) and committed to the
# secrets repository through the commit wrapper, from one host only, as its operator user. The snapshot is the raft database as OpenBao stores it, already
# encrypted by the barrier; sops adds a second layer, so nothing of OpenBao is ever readable outside the circle.
# Cadence: WEEKLY (a constant of the deployment, not a knob). A snapshot is ~0.75 MB (~1 MB as sops text) and encrypted data does not
# delta-compress, so a daily commit would add ~365 MB of git history a year; weekly adds ~52 MB.
# Environment: EXPORT_DIR (the export directory), SECRETS_DIR (the secrets checkout), BRAIN_COMMIT (the commit wrapper).
set -euo pipefail
umask 077
export_dir=${EXPORT_DIR:?}; secrets=${SECRETS_DIR:?}; commit=${BRAIN_COMMIT:?}
snap=$(ls -1t "$export_dir"/openbao-raft-*.snap 2>/dev/null | head -n1 || true)
[ -n "$snap" ] || { echo "no snapshot in the export directory" >&2; exit 1; }
(cd "$export_dir" && sha256sum -c "$(basename "$snap").sha256" >/dev/null) || { echo "snapshot does not match its checksum file" >&2; exit 1; }
name=$(basename "$snap")
out=$secrets/openbao-raft-snapshot.yml
tmp=$(mktemp "$secrets/.openbao-raft.XXXXXX")
trap 'rm -f -- "$tmp" "$tmp.plain"' EXIT
{ echo "name: $name"; echo "sha256: $(sha256sum < "$snap" | cut -d' ' -f1)"; printf 'snapshot_b64: '; base64 -w0 "$snap"; echo; } > "$tmp.plain"
sops --config "$secrets/.sops.yaml" --encrypt --filename-override "$out" --input-type yaml --output-type yaml "$tmp.plain" > "$tmp"
mv -f -- "$tmp" "$out"
cd "$secrets"
"$commit" -m "openbao: raft snapshot $name (sops, weekly)" "$out"
echo "committed $name"
