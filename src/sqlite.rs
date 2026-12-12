// SPDX-License-Identifier: LGPL-3.0-only WITH LGPL-3.0-linking-exception
//! `cbkp sqlite`: a nightly copy of one SQLite database that lives next to its app (for example on a replicated block device: live
//! copies are availability, not a backup).
//!
//!   1. a consistent snapshot with `VACUUM INTO` from a read-only connection (the app is not blocked: a separate process, a read
//!      transaction), into a scratch directory (`$TMPDIR/snap`, default /tmp/snap);
//!   2. the snapshot is checked: `PRAGMA integrity_check` is ok and it has at least one table (with --restore-check SQLite's own
//!      tables are not counted);
//!   3. it is copied into the backup directory under a temporary name (mode 0600, fsync), the checksum is compared with the snapshot's,
//!      and it is renamed into place as `<name>-YYYYMMDD-HHMM.db` (UTC), then the directory is fsynced;
//!   4. with --restore-check: the file as it lies in the backup directory is copied back to the scratch directory, opened like a
//!      restore would, checked, and its per-table row counts must equal the snapshot's;
//!   5. retention: of the files `<name>-YYYYMMDD-HHMM.db`, the newest --keep are kept (by name, which sorts by time).

use crate::util::{Res, fsync_path, now_secs, sha256_file, utc_stamp};
use rusqlite::{Connection, OpenFlags};
use std::collections::BTreeMap;
use std::fs;
use std::os::unix::fs::{DirBuilderExt, PermissionsExt};
use std::path::PathBuf;

#[derive(Debug, PartialEq)]
pub struct Options {
    pub name: String,
    pub db: PathBuf,
    pub dir: PathBuf,
    pub keep: usize,
    pub restore_check: bool,
}

impl Options {
    pub fn parse(args: &[String]) -> Res<Options> {
        let (mut name, mut db, mut dir, mut keep, mut restore_check) =
            (None, None, None, 14, false);
        let mut it = args.iter();
        while let Some(a) = it.next() {
            let mut val = || it.next().cloned().ok_or(format!("{a} needs a value"));
            match a.as_str() {
                "--name" => name = Some(val()?),
                "--db" => db = Some(PathBuf::from(val()?)),
                "--dir" => dir = Some(PathBuf::from(val()?)),
                "--keep" => {
                    keep = val()?
                        .parse()
                        .map_err(|_| "--keep needs a number".to_string())?
                }
                "--restore-check" => restore_check = true,
                _ => return Err(format!("unknown argument {a}")),
            }
        }
        let name = name.ok_or("--name is required")?;
        if name.is_empty()
            || !name
                .chars()
                .all(|c| c.is_ascii_alphanumeric() || c == '_' || c == '.')
        {
            return Err(format!("--name {name}: letters, digits, '_' and '.' only"));
        }
        Ok(Options {
            name,
            db: db.ok_or("--db is required")?,
            dir: dir.ok_or("--dir is required")?,
            keep,
            restore_check,
        })
    }
}

fn log(msg: &str) {
    println!("[db-backup] {msg}");
}

fn e<E: std::fmt::Display>(what: &str) -> impl Fn(E) -> String + '_ {
    move |err| format!("[db-backup] {what}: {err}")
}

fn check(c: &Connection, what: &str) -> Res<()> {
    let mut st = c.prepare("PRAGMA integrity_check").map_err(e(what))?;
    let rows: Vec<String> = st
        .query_map([], |r| r.get(0))
        .map_err(e(what))?
        .collect::<Result<_, _>>()
        .map_err(e(what))?;
    if rows.len() != 1 || rows[0] != "ok" {
        let mut s = rows.join(", ");
        s.truncate(200);
        return Err(format!("[db-backup] {what}: integrity_check {s}"));
    }
    Ok(())
}

/// The row count of every table but SQLite's own.
fn counts(c: &Connection) -> Res<BTreeMap<String, i64>> {
    let mut st = c
        .prepare("SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%' ORDER BY name")
        .map_err(e("tables"))?;
    let names: Vec<String> = st
        .query_map([], |r| r.get(0))
        .map_err(e("tables"))?
        .collect::<Result<_, _>>()
        .map_err(e("tables"))?;
    names
        .into_iter()
        .map(|n| {
            let q = format!("SELECT count(*) FROM \"{}\"", n.replace('"', "\"\""));
            let k: i64 = c.query_row(&q, [], |r| r.get(0)).map_err(e("count"))?;
            Ok((n, k))
        })
        .collect()
}

/// Whether `file` is one of the dated copies of `name`.
pub fn is_copy(name: &str, file: &str) -> bool {
    let Some(rest) = file
        .strip_prefix(name)
        .and_then(|r| r.strip_prefix('-'))
        .and_then(|r| r.strip_suffix(".db"))
    else {
        return false;
    };
    let b = rest.as_bytes();
    b.len() == 13
        && b[8] == b'-'
        && b.iter()
            .enumerate()
            .all(|(i, c)| i == 8 || c.is_ascii_digit())
}

pub fn run(o: &Options) -> Res<()> {
    if !o.db.exists() {
        return Err(format!("[db-backup] no database at {}", o.db.display()));
    }
    let scratch = std::env::temp_dir().join("snap");
    let _ = fs::remove_dir_all(&scratch);
    fs::DirBuilder::new()
        .mode(0o700)
        .create(&scratch)
        .map_err(e("scratch"))?;
    let snap = scratch.join("snapshot.db");
    {
        let flags = OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX;
        let src = Connection::open_with_flags(&o.db, flags).map_err(e("open"))?;
        src.execute_batch("PRAGMA busy_timeout = 5000")
            .map_err(e("busy_timeout"))?;
        let target = snap
            .to_str()
            .ok_or("[db-backup] scratch path is not UTF-8")?
            .replace('\'', "''");
        src.execute_batch(&format!("VACUUM INTO '{target}'"))
            .map_err(e("VACUUM INTO"))?;
    }
    let want = {
        let c = Connection::open(&snap).map_err(e("snapshot"))?;
        check(&c, "snapshot")?;
        let w = counts(&c)?;
        // without the restore check, every table counts (SQLite's own too), as the variant without it always counted
        let all: i64 = c
            .query_row(
                "SELECT count(*) FROM sqlite_master WHERE type = 'table'",
                [],
                |r| r.get(0),
            )
            .map_err(e("tables"))?;
        let n = if o.restore_check { w.len() as i64 } else { all };
        if n < 1 {
            return Err("[db-backup] no tables".into());
        }
        (w, n)
    };
    let (want, tables) = want;
    fs::DirBuilder::new()
        .recursive(true)
        .mode(0o700)
        .create(&o.dir)
        .map_err(e("backup directory"))?;
    let tmp = o.dir.join(format!(".{}.db.tmp", o.name));
    let fin = o
        .dir
        .join(format!("{}-{}.db", o.name, utc_stamp(now_secs())));
    fs::copy(&snap, &tmp).map_err(e("copy"))?;
    fs::set_permissions(&tmp, fs::Permissions::from_mode(0o600)).map_err(e("chmod"))?;
    fsync_path(&tmp)?;
    if sha256_file(&tmp)? != sha256_file(&snap)? {
        let _ = fs::remove_file(&tmp);
        return Err("[db-backup] checksum differs after the copy".into());
    }
    fs::rename(&tmp, &fin).map_err(e("rename"))?;
    fsync_path(&o.dir)?;
    if o.restore_check {
        let restored = scratch.join("restored.db");
        fs::copy(&fin, &restored).map_err(e("restore copy"))?;
        let c = Connection::open_with_flags(&restored, OpenFlags::SQLITE_OPEN_READ_ONLY)
            .map_err(e("restored copy"))?;
        check(&c, "restored copy")?;
        let got = counts(&c)?;
        if got != want {
            let mut s = format!("want {want:?}, got {got:?}");
            s.truncate(300);
            return Err(format!(
                "[db-backup] row counts differ after the restore: {s}"
            ));
        }
    }
    let mut all: Vec<String> = fs::read_dir(&o.dir)
        .map_err(e("list"))?
        .filter_map(|d| d.ok()?.file_name().into_string().ok())
        .filter(|f| is_copy(&o.name, f))
        .collect();
    all.sort();
    let drop = all.len().saturating_sub(o.keep);
    for old in &all[..drop] {
        fs::remove_file(o.dir.join(old)).map_err(e("retention"))?;
    }
    let _ = fs::remove_dir_all(&scratch);
    let size = fs::metadata(&fin).map_err(e("stat"))?.len();
    let rows: i64 = want.values().sum();
    let sum = sha256_file(&fin)?;
    let detail = if o.restore_check {
        format!("{tables} tables, {rows} rows, restore check ok")
    } else {
        format!("{tables} tables")
    };
    log(&format!(
        "wrote {} ({size} bytes, {detail}, sha256 {}); {} kept",
        fin.display(),
        &sum[..12],
        all.len().min(o.keep)
    ));
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn s(v: &[&str]) -> Vec<String> {
        v.iter().map(|x| x.to_string()).collect()
    }

    #[test]
    fn options() {
        let o = Options::parse(&s(&[
            "--name",
            "demo",
            "--db",
            "/d/p.db",
            "--dir",
            "/d/out",
            "--restore-check",
        ]))
        .unwrap();
        assert_eq!(
            o,
            Options {
                name: "demo".into(),
                db: "/d/p.db".into(),
                dir: "/d/out".into(),
                keep: 14,
                restore_check: true
            }
        );
        assert!(Options::parse(&s(&["--db", "/x", "--dir", "/o"])).is_err());
        assert!(Options::parse(&s(&["--name", "a", "--db", "/x"])).is_err());
        assert!(Options::parse(&s(&["--name", "a/b", "--db", "/x", "--dir", "/o"])).is_err());
        assert!(
            Options::parse(&s(&[
                "--name", "a", "--db", "/x", "--dir", "/o", "--keep", "z"
            ]))
            .is_err()
        );
    }

    #[test]
    fn dated_copies() {
        assert!(is_copy("alpha", "alpha-20261101-0220.db"));
        assert!(!is_copy("alpha", ".alpha.db.tmp"));
        assert!(!is_copy("alpha", "alpha-20261101-022.db"));
        assert!(!is_copy("alpha", "alpha-2026110a-0220.db"));
        assert!(!is_copy("beta", "alpha-20261101-0220.db"));
    }
}
