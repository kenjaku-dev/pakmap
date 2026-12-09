use std::sync::OnceLock;

use alpm::{Alpm, SigLevel};
use pacmanconf::Config;

use crate::model::Package;

static CACHED_CONFIG: OnceLock<Config> = OnceLock::new();

/// Get cached pacman config (parses pacman.conf once per process)
/// Falls back to fresh parse if cache not yet initialized or on error
pub fn get_cached_config() -> anyhow::Result<Config> {
    if let Some(cfg) = CACHED_CONFIG.get() {
        return Ok(cfg.clone());
    }
    let cfg = Config::new().map_err(|e| anyhow::anyhow!("pacmanconf failed: {e:?}"))?;
    let _ = CACHED_CONFIG.set(cfg.clone());
    Ok(cfg)
}

/// Shared pacman.conf loader (cached once per process).
pub(crate) fn pacman_config() -> anyhow::Result<Config> {
    get_cached_config()
}

/// Single deep helper for opening libalpm across search, updates, orphans, and stats.
/// Zero redundant String clones; optionally registers configured syncdbs.
pub(crate) fn open_alpm(config: &Config, register_sync: bool) -> anyhow::Result<Alpm> {
    let db_path = if config.db_path.is_empty() {
        "/var/lib/pacman"
    } else {
        config.db_path.as_str()
    };
    let root_dir = if config.root_dir.is_empty() {
        "/"
    } else {
        config.root_dir.as_str()
    };
    let handle = Alpm::new(root_dir, db_path)
        .map_err(|e| anyhow::anyhow!("alpm init failed: {e:?} (db_path={db_path})"))?;
    if register_sync {
        for repo in &config.repos {
            if let Err(e) = handle.register_syncdb(repo.name.as_str(), SigLevel::USE_DEFAULT) {
                tracing::warn!(repo=%repo.name, err=?e, "failed to register syncdb, skipping");
            }
        }
    }
    Ok(handle)
}

/// Case-insensitive substring check without allocating in the common case.
/// Package names/descs are overwhelmingly ASCII, so a direct `contains`
/// against the already-lowercased needle usually hits; only fall back to a
/// lowercased clone on miss (e.g. non-ASCII or uppercase haystack).
fn contains_ci(haystack: &str, needle_lower: &str) -> bool {
    if haystack.contains(needle_lower) {
        return true;
    }
    // Avoid the allocation when there is no case overlap at all.
    if !haystack.bytes().any(|b| b.is_ascii_uppercase()) && haystack.is_ascii() {
        return false;
    }
    haystack.to_lowercase().contains(needle_lower)
}

pub fn search_repo_with_config(
    config: &Config,
    query: &str,
    limit: usize,
    use_regex: bool,
    installed_only: bool,
) -> anyhow::Result<Vec<Package>> {
    tracing::debug!(
        db_path=%if config.db_path.is_empty() { "/var/lib/pacman" } else { config.db_path.as_str() },
        repos=?config.repos.iter().map(|r| &r.name).collect::<Vec<_>>(),
        "init alpm (cached)"
    );

    let handle = open_alpm(config, true)?;

    let syncdbs = handle.syncdbs();
    if syncdbs.is_empty() {
        tracing::warn!("no syncdbs registered — is pacman DB synced? Run `sudo pacman -Sy`");
    }

    let localdb = handle.localdb();
    let mut results: Vec<Package> = Vec::new();
    let query_lower = query.to_lowercase();
    let re = if use_regex {
        Some(
            regex::RegexBuilder::new(query)
                .case_insensitive(true)
                .build()?,
        )
    } else {
        None
    };

    for db in syncdbs.iter() {
        let db_name = db.name().to_string();
        if use_regex {
            // NOTE: the raw query is a *regex*, not a literal — it must NOT be
            // passed to libalpm's substring `db.search()` (e.g. `linux.*headers`
            // matches nothing literally). Scan all packages and filter with the
            // compiled regex instead (recall-first; same cost class as the
            // substring path below).
            let rx = match re.as_ref() {
                Some(rx) => rx,
                None => continue, // unreachable: built above when use_regex
            };
            for pkg in db.pkgs().iter() {
                let is_installed = localdb.pkg(pkg.name()).is_ok();
                if installed_only && !is_installed {
                    continue;
                }
                let desc = pkg.desc().unwrap_or("");
                if !rx.is_match(pkg.name()) && !rx.is_match(desc) {
                    continue;
                }
                let version = pkg.version().to_string();
                let desc_owned = pkg.desc().map(|s| s.to_string());
                let arch = pkg.arch().map(|a| a.to_string());
                let url = pkg.url().map(|u| u.to_string());
                results.push(Package {
                    name: pkg.name().to_string(),
                    version,
                    description: desc_owned,
                    repo: db_name.clone(),
                    arch,
                    url,
                    installed: is_installed,
                    votes: None,
                    popularity: None,
                    out_of_date: None,
                    maintainer: None,
                    num_votes: None,
                    last_modified: None,
                    depends: None,
                    optdepends: None,
                    required_by: None,
                    optional_for: None,
                    reason: None,
                    orphan: false,
                });
                if limit != 0 && results.len() >= limit {
                    break;
                }
            }
        } else {
            for pkg in db.pkgs().iter() {
                // Fast path: name check first (zero-alloc hit in the common
                // case); desc is only touched when the name misses.
                if !contains_ci(pkg.name(), &query_lower) {
                    let desc_hit = pkg
                        .desc()
                        .map(|d| contains_ci(d, &query_lower))
                        .unwrap_or(false);
                    if !desc_hit {
                        continue;
                    }
                }
                let is_installed = localdb.pkg(pkg.name()).is_ok();
                if installed_only && !is_installed {
                    continue;
                }
                let version = pkg.version().to_string();
                let desc_owned = pkg.desc().map(|s| s.to_string());
                let arch = pkg.arch().map(|a| a.to_string());
                let url = pkg.url().map(|u| u.to_string());
                results.push(Package {
                    name: pkg.name().to_string(),
                    version,
                    description: desc_owned,
                    repo: db_name.clone(),
                    arch,
                    url,
                    installed: is_installed,
                    votes: None,
                    popularity: None,
                    out_of_date: None,
                    maintainer: None,
                    num_votes: None,
                    last_modified: None,
                    depends: None,
                    optdepends: None,
                    required_by: None,
                    optional_for: None,
                    reason: None,
                    orphan: false,
                });
                if limit != 0 && results.len() >= limit {
                    break;
                }
            }
        }
        if limit != 0 && results.len() >= limit {
            break;
        }
    }

    results.sort_by(|a, b| a.repo.cmp(&b.repo).then(a.name.cmp(&b.name)));
    if limit != 0 && results.len() > limit {
        results.truncate(limit);
    }
    Ok(results)
}

pub fn search_repo(
    query: &str,
    limit: usize,
    use_regex: bool,
    installed_only: bool,
) -> anyhow::Result<Vec<Package>> {
    let config = pacman_config()?;
    search_repo_with_config(&config, query, limit, use_regex, installed_only)
}

/// List/filter explicitly installed packages (localdb) for Remover mode.
/// Empty query returns all installed up to `limit` (0 = no limit), sorted by name.
/// Fast path: single ALPM handle, no syncdb registration, no per-pkg lowercase clones
/// when name already matches.
pub fn search_local(query: &str, limit: usize, use_regex: bool) -> anyhow::Result<Vec<Package>> {
    let config = pacman_config()?;
    search_local_with_config(&config, query, limit, use_regex)
}

pub fn search_local_with_config(
    config: &Config,
    query: &str,
    limit: usize,
    use_regex: bool,
) -> anyhow::Result<Vec<Package>> {
    let handle = open_alpm(config, false)?;
    let localdb = handle.localdb();

    let q = query.trim();
    let q_lower = q.to_lowercase();
    let re = if use_regex && !q.is_empty() {
        Some(regex::RegexBuilder::new(q).case_insensitive(true).build()?)
    } else {
        None
    };

    let mut results: Vec<Package> = Vec::new();
    for pkg in localdb.pkgs().iter() {
        let name = pkg.name();
        if !q.is_empty() {
            if let Some(ref rx) = re {
                let desc = pkg.desc().unwrap_or("");
                if !rx.is_match(name) && !rx.is_match(desc) {
                    continue;
                }
            } else {
                // Fast path: name check first (zero-alloc hit in the common
                // case); desc is only touched when the name misses.
                if !contains_ci(name, &q_lower) {
                    let desc_hit = pkg
                        .desc()
                        .map(|d| contains_ci(d, &q_lower))
                        .unwrap_or(false);
                    if !desc_hit {
                        continue;
                    }
                }
            }
        }
        results.push(Package {
            name: name.to_string(),
            version: pkg.version().to_string(),
            description: pkg.desc().map(|s| s.to_string()),
            repo: "local".to_string(),
            arch: pkg.arch().map(|a| a.to_string()),
            url: pkg.url().map(|u| u.to_string()),
            installed: true,
            votes: None,
            popularity: None,
            out_of_date: None,
            maintainer: None,
            num_votes: None,
            last_modified: None,
            depends: None,
            optdepends: None,
            required_by: None,
            optional_for: None,
            reason: None,
            orphan: false,
        });
        if limit != 0 && results.len() >= limit {
            break;
        }
    }
    results.sort_by(|a, b| a.name.cmp(&b.name));
    if limit != 0 && results.len() > limit {
        results.truncate(limit);
    }
    Ok(results)
}

/// Fallback for Remover mode when ALPM fails — parses `pacman -Q` output.
/// `pacman -Q` has no descriptions, so regex (when enabled) matches the
/// package name only — same recall contract as the ALPM path's name match.
/// Bounded (perf P2): timeout surfaces as Err like a spawn failure.
pub fn search_local_fallback(
    query: &str,
    limit: usize,
    use_regex: bool,
) -> anyhow::Result<Vec<Package>> {
    let output = crate::process::output_bounded("pacman", &["-Q"], crate::process::QUICK_TIMEOUT)
        .ok_or_else(|| anyhow::anyhow!("pacman -Q timed out or failed to run"))?;
    if !output.status.success() {
        return Ok(vec![]);
    }
    let stdout = String::from_utf8_lossy(&output.stdout);
    let q = query.trim();
    let q_lower = q.to_lowercase();
    let re = if use_regex && !q.is_empty() {
        Some(regex::RegexBuilder::new(q).case_insensitive(true).build()?)
    } else {
        None
    };
    let mut results = Vec::new();
    for line in stdout.lines() {
        let mut parts = line.splitn(2, ' ');
        let name = parts.next().unwrap_or("").trim();
        let version = parts.next().unwrap_or("").trim().to_string();
        if name.is_empty() {
            continue;
        }
        if !q.is_empty() {
            if let Some(ref rx) = re {
                if !rx.is_match(name) {
                    continue;
                }
            } else if !contains_ci(name, &q_lower) {
                continue;
            }
        }
        results.push(Package {
            name: name.to_string(),
            version,
            description: None,
            repo: "local".to_string(),
            arch: None,
            url: None,
            installed: true,
            votes: None,
            popularity: None,
            out_of_date: None,
            maintainer: None,
            num_votes: None,
            last_modified: None,
            depends: None,
            optdepends: None,
            required_by: None,
            optional_for: None,
            reason: None,
            orphan: false,
        });
        if limit != 0 && results.len() >= limit {
            break;
        }
    }
    results.sort_by(|a, b| a.name.cmp(&b.name));
    Ok(results)
}

// Fallback when alpm fails — parses `pacman -Ss` output ( Butter fallback )
// Handles wrapped descriptions (multiple lines) and distinguishes no-results vs error.
// Bounded (perf P2): timeout degrades to empty like a no-results run.
pub fn search_repo_fallback(query: &str, limit: usize) -> anyhow::Result<Vec<Package>> {
    let output = match crate::process::output_bounded(
        "pacman",
        &["-Ss", query],
        crate::process::NETWORK_TIMEOUT,
    ) {
        Some(o) => o,
        None => {
            tracing::warn!("pacman -Ss timed out or failed to run");
            return Ok(vec![]);
        }
    };
    if !output.status.success() {
        let stderr = String::from_utf8_lossy(&output.stderr);
        // pacman -Ss returns 1 when no results, but also on error; check stderr for real errors
        if stderr.contains("error:") || stderr.contains("failed") {
            tracing::warn!(stderr=%stderr, "pacman -Ss error");
            // Still return empty for TUI, but log
        }
        // No results or error -> empty
        return Ok(vec![]);
    }
    let stdout = String::from_utf8_lossy(&output.stdout);
    let mut results = Vec::new();
    let mut lines = stdout.lines().peekable();
    while let Some(line) = lines.next() {
        if line.trim().is_empty() {
            continue;
        }
        // Package header always contains '/' and is not indented (desc lines are indented with 4 spaces)
        // But also check: if line starts with whitespace, it's continuation of previous desc, not header
        if line.starts_with(' ') || line.starts_with('\t') || !line.contains('/') {
            continue;
        }
        let mut parts = line.splitn(2, ' ');
        let repo_name = parts.next().unwrap_or("");
        let (repo, name) = repo_name.split_once('/').unwrap_or(("", repo_name));
        let version = parts
            .next()
            .unwrap_or("")
            .split_whitespace()
            .next()
            .unwrap_or("")
            .to_string();
        let installed = line.contains("[installed");
        // Collect all following indented lines as description (may be wrapped across multiple lines)
        let mut desc_parts: Vec<String> = Vec::new();
        while let Some(peek) = lines.peek() {
            if peek.contains('/') && !peek.starts_with(' ') && !peek.starts_with('\t') {
                // Next package header
                break;
            }
            if peek.trim().is_empty() {
                lines.next();
                continue;
            }
            // It's a description line (indented)
            desc_parts.push(peek.trim().to_string());
            lines.next();
        }
        let desc = if desc_parts.is_empty() {
            None
        } else {
            Some(desc_parts.join(" "))
        };
        results.push(Package {
            name: name.to_string(),
            version,
            description: desc,
            repo: repo.to_string(),
            arch: None,
            url: None,
            installed,
            votes: None,
            popularity: None,
            out_of_date: None,
            maintainer: None,
            num_votes: None,
            last_modified: None,
            depends: None,
            optdepends: None,
            required_by: None,
            optional_for: None,
            reason: None,
            orphan: false,
        });
        if limit != 0 && results.len() >= limit {
            break;
        }
    }
    Ok(results)
}

#[cfg(test)]
mod tests {
    use super::*;

    /// `pacman -Q` backed: skips gracefully off-Arch (no pacman binary).
    fn fallback_or_skip(query: &str, limit: usize, use_regex: bool) -> Option<Vec<Package>> {
        search_local_fallback(query, limit, use_regex).ok()
    }

    #[test]
    fn local_fallback_lists_and_filters() {
        let Some(all) = fallback_or_skip("", 0, false) else {
            return;
        };
        assert!(!all.is_empty(), "pacman -Q should list packages");
        let Some(sub) = fallback_or_skip("pacma", 0, false) else {
            return;
        };
        assert!(!sub.is_empty());
        assert!(sub.iter().all(|p| p.name.contains("pacma")));
    }

    #[test]
    fn local_fallback_regex_matches_names() {
        let Some(res) = fallback_or_skip("^pacman", 0, true) else {
            return;
        };
        assert!(!res.is_empty(), "pacman itself is always installed");
        assert!(res.iter().all(|p| p.name.starts_with("pacman")));
        // Invalid regex surfaces as Err like the ALPM path.
        assert!(search_local_fallback("([", 0, true).is_err());
    }
}
