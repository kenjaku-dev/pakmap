use colored::Colorize;

use crate::cli::Source;
use crate::model::{Package, SortOrder, sort_packages};

/// Combine the enabled sources into a single list. When `sort != Relevance`,
/// sorts globally across all enabled sources (so e.g. `--sort votes` surfaces
/// high-vote AUR rows ahead of repo rows with `votes: None`), and reverses the
/// combined order when `bottom_up` is true.
pub fn collect_sorted_packages(
    repo_packages: &[Package],
    aur_packages: &[Package],
    flatpak_packages: &[Package],
    source: Source,
    sort: SortOrder,
    bottom_up: bool,
) -> Vec<Package> {
    let mut all = Vec::new();
    if matches!(source, Source::Repo | Source::All) {
        all.extend_from_slice(repo_packages);
    }
    if matches!(source, Source::Aur | Source::All) {
        all.extend_from_slice(aur_packages);
    }
    if matches!(source, Source::Flatpak | Source::All) {
        all.extend_from_slice(flatpak_packages);
    }
    if sort != SortOrder::Relevance {
        sort_packages(&mut all, sort);
        if bottom_up {
            all.reverse();
        }
    }
    all
}

pub fn print_packages(
    repo_packages: &[Package],
    aur_packages: &[Package],
    flatpak_packages: &[Package],
    source: Source,
    bottom_up: bool,
    json: bool,
    no_color: bool,
) -> anyhow::Result<()> {
    print_packages_sorted(
        repo_packages,
        aur_packages,
        flatpak_packages,
        source,
        SortOrder::Relevance,
        bottom_up,
        json,
        no_color,
    )
}

#[allow(clippy::too_many_arguments)]
pub fn print_packages_sorted(
    repo_packages: &[Package],
    aur_packages: &[Package],
    flatpak_packages: &[Package],
    source: Source,
    sort: SortOrder,
    bottom_up: bool,
    json: bool,
    no_color: bool,
) -> anyhow::Result<()> {
    if json {
        let all = collect_sorted_packages(
            repo_packages,
            aur_packages,
            flatpak_packages,
            source,
            sort,
            bottom_up,
        );
        println!("{}", serde_json::to_string_pretty(&all)?);
        return Ok(());
    }

    if no_color {
        colored::control::set_override(false);
    }

    if sort != SortOrder::Relevance {
        let all = collect_sorted_packages(
            repo_packages,
            aur_packages,
            flatpak_packages,
            source,
            sort,
            bottom_up,
        );
        if all.is_empty() {
            eprintln!("{}", "No packages found.".yellow());
            return Ok(());
        }
        for pkg in &all {
            let kind = if pkg.repo == "aur" {
                "aur"
            } else if pkg.repo == "flatpak" {
                "flatpak"
            } else {
                "repo"
            };
            print_package(pkg, kind);
        }
        eprintln!(
            "\n{} {} (repo: {}, aur: {}, flatpak: {})",
            "Found".dimmed(),
            all.len().to_string().bold(),
            repo_packages.len(),
            aur_packages.len(),
            flatpak_packages.len()
        );
        return Ok(());
    }

    // Order handling
    let mut sections: Vec<(&str, &[Package])> = vec![];
    if bottom_up {
        // Flatpak first (reverse of default)
        if matches!(source, Source::Flatpak | Source::All) {
            sections.push(("flatpak", flatpak_packages));
        }
        if matches!(source, Source::Aur | Source::All) {
            sections.push(("aur", aur_packages));
        }
        if matches!(source, Source::Repo | Source::All) {
            sections.push(("repo", repo_packages));
        }
    } else {
        // Repo first (default like pacman), flatpak last
        if matches!(source, Source::Repo | Source::All) {
            sections.push(("repo", repo_packages));
        }
        if matches!(source, Source::Aur | Source::All) {
            sections.push(("aur", aur_packages));
        }
        if matches!(source, Source::Flatpak | Source::All) {
            sections.push(("flatpak", flatpak_packages));
        }
    }

    let mut total = 0usize;
    for (_kind, pkgs) in &sections {
        total += pkgs.len();
    }

    if total == 0 {
        eprintln!("{}", "No packages found.".yellow());
        return Ok(());
    }

    for (kind, pkgs) in sections {
        for pkg in pkgs {
            print_package(pkg, kind);
        }
    }

    eprintln!(
        "\n{} {} (repo: {}, aur: {}, flatpak: {})",
        "Found".dimmed(),
        total.to_string().bold(),
        repo_packages.len(),
        aur_packages.len(),
        flatpak_packages.len()
    );

    Ok(())
}

/// v0.10.3 Phase B: single-package detail view for `--info PKG`.
/// Head = the exact search-row rendering (`print_package` — one seam, so
/// colors/badges/sanitization cannot drift between rows and info), then the
/// detail block rows don't show. `--json` emits the raw `Package` object
/// byte-identical by design (no sanitization on the data pipe).
pub fn print_info(pkg: &Package, json: bool, no_color: bool) -> anyhow::Result<()> {
    if json {
        println!("{}", serde_json::to_string_pretty(pkg)?);
        return Ok(());
    }
    if no_color {
        colored::control::set_override(false);
    }

    print_package(pkg, pkg.repo.as_str());

    // Detail block — deliberately skips required_by/optdepends (the head
    // line already renders both) and everything absent.
    if let Some(url) = pkg.url.as_deref().filter(|u| !u.trim().is_empty()) {
        println!(
            "    {}",
            format!("URL: {}", crate::safety::text::sanitize_terminal(url)).dimmed()
        );
    }
    if let Some(m) = pkg
        .maintainer
        .as_deref()
        .map(str::trim)
        .filter(|m| !m.is_empty())
    {
        println!(
            "    {}",
            format!("Maintainer: {}", crate::safety::text::sanitize_terminal(m)).dimmed()
        );
    }
    if let Some(depends) = pkg.depends.as_ref().filter(|d| !d.is_empty()) {
        println!(
            "    {}",
            format!(
                "Depends: {}",
                crate::safety::text::sanitize_terminal(&depends.join(", "))
            )
            .dimmed()
        );
    }
    if let Some(optfor) = pkg.optional_for.as_ref().filter(|d| !d.is_empty()) {
        println!(
            "    {}",
            format!(
                "Optional for: {}",
                crate::safety::text::sanitize_terminal(&optfor.join(", "))
            )
            .dimmed()
        );
    }
    if let Some(reason) = pkg.reason.as_deref().filter(|r| !r.is_empty()) {
        println!(
            "    {}",
            format!(
                "Install reason: {}",
                crate::safety::text::sanitize_terminal(reason)
            )
            .dimmed()
        );
    }
    Ok(())
}

fn print_package(pkg: &Package, kind: &str) {
    // Format: repo/name version [installed] (votes/pop) - desc
    // v0.9.3 (CWE-150): AUR/RPC strings reach a real terminal here — filter
    // to display-safe characters at the print boundary. The `--json` path
    // (send to scripts) stays byte-identical by design.
    let repo_part = format!(
        "{}/{}",
        crate::safety::text::sanitize_terminal(&pkg.repo),
        crate::safety::text::sanitize_terminal(&pkg.name)
    );
    let repo_colored = if kind == "aur" {
        repo_part.bright_magenta().bold()
    } else if kind == "flatpak" {
        repo_part.bright_cyan().bold()
    } else {
        match pkg.repo.as_str() {
            "core" => repo_part.red().bold(),
            "extra" => repo_part.green().bold(),
            "multilib" => repo_part.blue().bold(),
            "local" => repo_part.green().bold(),
            "system" | "world" | "galaxy" | "lib32" => repo_part.cyan().bold(),
            _ => repo_part.yellow().bold(),
        }
    };

    let version = crate::safety::text::sanitize_terminal(&pkg.version).white();
    let installed = if pkg.installed {
        " [installed]".bright_green().bold().to_string()
    } else {
        "".to_string()
    };

    let aur_extra = if pkg.repo == "aur" {
        let votes = pkg.votes.unwrap_or(0);
        let pop = pkg.popularity.unwrap_or(0.0);
        let ood = pkg
            .out_of_date
            .map(|_| " [OOD]".red().bold().to_string())
            .unwrap_or_default();
        let orphan = if pkg.orphan {
            " [ORPHAN]".red().to_string()
        } else {
            String::new()
        };
        let unmaint = if pkg
            .maintainer
            .as_deref()
            .map(|m| m.trim().is_empty())
            .unwrap_or(true)
        {
            " [UNMAINTAINED]".yellow().to_string()
        } else {
            String::new()
        };
        format!(" (+{} {:.2}){}{}{}", votes, pop, ood, orphan, unmaint)
    } else if pkg.orphan {
        " [ORPHAN]".red().to_string()
    } else {
        String::new()
    };

    let desc = crate::safety::text::sanitize_terminal(pkg.short_desc()).dimmed();

    println!("{} {} {}{}", repo_colored, version, aur_extra, installed);
    println!("    {}", desc);
    // 0.5.0: dependency hints for safety (remove path) — one line, dimmed.
    if let Some(req) = pkg.required_by.as_ref().filter(|v| !v.is_empty()) {
        let preview: Vec<&str> = req.iter().take(5).map(|s| s.as_str()).collect();
        let more = if req.len() > 5 {
            format!(" +{}", req.len() - 5)
        } else {
            String::new()
        };
        println!(
            "    {}",
            format!("Required by: {}{}", preview.join(", "), more).dimmed()
        );
    }
    if let Some(opt) = pkg.optdepends.as_ref().filter(|v| !v.is_empty()) {
        let preview: Vec<&str> = opt.iter().take(3).map(|s| s.as_str()).collect();
        println!(
            "    {}",
            format!("Optdepends: {}", preview.join(", ")).dimmed()
        );
    }
}

pub fn print_updates(
    updates: &[crate::updates::PkgUpdate],
    json: bool,
    no_color: bool,
) -> anyhow::Result<()> {
    if json {
        println!("{}", serde_json::to_string_pretty(updates)?);
        return Ok(());
    }
    if no_color {
        colored::control::set_override(false);
    }
    if updates.is_empty() {
        eprintln!("{}", "System up to date.".green());
        return Ok(());
    }
    for u in updates {
        // Display boundary (v0.9.3): AUR-provided versions and names are
        // untrusted; the --json path above stays byte-identical.
        let name = format!(
            "{}/{}",
            crate::safety::text::sanitize_terminal(&u.repo),
            crate::safety::text::sanitize_terminal(&u.name)
        )
        .bold();
        let arrow = format!(
            "{} -> {}",
            crate::safety::text::sanitize_terminal(&u.old_version).dimmed(),
            crate::safety::text::sanitize_terminal(&u.new_version)
                .green()
                .bold()
        );
        let ood = if u.out_of_date {
            " [OOD]".red().bold().to_string()
        } else {
            String::new()
        };
        println!("{}{} {}", name, ood, arrow);
    }
    eprintln!(
        "\n{} {}",
        "Updates:".dimmed(),
        updates.len().to_string().bold()
    );
    Ok(())
}

pub fn print_orphans(pkgs: &[Package], json: bool, no_color: bool) -> anyhow::Result<()> {
    if json {
        println!("{}", serde_json::to_string_pretty(pkgs)?);
        return Ok(());
    }
    if no_color {
        colored::control::set_override(false);
    }
    if pkgs.is_empty() {
        eprintln!("{}", "No orphans found.".green());
        return Ok(());
    }
    for pkg in pkgs {
        println!(
            "{} {}",
            format!("local/{}", pkg.name).bold(),
            pkg.version.dimmed()
        );
    }
    eprintln!(
        "\n{} {}",
        "Orphans:".dimmed(),
        pkgs.len().to_string().bold()
    );
    eprintln!(
        "{}",
        "Remove with: pakmap --remove <pkg>  (or Tab remover in TUI)".dimmed()
    );
    Ok(())
}

pub fn print_stats(
    stats: &crate::stats::SysStats,
    json: bool,
    no_color: bool,
) -> anyhow::Result<()> {
    if json {
        println!("{}", serde_json::to_string_pretty(stats)?);
        return Ok(());
    }
    if no_color {
        colored::control::set_override(false);
    }
    println!("{} {}", "Explicit:".bold(), stats.explicit);
    println!("{} {}", "Dependencies:".bold(), stats.dependencies);
    println!(
        "{} {}",
        "Orphans:".bold(),
        if stats.orphans == 0 {
            stats.orphans.to_string().green().bold().to_string()
        } else {
            stats.orphans.to_string().yellow().bold().to_string()
        }
    );
    println!("{} {}", "Repo updates:".bold(), stats.updates_repo);
    if stats.updates_aur > 0 {
        println!("{} {}", "AUR updates:".bold(), stats.updates_aur);
    }
    if stats.updates_flatpak > 0 {
        println!("{} {}", "Flatpak updates:".bold(), stats.updates_flatpak);
    }
    if stats.flatpak_installed > 0 {
        println!("{} {}", "Flatpak apps:".bold(), stats.flatpak_installed);
    }
    println!(
        "{} {}",
        "Pacman cache:".bold(),
        crate::stats::human_bytes(stats.cache_pacman_bytes).dimmed()
    );
    println!(
        "{} {}",
        "pakmap cache:".bold(),
        crate::stats::human_bytes(stats.cache_pakmap_bytes).dimmed()
    );
    Ok(())
}

pub fn print_json_error(msg: &str) {
    let v = serde_json::json!({"error": msg});
    let s =
        serde_json::to_string_pretty(&v).unwrap_or_else(|_| format!(r#"{{"error":"{}"}}"#, msg));
    eprintln!("{}", s);
}

/// The `--clean --json` report (v0.10.3 phase 3): one pretty JSON object on
/// stdout. The shape is golden-pinned in `install::clean::tests` and driven
/// end-to-end by the bin tests in `tests/config_cli.rs`.
pub fn print_clean_report(report: &crate::install::clean::CleanReport) -> anyhow::Result<()> {
    println!("{}", serde_json::to_string_pretty(report)?);
    Ok(())
}

/// Human clean output (the `--json` twin lives in `print_clean_report`).
pub fn print_clean(
    preview: &crate::install::clean::CleanPreview,
    dry_run: bool,
    no_color: bool,
) -> anyhow::Result<()> {
    if no_color {
        colored::control::set_override(false);
    }
    if preview.files == 0 {
        eprintln!("{}", "Cache already clean.".green());
        return Ok(());
    }
    let size = crate::stats::human_bytes(preview.bytes);
    if dry_run {
        println!(
            "Would remove {} files ({}) [keep {}]",
            preview.files,
            size.green().bold(),
            preview.keep,
        );
        eprintln!(
            "{}",
            "Preview only — nothing removed. Drop --dry-run to clean.".dimmed()
        );
    } else {
        println!(
            "{} {} files ({})",
            "✓ Cleaned".green().bold(),
            preview.files,
            size.green().bold(),
        );
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn collect_sorted_packages_sorts_globally_across_all_sources() {
        let repo = vec![Package::minimal(
            "zlib".into(),
            "1.3-1".into(),
            "core".into(),
        )];
        let mut aur_hi = Package::minimal("abseil".into(), "2.0-1".into(), "aur".into());
        aur_hi.votes = Some(500);
        aur_hi.popularity = Some(12.5);
        let flatpak = vec![Package::minimal(
            "org.mozilla.firefox".into(),
            "130.0".into(),
            "flatpak".into(),
        )];
        let aur = vec![aur_hi];

        // Votes: AUR (500) must precede repo (None) and flatpak (None).
        let by_votes =
            collect_sorted_packages(&repo, &aur, &flatpak, Source::All, SortOrder::Votes, false);
        let names: Vec<&str> = by_votes.iter().map(|p| p.name.as_str()).collect();
        assert_eq!(names, ["abseil", "org.mozilla.firefox", "zlib"]);

        // Name: AUR abseil precedes flatpak and core/zlib globally.
        let by_name =
            collect_sorted_packages(&repo, &aur, &flatpak, Source::All, SortOrder::Name, false);
        let names: Vec<&str> = by_name.iter().map(|p| p.name.as_str()).collect();
        assert_eq!(names, ["abseil", "org.mozilla.firefox", "zlib"]);

        // Version: flatpak 130.0 > aur 2.0-1 > core 1.3-1 globally.
        let by_ver = collect_sorted_packages(
            &repo,
            &aur,
            &flatpak,
            Source::All,
            SortOrder::Version,
            false,
        );
        let names: Vec<&str> = by_ver.iter().map(|p| p.name.as_str()).collect();
        assert_eq!(names, ["org.mozilla.firefox", "abseil", "zlib"]);

        // bottom_up reverses the globally sorted order so best match sits at bottom.
        let by_votes_rev =
            collect_sorted_packages(&repo, &aur, &flatpak, Source::All, SortOrder::Votes, true);
        let names: Vec<&str> = by_votes_rev.iter().map(|p| p.name.as_str()).collect();
        assert_eq!(names, ["zlib", "org.mozilla.firefox", "abseil"]);
    }
}
