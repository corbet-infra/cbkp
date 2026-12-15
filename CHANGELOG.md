# Changelog

## 0.1.1

- `cbkp push`: the integrity check opens the database copy immutable, so checking the copy of a WAL database no longer leaves `-wal` and `-shm` files beside it (the receiver counted them as files the plan never listed).

## 0.1.0

- `cbkp push`, `cbkp pull` and `cbkp sqlite`: the per-app backup commands.
- `contrib/offsite`, `contrib/openbao`, `contrib/pitr`, `contrib/pgdump`: the backup scripts, each with its test.
- Release: one static x86_64 Linux binary with `SHA256SUMS`.
