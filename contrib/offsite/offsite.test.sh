#!/usr/bin/env bash
# The last-resort off-site backup (offsite.sh) against a throwaway PostgreSQL on a Unix socket and
# throwaway age identities, all inside one temporary directory, with fixture sources of every item kind: an export directory that also
# holds an unseal file, dumps with an older sibling, a secrets tree with .git and an unseal file, a sops file, a key tree, named files,
# two LUKS2 headers (one published, one taken live through a stub lsblk), a passphrase-locked identity stored as it is, and the
# laptop's half (seal there, receive here, the spool item). No network, no root, nothing outside the directory.
# Proves: the dry run touches no database; every stored blob decrypts with the identity to exactly its source and its tag; the unseal
# material and .git never enter a set; a trimmed LUKS header restored onto a wiped device unlocks it; an unchanged run stores nothing
# new; the retention keeps exactly the 7/4/6 sets; a set over the budget changes nothing; the unseal guard and the size bounds stop a
# run; the receiver refuses what is not a sealed copy and keeps the newest 3; a missing or stale laptop copy is reported; the check
# passes, and fails for a missing item, a stale set, a foreign recipient, a second recipient stanza and a changed byte; the arrival proof
# (prove START) passes for the run that took the newest set, and fails for a set older than the run, a flagged set, a foreign recipient, a
# missing item, a second recipient stanza and a changed byte.
# Run: bash contrib/offsite/offsite.test.sh
set -euo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
t=$(mktemp -d)
cleanup() { pg_ctl -D "$t/pg" -m immediate stop >/dev/null 2>&1 || true; rm -rf -- "$t"; }
trap cleanup EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
ok() { echo "ok: $*"; }
export LC_ALL=C TZ=UTC

# ── a throwaway PostgreSQL, socket only ──
initdb -D "$t/pg" -U offsite --auth=trust --no-locale -E UTF8 >/dev/null
mkdir "$t/sock"
pg_ctl -D "$t/pg" -l "$t/pg.log" -w -o "-k $t/sock -c listen_addresses= -c fsync=off" start >/dev/null
createdb -h "$t/sock" -U offsite offsite
export PGHOST=$t/sock PGUSER=offsite PGDATABASE=offsite
q() { psql -X -qAt -v ON_ERROR_STOP=1 -c "$1"; }

# ── identities: the recipient's, and a stand-in for the server's sops key ──
age-keygen -o "$t/id" 2>/dev/null; rcpt=$(age-keygen -y "$t/id")
age-keygen -o "$t/sops-id" 2>/dev/null; sops_rcpt=$(age-keygen -y "$t/sops-id")
age-keygen -o "$t/other" 2>/dev/null; other=$(age-keygen -y "$t/other")
mkdir -p "$t/cred"; echo unused > "$t/cred/pgpass"; cp "$t/sops-id" "$t/cred/sops-age"

# ── fixture sources ──
s=$t/src; mkdir -p "$s/export" "$s/dumps" "$s/secrets/sub" "$s/secrets/.git" "$s/pki/keys/PK" "$s/etc/ssh"
withsum() { (cd "$(dirname "$1")" && sha256sum "$(basename "$1")" > "$(basename "$1").sha256"); }
head -c 200000 /dev/urandom > "$s/export/openbao-raft-20201115T033002Z.snap"; withsum "$s/export/openbao-raft-20201115T033002Z.snap"
echo "unseal share" > "$s/export/openbao-unseal.age"; withsum "$s/export/openbao-unseal.age"
for db in vaultwarden lldap pocketid; do
  head -c 30000 /dev/urandom > "$s/dumps/pg-$db-20201114T002000Z.dump"; withsum "$s/dumps/pg-$db-20201114T002000Z.dump"
  touch -d '2 days ago' "$s/dumps/pg-$db-20201114T002000Z.dump"
  head -c 40000 /dev/urandom > "$s/dumps/pg-$db-20201115T002000Z.dump"; withsum "$s/dumps/pg-$db-20201115T002000Z.dump"
done
head -c 5000 /dev/urandom > "$s/dumps/pg-vaultwarden-pre-upgrade.dump" # not a dated dump: never picked
for f in a b sub/c; do printf 'key: %s\n' "$(head -c 3000 /dev/urandom | base64 -w0)" > "$s/secrets/$f.yml"; done
echo "[core]" > "$s/secrets/.git/config"
echo "sealed" > "$s/secrets/openbao-unseal.age"
printf 'private_key: %s\n' "$(head -c 900 /dev/urandom | base64 -w0)" > "$t/netboot.plain.yml"
printf 'creation_rules:\n  - age: %s\n' "$sops_rcpt" > "$t/sops.yaml" # its own rules: never the repository's .sops.yaml
(cd "$t" && sops --config "$t/sops.yaml" encrypt --input-type yaml --output-type yaml "$t/netboot.plain.yml") > "$s/secrets/netboot-signing.yml"
cp "$s/secrets/netboot-signing.yml" "$t/netboot.enc.yml" # the tree holds it too, encrypted
{ echo age-encryption.org/v1; echo "-> scrypt $(head -c 16 /dev/urandom | base64 -w0 | tr -d =) 18"; head -c 32 /dev/urandom | base64 -w0 | tr -d =; echo
  echo "--- $(head -c 32 /dev/urandom | base64 -w0 | tr -d =)"; head -c 200 /dev/urandom; } > "$s/secrets/offsite-master-identity.age" # the shape: age -p needs a terminal
echo 8be4df61-93ca-11d2-aa0d-00e098032b8c > "$s/pki/GUID"; head -c 3000 /dev/urandom > "$s/pki/keys/PK/PK.key"
head -c 400 /dev/urandom > "$s/etc/ssh/ssh_host_ed25519_key"; head -c 2000 /dev/urandom > "$s/etc/ssh/ssh_host_rsa_key"

# two LUKS2 "devices" (regular files): a is published like nixluks does, b only "live"
head -c 32 /dev/urandom > "$t/luks.key"
for d in a b; do
  truncate -s 20M "$t/dev-$d.img"
  cryptsetup luksFormat --batch-mode --disable-locks --type luks2 --pbkdf pbkdf2 --pbkdf-force-iterations 1000 --key-file "$t/luks.key" "$t/dev-$d.img" 2>/dev/null
done
mkdir "$t/pub"; cryptsetup luksHeaderBackup --disable-locks --header-backup-file "$t/pub/alpha.img" "$t/dev-a.img" 2>/dev/null
ua=$(blkid -c /dev/null -o value -s UUID "$t/dev-a.img"); ub=$(blkid -c /dev/null -o value -s UUID "$t/dev-b.img")
mkdir "$t/bin"
cat > "$t/bin/lsblk" <<EOF
#!/usr/bin/env bash
if [ -n "\${LSBLK_JSON:-}" ]; then exec cat "\$LSBLK_JSON"; fi
cat <<'JSON'
{"blockdevices": [
  {"path": "$t/dev-a.img", "type": "disk", "fstype": "crypto_LUKS", "uuid": "$ua", "name": "$t/dev-a.img",
   "children": [{"path": "/dev/mapper/alpha", "type": "crypt", "fstype": "zfs_member", "uuid": null, "name": "/dev/mapper/alpha"}]},
  {"path": "$t/dev-b.img", "type": "part", "fstype": "crypto_LUKS", "uuid": "$ub", "name": "$t/dev-b.img"},
  {"path": "$t/plain.img", "type": "disk", "fstype": "xfs", "uuid": "00000000-0000-0000-0000-000000000000", "name": "$t/plain.img"}
]}
JSON
EOF
chmod +x "$t/bin/lsblk"
export PATH=$t/bin:$PATH

# ── the declared items, as the module writes them ──
items() { # [MAX_OF_LLDAP] [ANOTHER_PUBLISHED_HEADER]
  jq -n --arg s "$s" --arg t "$t" --argjson lmax "${1:-1048576}" --arg extra "${2:-}" '[
    {name: "recovery-guide", kind: "text", path: ($t + "/guide.txt"), min: 64, max: 65536},
    {name: "openbao-snapshot", kind: "newest", dir: ($s + "/export"), glob: "openbao-raft-*.snap", min: 1024, max: 1048576},
    {name: "vaultwarden-dump", kind: "newest", dir: ($s + "/dumps"), glob: "pg-vaultwarden-[0-9]*.dump", min: 1024, max: 1048576},
    {name: "lldap-dump", kind: "newest", dir: ($s + "/dumps"), glob: "pg-lldap-[0-9]*.dump", min: 1024, max: $lmax},
    {name: "pocketid-dump", kind: "newest", dir: ($s + "/dumps"), glob: "pg-pocketid-[0-9]*.dump", min: 1024, max: 1048576},
    {name: "sops-tree", kind: "tree", dir: ($s + "/secrets"), exclude: [".git", "openbao-unseal.age"], min: 1024, max: 1048576},
    {name: "luks-headers", kind: "luks", published: ([($t + "/pub/alpha.img"), ($t + "/pub/missing.img")] + (if $extra == "" then [] else [$extra] end)), min: 1024, max: 4194304},
    {name: "secureboot-pki", kind: "tree", dir: ($s + "/pki"), exclude: [], min: 64, max: 65536},
    {name: "netboot-signing-key", kind: "sops", file: ($s + "/secrets/netboot-signing.yml"), min: 64, max: 65536},
    {name: "ssh-host-keys", kind: "files", paths: [($s + "/etc/ssh/ssh_host_ed25519_key"), ($s + "/etc/ssh/ssh_host_rsa_key")], min: 64, max: 65536},
    {name: "master-identity", kind: "raw", path: ($s + "/secrets/offsite-master-identity.age"), stanza: "scrypt", min: 64, max: 65536},
    {name: "laptop-luks-headers", kind: "spool", dir: ($t + "/spool"), maxAgeDays: 14, min: 1024, max: 4194304}
  ]' > "$t/items.json"
}
items
echo "RECOVERY GUIDE (fixture) $(head -c 200 /dev/urandom | base64 -w0)" > "$t/guide.txt"
export ITEMS=$t/items.json RECIPIENT=$rcpt BUDGET=$((256 * 1024 * 1024)) STATE_DIR=$t/state TAG_PY=$here/tag.py SCHEMA=$here/schema.sql
export KEEP_DAILY=7 KEEP_WEEKLY=4 KEEP_MONTHLY=6 CREDENTIALS_DIRECTORY=$t/cred MAX_AGE_DAYS=2 STAMP=$t/state/check-stamp
mkdir -p "$t/state"
run() { # SUBCOMMAND [ENV=VALUE...]: one run in a fresh runtime directory, like systemd gives each start
  local sub=$1; shift
  rm -rf -- "$t/run"; mkdir -m 0700 "$t/run"
  (cd "$t" && env RUNTIME_DIRECTORY="$t/run" "$@" bash "$here/offsite.sh" "$sub") # outside the repository: sops probes .sops.yaml upwards
}
n=$(jq length "$ITEMS")
today=$(date -u +%F)

# ── E0: the laptop's half: seal there (its own dedup key, published none: every header live), receive here ──
jq -n '[{name: "laptop-luks-headers", kind: "luks", published: [], min: 1024, max: 4194304}]' > "$t/eb-items.json"
mkdir -p "$t/eb-state" "$t/spool"
recv() { (cd "$t" && env SSH_ORIGINAL_COMMAND="$1" SPOOL_DIR="$t/spool" MAX_BYTES="${2:-4194304}" KEEP=3 bash "$here/offsite.sh" receive); }
sealed=$(run seal ITEMS="$t/eb-items.json" STATE_DIR="$t/eb-state" 2> "$t/seal.err") || { cat "$t/seal.err"; fail "seal"; }
cp "$sealed" "$t/sealed.age"; ebname=${sealed##*/}
recv "$ebname" < "$t/sealed.age" > "$t/recv.out" 2>&1 || { cat "$t/recv.out"; fail "receive"; }
[ -f "$t/spool/$ebname" ] && cmp -s "$t/spool/$ebname" "$t/sealed.age" || fail "the spool does not hold the sealed copy"
if recv "../x.age" < "$t/sealed.age" > /dev/null 2>&1; then fail "receive took a path"; fi
if echo "not age" | recv "$(printf '%064d' 0).age" > /dev/null 2>&1; then fail "receive took a non-age file"; fi
if recv "$(printf '%064d' 1).age" 100 < "$t/sealed.age" > /dev/null 2>&1; then fail "receive took a file over MAX_BYTES"; fi
[ "$(find "$t/spool" -type f | wc -l)" = 1 ] || fail "a refused copy left a file"
ok "laptop half: sealed, received; a path, a non-age file and an oversize copy refused"

# ── T: luks_trim on hard layouts: slot 0 killed with two slots left and a token, a non-default layout, LUKS1; a cut copy dies ──
lc() { cryptsetup --batch-mode --disable-locks "$@" 2>/dev/null; }
pb=(--pbkdf pbkdf2 --pbkdf-force-iterations 1000)
for k in 0 1 2; do head -c 32 /dev/urandom > "$t/k$k"; done
truncate -s 20M "$t/dev-m.img"; lc luksFormat --type luks2 "${pb[@]}" --key-file "$t/k0" "$t/dev-m.img"
lc luksAddKey "${pb[@]}" --key-file "$t/k0" "$t/dev-m.img" "$t/k1"; lc luksAddKey "${pb[@]}" --key-file "$t/k0" "$t/dev-m.img" "$t/k2"
lc luksKillSlot --key-file "$t/k1" "$t/dev-m.img" 0
echo '{"type":"cbkp-test","keyslots":["1"],"note":"fixture"}' > "$t/tok.json"; lc token import --json-file "$t/tok.json" --token-id 0 "$t/dev-m.img"
truncate -s 32M "$t/dev-n.img"; lc luksFormat --type luks2 --luks2-metadata-size 256k --luks2-keyslots-size 8m "${pb[@]}" --key-file "$t/k0" "$t/dev-n.img"
truncate -s 20M "$t/dev-l.img"; lc luksFormat --type luks1 --pbkdf-force-iterations 1000 --key-file "$t/k0" "$t/dev-l.img"
meta() { cryptsetup luksDump --disable-locks --dump-json-metadata "$1" 2>/dev/null || cryptsetup luksDump --disable-locks "$1" 2>/dev/null | tail -n +2; }
for d in m n l; do meta "$t/dev-$d.img" > "$t/meta-$d"; eval "u$d=\$(blkid -c /dev/null -o value -s UUID \"\$t/dev-\$d.img\")"; done
[ "$(jq '.keyslots | keys | length' "$t/meta-m")" = 2 ] && [ "$(jq '.tokens | length' "$t/meta-m")" = 1 ] || fail "fixture: dev-m slots or token"
jq -n --arg t "$t" --arg um "$um" --arg un "$un" --arg ul "$ul" '{blockdevices: [
  {path: ($t + "/dev-m.img"), type: "disk", fstype: "crypto_LUKS", uuid: $um, name: ($t + "/dev-m.img")},
  {path: ($t + "/dev-n.img"), type: "disk", fstype: "crypto_LUKS", uuid: $un, name: ($t + "/dev-n.img")},
  {path: ($t + "/dev-l.img"), type: "part", fstype: "crypto_LUKS", uuid: $ul, name: ($t + "/dev-l.img")}]}' > "$t/lsblk-hard.json"
jq -n '[{name: "hard-luks", kind: "luks", published: [], min: 1024, max: 67108864}]' > "$t/hard-items.json"
sealed=$(run seal ITEMS="$t/hard-items.json" STATE_DIR="$t/eb-state" LSBLK_JSON="$t/lsblk-hard.json" 2> "$t/hard.err") || { cat "$t/hard.err"; fail "seal of the hard layouts"; }
mkdir "$t/h"; age -d -i "$t/id" "$sealed" | zstd -d -q -c | tar -xf - -C "$t/h"
for d in m n l; do
  eval "u=\$u$d"; m=$t/h/$u.img
  [ "$(stat -c %s "$m")" = "$(awk -F'\t' -v u="$u" '$2 == u {print $5}' "$t/h/MANIFEST.tsv")" ] || fail "dev-$d: size against MANIFEST.tsv"
  [ "$(meta "$m")" = "$(cat "$t/meta-$d")" ] || fail "dev-$d: the trimmed header's metadata"
  dd if=/dev/zero of="$t/dev-$d.img" bs=1M count=16 conv=notrunc status=none
  lc luksHeaderRestore --header-backup-file "$m" "$t/dev-$d.img" || fail "dev-$d: restore"
  [ "$(meta "$t/dev-$d.img")" = "$(cat "$t/meta-$d")" ] || fail "dev-$d: metadata after the restore"
done
for s_k in 1:1 2:2; do lc open --test-passphrase --key-slot "${s_k%:*}" --key-file "$t/k${s_k#*:}" "$t/dev-m.img" || fail "dev-m: slot ${s_k%:*} does not open"; done
if lc open --test-passphrase --key-slot 0 --key-file "$t/k0" "$t/dev-m.img"; then fail "dev-m: the killed slot 0 opens"; fi
[ "$(cryptsetup token export --disable-locks --token-id 0 "$t/dev-m.img" 2>/dev/null | jq -c .)" = "$(jq -c . "$t/tok.json")" ] || fail "dev-m: the token"
lc open --test-passphrase --key-slot 0 --key-file "$t/k0" "$t/dev-n.img" || fail "dev-n (256k metadata, 8m keyslots) does not open"
lc open --test-passphrase --key-slot 0 --key-file "$t/k0" "$t/dev-l.img" || fail "dev-l (LUKS1) does not open"
lc luksHeaderBackup --header-backup-file "$t/full-m.img" "$t/dev-m.img"; head -c 307200 "$t/full-m.img" > "$t/cut.img" # cut inside the area of slot 1
jq -n --arg c "$t/cut.img" '[{name: "hard-luks", kind: "luks", published: [$c], min: 1024, max: 67108864}]' > "$t/cut-items.json"
if run seal ITEMS="$t/cut-items.json" STATE_DIR="$t/eb-state" LSBLK_JSON="$t/lsblk-hard.json" > /dev/null 2> "$t/cut.err"; then fail "a cut header copy was sealed"; fi
grep -q -E "ends beyond the header backup|is not a LUKS header" "$t/cut.err" || { cat "$t/cut.err"; fail "cut copy message"; }
ok "luks_trim: killed slot 0 + 2 slots + token, 256k/8m layout, LUKS1: metadata equal after restore, every slot opens; a cut copy dies"

# ── A: the dry run opens no connection ──
run push UPLOAD=0 > "$t/dry.out" 2>&1 || { cat "$t/dry.out"; fail "dry run"; }
grep -q "dry run (UPLOAD=0): $n items" "$t/dry.out" || { cat "$t/dry.out"; fail "dry run summary"; }
[ "$(q "select to_regclass('offsite_blob') is null")" = t ] || fail "the dry run created tables"
[ -s "$t/state/dedup.key" ] && [ "$(stat -c %s "$t/state/dedup.key")" = 32 ] || fail "dedup key not generated"
ok "dry run: $n items, no database"

# ── B: the first upload, then every blob decrypted and compared ──
run push UPLOAD=1 > "$t/push1.out" 2>&1 || { cat "$t/push1.out"; fail "first push"; }
[ "$(q "select count(*) from offsite_set")" = 1 ] || fail "one set expected"
[ "$(q "select count(*) from offsite_set_item where day = '$today'")" = "$n" ] || fail "set references"
[ "$(q "select count(*) from offsite_blob")" = "$n" ] || fail "blob count"
[ "$(q "select recipient from offsite_set")" = "$rcpt" ] || fail "recipient recorded"
mkdir "$t/out"
while IFS=$'\t' read -r item tag; do
  q "select translate(encode(data, 'base64'), E'\n', '') from offsite_blob where tag = decode('$tag', 'hex')" | base64 -d > "$t/out/$item.age"
  if [ "$item" = master-identity ]; then cmp -s "$t/out/$item.age" "$s/secrets/offsite-master-identity.age" || fail "identity not stored as it is"; continue; fi
  age -d -i "$t/id" "$t/out/$item.age" | zstd -d -q -c > "$t/out/$item"
  k=$t/state/dedup.key; [ "$item" = laptop-luks-headers ] && k=$t/eb-state/dedup.key
  [ "$(python3 -I "$here/tag.py" "$k" "$item" "$t/out/$item")" = "$tag" ] || fail "$item: tag of the decrypted plaintext"
  if age -d -i "$t/other" "$t/out/$item.age" >/dev/null 2>&1; then fail "$item: opens with a foreign identity"; fi
done < <(q "select item, encode(tag, 'hex') from offsite_set_item where day = '$today'" | tr '|' '\t')
cmp -s "$t/out/openbao-snapshot" "$s/export/openbao-raft-20201115T033002Z.snap" || fail "snapshot content"
for db in vaultwarden lldap pocketid; do cmp -s "$t/out/$db-dump" "$s/dumps/pg-$db-20201115T002000Z.dump" || fail "$db: not the newest dump"; done
cmp -s "$t/out/netboot-signing-key" "$t/netboot.plain.yml" || fail "netboot key: not the decrypted sops file"
cmp -s "$t/out/recovery-guide" "$t/guide.txt" || fail "recovery guide"
tar -tf "$t/out/sops-tree" | sort > "$t/tree.lst"
{ grep -qx './sub/c.yml' "$t/tree.lst" && grep -qx './netboot-signing.yml' "$t/tree.lst"; } || fail "sops tree members"
if grep -E 'unseal|\.git' "$t/tree.lst"; then fail "sops tree carries unseal material or .git"; fi
mkdir "$t/x"; tar -xf "$t/out/ssh-host-keys" -C "$t/x"
cmp -s "$t/x/${s#/}/etc/ssh/ssh_host_rsa_key" "$s/etc/ssh/ssh_host_rsa_key" || fail "ssh host key content"
mkdir "$t/l"; tar -xf "$t/out/luks-headers" -C "$t/l"
[ -f "$t/l/alpha.img" ] && [ -f "$t/l/$ub.img" ] && [ -f "$t/l/MANIFEST.tsv" ] || fail "luks members"
{ grep -qx "alpha.img"$'\t'"$ua"$'\t'"alpha"$'\t'"published"$'\t'"16777216"$'\t' "$t/l/MANIFEST.tsv" && grep -qx "$ub.img"$'\t'"$ub"$'\t\t'"live"$'\t'"16777216"$'\t' "$t/l/MANIFEST.tsv"; } || { cat "$t/l/MANIFEST.tsv"; fail "luks manifest"; }
[ "$(stat -c %s "$t/l/alpha.img")" = 16777216 ] || fail "trimmed header keeps the header backup's size"
(( $(stat -c %s "$t/out/luks-headers.age") < 2 * 1024 * 1024 )) || fail "trimmed headers are not small"
for d in a b; do # wipe the device's header, restore the trimmed one, unlock
  m=$([ $d = a ] && echo alpha.img || echo "$ub.img")
  dd if=/dev/zero of="$t/dev-$d.img" bs=1M count=16 conv=notrunc status=none
  if cryptsetup open --disable-locks --test-passphrase --key-file "$t/luks.key" "$t/dev-$d.img" 2>/dev/null; then fail "wipe of dev-$d"; fi
  cryptsetup luksHeaderRestore --disable-locks --batch-mode --header-backup-file "$t/l/$m" "$t/dev-$d.img" 2>/dev/null
  cryptsetup open --disable-locks --test-passphrase --key-file "$t/luks.key" "$t/dev-$d.img" 2>/dev/null || fail "dev-$d does not unlock with its trimmed header"
done
mkdir "$t/el"; tar -xf "$t/out/laptop-luks-headers" -C "$t/el"
[ -f "$t/el/alpha.img" ] && [ -f "$t/el/$ub.img" ] && grep -q $'\tlive\t' "$t/el/MANIFEST.tsv" || fail "the laptop copy's headers"
ok "first upload: $n blobs decrypt to their sources (the identity stored as it is), no unseal or .git, trimmed LUKS headers unlock"

# ── C: unchanged sources store nothing new ──
run push UPLOAD=1 > "$t/push2.out" 2>&1 || { cat "$t/push2.out"; fail "second push"; }
grep -q "0 new blobs" "$t/push2.out" || { cat "$t/push2.out"; fail "an unchanged run stored blobs"; }
[ "$(q "select count(*) from offsite_blob")" = "$n" ] && [ "$(q "select count(*) from offsite_set")" = 1 ] || fail "unchanged run"
ok "unchanged run: 0 new blobs"

# ── D: retention 7 daily, 4 weekly, 6 monthly over 400 fixture days ──
q "insert into offsite_set (day, host, recipient, items) select d::date, 'fixture', '$rcpt', $n from generate_series(current_date - 400, current_date - 1, '1 day') d"
q "insert into offsite_set_item (day, item, tag) select s.day, i.item, i.tag from offsite_set s, offsite_set_item i where s.host = 'fixture' and i.day = '$today'"
head -c 40000 /dev/urandom > "$s/dumps/pg-lldap-20201115T012000Z.dump"; withsum "$s/dumps/pg-lldap-20201115T012000Z.dump"
run push UPLOAD=1 > "$t/push3.out" 2>&1 || { cat "$t/push3.out"; fail "third push"; }
grep -q "1 new blobs" "$t/push3.out" || { cat "$t/push3.out"; fail "a changed item is one new blob"; }
python3 -I - "$today" > "$t/want.lst" <<'EOF'
import datetime, sys
today = datetime.date.fromisoformat(sys.argv[1])
days = [today - datetime.timedelta(n) for n in range(0, 401)]
keep = set(sorted(days, reverse=True)[:7])
for key, n in ((lambda d: d - datetime.timedelta(d.weekday()), 4), (lambda d: (d.year, d.month), 6)):
    periods = sorted({key(d) for d in days}, reverse=True)[:n]
    for p in periods:
        keep.add(min(d for d in days if key(d) == p))
print("\n".join(str(d) for d in sorted(keep)))
EOF
q "select day from offsite_set order by day" > "$t/got.lst"
diff "$t/want.lst" "$t/got.lst" || fail "retention kept other sets"
[ "$(q "select count(*) from offsite_blob")" = $((n + 1)) ] || fail "the old lldap dump is still referenced by kept sets: n+1 blobs"
ok "retention: $(wc -l < "$t/got.lst") sets kept, as 7/4/6 prescribes"

# ── E: over the budget nothing changes ──
before=$(q "select count(*), sum(size) from offsite_blob")
head -c 40000 /dev/urandom > "$s/dumps/pg-pocketid-20201115T013000Z.dump"; withsum "$s/dumps/pg-pocketid-20201115T013000Z.dump"
if run push UPLOAD=1 BUDGET=100000 > "$t/push4.out" 2>&1; then fail "a set over the budget was stored"; fi
grep -q "over the budget" "$t/push4.out" || { cat "$t/push4.out"; fail "budget message"; }
[ "$(q "select count(*), sum(size) from offsite_blob")" = "$before" ] || fail "the failed run changed the store"
ok "budget: refused loudly, store unchanged"

# ── F: guards before anything leaves ──
echo x > "$s/secrets/stray-unseal.yml"
if run push UPLOAD=0 > "$t/g1.out" 2>&1; then fail "unseal member passed"; fi
grep -q "names unseal material" "$t/g1.out" || { cat "$t/g1.out"; fail "unseal message"; }
rm "$s/secrets/stray-unseal.yml"
items 2000
if run push UPLOAD=0 > "$t/g2.out" 2>&1; then fail "size bounds passed"; fi
grep -q "lldap-dump: .* outside the declared bounds" "$t/g2.out" || { cat "$t/g2.out"; fail "bounds message"; }
items
ok "guards: unseal member and size bounds stop the run"

# ── F2: bounded loss: a failing item fails alone, the day's set is stored without it, flagged, and the unit fails ──
echo x > "$s/secrets/stray-unseal.yml"
if run push UPLOAD=1 > "$t/b1.out" 2>&1; then fail "a failed item left the run green"; fi
grep -q "1 item(s) failed and are missing from the set of $today: sops-tree" "$t/b1.out" || { cat "$t/b1.out"; fail "bounded-loss message"; }
[ "$(q "select count(*) from offsite_set_item where day = '$today' and item = 'openbao-snapshot'")" = 1 ] || fail "the snapshot was not stored"
[ "$(q "select count(*) from offsite_set_item where day = '$today' and item = 'sops-tree'")" = 0 ] || fail "the failed item is in the set"
q "select array_to_string(notes, '; ') from offsite_set where day = '$today'" | grep -q "sops-tree: failed" || fail "the set is not flagged"
rm "$s/secrets/stray-unseal.yml"
ok "bounded loss: the other items stored, the set flagged, the run red"

# ── F3: a published header without its device is kept and flagged; a published copy that differs from the device is taken live ──
truncate -s 20M "$t/dev-c.img"; lc luksFormat --type luks2 "${pb[@]}" --key-file "$t/k0" "$t/dev-c.img"
lc luksHeaderBackup --header-backup-file "$t/pub/gamma.img" "$t/dev-c.img"
lc luksAddKey "${pb[@]}" --key-file "$t/luks.key" "$t/dev-a.img" "$t/k1" # the published alpha.img is stale now
items "" "$t/pub/gamma.img"
run push UPLOAD=1 > "$t/o1.out" 2>&1 || { cat "$t/o1.out"; fail "push with an orphan header"; }
grep -q "the published copy of alpha.img differs from the live device; taken live" "$t/o1.out" || { cat "$t/o1.out"; fail "stale published copy"; }
q "select translate(encode(b.data, 'base64'), E'\n', '') from offsite_set_item i join offsite_blob b using (tag) where i.day = '$today' and i.item = 'luks-headers'" | base64 -d | age -d -i "$t/id" | zstd -d -q -c > "$t/o1.tar"
mkdir "$t/o"; tar -xf "$t/o1.tar" -C "$t/o"
grep -q $'^no-device-gamma.img\t.*\tpublished-no-device\t' "$t/o/MANIFEST.tsv" && grep -q $'^alpha.img\t.*\tlive\t' "$t/o/MANIFEST.tsv" || { cat "$t/o/MANIFEST.tsv"; fail "orphan/live in MANIFEST.tsv"; }
q "select array_to_string(notes, '; ') from offsite_set where day = '$today'" | grep -q "1 published header(s) without a live device" || fail "orphan not noted"
items
lc luksHeaderBackup --header-backup-file "$t/pub/alpha.img.new" "$t/dev-a.img"; mv -f "$t/pub/alpha.img.new" "$t/pub/alpha.img"
ok "published headers: an orphan kept and flagged, a stale copy replaced by the live header"

# ── G: the monthly check ──
expect_check_fail_early() { rm -f "$STAMP"; if run check > "$t/cf0.out" 2>&1; then fail "check passed a flagged set"; fi; grep -q "is flagged" "$t/cf0.out" || { cat "$t/cf0.out"; fail "flag message"; }; }
expect_check_fail_early
prove_() { # START [ENV=VALUE...]: the arrival proof of the run that started at START, in a fresh runtime directory
  local s=$1; shift
  rm -rf -- "$t/run"; mkdir -m 0700 "$t/run"
  (cd "$t" && env RUNTIME_DIRECTORY="$t/run" "$@" bash "$here/offsite.sh" prove "$s")
}
expect_prove_fail() { # WHAT PATTERN START [ENV...]
  local what=$1 pat=$2 s=$3; shift 3
  if prove_ "$s" "$@" > "$t/pf.out" 2>&1; then fail "prove passed with $what"; fi
  grep -q "$pat" "$t/pf.out" || { cat "$t/pf.out"; fail "prove message for $what"; }
}
expect_prove_fail "a flagged set" "is flagged" 0
s0=$(date +%s)
run push UPLOAD=1 > /dev/null 2>&1 || fail "push before check"
prove_ "$s0" > "$t/p1.out" 2>&1 || { cat "$t/p1.out"; fail "prove of this run's set"; }
grep -q "stored whole" "$t/p1.out" || { cat "$t/p1.out"; fail "prove message"; }
expect_prove_fail "a set older than the run" "before this run started" "$((s0 + 3600))"
expect_prove_fail "a foreign recipient" "not the declared recipient" "$s0" RECIPIENT="$other"
expect_prove_fail "no start" "not an epoch" ""
run check > "$t/c1.out" 2>&1 || { cat "$t/c1.out"; fail "check of a good store"; }
[ -s "$STAMP" ] || fail "check stamp"
expect_check_fail() { # WHAT PATTERN [ENV...]
  local what=$1 pat=$2; shift 2
  rm -f "$STAMP"
  if run check "$@" > "$t/cf.out" 2>&1; then fail "check passed with $what"; fi
  grep -q "$pat" "$t/cf.out" || { cat "$t/cf.out"; fail "check message for $what"; }
  [ ! -e "$STAMP" ] || fail "stamp written despite $what"
}
expect_check_fail "a stale set" "days old" MAX_AGE_DAYS=-1
expect_check_fail "a foreign recipient" "not the declared recipient" RECIPIENT="$other"
q "delete from offsite_set_item where day = '$today' and item = 'lldap-dump'"
expect_check_fail "a missing item" "missing: *lldap-dump"
expect_prove_fail "a missing item" "missing: *lldap-dump" "$s0"
run push UPLOAD=1 > /dev/null 2>&1 || fail "push to repair"
run check > /dev/null 2>&1 || fail "check after repair"
q "alter table offsite_blob drop constraint offsite_blob_sha256"
q "alter table offsite_blob drop constraint offsite_blob_size"
echo x | age -r "$rcpt" -r "$other" > "$t/two.age"
# the pocketid blob of today is referenced by today's set only (it changed in E): replacing the dump lets the next push drop it
pid="(select tag from offsite_set_item where day = '$today' and item = 'pocketid-dump')"
[ "$(q "select count(*) from offsite_set_item where tag = $pid")" = 1 ] || fail "fixture: pocketid blob shared"
q "update offsite_blob set data = decode('$(base64 -w0 "$t/two.age")', 'base64') where tag = $pid"
q "update offsite_blob set sha256 = sha256(data), size = octet_length(data) where tag = $pid"
expect_check_fail "two recipient stanzas" "with one X25519 stanza"
expect_prove_fail "two recipient stanzas" "with one X25519 stanza" 0
head -c 40000 /dev/urandom > "$s/dumps/pg-pocketid-20201115T014000Z.dump"; withsum "$s/dumps/pg-pocketid-20201115T014000Z.dump"
run push UPLOAD=1 > /dev/null 2>&1 || fail "push with a new dump"
run check > /dev/null 2>&1 || fail "check after the new dump"
ok "check: passes on a good store; fails on stale, foreign recipient, missing item, two stanzas"
ok "prove: passes for this run's set; fails on a flagged set, a set older than the run, foreign recipient, missing item, two stanzas"

# ── H: the laptop copy away and stale ──
for i in 1 2 3 4; do
  e=$(printf '%064x' "$i").age; age -r "$rcpt" -o "$t/e$i.age" < /dev/null
  recv "$e" < "$t/e$i.age" > /dev/null || fail "receive $i"; touch -d "$((10 - i)) minutes ago" "$t/spool/$e"
done
[ "$(find "$t/spool" -name '*.age' | wc -l)" = 3 ] || fail "the spool keeps the newest 3"
rm -f "$t/spool"/*.age
run push UPLOAD=1 > "$t/h1.out" 2>&1 || { cat "$t/h1.out"; fail "push without a laptop copy"; }
grep -q "laptop-luks-headers: no copy" "$t/h1.out" || { cat "$t/h1.out"; fail "absent copy message"; }
expect_check_fail "no laptop copy" "missing: *laptop-luks-headers"
recv "$ebname" < "$t/sealed.age" > /dev/null || fail "receive again"
touch -d '20 days ago' "$t/spool/$ebname"
run push UPLOAD=1 > /dev/null 2>&1 || fail "push with a stale copy"
expect_check_fail "a stale laptop copy" "20 days old, older than 14 days"
touch "$t/spool/$ebname"
run push UPLOAD=1 > /dev/null 2>&1 || fail "push with a fresh copy"
run check > /dev/null 2>&1 || fail "check with a fresh copy"
ok "laptop copy: the newest 3 kept; absent and stale are reported by the check; fresh passes"

# ── I: a byte changed on the server (last: it needs the constraints gone) ──
q "update offsite_blob set data = overlay(data placing '\x00'::bytea from 300 for 1) where tag = (select tag from offsite_set_item where day = '$today' and item = 'openbao-snapshot')"
expect_check_fail "a changed byte" "do not hash"
expect_prove_fail "a changed byte" "do not hash" 0
ok "check and prove: fail on a changed byte"
echo "all offsite tests passed"
