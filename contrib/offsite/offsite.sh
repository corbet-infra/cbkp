#!/usr/bin/env bash
# The last-resort off-site backup of one host. Subcommands:
#
# push   builds today's SET of the declared items (ITEMS, a JSON list the module writes) and stores it in the off-site PostgreSQL:
#   1. each item's plaintext is materialised in $RUNTIME_DIRECTORY (this unit's tmpfs, 0700, removed by systemd when the unit stops);
#      a key or a dump never touches a disk and is never printed
#   2. its dedup tag = HMAC-SHA256(dedup key, "corbet-offsite-v2" 0x00 item 0x00 plaintext) (tag.py). The key, $STATE_DIR/dedup.key, is
#      32 random bytes generated on the first run; it never leaves the server and no restore needs it (a lost key costs one full upload)
#   3. only an item whose tag the store does not hold yet is compressed (zstd -19) and encrypted (age) to the ONE recipient; its header
#      must be exactly one X25519 stanza and its size within the item's declared bounds before it may leave the host
#   4. ONE transaction: the new blobs, the day's set and its references, the retention (KEEP_DAILY / KEEP_WEEKLY / KEEP_MONTHLY sets), the
#      removal of blobs no set references, and the budget: above BUDGET bytes of ciphertext in all, the transaction raises and nothing
#      changes. The server's CHECK constraints refuse a blob whose bytes do not hash to the sha256 sent with it.
#   UPLOAD=0 stops after step 3 and prints the measured sizes (the gate before the first upload): no database connection is opened.
#
# check  the monthly proof, without decrypting (no machine holds the identity): the newest set is at most MAX_AGE_DAYS old, encrypted to
#   RECIPIENT and references exactly the declared items; every stored blob hashes to its sha256 on the server and starts with a header of
#   one X25519 stanza; the newest set's blobs are downloaded and hashed here as well; every size lies within its item's bounds; every set
#   is whole; the total is within BUDGET and no more sets are kept than the retention allows. Writes STAMP only when every step passed.
#
# prove START  the arrival proof of the push that started at START (epoch), run after every successful push by the proof unit of
#   nixbackup.backups with the push's own credential: the newest set was taken by this run on this host, for RECIPIENT, carries no note,
#   references exactly the declared items, and every blob of it is intact on the server (sha256, size, an age header with its one stanza).
#
# seal     the laptop's half: ITEMS holds ONE item; it is built, tagged under the laptop's own
#   dedup key and sealed (zstd -19, age to RECIPIENT) there; the path of $RUNTIME_DIRECTORY/out/<tag>.age goes to stdout for the push to the server.
# receive  the server's door for such a copy (the forced command of the user offsite-spool): SSH_ORIGINAL_COMMAND is <64 hex>.age, the bytes come
#   on stdin; only an age file for one X25519 recipient within MAX_BYTES is kept, in SPOOL_DIR, the newest KEEP of them.
#
# Item kinds: text, newest, tree, files, sops, luks (built here, then sealed), raw (a file that is already an age file, stored as it is: the
# passphrase-locked identity, stanza scrypt) and spool (the newest copy another host sealed, stored as it is; absent: left out of the set,
# which the check reports). Items may declare `stanza` (X25519 or scrypt) and `maxAgeDays` (the check's limit on the source's age).
#
# Environment: ITEMS RECIPIENT BUDGET KEEP_DAILY KEEP_WEEKLY KEEP_MONTHLY; push: UPLOAD STATE_DIR TAG_PY SCHEMA; check: STAMP MAX_AGE_DAYS;
# prove: ITEMS RECIPIENT and RUNTIME_DIRECTORY;
# with a database: PGHOST PGPORT PGDATABASE PGUSER (PGSSLMODE=verify-full for a network host) and the credential `pgpass` (the role's
# password, one line) in $CREDENTIALS_DIRECTORY; an item of kind sops: the credential `sops-age` (an age identity that opens the file);
# seal: ITEMS RECIPIENT STATE_DIR TAG_PY; receive: SPOOL_DIR MAX_BYTES KEEP.
set -euo pipefail
umask 077

die() { echo "offsite: $*" >&2; exit 1; }
psql_() { psql -X -v ON_ERROR_STOP=1 -qAt "$@"; }
# GNU tar with every varying field fixed: the same files give the same bytes, so the same tag
tar_() { tar --sort=name --owner=0 --group=0 --numeric-owner --mtime=@0 --format=gnu "$@"; }

pg_env() {
  : "${CREDENTIALS_DIRECTORY:?}" "${PGHOST:?}"
  case $PGHOST in
    /*) ;; # a Unix socket: local, no TLS
    *) [ "${PGSSLMODE:-}" = verify-full ] || die "PGSSLMODE must be verify-full for the network host $PGHOST" ;;
  esac
  PGPASSWORD=$(head -n1 "$CREDENTIALS_DIRECTORY/pgpass"); export PGPASSWORD
}

# An age v1 file with exactly ONE stanza of the given type (default X25519: one recipient, no passphrase, no second key; scrypt: one
# passphrase and nothing else). An X25519 stanza does not name its recipient, so which key it is cannot be read from the ciphertext; the
# module encrypts to the declared constant and records it per set.
age_header_ok() { # FILE [X25519|scrypt]
  local l1 l2 l3 l4 r2
  case ${2:-X25519} in
    X25519) r2='^-> X25519 [A-Za-z0-9+/]{43}$' ;;
    scrypt) r2='^-> scrypt [A-Za-z0-9+/]{22} [0-9]{1,2}$' ;;
    *) return 1 ;;
  esac
  local r3='^[A-Za-z0-9+/]{43}$' r4='^--- [A-Za-z0-9+/]{43}$'
  local top; top=$(head -c 512 -- "$1" | head -n 4) || return 1
  { IFS= read -r l1 && IFS= read -r l2 && IFS= read -r l3 && IFS= read -r l4; } <<<"$top" || return 1
  [ "$l1" = age-encryption.org/v1 ] && [[ $l2 =~ $r2 ]] && [[ $l3 =~ $r3 ]] && [[ $l4 =~ $r4 ]]
}

# OpenBao's unseal key never travels next to its snapshot: a member or a source whose name says unseal stops the run.
no_unseal_members() {
  if tar -tf "$1" | grep -qi unseal; then die "$2: a member names unseal material; it is never part of the off-site set"; fi
}

# shellcheck disable=SC2153 # ITEMS comes from the environment (checked by push and check)
bounds() { # ITEM -> "min max" (bytes of ciphertext), or nothing for an item no longer declared
  jq -r --arg n "$1" '.[] | select(.name == $n) | "\(.min) \(.max)"' "$ITEMS"
}

stanza_of() { # ITEM -> the stanza type its stored bytes carry (X25519 unless the item declares otherwise)
  local s; s=$(jq -r --arg n "$1" '.[] | select(.name == $n) | .stanza // "X25519"' "$ITEMS")
  echo "${s:-X25519}"
}

dedup_key() { # the machine-held key of the tags: generated once, never leaves the host, no restore needs it
  local key=$STATE_DIR/dedup.key
  if [ ! -s "$key" ]; then
    head -c 32 /dev/urandom > "$key.new" && mv -f -- "$key.new" "$key"
    echo "a new dedup key: every item is stored once again" >&2
  fi
  echo "$key"
}

in_bounds() { # ITEM SIZE: the size lies within the item's declared bounds (else a line on stderr, status 1)
  local b; b=$(bounds "$1")
  [ -n "$b" ] || return 0
  (( $2 >= ${b% *} && $2 <= ${b#* } )) || { echo "offsite: $1: $2 bytes of ciphertext lie outside the declared bounds ${b% *}..${b#* }" >&2; return 1; }
}
within() { in_bounds "$@" || exit 1; }

copy_range() { # SRC DST OFFSET LENGTH: one 4 KiB-aligned range of SRC into the same place of DST, then compared byte for byte
  local o=$3 n=$4
  (( o % 4096 == 0 && n % 4096 == 0 && n > 0 )) || die "$1: LUKS area $o+$n is not 4 KiB aligned"
  (( o + n <= $(stat -c %s -- "$1") )) || die "$1: LUKS area $o+$n ends beyond the header backup"
  dd if="$1" of="$2" bs=4096 skip=$((o / 4096)) seek=$((o / 4096)) count=$((n / 4096)) conv=notrunc,sparse status=none
  cmp -s -i "$o:$o" -n "$n" -- "$1" "$2" || die "$1: range $o+$n differs after the copy"
}

# A LUKS2 header backup (cryptsetup luksHeaderBackup) is 16 MiB per disk, nearly all of it the keyslot area's random filler: 17
# headers are 272 MiB and do not compress. Only the two metadata copies (binary header + JSON, which hold the tokens and digests too) and
# the areas of ALL keyslots the metadata lists (every type: passphrase, recovery, TPM/machine keys, reencryption) are ever read (open,
# luksDump, luksHeaderRestore), ~284 KiB per disk and slot here. DST keeps exactly those bytes at their offsets, zeros (holes) elsewhere,
# and is proven before use: every kept range is byte-identical to SRC, as many areas were copied as the metadata lists keyslots, and DST
# parses to the same metadata. A LUKS1 header is kept whole.
luks_trim() {
  local src=$1 dst=$2 meta hdr areas want got=0 r
  if ! cryptsetup isLuks --type luks2 -- "$src"; then
    cryptsetup isLuks -- "$src" || die "$src is not a LUKS header"
    cp --sparse=always -- "$src" "$dst"
    return
  fi
  meta=$(cryptsetup luksDump --dump-json-metadata -- "$src")
  hdr=$(( 2 * (4096 + $(jq -r .config.json_size <<<"$meta")) )) # the binary header + JSON area, twice (primary and secondary)
  areas=$(jq -r '.keyslots[] | .area | "\(.offset) \(.size)"' <<<"$meta")
  want=$(jq -r '.keyslots | length' <<<"$meta")
  truncate -s "$(stat -c %s -- "$src")" -- "$dst"
  copy_range "$src" "$dst" 0 "$hdr"
  if [ -n "$areas" ]; then
    while read -r r; do copy_range "$src" "$dst" "${r% *}" "${r#* }"; got=$((got + 1)); done <<<"$areas"
  fi
  (( got == want )) || die "$src: $got keyslot areas copied, the metadata lists $want keyslots"
  [ "$(cryptsetup luksDump --dump-json-metadata -- "$dst")" = "$meta" ] || die "$src: the trimmed header does not parse to the same metadata"
}

meta_of() { # DEVICE-OR-FILE: its LUKS metadata as text to compare (LUKS2: the JSON; LUKS1: the dump without its first line, which names the path)
  cryptsetup luksDump --dump-json-metadata -- "$1" 2>/dev/null || cryptsetup luksDump -- "$1" | tail -n +2
}

# Every LUKS device of the live host (disks and partitions with a LUKS signature, from lsblk). A device nixluks publishes (the declared
# destinations, matched by UUID) takes the published copy only when its metadata equals the live device's; otherwise, and for a device
# nixluks does not publish, luksHeaderBackup now. A published header without a live device (a disk that is not attached) is kept as well,
# marked in MANIFEST.tsv and noted on the set, which the monthly check reports. A published header is read ONCE, in one 16 MiB read, into
# the tmpfs: a ZFS dataset (16M records, primarycache=metadata) re-reads the whole record for every small read (70 s and 57 GB for 16 probes).
build_luks() {
  local j=$1 out=$2 d=$work/luks p=$work/luks-published f u path uuid mapper member how byid orphans=0
  local -A pubname=()
  mkdir "$d" "$p"
  while IFS= read -r f; do
    [ -f "$f" ] || continue
    dd if="$f" of="$work/copy.img" bs=16M iflag=fullblock status=none
    u=$(blkid -c /dev/null -o value -s UUID -- "$work/copy.img") || die "luks-headers: $f carries no UUID"
    [[ $u =~ ^[0-9a-f-]{36}$ ]] || die "luks-headers: $f carries no LUKS UUID"
    luks_trim "$work/copy.img" "$p/$u.img"
    rm -f -- "$work/copy.img"
    pubname[$u]=$(basename "$f")
  done < <(jq -r '.published[]' <<<"$j")
  local lines=() devices
  devices=$(lsblk -J -p -o PATH,TYPE,FSTYPE,UUID,NAME | jq -r '
    [.. | objects | select(.fstype? == "crypto_LUKS" and (.type == "disk" or .type == "part"))
      | [.path, (.uuid // ""), ((.children // []) | map(select(.type == "crypt")) | (.[0].name // "") | sub("^/dev/mapper/"; ""))]]
    | unique | .[] | @tsv')
  while IFS=$'\t' read -r path uuid mapper; do
    [ -n "$path" ] || continue
    [[ $uuid =~ ^[0-9a-f-]{36}$ ]] || die "luks-headers: $path has no readable LUKS UUID"
    [[ $mapper =~ ^[A-Za-z0-9_.-]*$ ]] || die "luks-headers: unexpected mapper name of $path"
    member=${mapper:-$uuid}.img
    if [ -f "$p/$uuid.img" ] && [ "$(meta_of "$path")" = "$(meta_of "$p/$uuid.img")" ]; then
      mv -- "$p/$uuid.img" "$d/$member"; how=published
    else
      [ ! -f "$p/$uuid.img" ] || { echo "luks-headers: the published copy of $member differs from the live device; taken live" >&2; rm -f -- "$p/$uuid.img"; }
      cryptsetup luksHeaderBackup --header-backup-file "$work/copy.img" "$path"
      luks_trim "$work/copy.img" "$d/$member"
      rm -f -- "$work/copy.img"; how=live
    fi
    byid=$({ find /dev/disk/by-id -maxdepth 1 -lname "*/${path##*/}" -printf '%f\n' 2>/dev/null || true; } | sort | paste -sd, -)
    lines+=("$(printf '%s\t%s\t%s\t%s\t%s\t%s' "$member" "$uuid" "$mapper" "$how" "$(stat -c %s -- "$d/$member")" "$byid")")
  done <<<"$devices"
  (( ${#lines[@]} > 0 )) || die "luks-headers: no LUKS device on this host"
  for f in "$p"/*.img; do
    [ -e "$f" ] || continue
    u=$(basename "$f" .img); member=no-device-${pubname[$u]}
    mv -- "$f" "$d/$member"; orphans=$((orphans + 1))
    echo "luks-headers: the published header ${pubname[$u]} belongs to no live device; kept as $member" >&2
    lines+=("$(printf '%s\t%s\t%s\t%s\t%s\t%s' "$member" "$u" "" "published-no-device" "$(stat -c %s -- "$d/$member")" "")")
  done
  (( orphans == 0 )) || notes+=("$(jq -r .name <<<"$j"): $orphans published header(s) without a live device, kept (MANIFEST.tsv)")
  rmdir -- "$p"
  { printf 'member\tuuid\tmapper\tsource\tsize\tby-id\n'; printf '%s\n' "${lines[@]}" | sort -t $'\t' -k2,2; } > "$d/MANIFEST.tsv"
  tar_ --sparse -C "$d" -cf "$out" .
}

# INDEX: the plaintext of item INDEX of ITEMS into $work/plain/<name>. Kinds raw and spool instead name the bytes to store as they are
# (asis[name]); spool names its tag (tag[name]) or marks itself absent (skip[name]). newest, raw and spool record the source's mtime (stime).
build_item() {
  local j name kind out dir glob src want e p
  j=$(jq -c ".[$1]" "$ITEMS"); name=$(jq -r .name <<<"$j"); kind=$(jq -r .kind <<<"$j")
  out=$work/plain/$name
  case $kind in
    text) cp -- "$(jq -r .path <<<"$j")" "$out" ;;
    newest) # the newest file of a directory whose writer leaves <file>.sha256 beside it; copied once, then checked against it
      dir=$(jq -r .dir <<<"$j"); glob=$(jq -r .glob <<<"$j")
      src=$(find "$dir" -maxdepth 1 -type f -name "$glob" -printf '%T@\t%p\n' | sort -n | tail -n1 | cut -f2-)
      [ -n "$src" ] || die "$name: no file $glob in $dir"
      case ${src##*/} in *unseal*) die "$name: the source $src names unseal material" ;; esac
      cp -- "$src" "$out"
      want=$(cut -d' ' -f1 -- "$src.sha256") || die "$name: $src has no checksum file"
      [ "$(sha256sum < "$out" | cut -d' ' -f1)" = "$want" ] || die "$name: the copy of $src does not match its checksum file"
      stime[$name]=$(stat -c %Y -- "$src")
      ;;
    raw) # a file that is already an age file of the declared stanza (the passphrase-locked identity): stored exactly as it is
      src=$(jq -r .path <<<"$j")
      cp -- "$src" "$out"
      age_header_ok "$out" "$(jq -r '.stanza // "X25519"' <<<"$j")" || die "$name: $src is not an age file with one $(jq -r '.stanza // "X25519"' <<<"$j") stanza"
      asis[$name]=$out; stime[$name]=$(stat -c %Y -- "$src")
      ;;
    spool) # the newest copy another host sealed (seal/receive): stored as it is, its file name is its tag
      dir=$(jq -r .dir <<<"$j")
      src=$({ find "$dir" -maxdepth 1 -type f -regextype posix-extended -regex '.*/[0-9a-f]{64}\.age' -printf '%T@\t%p\n' 2>/dev/null || true; } | sort -n | tail -n1 | cut -f2-)
      if [ -z "$src" ]; then echo "$name: no copy in $dir yet; left out of this set" >&2; skip[$name]=1; notes+=("$name: no copy delivered yet"); return; fi
      cp -- "$src" "$work/ct/$name.age"
      age_header_ok "$work/ct/$name.age" || die "$name: $src is not an age file for exactly one X25519 recipient"
      src=${src##*/}; tag[$name]=${src%.age}
      asis[$name]=$work/ct/$name.age; stime[$name]=$(stat -c %Y -- "$dir/$src")
      return
      ;;
    tree) # a directory, files only (the excluded names are never read)
      local ex=()
      while IFS= read -r e; do ex+=("--exclude=./$e"); done < <(jq -r '.exclude[]' <<<"$j")
      tar_ --anchored "${ex[@]}" -C "$(jq -r .dir <<<"$j")" -cf "$out" .
      no_unseal_members "$out" "$name"
      ;;
    files) # named files, stored with their absolute path (without the leading /)
      local rel=()
      while IFS= read -r p; do [ -f "$p" ] || die "$name: $p is missing"; rel+=("${p#/}"); done < <(jq -r '.paths[]' <<<"$j")
      tar_ -C / -cf "$out" "${rel[@]}"
      no_unseal_members "$out" "$name"
      ;;
    sops) # a sops file, decrypted with this host's own age identity
      : "${CREDENTIALS_DIRECTORY:?}"
      SOPS_AGE_KEY_FILE=$CREDENTIALS_DIRECTORY/sops-age sops -d -- "$(jq -r .file <<<"$j")" > "$out"
      ;;
    luks) build_luks "$j" "$out" ;;
    *) die "$name: unknown kind $kind" ;;
  esac
  [ -s "$out" ] || die "$name: the plaintext is empty"
}

# One item in its own process (push runs one per item): a failing item fails alone, the others still make the day's set. Writes
# $work/meta/<name>: asis=, stime=, tag=, skip=, note= lines for push.
build_one() {
  : "${ITEMS:?}"
  work=${RUNTIME_DIRECTORY:?}
  local name; local -A tag=() asis=() stime=() skip=(); local notes=()
  name=$(jq -r ".[$1].name" "$ITEMS")
  build_item "$1"
  {
    [ -z "${asis[$name]:-}" ] || echo "asis=${asis[$name]}"
    [ -z "${stime[$name]:-}" ] || echo "stime=${stime[$name]}"
    [ -z "${tag[$name]:-}" ] || echo "tag=${tag[$name]}"
    [ -z "${skip[$name]:-}" ] || echo "skip=1"
    local x; for x in "${notes[@]}"; do echo "note=$x"; done
  } > "$work/meta/$name"
}

push() {
  : "${ITEMS:?}" "${RECIPIENT:?}" "${BUDGET:?}" "${UPLOAD:?}" "${STATE_DIR:?}" "${TAG_PY:?}" "${SCHEMA:?}"
  : "${KEEP_DAILY:?}" "${KEEP_WEEKLY:?}" "${KEEP_MONTHLY:?}"
  work=${RUNTIME_DIRECTORY:?}
  [[ $RECIPIENT =~ ^age1[0-9a-z]{58}$ ]] || die "RECIPIENT is not an age X25519 recipient"
  local host day key n i name t ct size sha new=0 newbytes=0 k v
  host=$(uname -n); [[ $host =~ ^[a-z0-9.-]+$ ]] || die "unexpected host name"
  day=$(date -u +%F)
  key=$(dedup_key)
  mkdir -p "$work/plain" "$work/ct" "$work/meta"
  n=$(jq length "$ITEMS"); (( n > 0 )) || die "no item declared"
  local built=() names=() failed=() notes=(); local -A tag=() stored=() asis=() stime=() skip=() ctof=() sizeof=() shaof=()
  for ((i = 0; i < n; i++)); do
    name=$(jq -r ".[$i].name" "$ITEMS")
    [[ $name =~ ^[a-z0-9-]+$ ]] || die "item $i: invalid name"
    if ! bash "${BASH_SOURCE[0]}" build "$i"; then failed+=("$name"); continue; fi
    while IFS='=' read -r k v; do
      case $k in
        asis) asis[$name]=$v ;; stime) stime[$name]=$v ;; tag) tag[$name]=$v ;; skip) skip[$name]=1 ;; note) notes+=("$v") ;;
      esac
    done < "$work/meta/$name"
    [ -z "${skip[$name]:-}" ] || continue
    if [ -z "${tag[$name]:-}" ] && ! tag[$name]=$(python3 -I "$TAG_PY" "$key" "$name" "$work/plain/$name"); then failed+=("$name"); continue; fi
    built+=("$name")
  done

  if [ "$UPLOAD" = 1 ]; then
    pg_env
    psql_ -f "$SCHEMA"
    while IFS= read -r t; do [ -n "$t" ] && stored[$t]=1; done < <(psql_ -c "select encode(tag, 'hex') from offsite_blob")
  fi

  # sealing: what the store does not hold yet; an item that fails here fails alone, like a build
  for name in "${built[@]}"; do
    t=${tag[$name]}
    if [ -n "${stored[$t]:-}" ]; then echo "$name: unchanged (${t:0:12})" >&2; rm -f -- "$work/plain/$name"; names+=("$name"); continue; fi
    if [ -n "${asis[$name]:-}" ]; then
      ct=${asis[$name]}
    else
      ct=$work/ct/$name.age
      if ! zstd -19 -q -c -- "$work/plain/$name" | age -r "$RECIPIENT" -o "$ct"; then echo "offsite: $name: sealing failed" >&2; failed+=("$name"); continue; fi
    fi
    if ! age_header_ok "$ct" "$(stanza_of "$name")"; then
      echo "offsite: $name: the stored bytes are not an age file with one $(stanza_of "$name") stanza" >&2; failed+=("$name"); continue
    fi
    size=$(stat -c %s -- "$ct")
    in_bounds "$name" "$size" || { failed+=("$name"); continue; }
    sha=$(sha256sum < "$ct" | cut -d' ' -f1)
    echo "$name: $(if [ -f "$work/plain/$name" ]; then echo "$(stat -c %s -- "$work/plain/$name") bytes plain,"; else echo "stored as it is,"; fi) $size bytes stored (${t:0:12})" >&2
    [ -n "${asis[$name]:-}" ] || rm -f -- "$work/plain/$name" # the plaintext; an item stored as it is keeps its one copy for the upload
    ctof[$name]=$ct sizeof[$name]=$size shaof[$name]=$sha
    new=$((new + 1)); newbytes=$((newbytes + size)); names+=("$name")
  done
  n=${#names[@]}
  for name in "${failed[@]}"; do notes+=("$name: failed, not in this set (journalctl -u offsite-backup on this host)"); done
  local notelist="" x
  for x in "${notes[@]}"; do x=${x//[^A-Za-z0-9 :(),._\/-]/}; notelist+="${notelist:+, }'$x'"; done

  local sql=$work/tx.sql
  {
    echo 'begin;'
    for name in "${names[@]}"; do
      [ -n "${ctof[$name]:-}" ] || continue
      if [ "$UPLOAD" = 1 ]; then
        ct=${ctof[$name]}
        base64 -w0 -- "$ct" > "$ct.b64"
        # shellcheck disable=SC2016 # the backtick is psql's: it reads the file into the variable
        printf '\\set data `cat %s`\n' "$ct.b64"
        printf "insert into offsite_blob (tag, sha256, size, data) values (decode('%s', 'hex'), decode('%s', 'hex'), %s, decode(:'data', 'base64')) on conflict (tag) do nothing;\n" "${tag[$name]}" "${shaof[$name]}" "${sizeof[$name]}"
        echo '\unset data'
      fi
    done
    echo "delete from offsite_set where day = '$day';"
    echo "insert into offsite_set (day, host, recipient, items, notes) values ('$day', '$host', '$RECIPIENT', $n, array[$notelist]::text[]);"
    for name in "${names[@]}"; do
      echo "insert into offsite_set_item (day, item, tag, source_time) values ('$day', '$name', decode('${tag[$name]}', 'hex'), $([ -n "${stime[$name]:-}" ] && echo "to_timestamp(${stime[$name]})" || echo null));"
    done
    cat <<SQL
with ranked as (
  select day,
    row_number() over (order by day desc) as newest,
    dense_rank() over (order by date_trunc('week', day) desc) as week, row_number() over (partition by date_trunc('week', day) order by day) as in_week,
    dense_rank() over (order by date_trunc('month', day) desc) as month, row_number() over (partition by date_trunc('month', day) order by day) as in_month
  from offsite_set)
delete from offsite_set s using ranked r
  where s.day = r.day and not (r.newest <= $KEEP_DAILY or (r.week <= $KEEP_WEEKLY and r.in_week = 1) or (r.month <= $KEEP_MONTHLY and r.in_month = 1));
delete from offsite_blob b where not exists (select 1 from offsite_set_item i where i.tag = b.tag);
do \$\$ declare total bigint; begin
  select coalesce(sum(size), 0) into total from offsite_blob;
  if total > $BUDGET then raise exception 'offsite: the store would hold % bytes of ciphertext, over the budget of % bytes; nothing was changed', total, $BUDGET; end if;
end \$\$;
commit;
SQL
  } > "$sql"

  (( n > 0 )) || die "no item could be built: no set stored"
  if [ "$UPLOAD" != 1 ]; then
    (( newbytes <= BUDGET )) || die "one set alone is $newbytes bytes of ciphertext, over the budget of $BUDGET bytes"
    echo "dry run (UPLOAD=0): $n items, $newbytes bytes of ciphertext; no database contacted"
    (( ${#failed[@]} == 0 )) || die "${#failed[@]} item(s) failed: ${failed[*]}"
    return
  fi
  psql_ -f "$sql"
  local refs total sets
  refs=$(psql_ -c "select count(*) from offsite_set_item where day = '$day'")
  [ "$refs" = "$n" ] || die "the stored set of $day references $refs items, not $n"
  read -r total sets < <(psql_ -F ' ' -c "select coalesce((select sum(size) from offsite_blob), 0), (select count(*) from offsite_set)")
  echo "set $day stored: $n items, $new new blobs ($newbytes bytes); the store holds $total of $BUDGET bytes in $sets sets"
  (( ${#notes[@]} == 0 )) || printf 'note: %s\n' "${notes[@]}" >&2
  (( ${#failed[@]} == 0 )) || die "${#failed[@]} item(s) failed and are missing from the set of $day: ${failed[*]} (the set is stored without them; no stamp)"
  mkdir -p "$STATE_DIR/stamps"
  date +%s > "$STATE_DIR/stamps/push.new" && mv -f -- "$STATE_DIR/stamps/push.new" "$STATE_DIR/stamps/push"
}

check() {
  : "${ITEMS:?}" "${RECIPIENT:?}" "${BUDGET:?}" "${STAMP:?}" "${MAX_AGE_DAYS:?}" "${KEEP_DAILY:?}" "${KEEP_WEEKLY:?}" "${KEEP_MONTHLY:?}"
  work=${RUNTIME_DIRECTORY:?}
  pg_env
  local row day rcpt items agedays declared stored t item nitems size ok hdr sha got total sets bad
  row=$(psql_ -F $'\t' -c "select day, recipient, items, current_date - day from offsite_set order by day desc limit 1")
  [ -n "$row" ] || die "no set is stored"
  IFS=$'\t' read -r day rcpt items agedays <<<"$row"
  (( agedays <= MAX_AGE_DAYS )) || die "the newest set ($day) is $agedays days old"
  [ "$rcpt" = "$RECIPIENT" ] || die "the newest set ($day) was encrypted to $rcpt, not the declared recipient"
  declared=$(jq -r '.[].name' "$ITEMS" | LC_ALL=C sort)
  stored=$(psql_ -c "select item from offsite_set_item where day = '$day'" | LC_ALL=C sort)
  [ "$declared" = "$stored" ] || die "the newest set ($day) does not reference exactly the declared items:
$(diff <(echo "$declared") <(echo "$stored") | grep '^[<>]' | sed 's/^</  missing:/; s/^>/  not declared:/')"
  [ "$items" = "$(wc -l <<<"$stored")" ] || die "the newest set ($day) says $items items"
  local flagged; flagged=$(psql_ -c "select array_to_string(notes, '; ') from offsite_set where day = '$day'")
  [ -z "$flagged" ] || die "the newest set ($day) is flagged: $flagged"
  bad=$(psql_ -c "select s.day from offsite_set s left join offsite_set_item i using (day) group by s.day, s.items having count(i.item) <> s.items")
  [ -z "$bad" ] || die "sets that are not whole: $bad"

  # every blob: the server's hash of its bytes, its header, its size against its item's bounds; no blob without a set
  psql_ -F $'\t' -c "select encode(b.tag, 'hex'), coalesce(min(i.item), ''), count(distinct i.item), b.size,
      b.sha256 = sha256(b.data) and b.size = octet_length(b.data), translate(encode(substring(b.data from 1 for 512), 'base64'), E'\n', '')
    from offsite_blob b left join offsite_set_item i using (tag) group by b.tag order by 1" > "$work/blobs.tsv"
  local nblobs=0
  while IFS=$'\t' read -r t item nitems size ok hdr; do
    nblobs=$((nblobs + 1))
    [ "$nitems" = 1 ] || die "blob ${t:0:12} is referenced by $nitems item names (none: an orphan)"
    [ "$ok" = t ] || die "blob ${t:0:12} ($item): the stored bytes do not hash to its sha256 or differ from its size"
    base64 -d <<<"$hdr" > "$work/head"
    age_header_ok "$work/head" "$(stanza_of "$item")" || die "blob ${t:0:12} ($item): not an age file with one $(stanza_of "$item") stanza"
    within "$item" "$size"
  done < "$work/blobs.tsv"
  (( nblobs > 0 )) || die "no blob is stored"

  # the newest set end to end: every byte downloaded and hashed here
  while IFS=$'\t' read -r item t sha; do
    psql_ -c "select translate(encode(data, 'base64'), E'\n', '') from offsite_blob where tag = decode('$t', 'hex')" | base64 -d > "$work/blob"
    got=$(sha256sum < "$work/blob" | cut -d' ' -f1)
    [ "$got" = "$sha" ] || die "$item of $day: the downloaded bytes do not hash to the stored sha256"
    age_header_ok "$work/blob" "$(stanza_of "$item")" || die "$item of $day: not an age file with one $(stanza_of "$item") stanza"
  done < <(psql_ -F $'\t' -c "select i.item, encode(i.tag, 'hex'), encode(b.sha256, 'hex') from offsite_set_item i join offsite_blob b using (tag) where i.day = '$day'")
  rm -f -- "$work/blob" "$work/head"

  # sources with a declared age limit (the laptop's copy: the laptop is away for days, not for weeks)
  local limit days
  while IFS=$'\t' read -r item days; do
    limit=$(jq -r --arg n "$item" '.[] | select(.name == $n) | .maxAgeDays // empty' "$ITEMS")
    [ -n "$limit" ] || continue
    [ -n "$days" ] || die "$item of $day: no source time recorded"
    (( days <= limit )) || die "$item of $day: its source is $days days old, older than $limit days"
  done < <(psql_ -F $'\t' -c "select item, (extract(epoch from now() - source_time) / 86400)::bigint from offsite_set_item where day = '$day'")

  read -r total sets < <(psql_ -F ' ' -c "select coalesce((select sum(size) from offsite_blob), 0), (select count(*) from offsite_set)")
  (( total <= BUDGET )) || die "the store holds $total bytes, over the budget of $BUDGET"
  (( sets <= KEEP_DAILY + KEEP_WEEKLY + KEEP_MONTHLY )) || die "$sets sets are kept, more than the retention allows"
  echo "check passed: newest set $day ($items items), $nblobs blobs, $total of $BUDGET bytes, $sets sets"
  date +%s > "$STAMP.new" && mv -f -- "$STAMP.new" "$STAMP"
}

prove() { # START: the arrival proof of the push that started at START (epoch; nixbackup.backups, run by backup-proof-offsite-backup with
  # the push's own credential): the newest set was taken by THIS run, on this host, for the declared recipient, without a note, it
  # references exactly the declared items, and the server holds every blob of it with the bytes its sha256 and size describe and an age
  # header with the item's one stanza. The monthly check stays the deep one (every byte downloaded, the budget, the retention).
  : "${ITEMS:?}" "${RECIPIENT:?}"
  local start=${1:-} host row day taken shost rcpt items notes declared stored item intact hdr
  [[ $start =~ ^[0-9]+$ ]] || die "prove: the run's start is not an epoch: '$start'"
  work=${RUNTIME_DIRECTORY:?}
  pg_env
  host=$(uname -n)
  row=$(psql_ -F $'\t' -c "select day, extract(epoch from taken_at)::bigint, host, recipient, items, array_to_string(notes, '; ') from offsite_set order by taken_at desc limit 1")
  [ -n "$row" ] || die "prove: no set is stored"
  IFS=$'\t' read -r day taken shost rcpt items notes <<<"$row"
  # the set is written at the end of the run; 60 s allow for the two clocks (the server's now() against this host's start)
  (( taken + 60 >= start )) || die "prove: the newest set ($day) was taken at $(date -u -d "@$taken" +%FT%TZ), before this run started at $(date -u -d "@$start" +%FT%TZ)"
  [ "$shost" = "$host" ] || die "prove: the newest set ($day) is from $shost, not $host"
  [ "$rcpt" = "$RECIPIENT" ] || die "prove: the newest set ($day) was encrypted to $rcpt, not the declared recipient"
  [ -z "$notes" ] || die "prove: the newest set ($day) is flagged: $notes"
  declared=$(jq -r '.[].name' "$ITEMS" | LC_ALL=C sort)
  stored=$(psql_ -c "select item from offsite_set_item where day = '$day'" | LC_ALL=C sort)
  [ "$declared" = "$stored" ] || die "prove: the set of $day does not reference exactly the declared items:
$(diff <(echo "$declared") <(echo "$stored") | grep '^[<>]' | sed 's/^</  missing:/; s/^>/  not declared:/')"
  [ "$items" = "$(wc -l <<<"$stored")" ] || die "prove: the set of $day says $items items"
  while IFS=$'\t' read -r item intact hdr; do
    [ "$intact" = t ] || die "prove: $item of $day: the server's bytes do not hash to the stored sha256 or differ from the stored size"
    base64 -d <<<"$hdr" > "$work/head"
    age_header_ok "$work/head" "$(stanza_of "$item")" || die "prove: $item of $day: not an age file with one $(stanza_of "$item") stanza"
  done < <(psql_ -F $'\t' -c "select i.item, b.sha256 = sha256(b.data) and b.size = octet_length(b.data),
      translate(encode(substring(b.data from 1 for 512), 'base64'), E'\n', '') from offsite_set_item i join offsite_blob b using (tag) where i.day = '$day'")
  rm -f -- "$work/head"
  echo "prove: the set of $day ($items items), taken $(date -u -d "@$taken" +%FT%TZ) by this run, is stored whole"
}

seal() {
  : "${ITEMS:?}" "${RECIPIENT:?}" "${STATE_DIR:?}" "${TAG_PY:?}"
  work=${RUNTIME_DIRECTORY:?}
  [[ $RECIPIENT =~ ^age1[0-9a-z]{58}$ ]] || die "RECIPIENT is not an age X25519 recipient"
  [ "$(jq length "$ITEMS")" = 1 ] || die "seal takes exactly one item"
  local key name t ct size; local -A tag=() asis=() stime=() skip=()
  key=$(dedup_key)
  mkdir -p "$work/plain" "$work/ct" "$work/out"
  name=$(jq -r '.[0].name' "$ITEMS"); [[ $name =~ ^[a-z0-9-]+$ ]] || die "invalid item name"
  case $(jq -r '.[0].kind' "$ITEMS") in raw|spool) die "seal builds and seals an item; $name is stored as it is" ;; esac
  build_item 0
  t=$(python3 -I "$TAG_PY" "$key" "$name" "$work/plain/$name")
  ct=$work/out/$t.age
  zstd -19 -q -c -- "$work/plain/$name" | age -r "$RECIPIENT" -o "$ct"
  rm -f -- "$work/plain/$name"
  age_header_ok "$ct" || die "$name: the ciphertext is not an age file for exactly one X25519 recipient"
  size=$(stat -c %s -- "$ct"); within "$name" "$size"
  echo "$name: $size bytes sealed (${t:0:12})" >&2
  echo "$ct"
}

receive() {
  : "${SPOOL_DIR:?}" "${MAX_BYTES:?}" "${KEEP:?}"
  local f=${SSH_ORIGINAL_COMMAND:-} size
  [[ $f =~ ^[0-9a-f]{64}\.age$ ]] || die "refused: the command must be <64 hex>.age"
  tmp=$SPOOL_DIR/.incoming.$$ # global: the EXIT trap runs after this function has returned
  trap 'rm -f -- "${tmp:-}"' EXIT
  head -c $((MAX_BYTES + 1)) > "$tmp"
  size=$(stat -c %s -- "$tmp")
  (( size > 0 && size <= MAX_BYTES )) || die "refused: $size bytes (at most $MAX_BYTES)"
  age_header_ok "$tmp" || die "refused: not an age file for exactly one X25519 recipient"
  mv -f -- "$tmp" "$SPOOL_DIR/$f"
  find "$SPOOL_DIR" -maxdepth 1 -type f -name '*.age' -printf '%T@\t%p\n' | sort -rn | tail -n +$((KEEP + 1)) | cut -f2- | xargs -r rm -f --
  echo "stored $f ($size bytes)"
}

case ${1:-} in
  push) push ;;
  build) build_one "${2:?}" ;; # internal: one item of push
  check) check ;;
  prove) prove "${2:-}" ;;
  seal) seal ;;
  receive) receive ;;
  *) die "usage: offsite.sh push|check|seal|receive" ;;
esac
