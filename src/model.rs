use serde::{Deserialize, Serialize};

/// Search source filter shared across CLI, TUI, config, and library callers.
#[derive(Copy, Clone, Debug, PartialEq, Eq)]
#[cfg_attr(feature = "cli", derive(clap::ValueEnum))]
pub enum Source {
    Aur,
    Repo,
    Flatpak,
    All,
}

/// AUR RPC v5 `by=` search field.
#[derive(Copy, Clone, Debug, PartialEq, Eq)]
#[cfg_attr(feature = "cli", derive(clap::ValueEnum))]
pub enum AurBy {
    Name,
    #[cfg_attr(feature = "cli", value(name = "name-desc"))]
    NameDesc,
    Maintainer,
    Depends,
    Makedepends,
    Optdepends,
    Checkdepends,
}

impl AurBy {
    pub fn as_str(&self) -> &'static str {
        match self {
            AurBy::Name => "name",
            AurBy::NameDesc => "name-desc",
            AurBy::Maintainer => "maintainer",
            AurBy::Depends => "depends",
            AurBy::Makedepends => "makedepends",
            AurBy::Optdepends => "optdepends",
            AurBy::Checkdepends => "checkdepends",
        }
    }
}

/// Result sort order shared across CLI (`--sort`) and library callers.
#[derive(Copy, Clone, Debug, Default, PartialEq, Eq)]
#[cfg_attr(feature = "cli", derive(clap::ValueEnum))]
pub enum SortOrder {
    #[default]
    Relevance,
    Name,
    Votes,
    Popularity,
    Version,
}

/// Sort a package slice in place according to `order`.
///
/// `Relevance` preserves the caller's existing order. All other modes use a
/// deterministic folded-name ascending tie-breaker. `Popularity` treats `None`
/// and non-finite floats (`NaN` / `±inf`) as lower than any finite value, and
/// `Version` compares descending with segment-aware `alpm::vercmp`.
pub fn sort_packages(pkgs: &mut [Package], order: SortOrder) {
    let cmp_name = |a: &Package, b: &Package| {
        a.name
            .to_lowercase()
            .cmp(&b.name.to_lowercase())
            .then_with(|| a.name.cmp(&b.name))
    };
    match order {
        SortOrder::Relevance => {}
        SortOrder::Name => pkgs.sort_by(cmp_name),
        SortOrder::Votes => pkgs.sort_by(|a, b| {
            b.votes
                .unwrap_or(i32::MIN)
                .cmp(&a.votes.unwrap_or(i32::MIN))
                .then_with(|| cmp_name(a, b))
        }),
        SortOrder::Popularity => pkgs.sort_by(|a, b| {
            let pop = |v: Option<f64>| v.filter(|x| x.is_finite()).unwrap_or(f64::NEG_INFINITY);
            pop(b.popularity)
                .total_cmp(&pop(a.popularity))
                .then_with(|| cmp_name(a, b))
        }),
        SortOrder::Version => pkgs.sort_by(|a, b| {
            alpm::vercmp(b.version.as_str(), a.version.as_str()).then_with(|| cmp_name(a, b))
        }),
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct Package {
    pub name: String,
    pub version: String,
    pub description: Option<String>,
    pub repo: String, // e.g., "extra", "aur", "system"
    pub arch: Option<String>,
    pub url: Option<String>,
    pub installed: bool,
    /// AUR votes (NumVotes) — primary field, used for sorting/display
    pub votes: Option<i32>,
    pub popularity: Option<f64>,
    pub out_of_date: Option<i64>,
    pub maintainer: Option<String>,
    /// Alias for `votes` kept for backwards compat with older JSON; always equals `votes` (aur-guides:aur-rpc)
    pub num_votes: Option<i32>,
    pub last_modified: Option<i64>,
    /// 0.5.0 maintenance+safety: dependency metadata (repo localdb; AUR info when available).
    /// All optional with serde defaults so older JSON still parses.
    #[serde(default)]
    pub depends: Option<Vec<String>>,
    #[serde(default)]
    pub optdepends: Option<Vec<String>>,
    #[serde(default)]
    pub required_by: Option<Vec<String>>,
    #[serde(default)]
    pub optional_for: Option<Vec<String>>,
    /// Install reason: "explicit" | "dependency" (localdb only).
    #[serde(default)]
    pub reason: Option<String>,
    /// True when installed as dependency with nothing requiring it (pacman -Qdt).
    #[serde(default)]
    pub orphan: bool,
}

impl Package {
    pub fn short_desc(&self) -> &str {
        self.description.as_deref().unwrap_or("-")
    }

    /// Minimal constructor — dependency metadata defaults to None/false.
    /// Use for search results where deps are not yet resolved.
    pub fn minimal(name: String, version: String, repo: String) -> Self {
        Self {
            name,
            version,
            description: None,
            repo,
            arch: None,
            url: None,
            installed: false,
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
        }
    }

    /// Safety badges for list UI: `[OOD] [ORPHAN] [installed]`-style tags.
    /// Pure, tested, no IO — ui-design single-signal per row.
    pub fn badges(&self) -> Vec<&'static str> {
        let mut b = Vec::with_capacity(3);
        if self.out_of_date.is_some() {
            b.push("[OOD]");
        }
        if self.orphan {
            b.push("[ORPHAN]");
        }
        if self
            .maintainer
            .as_deref()
            .map(|m| m.trim().is_empty())
            .unwrap_or(true)
            && self.repo == "aur"
        {
            b.push("[UNMAINTAINED]");
        }
        b
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn badges_cover_ood_orphan_unmaintained() {
        let mut p = Package::minimal("x".into(), "1-1".into(), "aur".into());
        // Unmaintained AUR (no maintainer) shows by default.
        assert!(p.badges().contains(&"[UNMAINTAINED]"));
        p.out_of_date = Some(1);
        p.orphan = true;
        p.maintainer = Some("bob".into());
        let b = p.badges();
        assert!(b.contains(&"[OOD]"));
        assert!(b.contains(&"[ORPHAN]"));
        assert!(!b.contains(&"[UNMAINTAINED]"));
    }

    #[test]
    fn old_json_without_new_fields_parses() {
        let v = serde_json::json!({
            "name": "firefox", "version": "1-1",
            "description": null, "repo": "extra",
            "arch": null, "url": null, "installed": false,
            "votes": null, "popularity": null,
            "out_of_date": null, "maintainer": null,
            "num_votes": null, "last_modified": null
        });
        let p: Package = serde_json::from_value(v).unwrap();
        assert_eq!(p.name, "firefox");
        assert!(!p.orphan);
        assert!(p.depends.is_none());
    }

    #[test]
    fn sort_packages_covers_all_orders_and_edge_cases() {
        let mk = |name: &str, ver: &str, votes: Option<i32>, pop: Option<f64>| {
            let mut p = Package::minimal(name.into(), ver.into(), "aur".into());
            p.votes = votes;
            p.popularity = pop;
            p
        };
        let base = vec![
            mk("zeta", "1.9-1", Some(10), Some(1.5)),
            mk("Alpha", "1.10-1", None, Some(f64::NAN)),
            mk("beta", "2.0-1", Some(100), Some(0.0)),
            mk("gamma", "1.10-1", Some(0), Some(4.2)),
        ];

        fn names(v: &[Package]) -> Vec<&str> {
            v.iter().map(|p| p.name.as_str()).collect()
        }

        // Relevance preserves input order verbatim.
        let mut rel = base.clone();
        sort_packages(&mut rel, SortOrder::Relevance);
        assert_eq!(names(&rel), ["zeta", "Alpha", "beta", "gamma"]);

        // Name: case-insensitive ascending.
        let mut by_name = base.clone();
        sort_packages(&mut by_name, SortOrder::Name);
        assert_eq!(names(&by_name), ["Alpha", "beta", "gamma", "zeta"]);

        // Votes: descending, Some(0) above None.
        let mut by_votes = base.clone();
        sort_packages(&mut by_votes, SortOrder::Votes);
        assert_eq!(names(&by_votes), ["beta", "zeta", "gamma", "Alpha"]);

        // Popularity: descending finite, NaN/None sorted last without panic.
        let mut by_pop = base.clone();
        sort_packages(&mut by_pop, SortOrder::Popularity);
        assert_eq!(names(&by_pop), ["gamma", "zeta", "beta", "Alpha"]);

        // Version: descending via alpm::vercmp (2.0 > 1.10 > 1.9), name tie-break.
        let mut by_ver = base;
        sort_packages(&mut by_ver, SortOrder::Version);
        assert_eq!(names(&by_ver), ["beta", "Alpha", "gamma", "zeta"]);
    }
}
