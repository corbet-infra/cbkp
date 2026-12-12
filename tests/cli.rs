// SPDX-License-Identifier: LGPL-3.0-only WITH LGPL-3.0-linking-exception
//! The contract of the commands, run as the binary: `push` against stub rsync and ssh that record their arguments, `sqlite` against
//! real SQLite files.

use rusqlite::Connection;
use std::fs;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::process::{Command, Output};

fn tmp(name: &str) -> PathBuf {
    let d = std::env::temp_dir().join(format!("cbkp-test-{}-{name}", std::process::id()));
    if d.exists() {
        let _ = Command::new("chmod").arg("-R").arg("u+w").arg(&d).status();
        fs::remove_dir_all(&d).unwrap();
    }
    fs::create_dir_all(&d).unwrap();
    d
}

/// A bin directory with stub `rsync` and `ssh`: each appends its arguments (one per line, then `--`) to $LOG; rsync prints a --stats
/// block when asked and exits with $RSYNC_RC (default 0).
fn stubs(dir: &Path) -> PathBuf {
    let bin = dir.join("bin");
    fs::create_dir_all(&bin).unwrap();
    let rsync = "#!/bin/sh\necho rsync >>\"$LOG\"; for a; do printf '%s\\n' \"$a\" >>\"$LOG\"; done; echo -- >>\"$LOG\"\n\
case \" $* \" in *' --stats '*) printf 'Number of files: 2 (reg: 1, dir: 1)\\nNumber of created files: 0\\nTotal file size: 5 bytes\\nTotal transferred file size: 5 bytes\\n';; esac\n\
exit \"${RSYNC_RC:-0}\"\n";
    let ssh = "#!/bin/sh\necho ssh >>\"$LOG\"; for a; do printf '%s\\n' \"$a\" >>\"$LOG\"; done; echo -- >>\"$LOG\"\n";
    for (n, body) in [("rsync", rsync), ("ssh", ssh)] {
        fs::write(bin.join(n), body).unwrap();
        fs::set_permissions(bin.join(n), fs::Permissions::from_mode(0o755)).unwrap();
    }
    bin
}

fn cbkp(args: &[&str], envs: &[(&str, &Path)], path: Option<&Path>) -> Output {
    let mut c = Command::new(env!("CARGO_BIN_EXE_cbkp"));
    c.args(args);
    for (k, v) in envs {
        c.env(k, v);
    }
    if let Some(p) = path {
        c.env(
            "PATH",
            format!("{}:{}", p.display(), std::env::var("PATH").unwrap()),
        );
    }
    c.output().unwrap()
}

fn text(b: &[u8]) -> String {
    String::from_utf8_lossy(b).into_owned()
}

fn make_db(path: &Path, wal: bool) {
    let c = Connection::open(path).unwrap();
    if wal {
        c.query_row("PRAGMA journal_mode = WAL", [], |_| Ok(()))
            .unwrap();
    }
    c.execute_batch("CREATE TABLE t (a INTEGER PRIMARY KEY AUTOINCREMENT, b TEXT); INSERT INTO t (b) VALUES ('x'), ('y'); CREATE TABLE u (c);")
        .unwrap();
}

fn plan(dir: &Path, root: &Path, must: &str, sqlite: &str) -> PathBuf {
    let p = dir.join("plan.json");
    let body = format!(
        r#"{{"app":"demo","sources":[{{"filters":["+ /data/","- *"],"into":"state","must":[{must}],"root":"{}","sqlite":[{sqlite}]}}],"target":"app-backup@receiver"}}"#,
        root.display()
    );
    fs::write(&p, body).unwrap();
    p
}

#[test]
fn push_copies_the_databases_and_pushes_tree_copies_meta_then_done() {
    let d = tmp("push");
    let bin = stubs(&d);
    let root = d.join("claim");
    fs::create_dir_all(root.join("data")).unwrap();
    make_db(&root.join("data/app.db"), false);
    let plan = plan(&d, &root, r#""data""#, r#""data/app.db""#);
    let stage = d.join("stage");
    let log = d.join("log");
    let o = cbkp(
        &["push"],
        &[
            ("APP_BACKUP_PLAN", &plan),
            ("APP_BACKUP_STAGE", &stage),
            ("LOG", &log),
        ],
        Some(&bin),
    );
    let out = text(&o.stdout);
    assert!(
        o.status.success(),
        "stdout {out} stderr {}",
        text(&o.stderr)
    );
    assert!(
        out.contains("app-backup demo: state/data/app.db: consistent copy, integrity ok, 3 tables"),
        "{out}"
    );
    assert!(
        out.contains("app-backup demo: state: Number of files: 2 (reg: 1, dir: 1)\n"),
        "{out}"
    );
    assert!(
        out.contains("app-backup demo: state: Total transferred file size: 5 bytes\n"),
        "{out}"
    );
    assert!(!out.contains("Number of created files"), "{out}");
    assert!(out.ends_with("app-backup demo: done\n"), "{out}");
    let tsv = fs::read_to_string(stage.join("meta/sqlite.tsv")).unwrap();
    let size = fs::metadata(stage.join("sqlite/state/data/app.db"))
        .unwrap()
        .len();
    assert_eq!(tsv, format!("state/data/app.db\t{size}\t3\n"));
    assert_eq!(
        fs::read_to_string(stage.join("meta/state.filter")).unwrap(),
        "+ /data/\n- *\n"
    );
    let ssh = "ssh\n-i\n/ssh/ssh_key\n-o\nIdentitiesOnly=yes\n-o\nBatchMode=yes\n-o\nStrictHostKeyChecking=yes\n-o\nUserKnownHostsFile=/etc/app-backup/known_hosts\n-o\nServerAliveInterval=30";
    let e = format!("-e\n{}", ssh.replace('\n', " "));
    let want = format!(
        "rsync\n{e}\n-aHX\n--numeric-ids\n--inplace\n--delete\n--mkpath\n--no-human-readable\n--stats\n-M--fake-super\n--filter=merge {s}/meta/state.filter\n{r}/\napp-backup@receiver:data/state/\n--\n\
rsync\n{e}\n-aX\n--numeric-ids\n--inplace\n-M--fake-super\n{s}/sqlite/state/\napp-backup@receiver:data/state/\n--\n\
rsync\n{e}\n-a\n--delete\n{s}/meta/\napp-backup@receiver:meta/\n--\n\
{ssh}\napp-backup@receiver\napp-backup-done\n--\n",
        s = stage.display(),
        r = root.display()
    );
    assert_eq!(fs::read_to_string(&log).unwrap(), want);
}

#[test]
fn push_refuses_a_missing_must_path_before_any_transfer() {
    let d = tmp("must");
    let bin = stubs(&d);
    let root = d.join("claim");
    fs::create_dir_all(&root).unwrap();
    let plan = plan(&d, &root, r#""data/upload""#, "");
    let log = d.join("log");
    let o = cbkp(
        &["push"],
        &[
            ("APP_BACKUP_PLAN", &plan),
            ("APP_BACKUP_STAGE", &d.join("stage")),
            ("LOG", &log),
        ],
        Some(&bin),
    );
    assert_eq!(o.status.code(), Some(1));
    assert!(
        text(&o.stderr).contains("data/upload is missing: state is not pushed"),
        "{}",
        text(&o.stderr)
    );
    assert!(!log.exists());
}

#[test]
fn push_accepts_vanished_files_and_fails_on_other_rsync_errors() {
    let d = tmp("rc");
    let bin = stubs(&d);
    let root = d.join("claim");
    fs::create_dir_all(&root).unwrap();
    let plan = plan(&d, &root, "", "");
    for (rc, ok) in [("24", true), ("23", false)] {
        let rcf = d.join(format!("rc{rc}"));
        let mut c = Command::new(env!("CARGO_BIN_EXE_cbkp"));
        c.arg("push")
            .env("APP_BACKUP_PLAN", &plan)
            .env("APP_BACKUP_STAGE", d.join("stage"))
            .env("LOG", &rcf)
            .env("RSYNC_RC", rc)
            .env(
                "PATH",
                format!("{}:{}", bin.display(), std::env::var("PATH").unwrap()),
            );
        let o = c.output().unwrap();
        assert_eq!(o.status.success(), ok, "rc {rc}: {}", text(&o.stderr));
        if ok {
            assert!(
                text(&o.stdout).contains("some files vanished during the transfer (24): accepted")
            );
        } else {
            assert!(text(&o.stderr).contains("rsync failed"));
        }
    }
}

#[test]
fn push_copies_a_wal_database_at_rest_on_a_read_only_directory() {
    let d = tmp("rest");
    let bin = stubs(&d);
    let root = d.join("claim");
    fs::create_dir_all(&root).unwrap();
    make_db(&root.join("app.db"), true);
    assert!(
        !root.join("app.db-wal").exists(),
        "the last connection removes the WAL"
    );
    fs::set_permissions(&root, fs::Permissions::from_mode(0o555)).unwrap();
    let plan = plan(&d, &root, "", r#""app.db""#);
    let stage = d.join("stage");
    let o = cbkp(
        &["push"],
        &[
            ("APP_BACKUP_PLAN", &plan),
            ("APP_BACKUP_STAGE", &stage),
            ("LOG", &d.join("log")),
        ],
        Some(&bin),
    );
    fs::set_permissions(&root, fs::Permissions::from_mode(0o755)).unwrap();
    let out = text(&o.stdout);
    assert!(o.status.success(), "{out} {}", text(&o.stderr));
    assert!(
        out.contains("copied immutable, unchanged during the copy"),
        "{out}"
    );
    let c = Connection::open(stage.join("sqlite/state/app.db")).unwrap();
    assert_eq!(
        c.query_row("select count(*) from t", [], |r| r.get::<_, i64>(0))
            .unwrap(),
        2
    );
}

#[test]
fn sqlite_writes_checks_and_retains() {
    let d = tmp("sqlite");
    let db = d.join("live.db");
    make_db(&db, true);
    let out = d.join("backup");
    fs::create_dir_all(&out).unwrap();
    for old in [
        "demo-20200101-0000.db",
        "demo-20200102-0000.db",
        "other-20200101-0000.db",
    ] {
        fs::write(out.join(old), b"").unwrap();
    }
    let scratch = d.join("tmp");
    fs::create_dir_all(&scratch).unwrap();
    let o = cbkp(
        &[
            "sqlite",
            "--name",
            "demo",
            "--db",
            db.to_str().unwrap(),
            "--dir",
            out.to_str().unwrap(),
            "--keep",
            "2",
            "--restore-check",
        ],
        &[("TMPDIR", &scratch)],
        None,
    );
    let stdout = text(&o.stdout);
    assert!(o.status.success(), "{stdout} {}", text(&o.stderr));
    assert!(stdout.starts_with("[db-backup] wrote "), "{stdout}");
    assert!(
        stdout.contains(" bytes, 2 tables, 2 rows, restore check ok, sha256 "),
        "{stdout}"
    );
    assert!(stdout.ends_with("; 2 kept\n"), "{stdout}");
    let mut names: Vec<String> = fs::read_dir(&out)
        .unwrap()
        .map(|e| e.unwrap().file_name().into_string().unwrap())
        .collect();
    names.sort();
    assert_eq!(names.len(), 3, "{names:?}");
    assert_eq!(names[0], "demo-20200102-0000.db");
    assert!(names[1].starts_with("demo-2") && names[1] != "demo-20200102-0000.db");
    assert_eq!(names[2], "other-20200101-0000.db");
    let new = out.join(&names[1]);
    assert_eq!(
        fs::metadata(&new).unwrap().permissions().mode() & 0o777,
        0o600
    );
    let c = Connection::open(&new).unwrap();
    assert_eq!(
        c.query_row("select count(*) from t", [], |r| r.get::<_, i64>(0))
            .unwrap(),
        2
    );
    assert!(!scratch.join("snap").exists());
}

#[test]
fn sqlite_without_restore_check_counts_every_table() {
    let d = tmp("plain");
    let db = d.join("live.db");
    make_db(&db, false);
    let scratch = d.join("tmp");
    fs::create_dir_all(&scratch).unwrap();
    let o = cbkp(
        &[
            "sqlite",
            "--name",
            "demo",
            "--db",
            db.to_str().unwrap(),
            "--dir",
            d.join("b").to_str().unwrap(),
        ],
        &[("TMPDIR", &scratch)],
        None,
    );
    let stdout = text(&o.stdout);
    assert!(o.status.success(), "{stdout} {}", text(&o.stderr));
    // t, u and SQLite's own sqlite_sequence
    assert!(stdout.contains(" bytes, 3 tables, sha256 "), "{stdout}");
    assert!(stdout.ends_with("; 1 kept\n"), "{stdout}");
}

#[test]
fn sqlite_fails_without_a_database() {
    let d = tmp("nodb");
    let o = cbkp(
        &[
            "sqlite",
            "--name",
            "demo",
            "--db",
            d.join("none.db").to_str().unwrap(),
            "--dir",
            d.to_str().unwrap(),
        ],
        &[],
        None,
    );
    assert_eq!(o.status.code(), Some(1));
    assert!(text(&o.stderr).contains("[db-backup] no database at"));
}

#[test]
fn usage_errors_exit_2() {
    assert_eq!(cbkp(&["frobnicate"], &[], None).status.code(), Some(2));
    assert_eq!(
        cbkp(&["sqlite", "--db", "/x"], &[], None).status.code(),
        Some(2)
    );
}

/// A receiver tree for `pull`: /backup with its marker, /arrived, /filters/<bucket>, and a stub rclone that records its arguments and
/// answers `lsf` with one line (or nothing when $EMPTY is set).
fn pull_tree(name: &str) -> (PathBuf, PathBuf) {
    let d = tmp(name);
    fs::create_dir_all(d.join("backup/.app-backup")).unwrap();
    fs::create_dir_all(d.join("arrived")).unwrap();
    fs::create_dir_all(d.join("filters")).unwrap();
    fs::write(d.join("backup/.app-backup/dataset"), "pool/app/bkt\n").unwrap();
    fs::write(d.join("backup/.app-backup/ready"), "").unwrap();
    fs::write(d.join("filters/bkt"), "+ **\n").unwrap();
    let bin = d.join("bin");
    fs::create_dir_all(&bin).unwrap();
    let rclone = "#!/bin/sh\necho rclone >>\"$LOG\"; for a; do printf '%s\\n' \"$a\" >>\"$LOG\"; done; echo -- >>\"$LOG\"\n\
[ \"$1\" = lsf ] && [ -z \"$EMPTY\" ] && printf 'a/b.bin\\t5\\n'\nexit 0\n";
    fs::write(bin.join("rclone"), rclone).unwrap();
    fs::set_permissions(bin.join("rclone"), fs::Permissions::from_mode(0o755)).unwrap();
    (d, bin)
}

fn pull(d: &Path, bin: &Path, extra: &[(&str, &str)]) -> Output {
    let mut c = Command::new(env!("CARGO_BIN_EXE_cbkp"));
    c.arg("pull")
        .env("CBKP_PULL_ROOT", d)
        .env("LOG", d.join("log"))
        .env("BUCKET", "bkt")
        .env("DATASET", "pool/app/bkt")
        .env(
            "PATH",
            format!("{}:{}", bin.display(), std::env::var("PATH").unwrap()),
        );
    for (k, v) in extra {
        c.env(k, v);
    }
    c.output().unwrap()
}

#[test]
fn pull_checks_lists_syncs_lists_and_stamps() {
    let (d, bin) = pull_tree("pull");
    let o = pull(&d, &bin, &[("MUST", ". a"), ("COMPARE", "size")]);
    assert!(o.status.success(), "{}", text(&o.stderr));
    assert_eq!(text(&o.stdout), "app-backup s3 bkt: done\n");
    let conn = "--ca-cert\n/ca/ca.crt\n--retries\n5\n--low-level-retries\n20\n--timeout\n120s";
    let r = d.display();
    let lsf = format!(
        "rclone\nlsf\n-R\n--files-only\n--format\nps\n--separator\n\t\n--fast-list\n--filter-from\n{r}/filters/bkt\n{conn}\nsrc:bkt\n--\n"
    );
    let want = format!(
        "rclone\nlsf\n--max-depth\n1\n{conn}\nsrc:bkt/\n--\nrclone\nlsf\n--max-depth\n1\n{conn}\nsrc:bkt/a\n--\n{lsf}\
rclone\nsync\nsrc:bkt\n{r}/backup\n--size-only\n--use-server-modtime\n--fast-list\n--filter\n- /.app-backup/**\n--filter-from\n{r}/filters/bkt\n{conn}\n--stats-one-line\n-v\n--\n{lsf}"
    );
    assert_eq!(fs::read_to_string(d.join("log")).unwrap(), want);
    assert_eq!(
        fs::read_to_string(d.join("backup/.app-backup/source.tsv")).unwrap(),
        "a/b.bin\t5\n"
    );
    assert!(d.join("backup/.app-backup/source.before.tsv").exists());
    let stamp: i64 = fs::read_to_string(d.join("arrived/s3-bkt"))
        .unwrap()
        .trim()
        .parse()
        .unwrap();
    assert!(stamp > 1_700_000_000);
}

#[test]
fn pull_refuses_a_wrong_dataset_an_unready_one_an_empty_prefix_and_a_bad_ca() {
    let (d, bin) = pull_tree("pullbad");
    let o = pull(&d, &bin, &[("MUST", "a"), ("EMPTY", "1")]);
    assert_eq!(o.status.code(), Some(1));
    assert!(
        text(&o.stderr).contains("nothing under bkt/a: not synced"),
        "{}",
        text(&o.stderr)
    );
    let o = pull(&d, &bin, &[("SRC_CA", "other")]);
    assert!(text(&o.stderr).contains("SRC_CA must be gateway or system, not other"));
    fs::remove_file(d.join("backup/.app-backup/ready")).unwrap();
    assert!(text(&pull(&d, &bin, &[]).stderr).contains("the dataset is not ready"));
    fs::write(d.join("backup/.app-backup/dataset"), "pool/other\n").unwrap();
    assert!(
        text(&pull(&d, &bin, &[]).stderr)
            .contains("/backup is not the dataset pool/app/bkt (not mounted?)")
    );
    assert!(!d.join("arrived/s3-bkt").exists());
}
