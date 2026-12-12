// SPDX-License-Identifier: LGPL-3.0-only WITH LGPL-3.0-linking-exception
//! `cbkp pull`: the S3 case of a per-app backup (one generic program; every per-bucket value comes from the environment).
//!
//! Runs on the RECEIVER (a pod with the bucket's dataset as /backup and the arrival directory as /arrived) and reads the app's bucket
//! through the S3 gateway that serves it with a read-only user (or straight from a plain S3 store with the bucket's own key); rclone's
//! remote `src` is configured by the environment of the pod. SRC_CA says whose CA signs the source (gateway = /ca/ca.crt, system = the
//! public roots).
//!   1. /backup must be the bucket's dataset (the marker .app-backup/dataset names it) and ready (a declared seed has finished);
//!   2. the MUST prefixes must list something: an empty or wrong bucket never reaches the sync (it would delete the copy);
//!   3. rclone sync: only objects whose size (and, unless COMPARE=size, modification time) differ are fetched, with the source's own
//!      modification times (--use-server-modtime); history is the dataset's snapshots;
//!   4. the source is listed (path TAB size) BEFORE the sync (.app-backup/source.before.tsv) and AFTER it (.app-backup/source.tsv),
//!      then the arrival stamp /arrived/s3-<bucket> (seconds since the epoch).
//!
//! Environment: BUCKET, DATASET (required), COMPARE (modtime | size, default modtime), SRC_CA (gateway | system, default gateway),
//! MUST (prefixes separated by blanks, `.` = the bucket's top). CBKP_PULL_ROOT prefixes the fixed paths (tests only; default none).

use crate::util::{Res, now_secs};
use std::fs;
use std::process::{Command, Stdio};

struct Pull {
    bucket: String,
    root: String,
    conn: Vec<String>,
}

impl Pull {
    fn fail(&self, msg: &str) -> String {
        format!("app-backup s3 {}: {msg}", self.bucket)
    }

    fn path(&self, p: &str) -> String {
        format!("{}{p}", self.root)
    }

    fn filters(&self) -> String {
        self.path(&format!("/filters/{}", self.bucket))
    }

    /// The source listing (path TAB size) into `name` under /backup/.app-backup, written whole, then renamed.
    fn list(&self, name: &str) -> Res<()> {
        let tmp = self.path(&format!("/backup/.app-backup/{name}.tmp"));
        let out = fs::File::create(&tmp).map_err(|e| self.fail(&format!("{tmp}: {e}")))?;
        let mut args: Vec<String> = [
            "lsf",
            "-R",
            "--files-only",
            "--format",
            "ps",
            "--separator",
            "\t",
            "--fast-list",
            "--filter-from",
        ]
        .iter()
        .map(|s| s.to_string())
        .collect();
        args.push(self.filters());
        args.extend(self.conn.iter().cloned());
        args.push(format!("src:{}", self.bucket));
        let st = Command::new("rclone")
            .args(&args)
            .stdout(Stdio::from(out))
            .status()
            .map_err(|e| self.fail(&format!("rclone: {e}")))?;
        if !st.success() {
            return Err(self.fail(&format!("rclone lsf failed ({st})")));
        }
        fs::rename(&tmp, self.path(&format!("/backup/.app-backup/{name}")))
            .map_err(|e| self.fail(&e.to_string()))
    }
}

pub fn run() -> Res<()> {
    let need = |k: &str| {
        std::env::var(k)
            .ok()
            .filter(|v| !v.is_empty())
            .ok_or(format!("{k}: parameter not set"))
    };
    let bucket = need("BUCKET")?;
    let dataset = need("DATASET")?;
    let compare = std::env::var("COMPARE")
        .ok()
        .filter(|v| !v.is_empty())
        .unwrap_or_else(|| "modtime".into());
    let root = std::env::var("CBKP_PULL_ROOT").unwrap_or_default();
    let mut p = Pull {
        bucket,
        root,
        conn: vec![],
    };
    let marker = fs::read_to_string(p.path("/backup/.app-backup/dataset")).unwrap_or_default();
    if marker.trim_end_matches('\n') != dataset {
        return Err(p.fail(&format!(
            "/backup is not the dataset {dataset} (not mounted?)"
        )));
    }
    if fs::symlink_metadata(p.path("/backup/.app-backup/ready")).is_err() {
        return Err(p.fail("the dataset is not ready (its seed has not finished)"));
    }
    let base = [
        "--retries",
        "5",
        "--low-level-retries",
        "20",
        "--timeout",
        "120s",
    ]
    .map(String::from);
    let src_ca = std::env::var("SRC_CA")
        .ok()
        .filter(|v| !v.is_empty())
        .unwrap_or_else(|| "gateway".into());
    p.conn = match src_ca.as_str() {
        "gateway" => ["--ca-cert".to_string(), "/ca/ca.crt".to_string()]
            .into_iter()
            .chain(base)
            .collect(),
        "system" => base.to_vec(),
        other => return Err(p.fail(&format!("SRC_CA must be gateway or system, not {other}"))),
    };
    for m in std::env::var("MUST").unwrap_or_default().split_whitespace() {
        let prefix = if m == "." { "" } else { m };
        let out = Command::new("rclone")
            .args(["lsf", "--max-depth", "1"])
            .args(&p.conn)
            .arg(format!("src:{}/{prefix}", p.bucket))
            .stderr(Stdio::null())
            .output()
            .map_err(|e| p.fail(&format!("rclone: {e}")))?;
        let first = out.stdout.split(|b| *b == b'\n').next().unwrap_or_default();
        if first.is_empty() {
            return Err(p.fail(&format!(
                "nothing under {}/{prefix}: not synced (an empty or wrong bucket would delete the copy)",
                p.bucket
            )));
        }
    }
    p.list("source.before.tsv")?;
    let mut args = vec![
        "sync".to_string(),
        format!("src:{}", p.bucket),
        p.path("/backup"),
    ];
    if compare == "size" {
        args.push("--size-only".into());
    }
    args.extend(
        [
            "--use-server-modtime",
            "--fast-list",
            "--filter",
            "- /.app-backup/**",
            "--filter-from",
        ]
        .map(String::from),
    );
    args.push(p.filters());
    args.extend(p.conn.iter().cloned());
    args.extend(["--stats-one-line", "-v"].map(String::from));
    let st = Command::new("rclone")
        .args(&args)
        .status()
        .map_err(|e| p.fail(&format!("rclone: {e}")))?;
    if !st.success() {
        return Err(p.fail(&format!("rclone sync failed ({st})")));
    }
    p.list("source.tsv")?;
    let tmp = p.path(&format!("/arrived/.s3-{}.tmp", p.bucket));
    fs::write(&tmp, format!("{}\n", now_secs())).map_err(|e| p.fail(&format!("{tmp}: {e}")))?;
    fs::rename(&tmp, p.path(&format!("/arrived/s3-{}", p.bucket)))
        .map_err(|e| p.fail(&e.to_string()))?;
    println!("app-backup s3 {}: done", p.bucket);
    Ok(())
}
