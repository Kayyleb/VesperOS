//! caller.rs
//!
//! Whether the program that calls the daemon over D-Bus is a sandboxed app (Flatpak or Snap).
//! Such an app may search file names, but not decide what is searched. Both put each app in a unit
//! of its own in the user's systemd, and the unit's name is in `/proc/<pid>/cgroup`. A Flatpak
//! app's calls come from its `xdg-dbus-proxy`, which is in the same unit.
//!
//! This holds for apps that can't reach much else on the bus. One that was given the whole
//! session bus can have systemd start a program outside its sandbox: nothing here stops that one.
//!
//! Author: Kayyleb
//! Created: 2026-12-27
//! License: GPL-3.0-or-later

use std::fs;
use std::path::Path;

/// Whether process `pid` is part of a sandboxed app, by `proc` (`/proc`). Also true if that can't
/// be told, as when the process has ended.
pub fn is_sandboxed(proc: &Path, pid: u32) -> bool {
    match fs::read(proc.join(pid.to_string()).join("cgroup")) {
        Ok(text) if !text.is_empty() => in_app_unit(&text),
        _ => true,
    }
}

/// Whether one of the control groups in `text`, or one around it, is a Flatpak or Snap app's.
/// A line is `number:controllers:/path`.
fn in_app_unit(text: &[u8]) -> bool {
    text.split(|&b| b == b'\n')
        .filter_map(|line| line.splitn(3, |&b| b == b':').nth(2))
        .flat_map(|path| path.split(|&b| b == b'/'))
        .any(|unit| unit.starts_with(b"app-flatpak-") || unit.starts_with(b"snap."))
}

#[cfg(test)]
mod tests {
    use super::*;

    const USER: &str = "0::/user.slice/user-1000.slice/user@1000.service";

    #[test]
    fn flatpak_and_snap_apps_are_known_by_their_unit() {
        for unit in [
            "app.slice/app-flatpak-org.example.App-2533726319.scope",
            "app.slice/app-flatpak-org.example.App-1.scope/inner",
            "app.slice/snap.example.app-0b2c7c4e.scope",
        ] {
            assert!(in_app_unit(format!("{USER}/{unit}\n").as_bytes()), "{unit}");
        }
        // The old way, with a line for each controller.
        let old =
            b"5:devices:/user.slice\n1:name=systemd:/user.slice/app-flatpak-org.example.App-1.scope\n0::/\n";
        assert!(in_app_unit(old));
    }

    #[test]
    fn other_programs_are_not() {
        for unit in [
            "app.slice/app-org.kde.konsole-1234.scope",
            "session.slice/plasma-plasmashell.service",
            "app.slice/app-my\\x2dflatpak-1.scope",
            "app.slice/snapper.service",
        ] {
            assert!(!in_app_unit(format!("{USER}/{unit}\n").as_bytes()), "{unit}");
        }
        assert!(!in_app_unit(b"0::/user.slice/user-1000.slice/session-3.scope\n"));
        assert!(!in_app_unit(b"0::/\n"), "in a container");
    }

    #[test]
    fn a_process_that_cant_be_looked_at_counts_as_sandboxed() {
        assert!(is_sandboxed(Path::new("/nonexistent"), 1));
    }
}
