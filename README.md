# cbkp

<!-- ccid:security:begin (rendered by ccid render; do not edit by hand) -->
**Security and dependencies:** watched by Renovate (with OSV vulnerability alerts); an update is merged only when its tests pass. See the [security policy](SECURITY.md).
<!-- ccid:security:end -->

> **Moved.** This repository is a former home and takes no more changes. `cbkp` continues as the package `cbkp/` of
> [`corbet-infra/chqb`](https://git.corbet.ch/corbet-infra/chqb) (imported with its complete history), which also cuts its
> releases. Releases already published here stay where they are.

Backup tooling: off-site copies, the OpenBao backup chain, point-in-time recovery of PostgreSQL
and nightly logical dumps. The deployment (units, timers, keys, paths) lives in the deployment
repository; this repository holds the logic it runs.

Today the pieces are shell scripts, moved here as they were in production. Each is a candidate
for a rewrite into Rust, one script at a time, with its test as the contract.

## The tool: `cbkp`

One static binary (Rust, SQLite compiled in), released for x86_64 Linux. It replaces scripts that were carried inside
deployment manifests; each command behaves as the script it replaces did (same calls, same files, same log lines).

| Command | Does | Replaces |
|---|---|---|
| `cbkp push` | the files case of a per-app backup: the plan (JSON, `APP_BACKUP_PLAN`) names each source's root, the paths that must exist, its rsync filters and its SQLite databases; the databases are copied with SQLite's online backup (an app at rest: opened immutable, refused if it changed) and checked, the tree and the copies go to a forced-command rsync receiver over ssh, the statistics and checks to `meta/`, then `app-backup-done` | the generic `push.sh` of the deployment's per-app backups |
| `cbkp pull` | the S3 case of a per-app backup, on the receiver: the dataset marker and readiness, the must-prefixes listed, the source listed before and after an `rclone sync` (size, or size and modification time), then the arrival stamp; environment `BUCKET`, `DATASET`, `COMPARE`, `SRC_CA`, `MUST` | the generic `pull.sh` of the per-app backups |
| `cbkp sqlite --name <n> --db <path> --dir <d> [--keep <k>] [--restore-check]` | a nightly `VACUUM INTO` snapshot of one database, checked, copied as `<n>-YYYYMMDD-HHMM.db` (UTC) with a checksum comparison and an atomic rename, optionally restored and compared table by table, the newest `k` kept | per-app `backup.mjs` dump scripts |

Tests: `cargo test` (stub `rsync`, `ssh` and `rclone` record every call; real SQLite files).

| Folder | Piece | Test |
|---|---|---|
| `contrib/offsite/` | `offsite.sh push\|check\|seal\|receive`: the last-resort off-site backup into a PostgreSQL database. Every item is deduplicated by an HMAC tag (`tag.py`), compressed with zstd and encrypted with age to one recipient; one SQL transaction stores a set with retention and a byte budget (`schema.sql`). `seal` and `receive` carry a laptop's sealed copy to the server through a forced ssh command. | `offsite.test.sh` against a throwaway PostgreSQL on a Unix socket; needs `postgres` 18, `age`, `zstd`, `cryptsetup`, GNU `tar` |
| `contrib/openbao/` | `backup.sh backup\|verify` (raft snapshot plus the unseal file into an export directory), `serve.sh` (forced command of the pull key: `newest`, `bundle`, `ack`), `pull.sh` (the laptop side, with validation), `vault-sync.sh` (copy into a vault container and prove it), `forge-copy.sh` (weekly sops-encrypted commit of the snapshot to a secrets repository). | `openbao-backup.test.sh` (fake `bao`, `ssh`, `systemctl`) |
| `contrib/pitr/` | `walrecv.sh` (`pg_receivewal` stream into the archive), `basebackup.sh` (nightly base backup, verify, retention, stamp), `prep.sh` (connection material from the cluster, run as root), `guard.sh` (one system identifier per archive; exit 3 = needs a person). | `pitr.test.sh` (stub PostgreSQL tools) |
| `contrib/pgdump/` | `home-dump.sh` (nightly `pg_dump` of every database through `kubectl exec`, retries, read-back with `pg_restore`, a freshness guard, the completeness stamp), `receive.sh` (forced command of the remote dump's ssh key: put by name and sha256, atomic rename, retention). | `home-dump.test.sh` (stub `kubectl`, `pg_restore`) |

Every script names its environment in its header. Values that are a deployment's own are
required variables, never defaults: `serve.sh` needs `STAMP_NAME` (the file name of the pull
stamp), `home-dump.sh` needs `PGPOD`, `prep.sh` needs `PGCLUSTER`.

`contrib/openbao/backup.sh` copies the unseal credential into a group-readable export (mode 0640, published as `openbao-unseal.age`) and relies on that credential being age-encrypted already: the script does not check it, so a plaintext unseal key given to it would be exported readable by the group.

## Build, run, release

Build: `cargo build --release --locked` (Rust, edition per `Cargo.toml`; SQLite is compiled in). Run: `cbkp <push|pull|sqlite> ...`; a command's environment is listed in its row above. The shell pieces under `contrib/` run as they are; each script's header lists its arguments and environment variables.

Release: the release workflow (`.forgejo/workflows/release.yml`, started by hand on `main`) tests the commit, builds one static x86_64 Linux binary named `cbkp-v<version>-x86_64-unknown-linux-musl` and publishes it as a release of this repository together with `SHA256SUMS`. A deployment consumes a release by pinning the version and the checksum of that file; it fetches the binary and never compiles it. The changes of each release are in [CHANGELOG.md](CHANGELOG.md).

## Checks

```sh
cargo test --locked
bash contrib/openbao/openbao-backup.test.sh
bash contrib/pitr/pitr.test.sh
bash contrib/pgdump/home-dump.test.sh
bash contrib/offsite/offsite.test.sh   # needs the tools named above; its age-keygen must make X25519 keys (age 1.4 makes post-quantum keys by default and the test then stops at seal)
```

## Licence

`LGPL-3.0-only WITH LGPL-3.0-linking-exception`; see `LICENSE` and `LICENSES/`.
