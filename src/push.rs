// SPDX-License-Identifier: LGPL-3.0-only WITH LGPL-3.0-linking-exception
//! `cbkp push`: the files case of a per-app backup (one generic program; every per-app value comes from the plan).
//!
//! Runs in a Kubernetes Job next to the app, with the app's volumes mounted read-only exactly as the app sees them, as the app's own
//! uid. For each source of the plan:
//!   1. the `must` paths are checked: an empty or wrong mount never reaches the receiver (its --delete would empty the copy);
//!   2. every declared SQLite database is copied with SQLite's online backup (a consistent copy, never a byte copy of a live file)
//!      and checked (`PRAGMA integrity_check`); the live file and its -journal/-wal/-shm are excluded from the tree copy by the plan's
//!      filters;
//!   3. the tree is pushed with rsync over ssh to a forced-command receiver (rrsync -wo: write only, one directory): only new or
//!      changed files cross the line, written in place; owners, modes and xattrs are stored on the receiver with --fake-super;
//!   4. the consistent database copies are pushed into the same tree (excluded files are never deleted by the tree push);
//!   5. the transfer statistics and the database checks go to meta/, last; then `app-backup-done` tells the receiver that this
//!      night's set is complete.
//!
//! rsync's 24 (a file vanished while it was read) is accepted and logged.
//!
//! Environment: APP_BACKUP_PLAN (the plan file, required); APP_BACKUP_STAGE (the scratch directory, default /stage).
//! rsync and ssh are run from PATH; the ssh key is /ssh/ssh_key, the known hosts /etc/app-backup/known_hosts.

use crate::util::{Res, stat_triple};
use rusqlite::{Connection, OpenFlags};
use serde_json::Value;
use std::fs;
use std::io::Write;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};

pub const SSH_CMD: &str = "ssh -i /ssh/ssh_key -o IdentitiesOnly=yes -o BatchMode=yes -o StrictHostKeyChecking=yes \
-o UserKnownHostsFile=/etc/app-backup/known_hosts -o ServerAliveInterval=30";

/// One source of the plan.
#[derive(Debug, PartialEq)]
pub struct Source {
    pub root: String,
    pub into: String,
    pub must: Vec<String>,
    pub filters: Vec<String>,
    pub sqlite: Vec<String>,
}

/// The plan: the app, the receiver (`user@host`) and the sources.
#[derive(Debug, PartialEq)]
pub struct Plan {
    pub app: String,
    pub target: String,
    pub sources: Vec<Source>,
}

fn strings(v: &Value, key: &str) -> Res<Vec<String>> {
    v.get(key)
        .and_then(Value::as_array)
        .ok_or(format!("the plan's source has no list {key}"))?
        .iter()
        .map(|x| {
            x.as_str()
                .map(str::to_owned)
                .ok_or(format!("{key}: not a string: {x}"))
        })
        .collect()
}

fn string(v: &Value, key: &str) -> Res<String> {
    v.get(key)
        .and_then(Value::as_str)
        .map(str::to_owned)
        .ok_or(format!("the plan has no string {key}"))
}

impl Plan {
    pub fn parse(text: &str) -> Res<Plan> {
        let v: Value =
            serde_json::from_str(text).map_err(|e| format!("the plan is not JSON: {e}"))?;
        let sources = v
            .get("sources")
            .and_then(Value::as_array)
            .ok_or("the plan has no list sources")?
            .iter()
            .map(|s| {
                Ok(Source {
                    root: string(s, "root")?,
                    into: string(s, "into")?,
                    must: strings(s, "must")?,
                    filters: strings(s, "filters")?,
                    sqlite: strings(s, "sqlite")?,
                })
            })
            .collect::<Res<Vec<_>>>()?;
        Ok(Plan {
            app: string(&v, "app")?,
            target: string(&v, "target")?,
            sources,
        })
    }
}

struct Push {
    app: String,
    target: String,
    stage: PathBuf,
}

impl Push {
    fn log(&self, msg: &str) {
        println!("app-backup {}: {msg}", self.app);
    }

    fn fail(&self, msg: &str) -> String {
        format!("app-backup {}: {msg}", self.app)
    }

    /// rsync to the receiver with the ssh command of the plan's key; 24 (vanished files) is accepted. stdout goes to `out` if given.
    fn rsync(&self, args: &[String], out: Option<&Path>) -> Res<()> {
        let mut c = Command::new("rsync");
        c.arg("-e").arg(SSH_CMD).args(args);
        if let Some(p) = out {
            let f = fs::File::create(p).map_err(|e| self.fail(&format!("{}: {e}", p.display())))?;
            c.stdout(Stdio::from(f));
        }
        let st = c.status().map_err(|e| self.fail(&format!("rsync: {e}")))?;
        match st.code() {
            Some(0) => Ok(()),
            Some(24) => {
                self.log("rsync: some files vanished during the transfer (24): accepted");
                Ok(())
            }
            _ => Err(self.fail(&format!("rsync failed ({st})"))),
        }
    }

    /// A consistent copy of the SQLite database `src` on the read-only mount into `out`.
    fn sqlite_copy(&self, src: &Path, out: &Path) -> Res<()> {
        let s = src.display();
        // A database in use: SQLite's own read transaction makes the copy consistent.
        let err = match backup(&format!("file:{s}?mode=ro"), out) {
            Ok(()) => return Ok(()),
            Err(e) => e,
        };
        // A WAL database whose app is at rest (scaled to zero) has no connection that keeps its -shm, and a read-only mount cannot
        // create one, so SQLite refuses mode=ro. A cleanly closed database is its main file alone: opened immutable, SQLite reads it
        // without locks or -shm. The file is compared before and after the copy, so an app that wakes during it makes the copy
        // refused (the next run takes it), never inconsistent.
        for x in ["-wal", "-journal"] {
            if nonempty(&side(src, x)) {
                return Err(self.fail(&format!(
                    "{s}: {err}; {s}{x} is not empty, so the database is in use or was not closed cleanly: no copy"
                )));
            }
        }
        let before = stat_triple(src).map_err(|e| self.fail(&e))?;
        let _ = fs::remove_file(out);
        backup(&format!("file:{s}?mode=ro&immutable=1"), out)
            .map_err(|_| self.fail(&format!("{s}: the immutable copy failed too")))?;
        let after = stat_triple(src).map_err(|e| self.fail(&e))?;
        for x in ["-wal", "-journal"] {
            if nonempty(&side(src, x)) {
                return Err(self.fail(&format!("{s}: the app wrote during the copy ({s}{x} appeared): no copy, the next run takes it")));
            }
        }
        if before != after {
            return Err(self.fail(&format!("{s} changed during the copy ({before:?} -> {after:?}): no copy, the next run takes it")));
        }
        self.log(&format!(
            "{s}: at rest (mode=ro said: {err}), copied immutable, unchanged during the copy"
        ));
        Ok(())
    }
}

fn side(src: &Path, suffix: &str) -> PathBuf {
    let mut p = src.as_os_str().to_owned();
    p.push(suffix);
    PathBuf::from(p)
}

fn nonempty(p: &Path) -> bool {
    fs::metadata(p).map(|m| m.len() > 0).unwrap_or(false)
}

/// SQLite's online backup of the database at `uri` into the file `out`.
fn backup(uri: &str, out: &Path) -> Result<(), String> {
    let flags = OpenFlags::SQLITE_OPEN_READ_ONLY
        | OpenFlags::SQLITE_OPEN_URI
        | OpenFlags::SQLITE_OPEN_NO_MUTEX;
    let src = Connection::open_with_flags(uri, flags).map_err(|e| e.to_string())?;
    src.backup(
        rusqlite::MAIN_DB,
        out,
        None::<fn(rusqlite::backup::Progress)>,
    )
    .map_err(|e| e.to_string())
}

/// `PRAGMA integrity_check` of a copy (every row, joined by newlines: "ok" when sound) and its number of tables.
///
/// The copy is opened immutable: it is a finished file nobody writes. The online backup copies the source's journal mode, so the
/// copy of a WAL database is a WAL database, and a plain read-only open of it creates `-wal` and `-shm` beside it that a read-only
/// connection cannot remove again; they would travel with the copy and make the receiver count two files the plan never listed.
pub fn check_copy(path: &Path) -> Res<(String, i64)> {
    let uri = format!("file:{}?immutable=1", uri_path(path));
    let c = Connection::open_with_flags(
        &uri,
        OpenFlags::SQLITE_OPEN_READ_ONLY
            | OpenFlags::SQLITE_OPEN_URI
            | OpenFlags::SQLITE_OPEN_NO_MUTEX,
    )
    .map_err(|e| format!("{}: {e}", path.display()))?;
    let mut st = c
        .prepare("PRAGMA integrity_check")
        .map_err(|e| e.to_string())?;
    let rows: Vec<String> = st
        .query_map([], |r| r.get::<_, String>(0))
        .map_err(|e| e.to_string())?
        .collect::<Result<_, _>>()
        .map_err(|e| e.to_string())?;
    let tables: i64 = c
        .query_row(
            "select count(*) from sqlite_master where type = 'table'",
            [],
            |r| r.get(0),
        )
        .map_err(|e| e.to_string())?;
    Ok((rows.join("\n"), tables))
}

/// The lines of rsync's --stats that the log shows.
pub fn stats_lines(stats: &str) -> Vec<&str> {
    stats
        .lines()
        .filter(|l| {
            l.starts_with("Number of files")
                || l.starts_with("Total file size")
                || l.starts_with("Total transferred file size")
        })
        .collect()
}

pub fn run() -> Res<()> {
    let plan_path = std::env::var("APP_BACKUP_PLAN")
        .map_err(|_| "APP_BACKUP_PLAN: the plan file".to_string())?;
    let text = fs::read_to_string(&plan_path).map_err(|e| format!("{plan_path}: {e}"))?;
    let plan = Plan::parse(&text)?;
    let stage =
        PathBuf::from(std::env::var("APP_BACKUP_STAGE").unwrap_or_else(|_| "/stage".into()));
    let p = Push {
        app: plan.app.clone(),
        target: plan.target.clone(),
        stage,
    };
    let meta = p.stage.join("meta");
    let io = |e: std::io::Error| p.fail(&e.to_string());
    fs::create_dir_all(&meta).map_err(io)?;
    fs::create_dir_all(p.stage.join("sqlite")).map_err(io)?;
    let tsv_path = meta.join("sqlite.tsv");
    fs::write(&tsv_path, "").map_err(io)?;
    for src in &plan.sources {
        let root = Path::new(&src.root);
        let into = &src.into;
        for m in src.must.iter().filter(|m| !m.is_empty()) {
            let path = format!("{}/{m}", src.root);
            if !Path::new(&path).exists() {
                return Err(p.fail(&format!("{path} is missing: {into} is not pushed (an empty or wrong mount would empty the copy)")));
            }
        }
        let filter = meta.join(format!("{into}.filter"));
        fs::write(
            &filter,
            src.filters
                .iter()
                .map(|f| format!("{f}\n"))
                .collect::<String>(),
        )
        .map_err(io)?;
        let dbdir = p.stage.join("sqlite").join(into);
        for db in src.sqlite.iter().filter(|d| !d.is_empty()) {
            let out = dbdir.join(db);
            if let Some(parent) = out.parent() {
                fs::create_dir_all(parent).map_err(io)?;
            }
            p.sqlite_copy(&root.join(db), &out)?;
            let (check, tables) = check_copy(&out).map_err(|e| p.fail(&e))?;
            if check != "ok" {
                return Err(p.fail(&format!(
                    "{into}/{db}: integrity_check of the copy says: {check}"
                )));
            }
            let size = fs::metadata(&out).map_err(io)?.len();
            let mut tsv = fs::OpenOptions::new()
                .append(true)
                .open(&tsv_path)
                .map_err(io)?;
            writeln!(tsv, "{into}/{db}\t{size}\t{tables}").map_err(io)?;
            p.log(&format!(
                "{into}/{db}: consistent copy, integrity ok, {tables} tables"
            ));
        }
        let stats = meta.join(format!("{into}.stats"));
        let args: Vec<String> = [
            "-aHX",
            "--numeric-ids",
            "--inplace",
            "--delete",
            "--mkpath",
            "--no-human-readable",
            "--stats",
            "-M--fake-super",
        ]
        .iter()
        .map(|s| s.to_string())
        .chain([
            format!("--filter=merge {}", filter.display()),
            format!("{}/", src.root),
            format!("{}:data/{into}/", p.target),
        ])
        .collect();
        p.rsync(&args, Some(&stats))?;
        let text = fs::read_to_string(&stats).unwrap_or_default();
        for l in stats_lines(&text) {
            println!("app-backup {}: {into}: {l}", p.app);
        }
        if dbdir.is_dir() {
            let args: Vec<String> = ["-aX", "--numeric-ids", "--inplace", "-M--fake-super"]
                .iter()
                .map(|s| s.to_string())
                .chain([
                    format!("{}/", dbdir.display()),
                    format!("{}:data/{into}/", p.target),
                ])
                .collect();
            p.rsync(&args, None)?;
        }
    }
    let args = vec![
        "-a".into(),
        "--delete".into(),
        format!("{}/", meta.display()),
        format!("{}:meta/", p.target),
    ];
    p.rsync(&args, None)?;
    let mut words = SSH_CMD.split_whitespace();
    let st = Command::new(words.next().unwrap_or("ssh"))
        .args(words)
        .arg(&p.target)
        .arg("app-backup-done")
        .status()
        .map_err(|e| p.fail(&format!("ssh: {e}")))?;
    if !st.success() {
        return Err(p.fail(&format!("app-backup-done failed ({st})")));
    }
    p.log("done");
    Ok(())
}

/// A path for a SQLite `file:` URI: the characters with a meaning in a URI (`%`, `?`, `#`) percent-encoded.
fn uri_path(path: &Path) -> String {
    let mut out = String::new();
    for ch in path.to_string_lossy().chars() {
        match ch {
            '%' => out.push_str("%25"),
            '?' => out.push_str("%3f"),
            '#' => out.push_str("%23"),
            c => out.push(c),
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_a_generated_plan() {
        let t = r#"{"app":"demo","sources":[{"filters":["+ /data/","- *"],"into":"state","must":[],"root":"/claims/state","sqlite":[]}],"target":"app-backup@host"}"#;
        let p = Plan::parse(t).unwrap();
        assert_eq!(p.app, "demo");
        assert_eq!(p.target, "app-backup@host");
        assert_eq!(p.sources[0].filters, vec!["+ /data/", "- *"]);
        assert!(Plan::parse(r#"{"app":"x","target":"y"}"#).is_err());
        assert!(Plan::parse(r#"{"app":"x","target":"y","sources":[{"root":"/r","into":"i","must":[1],"filters":[],"sqlite":[]}]}"#).is_err());
    }

    #[test]
    fn checking_a_wal_copy_leaves_no_side_files() {
        let dir = std::env::temp_dir().join(format!("cbkp-walcheck-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        let src = dir.join("live.db");
        let s = Connection::open(&src).unwrap();
        s.execute_batch("PRAGMA journal_mode=WAL; CREATE TABLE t(x); INSERT INTO t VALUES (1);")
            .unwrap();
        let out = dir.join("copy #1?.db");
        backup(&format!("file:{}?mode=ro", uri_path(&src)), &out).unwrap();
        drop(s);
        let (check, tables) = check_copy(&out).unwrap();
        assert_eq!((check.as_str(), tables), ("ok", 1));
        for x in ["-wal", "-shm"] {
            assert!(
                !side(&out, x).exists(),
                "the check left {x} beside the copy"
            );
        }
        fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn keeps_only_the_three_stats_lines() {
        let s = "Number of files: 3 (reg: 2, dir: 1)\nNumber of created files: 0\nTotal file size: 10 bytes\nTotal transferred file size: 0 bytes\nLiteral data: 0 bytes\n";
        assert_eq!(
            stats_lines(s),
            vec![
                "Number of files: 3 (reg: 2, dir: 1)",
                "Total file size: 10 bytes",
                "Total transferred file size: 0 bytes"
            ]
        );
    }
}
