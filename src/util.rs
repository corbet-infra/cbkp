// SPDX-License-Identifier: LGPL-3.0-only WITH LGPL-3.0-linking-exception
//! Small helpers shared by the commands.

use std::fs;
use std::io::Read;
use std::os::unix::fs::MetadataExt;
use std::path::Path;
use std::time::{SystemTime, UNIX_EPOCH};

/// The error of a command: the message that goes to stderr.
pub type Res<T> = Result<T, String>;

/// The SHA-256 of a file, lower-case hex.
pub fn sha256_file(path: &Path) -> Res<String> {
    use sha2::{Digest, Sha256};
    let mut f = fs::File::open(path).map_err(|e| format!("{}: {e}", path.display()))?;
    let mut h = Sha256::new();
    let mut buf = vec![0u8; 1 << 16];
    loop {
        let n = f
            .read(&mut buf)
            .map_err(|e| format!("{}: {e}", path.display()))?;
        if n == 0 {
            break;
        }
        h.update(&buf[..n]);
    }
    Ok(h.finalize().iter().map(|b| format!("{b:02x}")).collect())
}

/// fsync a file or a directory by its path.
pub fn fsync_path(path: &Path) -> Res<()> {
    fs::File::open(path)
        .and_then(|f| f.sync_all())
        .map_err(|e| format!("fsync {}: {e}", path.display()))
}

/// Size, modification time and change time (with nanoseconds) of a file: equal before and after a copy only when nobody wrote it.
pub fn stat_triple(path: &Path) -> Res<(u64, i64, i64, i64, i64)> {
    let m = fs::metadata(path).map_err(|e| format!("{}: {e}", path.display()))?;
    Ok((
        m.size(),
        m.mtime(),
        m.mtime_nsec(),
        m.ctime(),
        m.ctime_nsec(),
    ))
}

/// `YYYYMMDD-HHMM` in UTC for the given seconds since the epoch (the stamp of a dump file name).
pub fn utc_stamp(secs: i64) -> String {
    let days = secs.div_euclid(86_400);
    let rem = secs.rem_euclid(86_400);
    // civil-from-days (Howard Hinnant's algorithm), proleptic Gregorian
    let z = days + 719_468;
    let era = z.div_euclid(146_097);
    let doe = z.rem_euclid(146_097);
    let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let m = if mp < 10 { mp + 3 } else { mp - 9 };
    let y = yoe + era * 400 + i64::from(m <= 2);
    format!("{y:04}{m:02}{d:02}-{:02}{:02}", rem / 3600, rem % 3600 / 60)
}

/// The current time in seconds since the epoch.
pub fn now_secs() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs() as i64)
        .unwrap_or(0)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn stamp_matches_the_iso_form() {
        // 2026-11-03T02:40:59Z, as the old scripts wrote it: toISOString() without '-', ':' cut to 13 characters
        assert_eq!(utc_stamp(1_793_673_659), "20261103-0240");
        assert_eq!(utc_stamp(0), "19700101-0000");
        assert_eq!(utc_stamp(951_782_400), "20000229-0000");
    }

    #[test]
    fn sha256_of_a_file() {
        let d = std::env::temp_dir().join(format!("cbkp-sha-{}", std::process::id()));
        fs::write(&d, b"abc").unwrap();
        assert_eq!(
            sha256_file(&d).unwrap(),
            "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        );
        fs::remove_file(&d).unwrap();
    }
}
