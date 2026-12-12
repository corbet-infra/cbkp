#!/usr/bin/env bash
# Tests of the OpenBao backup scripts (backup.sh, serve.sh, pull.sh, vault-sync.sh) without a machine: a fake `bao`, a fake `ssh`
# that runs serve.sh directly, a fake `systemctl` that plays nixvault-commit. Run: bash contrib/openbao/openbao-backup.test.sh
# What it proves, besides the happy paths: the backup never touches a network client (no ssh, scp, rsync, curl, nc is ever called),
# the export holds exactly the newest snapshot and the unseal file, the forced command refuses every other request, and the
# laptop-side pull validates what it receives.
set -uo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
pass=0 fail=0
ok() { pass=$((pass + 1)); }
bad() { fail=$((fail + 1)); echo "FAIL: $*"; }
check() { # check <name> <command...>
  local name=$1; shift
  if "$@" >/dev/null 2>&1; then ok; else bad "$name"; fi
}
checkno() { local name=$1; shift; if "$@" >/dev/null 2>&1; then bad "$name"; else ok; fi; }

bin=$tmp/bin; mkdir -p "$bin"
net_marker=$tmp/network-was-used
for tool in scp rsync curl nc wget sftp; do
  printf '#!/bin/sh\necho %s >> "%s"\nexit 1\n' "$tool" "$net_marker" > "$bin/$tool"; chmod +x "$bin/$tool"
done
# fake bao: initialised/sealed state from $tmp/bao-state
cat > "$bin/bao" <<'FAKE'
#!/bin/sh
case "$1" in
  status) st=$(cat "$BAO_STATE"); case "$st" in open) echo '{"initialized":true,"sealed":false}'; exit 0;; sealed) echo '{"initialized":true,"sealed":true}'; exit 2;; esac ;;
  write) echo faketoken ;;
  operator) shift 4; printf 'raft-data-%s' "$(date +%s%N)" | gzip > "$1" ;;
esac
FAKE
chmod +x "$bin/bao"
export PATH="$bin:$PATH"
export BAO_STATE=$tmp/bao-state

mkdirs() { rm -rf -- "$tmp/state" "$tmp/cred"; mkdir -p "$tmp/state" "$tmp/cred"; echo open > "$BAO_STATE"; echo s3cret > "$tmp/cred/secret-id"; echo "age-encrypted-bytes" > "$tmp/cred/unseal"; }
run_backup() { # run_backup <mode>; fresh snapshot name each time needs distinct seconds
  BAO_ADDR=http://127.0.0.1:8200 BAO_BIN=$bin/bao ROLE_ID=raft-snapshot STATE_DIR=$tmp/state KEEP=3 CREDENTIALS_DIRECTORY=$tmp/cred \
    bash "$here/backup.sh" "$1"
}
exp=$tmp/state/export

# --- backup.sh -------------------------------------------------------------------------------------------------------------
mkdirs
check "backup succeeds" run_backup backup
check "export has the unseal file" test -s "$exp/openbao-unseal.age"
check "export has its checksum" test -s "$exp/openbao-unseal.age.sha256"
n=$(ls "$exp"/openbao-raft-*.snap | wc -l); [ "$n" = 1 ] && ok || bad "export holds one snapshot, has $n"
check "export checksum of the unseal file is right" bash -c "cd '$exp' && sha256sum --check --status openbao-unseal.age.sha256"
check "stamp snapshot-local" test -s "$tmp/state/stamps/snapshot-local"
check "stamp export" test -s "$tmp/state/stamps/export"
check "only the stamps of a backup run are written" bash -c "[ \"\$(ls '$tmp/state/stamps' | sort | tr '\\n' ' ')\" = 'export snapshot-local ' ]"
check "the export is group-readable, not world-readable" bash -c "[ \"\$(stat -c %a '$exp/openbao-unseal.age')\" = 640 ]"
for f in "$exp"/*; do [ "$(stat -c %a "$f")" = 640 ] && ok || bad "export file mode 0640: $f"; done
checkno "no network client was called by the backup" test -e "$net_marker"
sleep 1; run_backup backup >/dev/null 2>&1; sleep 1; run_backup backup >/dev/null 2>&1; sleep 1; run_backup backup >/dev/null 2>&1
n=$(ls "$exp"/openbao-raft-*.snap | wc -l); [ "$n" = 1 ] && ok || bad "after four runs the export still holds one snapshot, has $n"
n=$(ls "$tmp/state/snapshots"/openbao-raft-*.snap | wc -l); [ "$n" = 3 ] && ok || bad "retention keeps KEEP=3, has $n"
newest=$(ls "$tmp/state/snapshots"/openbao-raft-*.snap | sort | tail -n 1); newest=${newest##*/}
check "the export holds the newest snapshot" test -s "$exp/$newest"
check "verify passes" run_backup verify
check "verify needs no credentials (the verify unit has none)" env -u CREDENTIALS_DIRECTORY BAO_ADDR=x BAO_BIN=$bin/bao ROLE_ID=r STATE_DIR=$tmp/state KEEP=3 bash "$here/backup.sh" verify
checkno "backup refuses to run without credentials" env -u CREDENTIALS_DIRECTORY BAO_ADDR=x BAO_BIN=$bin/bao ROLE_ID=r STATE_DIR=$tmp/state KEEP=3 bash "$here/backup.sh" backup
check "stamp verify-export" test -s "$tmp/state/stamps/verify-export"
printf 'x' >> "$exp/openbao-unseal.age"
checkno "verify fails on a damaged export" run_backup verify
printf 'age-encrypted-bytes\n' > "$exp/openbao-unseal.age"

# sealed: skipped, export untouched
before=$(cat "$tmp/state/stamps/export"); echo sealed > "$BAO_STATE"; sleep 1
check "sealed is skipped with success" run_backup backup
[ "$(cat "$tmp/state/stamps/export")" = "$before" ] && ok || bad "a skipped run must not move the export stamp"
echo open > "$BAO_STATE"

# missing unseal credential: the run fails and the export stamp stays
before=$(cat "$tmp/state/stamps/export"); rm -f "$tmp/cred/unseal"; sleep 1
checkno "a missing unseal file fails the run" run_backup backup
[ "$(cat "$tmp/state/stamps/export")" = "$before" ] && ok || bad "a failed export must not move the stamp"
echo "age-encrypted-bytes" > "$tmp/cred/unseal"

# --- serve.sh --------------------------------------------------------------------------------------------------------------
mkdirs; run_backup backup >/dev/null 2>&1
touch "$tmp/state/export.lock"; mkdir -p "$tmp/pullstamps"
serve() { SSH_ORIGINAL_COMMAND=$1 EXPORT_DIR=$exp LOCK=$tmp/state/export.lock STAMPS_DIR=$tmp/pullstamps STAMP_NAME=laptop-pull bash "$here/serve.sh"; }
name=$(ls "$exp"/openbao-raft-*.snap); name=${name##*/}
sum=$(cut -d' ' -f1 < "$exp/$name.sha256")
[ "$(serve newest)" = "$name $sum" ] && ok || bad "newest answers name and checksum"
names=$(serve bundle | tar -tf - | sort | tr '\n' ' ')
[ "$names" = "$name $name.sha256 openbao-unseal.age openbao-unseal.age.sha256 " ] && ok || bad "bundle holds exactly four files: $names"
for evil in "" "id" "bundle; cat /etc/passwd" "get ../../etc/passwd" "put x y" "newest && id" "ack"; do
  checkno "refused: '$evil'" serve "$evil"
done
# "bundle; ..." is the verb "bundle;" and must not match
checkno "no stamp before an ack" test -e "$tmp/pullstamps/laptop-pull"
checkno "a wrong ack is stale" serve "ack $(printf 'a%.0s' $(seq 64))"
checkno "a wrong ack writes no stamp" test -e "$tmp/pullstamps/laptop-pull"
check "the right ack" serve "ack $sum"
check "the right ack writes the stamp" test -s "$tmp/pullstamps/laptop-pull"
# a damaged snapshot is not handed out
cp "$exp/$name" "$tmp/keep.snap"; printf 'junk' >> "$exp/$name"
checkno "a damaged snapshot is refused (bundle)" serve bundle
checkno "a damaged snapshot is refused (newest)" serve newest
cp "$tmp/keep.snap" "$exp/$name"

# --- pull.sh (fake ssh runs serve.sh) --------------------------------------------------------------------------------------
cat > "$bin/ssh" <<FAKE
#!/bin/bash
[ -e "$tmp/unreachable" ] && exit 255
for last; do :; done
echo "\$last" >> "$tmp/ssh-verbs"
SSH_ORIGINAL_COMMAND=\$last EXPORT_DIR=$exp LOCK=$tmp/state/export.lock STAMPS_DIR=$tmp/pullstamps STAMP_NAME=laptop-pull exec bash "$here/serve.sh"
FAKE
chmod +x "$bin/ssh"
rm -f "$tmp/pullstamps/laptop-pull"
pull() { SSH_KEY=/dev/null KNOWN_HOSTS=/dev/null HOSTS="192.0.2.1 192.0.2.2" SSH_USER=openbao-pull DEST=$tmp/laptop COPIES=3 bash "$here/pull.sh"; }
check "first pull" pull
ts=${name#openbao-raft-}; ts=${ts%.snap}
check "the copy is stored" test -s "$tmp/laptop/copies/$ts/$name"
check "the unseal file is stored" test -s "$tmp/laptop/copies/$ts/openbao-unseal.age"
[ "$(stat -c %a "$tmp/laptop/copies/$ts/$name")" = 600 ] && ok || bad "copy mode 0600"
[ "$(stat -c %a "$tmp/laptop/copies/$ts")" = 700 ] && ok || bad "copy dir mode 0700"
[ "$(stat -c %a "$tmp/laptop")" = 700 ] && ok || bad "state dir mode 0700"
check "the pull stamp" test -s "$tmp/laptop/stamps/pull"
check "the server's ack stamp" test -s "$tmp/pullstamps/laptop-pull"
: > "$tmp/ssh-verbs"; check "second pull" pull
checkno "an up-to-date pull does not fetch again" grep -q '^bundle' "$tmp/ssh-verbs"
check "an up-to-date pull still acks" grep -q '^ack ' "$tmp/ssh-verbs"
for i in 1 2 3 4; do sleep 1; run_backup backup >/dev/null 2>&1; pull >/dev/null 2>&1; done
n=$(ls "$tmp/laptop/copies" | wc -l); [ "$n" = 3 ] && ok || bad "the laptop keeps COPIES=3, has $n"
check "no scratch left behind" bash -c "! ls -A '$tmp/laptop' | grep -q incoming"
touch "$tmp/unreachable"; before=$(cat "$tmp/laptop/stamps/pull")
check "an unreachable server is not an error" pull
[ "$(cat "$tmp/laptop/stamps/pull")" = "$before" ] && ok || bad "an unreachable run must not move the pull stamp"
rm -f "$tmp/unreachable"
# a stream with a foreign member is refused
cat > "$bin/ssh" <<FAKE
#!/bin/bash
for last; do :; done
case "\$last" in
  newest) echo "$name $sum" ;;
  bundle) d=\$(mktemp -d); cp "$exp/$name" "$exp/$name.sha256" "$exp/openbao-unseal.age" "$exp/openbao-unseal.age.sha256" "\$d/"; echo x > "\$d/evil"; tar -C "\$d" -cf - . ;;
  *) echo ack ;;
esac
FAKE
rm -rf -- "$tmp/laptop2"; mkdir -p "$tmp/laptop2"
checkno "a stream with unexpected members is refused" env SSH_KEY=/dev/null KNOWN_HOSTS=/dev/null HOSTS=h SSH_USER=u DEST=$tmp/laptop2 bash "$here/pull.sh"
checkno "nothing was stored from the refused stream" bash -c "ls '$tmp/laptop2/copies' | grep -q ."

# --- vault-sync.sh ---------------------------------------------------------------------------------------------------------
mkdirs; run_backup backup >/dev/null 2>&1; touch "$tmp/state/export.lock"
rm -f "$bin/ssh"
vault=$tmp/vault/recoveryKeys/export; mkdir -p "$vault"
cat > "$bin/systemctl" <<FAKE
#!/bin/bash
# plays nixvault-commit: stage the export into the "container"
[ -e "$tmp/commit-fails" ] && exit 1
cp -f "$tmp/state/export"/* "$vault/"
FAKE
chmod +x "$bin/systemctl"
vsync() { STATE_DIR=$tmp/state VAULT_DIR=$vault bash "$here/vault-sync.sh"; }
check "vault sync" vsync
check "stamp vault-copy" test -s "$tmp/state/stamps/vault-copy"
rm -f "$tmp/state/stamps/vault-copy" "$vault"/*
echo stale > "$vault/leftover"; touch "$tmp/commit-fails"
checkno "a failed commit fails the sync" vsync
checkno "a failed commit leaves no stamp" test -e "$tmp/state/stamps/vault-copy"
rm -f "$tmp/commit-fails"
cat > "$bin/systemctl" <<FAKE
#!/bin/bash
cp -f "$tmp/state/export"/* "$vault/"; printf 'x' >> "$vault/openbao-unseal.age"
FAKE
checkno "a vault copy that differs from the export fails" vsync
checkno "no stamp for a differing vault copy" test -e "$tmp/state/stamps/vault-copy"
# the export lags behind the newest snapshot (a failed publish): no stamp
cat > "$bin/systemctl" <<FAKE
#!/bin/bash
cp -f "$tmp/state/export"/* "$vault/"
FAKE
sleep 1; echo sealed > "$BAO_STATE"; echo open > "$BAO_STATE"
cp "$tmp/state/snapshots/$(ls "$tmp/state/snapshots" | grep snap\$ | tail -n 1)" "$tmp/state/snapshots/openbao-raft-29991231T235959Z.snap"
echo "x  openbao-raft-29991231T235959Z.snap" > "$tmp/state/snapshots/openbao-raft-29991231T235959Z.snap.sha256"
checkno "an export that lags the newest local snapshot fails" vsync

echo "openbao-backup tests: $pass passed, $fail failed"
[ "$fail" = 0 ]
