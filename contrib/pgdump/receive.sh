#!/usr/bin/env bash
# The receiving end of the daily database backup of a remote cluster: the FORCED COMMAND of the one ssh key that the remote
# job uses. Whatever the client asks for
# (SSH_ORIGINAL_COMMAND), exactly one thing can happen:
#
#   put <name> <sha256>   stdin becomes <name> inside the one current set <DIR>/current/, if and only if it hashes to <sha256> and the
#                         name has the shape below. 3-2-1: the local pool holds the CURRENT state only, so a stored file
#                         replaces, atomically (rename), the older files of the same database; history is the dataset's snapshots.
#                         The sender can add or replace its own dumps, never delete anything else.
#
# Names (UTC timestamp of the run, the same for every file of one run):
#   pg-<database>-YYYYMMDDTHHMMSSZ.dump    pg_dump -Fc of one database ([a-z0-9_-], 1-63 characters)
#   pg-globals-YYYYMMDDTHHMMSSZ.sql        pg_dumpall --globals-only (roles and tablespaces)
# Each stored file gets <name>.sha256 (sha256sum format), written here, not by the sender. The completeness stamp `<DIR>/stamp-complete` (epoch) is
# written by the home dump job (home-dump.sh), which is what the monitor reads.
# Replacement happens HERE, after every put. A compromised sender can replace dumps with other dumps; it can fill the directory (MAX_FILES, MAX_BYTES per file).
#
# Environment: DBS_BACKUP_DIR (required), KEEP_DAYS (14), KEEP_MIN (3), MAX_FILES (200), MAX_DAYS (60), MAX_BYTES (8 GiB).
set -euo pipefail
umask 077

dir=${DBS_BACKUP_DIR:?DBS_BACKUP_DIR is not set}
keep_days=${KEEP_DAYS:-14}
keep_min=${KEEP_MIN:-3}
max_files=${MAX_FILES:-200}
max_days=${MAX_DAYS:-60}
max_bytes=${MAX_BYTES:-8589934592}

name_re='^pg-(globals-([0-9]{8})T[0-9]{6}Z\.sql|[a-z0-9_][a-z0-9_-]{0,62}-([0-9]{8})T[0-9]{6}Z\.dump)$'
sha_re='^[0-9a-f]{64}$'

die() { echo "refused: $*" >&2; exit "${2:-2}"; }

cmd=${SSH_ORIGINAL_COMMAND:-}
[[ $cmd != *$'\n'* ]] || die "multi-line command"
verb=""; name=""; want=""; extra=""
read -r verb name want extra <<<"$cmd" || true
[ -z "$extra" ] || die "too many words"
[ "$verb" = put ] || die "only put"
[ -d "$dir" ] || die "no backup directory" 5
cd "$dir"

[[ $name =~ $name_re ]] || die "bad name"
day=${BASH_REMATCH[2]:-${BASH_REMATCH[3]}}
[[ $want =~ $sha_re ]] || die "bad checksum"
date -u -d "$day" +%Y%m%d >/dev/null 2>&1 || die "bad date in the name"
[ "$(date -u -d "$day" +%Y%m%d)" = "$day" ] || die "bad date in the name"
[ "$(date -u -d "$day" +%s)" -ge "$(date -u -d "-${keep_days} days" +%s)" ] || die "the date is older than $keep_days days"
[ "$(date -u -d "$day" +%s)" -le "$(date -u -d "+2 days" +%s)" ] || die "the date is in the future"

mkdir -p current
cd current
[ ! -e "$name" ] || die "$name exists already" 3
[ "$(find . -maxdepth 1 -type f | wc -l)" -lt "$max_files" ] || die "the current set holds $max_files files" 3

tmp=$(mktemp "./.incoming.XXXXXX")
trap 'rm -f -- "$tmp" "$tmp.sha"' EXIT
head -c "$((max_bytes + 1))" > "$tmp"
size=$(stat -c %s -- "$tmp")
[ "$size" -gt 0 ] || die "empty upload" 4
[ "$size" -le "$max_bytes" ] || die "upload larger than $max_bytes bytes" 4
got=$(sha256sum < "$tmp"); got=${got%% *}
[ "$got" = "$want" ] || die "checksum mismatch: received $got" 4
printf '%s  %s\n' "$got" "$name" > "$tmp.sha"
ln -- "$tmp" "$name"                      # fails if the name appeared meanwhile
if ! ln -- "$tmp.sha" "$name.sha256"; then rm -f -- "$name"; die "could not store the checksum file" 5; fi
# the new file is complete: older files of the same stem (pg-<db>-*.dump or pg-globals-*.sql) are replaced
stem=${name%-[0-9]*T[0-9]*Z.*}
ext=${name##*.}
for old in "$stem"-[0-9]*T[0-9]*Z."$ext"; do
  [ "$old" != "$name" ] || continue
  [[ $old =~ ^${stem}-[0-9]{8}T[0-9]{6}Z\.${ext}$ ]] || continue
  rm -f -- "$old" "$old.sha256"
done
echo "stored current/$name $got $size"
find . -maxdepth 1 -name '.incoming.*' -mmin +1440 -delete
