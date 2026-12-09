//! Suspended-TTY package operations triggered from TUI confirmation dialogs
//! (`do_install`, `do_remove`, `do_refresh`, `do_upgrade`, `do_clean`).
//!
//! Every mutating operation enforces `readonly`, hands the real TTY over via
//! `suspend_and_run`, records status + popup + session ops-log entry, and
//! invalidates stale query/source caches before refreshing the active view.

use std::time::Instant;

use color_eyre::Result;
use ratatui::DefaultTerminal;

use crate::model::Package;

use super::app::{App, Popup, StatusKind};

impl App {
    /// Reject a mutating operation when readonly mode is active.
    fn refuse_readonly(&mut self, action: &str) {
        self.popup = Popup::Message(format!("Readonly mode — {action} disabled"));
        self.set_status(StatusKind::Warn, format!("Refused {action}: readonly mode"));
        self.dirty = true;
    }

    /// Record a completed operation's status banner, message popup, and
    /// in-memory operation log entry in one place.
    fn record_op_outcome(
        &mut self,
        kind: StatusKind,
        action: &str,
        target: &str,
        text: String,
        duration: &str,
    ) {
        self.log_op(action, target, &text, duration);
        self.set_status(kind, text.clone());
        self.popup = Popup::Message(text);
    }

    /// Clear all per-mode queries, result caches, and upstream update memos
    /// after a system-wide state change (refresh / upgrade / clean).
    fn reset_all_queries_and_refresh(&mut self, invalidate_flatpak_list: bool) {
        self.last_query.clear();
        self.last_query_search.clear();
        self.last_query_installed.clear();
        self.last_query_updates.clear();
        self.clear_cache();
        crate::updates::invalidate_aur_memo();
        crate::sources::invalidate_flatpak_memo();
        if invalidate_flatpak_list {
            crate::sources::invalidate_flatpak_list_memo();
        }
        self.dirty = true;
        if self.should_fetch_results() {
            self.is_loading = true;
            self.trigger_search();
        }
    }

    pub(super) fn do_install(
        &mut self,
        pkg: Package,
        terminal: &mut DefaultTerminal,
    ) -> Result<()> {
        if self.readonly {
            self.refuse_readonly("install");
            return Ok(());
        }
        // Suspend TUI and run pacman / makepkg / flatpak per aur-guides + tui-design lifecycle
        let is_aur = pkg.repo == "aur";
        let is_flatpak = pkg.repo == "flatpak";
        let name = pkg.name.clone();
        let cfg_for_closure = self.config.clone();

        // Phase 4: say what is about to happen before handing the TTY over,
        // and time the suspended command for the status/log feedback.
        self.set_status(StatusKind::Info, "Running pacman — terminal handed over");
        let started = Instant::now();
        let install_result = super::suspend_and_run(terminal, self.config.tui.mouse, move || {
            if is_flatpak {
                // Updates-tab rows carry installed=true (built from PkgUpdate);
                // Search rows carry installed=false. Update vs install follows.
                if pkg.installed {
                    crate::sources::update_flatpak_package(&pkg.name, &cfg_for_closure)
                } else {
                    crate::sources::install_flatpak_package(&pkg.name, &cfg_for_closure)
                }
            } else if is_aur {
                crate::install::aur::install_aur_package(&pkg)
            } else {
                crate::install::repo::install_repo_package(&pkg.name)
            }
        });

        let duration = Self::format_duration(started.elapsed());
        match install_result {
            Ok(()) => {
                if is_flatpak {
                    crate::sources::invalidate_flatpak_memo();
                    crate::sources::invalidate_flatpak_list_memo();
                }
                let text = format!(
                    "{} Installed {name} in {duration}",
                    self.glyph(crate::tui::ui::chrome::Glyph::Success)
                );
                self.record_op_outcome(StatusKind::Success, "install", &name, text, &duration);
            }
            Err(e) => {
                let text = format!(
                    "{} Failed {name}: {e}",
                    self.glyph(crate::tui::ui::chrome::Glyph::Error)
                );
                self.record_op_outcome(StatusKind::Error, "install", &name, text, &duration);
            }
        }
        // Refresh package list to update [installed] marker — force even if query==last_query
        self.last_query.clear();
        self.clear_cache();
        self.dirty = true;
        self.trigger_search();
        Ok(())
    }

    pub(super) fn do_remove(&mut self, pkg: Package, terminal: &mut DefaultTerminal) -> Result<()> {
        if self.readonly {
            self.refuse_readonly("remove");
            return Ok(());
        }
        let is_flatpak = pkg.repo == "flatpak";
        let name = pkg.name;
        let name_for_closure = name.clone();
        let cfg = self.config.clone();
        let flag_preview = cfg.remove_flag_arg();

        self.set_status(StatusKind::Info, "Running pacman — terminal handed over");
        let started = Instant::now();
        let remove_result = super::suspend_and_run(terminal, self.config.tui.mouse, move || {
            if is_flatpak {
                crate::sources::remove_flatpak_package(&name_for_closure, &cfg)
            } else {
                crate::install::remove::remove_package_with_config(&name_for_closure, &cfg)
            }
        });

        let duration = Self::format_duration(started.elapsed());
        match remove_result {
            Ok(()) => {
                let marker = if is_flatpak {
                    "flatpak"
                } else {
                    flag_preview.as_str()
                };
                if is_flatpak {
                    crate::sources::invalidate_flatpak_memo();
                    crate::sources::invalidate_flatpak_list_memo();
                }
                let text = format!(
                    "{} Removed {name} ({marker}) in {duration}",
                    self.glyph(crate::tui::ui::chrome::Glyph::Success)
                );
                self.record_op_outcome(StatusKind::Success, "remove", &name, text, &duration);
            }
            Err(e) => {
                let text = format!(
                    "{} Failed {name}: {e}",
                    self.glyph(crate::tui::ui::chrome::Glyph::Error)
                );
                self.record_op_outcome(StatusKind::Error, "remove", &name, text, &duration);
            }
        }
        // Refresh installed list — force even if filter unchanged
        self.last_query.clear();
        self.last_query_installed.clear();
        self.clear_cache();
        self.dirty = true;
        self.trigger_search();
        Ok(())
    }

    pub(super) fn do_refresh(&mut self, terminal: &mut DefaultTerminal) -> Result<()> {
        if self.readonly {
            self.refuse_readonly("refresh");
            return Ok(());
        }
        // Suspend TUI and run `sudo pacman -Sy` with inherited stdio (real TTY for sudo)
        let cfg = self.config.clone();
        self.set_status(StatusKind::Info, "Running pacman — terminal handed over");
        let started = Instant::now();
        let refresh_result = super::suspend_and_run(terminal, self.config.tui.mouse, move || {
            crate::install::refresh::refresh_sync_db(&cfg)
        });

        let duration = Self::format_duration(started.elapsed());
        match refresh_result {
            Ok(()) => {
                let text = format!(
                    "{} Sync databases refreshed in {duration}",
                    self.glyph(crate::tui::ui::chrome::Glyph::Success)
                );
                self.record_op_outcome(
                    StatusKind::Success,
                    "refresh",
                    "sync databases",
                    text,
                    &duration,
                );
            }
            Err(e) => {
                let text = format!(
                    "{} Refresh failed: {e}",
                    self.glyph(crate::tui::ui::chrome::Glyph::Error)
                );
                self.record_op_outcome(
                    StatusKind::Error,
                    "refresh",
                    "sync databases",
                    text,
                    &duration,
                );
            }
        }
        self.reset_all_queries_and_refresh(false);
        Ok(())
    }

    pub(super) fn do_upgrade(&mut self, terminal: &mut DefaultTerminal) -> Result<()> {
        if self.readonly {
            self.refuse_readonly("upgrade");
            return Ok(());
        }
        // 5.1: news warning already surfaced inline in the popup (set on `U`);
        // confirming here means the user read it — proceed directly.
        // Flatpak refs upgrade alongside pacman (best-effort, no sudo).
        let cfg = self.config.clone();
        self.set_status(StatusKind::Info, "Running pacman — terminal handed over");
        let started = Instant::now();
        let res = super::suspend_and_run(
            terminal,
            self.config.tui.mouse,
            move || -> anyhow::Result<()> {
                crate::install::upgrade::upgrade_system(&cfg)?;
                if let Err(e) = crate::sources::update_all_flatpak(&cfg) {
                    eprintln!("warning: flatpak update failed: {e}");
                }
                Ok(())
            },
        );
        let duration = Self::format_duration(started.elapsed());
        match res {
            Ok(()) => {
                let text = format!(
                    "{} System upgraded in {duration}",
                    self.glyph(crate::tui::ui::chrome::Glyph::Success)
                );
                self.record_op_outcome(
                    StatusKind::Success,
                    "upgrade-all",
                    "system",
                    text,
                    &duration,
                );
            }
            Err(e) => {
                let text = format!(
                    "{} Upgrade failed: {e}",
                    self.glyph(crate::tui::ui::chrome::Glyph::Error)
                );
                self.record_op_outcome(StatusKind::Error, "upgrade-all", "system", text, &duration);
            }
        }
        self.reset_all_queries_and_refresh(true);
        Ok(())
    }

    pub(super) fn do_clean(
        &mut self,
        files: usize,
        bytes: u64,
        flatpak: bool,
        clones: crate::install::clean::ClonePlan,
        terminal: &mut DefaultTerminal,
    ) -> Result<()> {
        if self.readonly {
            self.refuse_readonly("clean");
            return Ok(());
        }
        // Popup confirm covers both stages: force -y downstream.
        let keep = self.config.behavior.clean_keep.max(1);
        let mut cfg = self.config.clone();
        self.set_status(StatusKind::Info, "Running paccache — terminal handed over");
        let started = Instant::now();
        let res = super::suspend_and_run(
            terminal,
            self.config.tui.mouse,
            move || -> anyhow::Result<bool> {
                if files > 0 {
                    crate::install::clean::run_clean(&cfg, keep)?;
                }
                if flatpak {
                    cfg.behavior.flatpak_noconfirm = true;
                    crate::sources::clean_unused_flatpak(&cfg)?;
                }
                if clones.dirs > 0 {
                    // v0.10.x phase 2: user-owned dirs, never root; the prune
                    // re-scans so it acts on the truth at delete time.
                    crate::install::clean::prune_stale_clones(&cfg)?;
                }
                Ok(flatpak)
            },
        );
        let duration = Self::format_duration(started.elapsed());
        let target = format!("{files} files");
        match res {
            Ok(fp) => {
                let size = crate::stats::human_bytes(bytes);
                let mut body = format!("Cleaned {files} files ({size})");
                if clones.dirs > 0 {
                    body.push_str(&format!(" + {} AUR clone dirs", clones.dirs));
                }
                if fp {
                    body.push_str(" + flatpak unused");
                    // P5 audit: the unused-runtime drop changed the flatpak
                    // inventory — the 60s list memo must not serve stale rows.
                    crate::sources::invalidate_flatpak_list_memo();
                }
                let text = format!(
                    "{} {body} in {duration}",
                    self.glyph(crate::tui::ui::chrome::Glyph::Success)
                );
                self.record_op_outcome(StatusKind::Success, "clean", &target, text, &duration);
            }
            Err(e) => {
                let text = format!(
                    "{} Clean failed: {e}",
                    self.glyph(crate::tui::ui::chrome::Glyph::Error)
                );
                self.record_op_outcome(StatusKind::Error, "clean", &target, text, &duration);
            }
        }
        self.reset_all_queries_and_refresh(false);
        Ok(())
    }
}
