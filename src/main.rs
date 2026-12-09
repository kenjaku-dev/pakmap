use std::io::IsTerminal;

use clap::{CommandFactory, Parser};
use indicatif::{ProgressBar, ProgressStyle};
use tokio::task;
use tracing_subscriber::{EnvFilter, fmt};

use pakmap::cli::{Cli, Source};
use pakmap::config::Config;
use pakmap::confirm::{confirm_prompt, should_confirm};
use pakmap::output::{print_json_error, print_packages_sorted};
use pakmap::search::{search_aur_with_config, search_repo, search_repo_fallback};
use pakmap::sources::search_flatpak_with_config;

/// Disable ANSI styling when `--no-color` or `NO_COLOR` is active.
fn apply_no_color(no_color: bool) {
    if no_color || std::env::var("NO_COLOR").is_ok() {
        colored::control::set_override(false);
    }
}

/// Refuse mutating operations in readonly mode with exit code 2 (and the JSON
/// error envelope on stderr when `json` is true).
fn require_writable(readonly: bool, action: &str, json: bool) {
    if !readonly {
        return;
    }
    let msg = format!(
        "refusing to {action}: readonly mode is enabled (--readonly / [behavior] readonly)"
    );
    if json {
        print_json_error(&msg);
    } else {
        eprintln!("{msg}");
    }
    std::process::exit(2);
}

/// E2 dedupe (v0.10.2 phase 2): the CLI's one prompt affordance — the
/// stdin/TTY contract lives at this single site.
fn wants_prompt(noconfirm: bool) -> bool {
    should_confirm(noconfirm, std::io::stdin().is_terminal())
}

/// Prompt interactively on a TTY, bypass when `noconfirm` is true, or refuse
/// non-interactive runs with exit code 2. Returns `false` if the user declined.
fn confirm_or_refuse(action: &str, prompt: &str, noconfirm: bool, json: bool, hint: &str) -> bool {
    if wants_prompt(noconfirm) {
        let stdin = std::io::stdin();
        let mut input = stdin.lock();
        let mut output = std::io::stderr();
        if !confirm_prompt(prompt, &mut input, &mut output) {
            if json {
                print_json_error("cancelled");
            } else {
                eprintln!("cancelled");
            }
            return false;
        }
        true
    } else if !noconfirm {
        let msg = format!(
            "refusing to {action} without confirmation (no TTY); set PAKMAP_NOCONFIRM=1 {hint}"
        );
        if json {
            print_json_error(&msg);
        } else {
            eprintln!("{msg}");
        }
        std::process::exit(2);
    } else {
        true
    }
}

/// Merge config defaults into CLI flags where the CLI flag is still at default
/// (precedence: defaults < config < CLI).
fn merge_config(cli: &mut Cli, cfg: &Config) {
    if cli.limit == 50 && cfg.search.limit != 50 {
        cli.limit = cfg.search.limit;
    }
    if cli.source == Source::All && cfg.effective_source() != Source::All {
        cli.source = cfg.effective_source();
    }
    if cli.by == pakmap::cli::AurBy::NameDesc
        && cfg.effective_aur_by() != pakmap::cli::AurBy::NameDesc
    {
        cli.by = cfg.effective_aur_by();
    }
    if !cli.regex && cfg.search.regex {
        cli.regex = true;
    }
    if !cli.installed_only && cfg.search.installed_only {
        cli.installed_only = true;
    }
    if !cli.bottom_up && (cfg.search.bottom_up || cfg.behavior.bottom_up) {
        cli.bottom_up = true;
    }
    if !cli.no_color && cfg.theme.no_color {
        cli.no_color = true;
    }
}

/// The clean confirmation prompt — one builder shared by the TTY prompt and
/// the `--json` path, so both can never disagree on what is being confirmed.
fn clean_prompt_text(
    preview: &pakmap::install::clean::CleanPreview,
    keep: u32,
    flatpak_clean: bool,
    clones: &pakmap::install::clean::ClonePlan,
) -> String {
    let size = pakmap::stats::human_bytes(preview.bytes);
    let clone_note = if clones.dirs > 0 {
        format!(
            " — plus {} AUR clone dirs ({}) older than {} days",
            clones.dirs,
            pakmap::stats::human_bytes(clones.bytes),
            clones.days
        )
    } else {
        String::new()
    };
    let base = if preview.files == 0 {
        if clones.dirs > 0 {
            // clones-only clean: paccache found nothing to do
            format!(
                "Remove {} AUR clone dirs ({}) older than {} days?",
                clones.dirs,
                pakmap::stats::human_bytes(clones.bytes),
                clones.days
            )
        } else {
            "Pacman cache already clean. Remove unused flatpak runtimes?".to_string()
        }
    } else if flatpak_clean {
        format!(
            "Remove {} cached files ({})? [keep {}] + unused flatpak runtimes",
            preview.files, size, keep
        )
    } else {
        format!(
            "Remove {} cached files ({})? [keep {}]",
            preview.files, size, keep
        )
    };
    base + &clone_note
}

/// The three clean stages, one constructor each — the phase 3 report's
/// action entries. Successful entries carry their stage's payload fields;
/// failures carry nulls plus the message (stable shape — always all fields).
fn act_paccache(files: usize, bytes: u64) -> pakmap::install::clean::CleanAction {
    pakmap::install::clean::CleanAction {
        op: "paccache".into(),
        ok: true,
        files: Some(files),
        bytes: Some(bytes),
        dirs: None,
        error: None,
    }
}

fn act_flatpak_unused() -> pakmap::install::clean::CleanAction {
    pakmap::install::clean::CleanAction {
        op: "flatpak_unused".into(),
        ok: true,
        files: None,
        bytes: None,
        dirs: None,
        error: None,
    }
}

fn act_clone_prune(dirs: usize, bytes: u64) -> pakmap::install::clean::CleanAction {
    pakmap::install::clean::CleanAction {
        op: "clone_prune".into(),
        ok: true,
        files: None,
        bytes: Some(bytes),
        dirs: Some(dirs),
        error: None,
    }
}

fn act_failed(op: &str, error: String) -> pakmap::install::clean::CleanAction {
    pakmap::install::clean::CleanAction {
        op: op.into(),
        ok: false,
        files: None,
        bytes: None,
        dirs: None,
        error: Some(error),
    }
}

/// Print the report with the actions gathered so far, then exit 1 — the
/// phase 3 failure contract: the failed stage's error rides inside the
/// report, the stderr log line already happened, the exit code matches the
/// human path.
fn clean_report_exit(
    preview: &pakmap::install::clean::CleanPreview,
    clones: &pakmap::install::clean::ClonePlan,
    actions: Vec<pakmap::install::clean::CleanAction>,
) -> ! {
    let report = pakmap::install::clean::CleanReport {
        dry_run: false,
        preview: pakmap::install::clean::CleanJsonPreview {
            preview: preview.clone(),
            clones: *clones,
        },
        actions,
    };
    let _ = pakmap::output::print_clean_report(&report);
    std::process::exit(1);
}

/// Write a generated artifact to stdout. A closed reader (`| head`) surfaces
/// as EPIPE — pipe closure is success (the consumer got what it asked for);
/// anything else is a real error. Needed because the clap_complete generator
/// itself panics on write failure (v0.10.3 Phase A: no panics in production).
fn write_stdout_or_broken_pipe(buf: &[u8]) -> anyhow::Result<()> {
    use std::io::Write;
    match std::io::stdout()
        .write_all(buf)
        .and_then(|()| std::io::stdout().flush())
    {
        Ok(()) => Ok(()),
        Err(e) if e.kind() == std::io::ErrorKind::BrokenPipe => Ok(()),
        Err(e) => Err(e.into()),
    }
}

/// Warm the AUR HTTP pool asynchronously while local/repo probes run.
fn spawn_aur_warm(client: &reqwest::Client, cfg: &Config) {
    let warm_client = client.clone();
    let warm_rpc = cfg.aur_rpc_url();
    tokio::spawn(async move {
        pakmap::search::aur::warm_async(&warm_client, &warm_rpc).await;
    });
}

async fn run_info(name: String, cli: &Cli, cfg: &Config) -> anyhow::Result<()> {
    apply_no_color(cli.no_color);
    // spawn_blocking: the blocking AUR client owns an internal tokio runtime —
    // creating/dropping it inside #[tokio::main] panics on drop.
    let cfg_info = cfg.clone();
    let resolved =
        match task::spawn_blocking(move || pakmap::info::resolve_info(&name, &cfg_info)).await {
            Ok(res) => res,
            Err(_) => Err(anyhow::anyhow!("pakmap: --info worker crashed")),
        };
    match resolved {
        Ok(pkg) => pakmap::output::print_info(&pkg, cli.json, cli.no_color)?,
        Err(e) => {
            eprintln!("{e}");
            std::process::exit(1);
        }
    }
    Ok(())
}

async fn run_updates(cli: &Cli, cfg: &Config) -> anyhow::Result<()> {
    apply_no_color(cli.no_color);
    let repo_fut = async {
        let timer = pakmap::timing::start("repo-updates");
        let out =
            task::spawn_blocking(|| pakmap::updates::check_repo_updates().unwrap_or_default())
                .await
                .unwrap_or_default();
        timer.finish(out.len());
        out
    };
    let client = pakmap::search::aur::client_builder(cfg.search.timeout_secs).build();
    if let Ok(ref client) = client {
        spawn_aur_warm(client, cfg);
    }
    let mut all = Vec::new();
    if let Ok(client) = client {
        let aur_fut = async {
            let timer = pakmap::timing::start("aur-updates");
            let aur = pakmap::updates::check_aur_updates(&client, cfg).await;
            timer.finish(aur.len());
            aur
        };
        let cfg_fp = cfg.clone();
        let fp_fut = async {
            let timer = pakmap::timing::start("flatpak-updates");
            let out = task::spawn_blocking(move || {
                pakmap::sources::check_flatpak_updates_cached(&cfg_fp)
            })
            .await
            .unwrap_or_default();
            timer.finish(out.len());
            out
        };
        let (repo, aur, flatpak) = tokio::join!(repo_fut, aur_fut, fp_fut);
        all.extend(repo);
        all.extend(aur);
        all.extend(flatpak);
    } else {
        // No HTTP client (TLS init failure): still report repo results.
        all.extend(repo_fut.await);
    }
    all.sort_by(|a, b| a.repo.cmp(&b.repo).then(a.name.cmp(&b.name)));
    pakmap::output::print_updates(&all, cli.json, cli.no_color)?;
    Ok(())
}

fn run_orphans(cli: &Cli) -> anyhow::Result<()> {
    apply_no_color(cli.no_color);
    let orphans = pakmap::orphans::list_orphans()
        .or_else(|_| pakmap::orphans::list_orphans_fallback())
        .unwrap_or_default();
    pakmap::output::print_orphans(&orphans, cli.json, cli.no_color)?;
    Ok(())
}

async fn run_stats(cli: &Cli, cfg: &Config) -> anyhow::Result<()> {
    apply_no_color(cli.no_color);
    let client = pakmap::search::aur::client_builder(cfg.search.timeout_secs).build();
    if let Ok(ref client) = client {
        spawn_aur_warm(client, cfg);
    }
    let cfg_local = cfg.clone();
    let local_fut = async {
        let timer = pakmap::timing::start("local-stats");
        let out = match task::spawn_blocking(move || {
            pakmap::stats::gather_local_stats_with_config(&cfg_local)
        })
        .await
        {
            Ok(s) => s,
            Err(e) => {
                tracing::error!(err=?e, "spawn_blocking JoinError (local stats panicked)");
                pakmap::stats::SysStats::default()
            }
        };
        timer.finish(out.explicit.saturating_add(out.dependencies));
        out
    };
    let aur_fut = async {
        let timer = pakmap::timing::start("aur-updates");
        let out = match client {
            Ok(client) => pakmap::updates::check_aur_updates(&client, cfg).await,
            Err(_) => vec![],
        };
        timer.finish(out.len());
        out.len()
    };
    let cfg_fp = cfg.clone();
    let fp_fut = async move {
        if !cfg_fp.flatpak_enabled() {
            return (0usize, 0usize);
        }
        let timer = pakmap::timing::start("flatpak-list");
        let listed = match task::spawn_blocking(pakmap::sources::list_installed_cached).await {
            Ok(Ok(v)) => v,
            Ok(Err(e)) => {
                tracing::warn!(err=?e, "flatpak list failed");
                vec![]
            }
            Err(e) => {
                tracing::error!(err=?e, "spawn_blocking JoinError (flatpak list panicked)");
                vec![]
            }
        };
        timer.finish(listed.len());
        let n_listed = listed.len();
        let timer = pakmap::timing::start("flatpak-updates");
        let up = task::spawn_blocking(move || {
            pakmap::sources::check_flatpak_updates_cached_for(&listed, &cfg_fp)
        })
        .await
        .unwrap_or_default();
        timer.finish(up.len());
        (n_listed, up.len())
    };
    let (mut stats, aur_n, (fp_n, fp_up)) = tokio::join!(local_fut, aur_fut, fp_fut);
    stats.updates_aur = aur_n;
    stats.flatpak_installed = fp_n;
    stats.updates_flatpak = fp_up;
    pakmap::output::print_stats(&stats, cli.json, cli.no_color)?;
    Ok(())
}

fn run_upgrade(cli: &Cli, cfg: &Config, readonly: bool) -> anyhow::Result<()> {
    apply_no_color(cli.no_color);
    require_writable(readonly, "upgrade", false);
    // News guard unless explicitly non-interactive.
    let noconfirm_env = std::env::var("PAKMAP_NOCONFIRM").is_ok();
    if !noconfirm_env {
        let news = pakmap::news::fetch_arch_news(cfg);
        if pakmap::news::has_intervention(&news, true) {
            eprintln!("⚠ Arch news reports manual intervention may be required:");
            for item in news.iter().filter(|i| i.needs_action).take(3) {
                let title = pakmap::safety::text::sanitize_terminal(&item.title);
                if item.link.is_empty() {
                    eprintln!("  • {title} (see https://archlinux.org/news/)");
                } else {
                    eprintln!("  • {title} ({})", item.link);
                }
            }
            eprintln!("Read https://archlinux.org/news/ before upgrading.");
            if !confirm_or_refuse(
                "upgrade",
                "Proceed with system upgrade anyway?",
                cfg.upgrade_noconfirm(),
                false,
                "to force",
            ) {
                return Ok(());
            }
        }
    }
    if !confirm_or_refuse(
        "upgrade",
        "Upgrade system (sudo pacman -Syu + flatpak update)?",
        cfg.upgrade_noconfirm(),
        false,
        "for scripts",
    ) {
        return Ok(());
    }
    match pakmap::install::upgrade::upgrade_system(cfg) {
        Ok(()) => {
            pakmap::updates::invalidate_aur_memo();
            pakmap::sources::invalidate_flatpak_memo();
            pakmap::sources::invalidate_flatpak_list_memo();
            if let Err(e) = pakmap::sources::update_all_flatpak(cfg) {
                eprintln!("warning: flatpak update failed: {e}");
            }
            println!("System upgraded");
            Ok(())
        }
        Err(e) => {
            eprintln!("upgrade failed: {e}");
            std::process::exit(1);
        }
    }
}

fn run_clean(cli: &Cli, cfg: &Config, readonly: bool) -> anyhow::Result<()> {
    require_writable(readonly, "clean", cli.json);
    apply_no_color(cli.no_color);
    let keep = cfg.effective_keep(cli.keep);
    let preview = match pakmap::install::clean::preview_clean(keep) {
        Ok(p) => p,
        Err(e) => {
            let msg = format!("clean failed: {e}");
            if cli.json {
                print_json_error(&msg);
            } else {
                eprintln!("{msg}");
            }
            std::process::exit(1);
        }
    };
    let clones = pakmap::install::clean::scan_stale_clones(cfg);
    let flatpak_clean = cfg.flatpak_enabled() && pakmap::sources::has_flatpak();
    if cli.dry_run {
        if cli.json {
            let mut actions = Vec::new();
            if preview.files > 0 {
                actions.push(act_paccache(preview.files, preview.bytes));
            }
            if flatpak_clean {
                actions.push(act_flatpak_unused());
            }
            if clones.dirs > 0 {
                actions.push(act_clone_prune(clones.dirs, clones.bytes));
            }
            let report = pakmap::install::clean::CleanReport {
                dry_run: true,
                preview: pakmap::install::clean::CleanJsonPreview { preview, clones },
                actions,
            };
            pakmap::output::print_clean_report(&report)?;
            return Ok(());
        }
        pakmap::output::print_clean(&preview, true, cli.no_color)?;
        if flatpak_clean {
            eprintln!("+ unused flatpak runtimes (no preview available)");
        }
        if clones.dirs > 0 {
            eprintln!(
                "+ AUR clone cache: {} dirs ({}) older than {} days",
                clones.dirs,
                pakmap::stats::human_bytes(clones.bytes),
                clones.days
            );
        }
        return Ok(());
    }
    if cli.json {
        let prompt = clean_prompt_text(&preview, keep, flatpak_clean, &clones);
        if !confirm_or_refuse("clean", &prompt, cfg.clean_noconfirm(), true, "for scripts") {
            return Ok(());
        }
        let mut actions = Vec::new();
        if preview.files > 0 {
            match pakmap::install::clean::run_clean(cfg, keep) {
                Ok(()) => actions.push(act_paccache(preview.files, preview.bytes)),
                Err(e) => {
                    eprintln!("clean failed: {e}");
                    actions.push(act_failed("paccache", e.to_string()));
                    clean_report_exit(&preview, &clones, actions);
                }
            }
        }
        if flatpak_clean {
            let mut cfg_fp = cfg.clone();
            cfg_fp.behavior.flatpak_noconfirm = true;
            match pakmap::sources::clean_unused_flatpak(&cfg_fp) {
                Ok(()) => actions.push(act_flatpak_unused()),
                Err(e) => {
                    eprintln!("flatpak clean failed: {e}");
                    actions.push(act_failed("flatpak_unused", e.to_string()));
                    clean_report_exit(&preview, &clones, actions);
                }
            }
        }
        if clones.dirs > 0 {
            match pakmap::install::clean::prune_stale_clones(cfg) {
                Ok(p) => actions.push(act_clone_prune(p.dirs, p.bytes)),
                Err(e) => {
                    eprintln!("clone prune failed: {e}");
                    actions.push(act_failed("clone_prune", e.to_string()));
                    clean_report_exit(&preview, &clones, actions);
                }
            }
        }
        let report = pakmap::install::clean::CleanReport {
            dry_run: false,
            preview: pakmap::install::clean::CleanJsonPreview { preview, clones },
            actions,
        };
        pakmap::output::print_clean_report(&report)?;
        return Ok(());
    }
    if preview.files == 0 && !flatpak_clean && clones.dirs == 0 {
        pakmap::output::print_clean(&preview, true, cli.no_color)?;
        return Ok(());
    }
    let prompt = clean_prompt_text(&preview, keep, flatpak_clean, &clones);
    if !confirm_or_refuse(
        "clean",
        &prompt,
        cfg.clean_noconfirm(),
        false,
        "for scripts",
    ) {
        return Ok(());
    }
    if preview.files > 0 {
        match pakmap::install::clean::run_clean(cfg, keep) {
            Ok(()) => pakmap::output::print_clean(&preview, false, cli.no_color)?,
            Err(e) => {
                eprintln!("clean failed: {e}");
                std::process::exit(1);
            }
        }
    }
    if flatpak_clean {
        let mut cfg_fp = cfg.clone();
        cfg_fp.behavior.flatpak_noconfirm = true;
        match pakmap::sources::clean_unused_flatpak(&cfg_fp) {
            Ok(()) => println!("✓ Removed unused flatpak runtimes"),
            Err(e) => {
                eprintln!("flatpak clean failed: {e}");
                std::process::exit(1);
            }
        }
    }
    if clones.dirs > 0 {
        match pakmap::install::clean::prune_stale_clones(cfg) {
            Ok(p) => {
                println!(
                    "✓ Pruned {} AUR clone dirs ({})",
                    p.dirs,
                    pakmap::stats::human_bytes(p.bytes)
                );
            }
            Err(e) => {
                eprintln!("clone prune failed: {e}");
                std::process::exit(1);
            }
        }
    }
    Ok(())
}

fn run_remove(name: &str, cli: &Cli, cfg: &Config, readonly: bool) -> anyhow::Result<()> {
    require_writable(readonly, "remove", false);
    apply_no_color(cli.no_color);
    let is_flatpak = cfg.flatpak_enabled()
        && pakmap::sources::validate_app_id(name).is_ok()
        && pakmap::sources::is_flatpak_installed(name);
    let noconfirm = cfg.remove_noconfirm() || (is_flatpak && cfg.flatpak_noconfirm());
    let prompt = if is_flatpak {
        format!("Remove flatpak '{}'?", name.trim())
    } else {
        format!("Remove '{}'?", name.trim())
    };
    if !confirm_or_refuse("remove", &prompt, noconfirm, false, "for scripts") {
        return Ok(());
    }
    let res = if is_flatpak {
        let mut cfg_fp = cfg.clone();
        if noconfirm {
            cfg_fp.behavior.flatpak_noconfirm = true;
        }
        pakmap::sources::remove_flatpak_package(name, &cfg_fp)
    } else {
        pakmap::install::remove::remove_package_with_config(name, cfg)
    };
    match res {
        Ok(()) => {
            pakmap::sources::invalidate_flatpak_memo();
            pakmap::sources::invalidate_flatpak_list_memo();
            println!("Removed {}", name.trim());
            Ok(())
        }
        Err(e) => {
            eprintln!("remove failed: {e}");
            std::process::exit(1);
        }
    }
}

fn run_refresh(cli: &Cli, cfg: &Config, readonly: bool) -> anyhow::Result<()> {
    require_writable(readonly, "refresh", false);
    apply_no_color(cli.no_color);
    if !confirm_or_refuse(
        "refresh",
        "Refresh sync databases (sudo pacman -Sy)?",
        cfg.refresh_noconfirm(),
        false,
        "for scripts",
    ) {
        return Ok(());
    }
    match pakmap::install::refresh::refresh_sync_db(cfg) {
        Ok(()) => {
            println!("Sync databases refreshed");
            Ok(())
        }
        Err(e) => {
            eprintln!("refresh failed: {e}");
            std::process::exit(1);
        }
    }
}

async fn run_search(cli: &Cli, cfg: &Config) -> anyhow::Result<()> {
    let query = match cli.query.as_deref() {
        Some(q) if !q.trim().is_empty() => q.to_string(),
        _ if cli.installed_only => String::new(),
        _ => {
            eprintln!("Usage: pakmap <query>  or  pakmap --tui");
            eprintln!("Try 'pakmap --help' for more information.");
            std::process::exit(2);
        }
    };

    apply_no_color(cli.no_color);

    let repo_enabled = matches!(cli.source, Source::Repo | Source::All);
    let aur_enabled = matches!(cli.source, Source::Aur | Source::All) && !cli.installed_only;
    let flatpak_enabled = matches!(cli.source, Source::Flatpak | Source::All)
        && !cli.installed_only
        && cfg.flatpak_enabled();

    let client = if aur_enabled {
        let c = pakmap::search::aur::client_builder(cfg.search.timeout_secs).build()?;
        spawn_aur_warm(&c, cfg);
        Some(c)
    } else {
        None
    };

    let query_repo = query.clone();
    let query_flatpak = query.clone();
    let limit = cli.limit;
    let use_regex = cli.regex;
    let installed_only = cli.installed_only;
    let by_str = cli.by.as_str();
    let cfg_flatpak = cfg.clone();

    let repo_future = async {
        if !repo_enabled {
            Vec::new()
        } else {
            let timer = pakmap::timing::start("repo-search");
            let res = task::spawn_blocking(move || {
                if installed_only && query_repo.is_empty() {
                    pakmap::search::repo::search_local("", limit, use_regex)
                        .or_else(|_| {
                            pakmap::search::repo::search_local_fallback("", limit, use_regex)
                        })
                        .unwrap_or_else(|e| {
                            tracing::error!(err=?e, "local installed listing failed");
                            vec![]
                        })
                } else {
                    match search_repo(&query_repo, limit, use_regex, installed_only) {
                        Ok(v) => v,
                        Err(e) => {
                            tracing::warn!(err=?e, "alpm search failed, falling back to pacman -Ss");
                            match search_repo_fallback(&query_repo, limit) {
                                Ok(v) => v,
                                Err(e2) => {
                                    tracing::error!(err=?e2, "fallback also failed");
                                    vec![]
                                }
                            }
                        }
                    }
                }
            })
            .await;
            let out = match res {
                Ok(v) => v,
                Err(e) => {
                    tracing::error!(err=?e, "spawn_blocking JoinError (repo search panicked)");
                    vec![]
                }
            };
            timer.finish(out.len());
            out
        }
    };

    if cli.installed_only && !matches!(cli.source, Source::Repo) && !cli.json {
        eprintln!(
            "Note: --installed-only only applies to repo packages, AUR/flatpak results hidden"
        );
    }

    let aur_future = async {
        let Some(ref client) = client else {
            return Vec::new();
        };
        let timer = pakmap::timing::start("aur-search");
        let out = match search_aur_with_config(client, &query, by_str, limit, use_regex, cfg).await
        {
            Ok(v) => v,
            Err(e) => {
                tracing::error!(err=?e, "AUR search failed");
                if cli.json {
                    print_json_error(&format!("AUR error: {e}"));
                } else {
                    eprintln!("AUR search error: {e}");
                }
                Vec::new()
            }
        };
        timer.finish(out.len());
        out
    };

    let flatpak_future = async {
        if !flatpak_enabled {
            Vec::new()
        } else {
            let timer = pakmap::timing::start("flatpak-search");
            let res = task::spawn_blocking(move || {
                search_flatpak_with_config(&query_flatpak, limit, use_regex, &cfg_flatpak)
                    .unwrap_or_else(|e| {
                        tracing::warn!(err=?e, "flatpak search failed");
                        vec![]
                    })
            })
            .await;
            let out = match res {
                Ok(v) => v,
                Err(e) => {
                    tracing::error!(err=?e, "spawn_blocking JoinError (flatpak search panicked)");
                    vec![]
                }
            };
            timer.finish(out.len());
            out
        }
    };

    let spinner = if !cli.json && cli.verbose == 0 {
        let pb = ProgressBar::new_spinner();
        let tick = cfg
            .tui
            .tick_chars
            .clone()
            .unwrap_or_else(|| "⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏ ".into());
        let tmpl = cfg
            .tui
            .spinner_template
            .clone()
            .unwrap_or_else(|| "{spinner:.cyan} {msg}".into());
        let style = ProgressStyle::default_spinner()
            .tick_chars(&tick)
            .template(&tmpl)
            .unwrap_or_else(|_| ProgressStyle::default_spinner());
        pb.set_style(style);
        let msg = if query.is_empty() {
            "Listing installed packages...".to_string()
        } else {
            format!("Searching for '{query}'...")
        };
        pb.set_message(msg);
        pb.enable_steady_tick(std::time::Duration::from_millis(80));
        Some(pb)
    } else {
        None
    };

    let total_timer = pakmap::timing::start("search-total");
    let (repo_packages, aur_packages, flatpak_packages) =
        tokio::join!(repo_future, aur_future, flatpak_future);
    total_timer.finish(
        repo_packages
            .len()
            .saturating_add(aur_packages.len())
            .saturating_add(flatpak_packages.len()),
    );

    if let Some(pb) = spinner {
        pb.finish_and_clear();
    }

    print_packages_sorted(
        &repo_packages,
        &aur_packages,
        &flatpak_packages,
        cli.source,
        cli.sort,
        cli.bottom_up,
        cli.json,
        cli.no_color,
    )?;

    Ok(())
}

#[tokio::main]
async fn main() -> anyhow::Result<()> {
    let mut cli = Cli::parse();

    // --generate-completions / --generate-man early exit (v0.10.3 Phase A)
    if let Some(shell) = cli.generate_completions {
        let mut cmd = Cli::command();
        let mut buf = Vec::new();
        clap_complete::generate(shell, &mut cmd, "pakmap", &mut buf);
        write_stdout_or_broken_pipe(&buf)?;
        return Ok(());
    }
    if cli.generate_man {
        let mut buf = Vec::new();
        clap_mangen::Man::new(Cli::command()).render(&mut buf)?;
        write_stdout_or_broken_pipe(&buf)?;
        return Ok(());
    }

    // --init-config / --show-config early exit (no TUI, no search)
    if cli.init_config {
        match Config::init_example() {
            Ok(p) => {
                println!("Created {}", p.display());
                return Ok(());
            }
            Err(e) => {
                eprintln!("init-config: {e}");
                std::process::exit(1);
            }
        }
    }
    if cli.show_config {
        if let Some(p) = cli.config.clone().or_else(Config::default_path) {
            println!("{}", p.display());
        } else {
            println!("(no config dir)");
        }
        if let Some(p) = Config::project_path() {
            println!("project: {}", p.display());
        }
        return Ok(());
    }

    // Subcommands run before config load
    if let Some(cmd) = &cli.command {
        let code = match cmd {
            pakmap::cli::Command::AppImage { cmd } => pakmap::appimage::command::run(cmd),
            pakmap::cli::Command::Config { cmd } => {
                pakmap::settings::command::run(cmd, cli.config.as_deref())
            }
        };
        std::process::exit(code);
    }

    // Load config: --config PATH (strict) > project-local > XDG
    let cfg = if let Some(ref p) = cli.config {
        match Config::load_from_strict(p) {
            Ok(c) => c,
            Err(msg) => {
                if cli.json {
                    print_json_error(&msg);
                } else {
                    eprintln!("error: {msg}");
                }
                std::process::exit(2);
            }
        }
    } else {
        Config::load()
    };
    merge_config(&mut cli, &cfg);

    if let Some(name) = cli.info.clone() {
        return run_info(name, &cli, &cfg).await;
    }

    // Determine TUI mode before logging init: the TUI owns the terminal and
    // must stay log-silent (stderr writes would scribble over alt-screen).
    let is_tty = std::io::stdout().is_terminal() && std::io::stdin().is_terminal();
    let should_tui = if cli.no_tui || cli.json {
        false
    } else if cli.tui {
        true
    } else if cli.query.is_none() {
        is_tty
    } else {
        false
    };
    if should_tui {
        if !is_tty {
            eprintln!("Error: --tui requires a terminal (TTY).");
            eprintln!("Try: pakmap <query> --no-tui   or   pakmap --help");
            eprintln!("Tip: In headless/CI, use --json or --no-tui");
            std::process::exit(1);
        }
        let initial = cli.query.clone().unwrap_or_default();
        let _ = pakmap::logging::init_tui_logging(
            &cfg,
            cli.verbose,
            std::env::var("RUST_LOG").ok().as_deref(),
        );
        return pakmap::tui::run_with_config(initial, &cli, &cfg)
            .map_err(|e| anyhow::anyhow!("{e}"));
    }

    // Tracing init: all remaining paths are one-shot CLI (stderr or log file).
    let filter = EnvFilter::new(pakmap::logging::resolve_log_directive(
        &cfg.debug.log_level,
        cli.verbose,
        std::env::var("RUST_LOG").ok().as_deref(),
    ));
    match pakmap::logging::open_log_file(cfg.debug.log_file.as_deref()) {
        Some(file) => fmt()
            .with_env_filter(filter)
            .with_target(false)
            .without_time()
            .with_writer(file)
            .init(),
        None => fmt()
            .with_env_filter(filter)
            .with_target(false)
            .without_time()
            .with_writer(std::io::stderr)
            .init(),
    }

    let readonly = cli.readonly || cfg.is_readonly();

    if cli.updates {
        return run_updates(&cli, &cfg).await;
    }
    if cli.orphans {
        return run_orphans(&cli);
    }
    if cli.stats {
        return run_stats(&cli, &cfg).await;
    }
    if cli.upgrade {
        return run_upgrade(&cli, &cfg, readonly);
    }
    if cli.clean {
        return run_clean(&cli, &cfg, readonly);
    }
    if let Some(name) = cli.remove.clone() {
        return run_remove(&name, &cli, &cfg, readonly);
    }
    if cli.refresh {
        return run_refresh(&cli, &cfg, readonly);
    }

    run_search(&cli, &cfg).await
}
