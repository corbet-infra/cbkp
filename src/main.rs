// SPDX-License-Identifier: LGPL-3.0-only WITH LGPL-3.0-linking-exception
//! cbkp: the backup tool.
//!
//! `cbkp push`    the files case of a per-app backup: a plan (JSON) names the sources, their must-exist paths, rsync filters and
//!                SQLite databases; the trees go to a forced-command rsync receiver over ssh (see `push.rs`).
//! `cbkp pull`    the S3 case of a per-app backup: the receiver syncs the app's bucket with rclone, listed before and after (see
//!                `pull.rs`).
//! `cbkp sqlite`  a consistent, checked, retained copy of one SQLite database into a backup directory (see `sqlite.rs`).
//!
//! Exit status: 0 only when every step succeeded; 1 on any failure (the message names the step), 2 on a usage error.

mod pull;
mod push;
mod sqlite;
mod util;

const USAGE: &str = "usage: cbkp push                      (the plan file in APP_BACKUP_PLAN)
       cbkp pull                      (BUCKET, DATASET, COMPARE, SRC_CA, MUST in the environment)
       cbkp sqlite --name <name> --db <path> --dir <dir> [--keep <n>] [--restore-check]
       cbkp --version";

fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let result = match args.first().map(String::as_str) {
        Some("push") if args.len() == 1 => push::run(),
        Some("pull") if args.len() == 1 => pull::run(),
        Some("sqlite") => match sqlite::Options::parse(&args[1..]) {
            Ok(o) => sqlite::run(&o),
            Err(e) => usage(&e),
        },
        Some("--version") => {
            println!("cbkp {}", env!("CARGO_PKG_VERSION"));
            Ok(())
        }
        _ => usage("unknown command"),
    };
    if let Err(e) = result {
        eprintln!("{e}");
        std::process::exit(1);
    }
}

fn usage(why: &str) -> ! {
    eprintln!("cbkp: {why}\n{USAGE}");
    std::process::exit(2);
}
