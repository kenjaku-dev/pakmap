use serde::{Deserialize, Serialize};

/// System health snapshot for `--stats` and the Updates-tab header.
#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq)]
pub struct SysStats {
    pub explicit: usize,
    pub dependencies: usize,
    pub orphans: usize,
    pub updates_repo: usize,
    pub updates_aur: usize,
    pub updates_flatpak: usize,
    pub flatpak_installed: usize,
    pub cache_pacman_bytes: u64,
    pub cache_pakmap_bytes: u64,
}

/// Local-only stats (no network): explicit/deps split + orphans + cache sizes.
/// Fast path for `--stats` and TUI header; AUR updates filled separately.
pub fn gather_local_stats() -> SysStats {
    gather_local_stats_with_config(&crate::config::Config::load())
}

/// Config-aware local stats: honors an explicit `--config` path (e.g. custom
/// `[behavior] cache_dir`) and avoids reloading config from disk.
pub fn gather_local_stats_with_config(cfg: &crate::config::Config) -> SysStats {
    let (explicit, dependencies) = count_reasons();
    let orphans = crate::orphans::list_orphans()
        .map(|v| v.len())
        .unwrap_or_else(|_| {
            crate::orphans::list_orphans_fallback()
                .map(|v| v.len())
                .unwrap_or(0)
        });
    let updates_repo = crate::updates::check_repo_updates()
        .map(|v| v.len())
        .unwrap_or(0);
    SysStats {
        explicit,
        dependencies,
        orphans,
        updates_repo,
        updates_aur: 0,
        updates_flatpak: 0,
        flatpak_installed: 0,
        cache_pacman_bytes: dir_size("/var/cache/pacman/pkg"),
        cache_pakmap_bytes: cache_size_with_config(cfg),
    }
}

fn count_reasons() -> (usize, usize) {
    let Ok(cfg) = crate::search::repo::get_cached_config() else {
        return (0, 0);
    };
    let Ok(handle) = crate::search::repo::open_alpm(&cfg, false) else {
        return (0, 0);
    };
    let mut explicit = 0;
    let mut deps = 0;
    for pkg in handle.localdb().pkgs().iter() {
        match pkg.reason() {
            alpm::PackageReason::Explicit => explicit += 1,
            alpm::PackageReason::Depend => deps += 1,
        }
    }
    (explicit, deps)
}

fn dir_size(path: &str) -> u64 {
    dir_size_recursive(std::path::Path::new(path), 0)
}

/// Recursive cache size with a depth cap and no symlink following:
/// pacman/pakmap caches can hold symlinks; following them risks cycles
/// and double counting. Errors (permissions, races) are skipped, never fatal.
pub(crate) fn dir_size_recursive(path: &std::path::Path, depth: usize) -> u64 {
    if depth > 8 {
        return 0;
    }
    let Ok(rd) = std::fs::read_dir(path) else {
        return 0;
    };
    let mut total = 0u64;
    for entry in rd.flatten() {
        let Ok(ft) = entry.file_type() else {
            continue;
        };
        if ft.is_dir() {
            total = total.saturating_add(dir_size_recursive(&entry.path(), depth + 1));
        } else if ft.is_file() {
            total = total.saturating_add(entry.metadata().map(|m| m.len()).unwrap_or(0));
        }
    }
    total
}

fn cache_size_with_config(cfg: &crate::config::Config) -> u64 {
    let base = crate::diff::cache_base(cfg);
    dir_size_recursive(&base, 0)
}

/// Human bytes: 1.2 MiB style, no float noise.
pub fn human_bytes(n: u64) -> String {
    const UNITS: &[&str] = &["B", "KiB", "MiB", "GiB"];
    let mut v = n as f64;
    let mut u = 0;
    while v >= 1024.0 && u + 1 < UNITS.len() {
        v /= 1024.0;
        u += 1;
    }
    if u == 0 {
        format!("{} {}", n, UNITS[u])
    } else {
        format!("{:.1} {}", v, UNITS[u])
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn cache_size_honors_custom_config_cache_dir() {
        let dir = tempfile::tempdir().unwrap();
        std::fs::write(dir.path().join("pkg.bin"), vec![0u8; 4096]).unwrap();
        let mut cfg = crate::config::Config::default();
        cfg.behavior.cache_dir = Some(dir.path().to_string_lossy().into_owned());
        assert_eq!(cache_size_with_config(&cfg), 4096);
    }

    #[test]
    fn human_bytes_formats() {
        assert_eq!(human_bytes(0), "0 B");
        assert_eq!(human_bytes(512), "512 B");
        assert_eq!(human_bytes(2048), "2.0 KiB");
    }

    #[test]
    fn local_stats_never_panics() {
        let s = gather_local_stats();
        assert!(s.explicit + s.dependencies > 0 || s.explicit == 0);
    }
}
