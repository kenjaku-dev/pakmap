//! View lens, sorting ring, and list-selection navigation for the TUI.
//!
//! Pure projection contract (D2): `App::packages` is never mutated, reordered,
//! or filtered here; the lens only computes index projections into
//! `self.packages`, memoized by `lens_fingerprint()` so redraws and selection
//! movement stay O(1) cache hits.

use crate::model::Package;

use super::app::App;

/// v0.10.1 phase 4 / v0.13.1: the view-ordering ring behind `T` — arrival
/// (reset) → name asc → repo asc → version desc → votes desc. A pure view lens
/// input: it never touches `self.packages` (D2), only the order `view_indices`
/// hands the list widget. Version desc orders by `alpm::vercmp` (segment-aware,
/// so `1.10` sits above `1.9`); votes desc places highest AUR votes first.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SortCycle {
    Arrival,
    NameAsc,
    RepoAsc,
    VersionDesc,
    VotesDesc,
}

impl SortCycle {
    /// Advance one step around the `T` sort ring.
    pub fn next(self) -> Self {
        match self {
            Self::Arrival => Self::NameAsc,
            Self::NameAsc => Self::RepoAsc,
            Self::RepoAsc => Self::VersionDesc,
            Self::VersionDesc => Self::VotesDesc,
            Self::VotesDesc => Self::Arrival,
        }
    }

    /// Map a CLI `--sort` flag onto the closest TUI sort ring position.
    pub fn from_sort_order(order: crate::model::SortOrder) -> Self {
        match order {
            crate::model::SortOrder::Relevance => Self::Arrival,
            crate::model::SortOrder::Name => Self::NameAsc,
            crate::model::SortOrder::Version => Self::VersionDesc,
            crate::model::SortOrder::Votes | crate::model::SortOrder::Popularity => Self::VotesDesc,
        }
    }
}

impl App {
    /// 0.12 (TUI phase 4): one logical page = the visible list rows minus
    /// the two border rows, from the same geometry the renderer uses.
    pub(super) fn list_page_rows(&self) -> usize {
        let reg = super::ui::layout::regions(
            self.frame_area.get(),
            self.config.tui.show_tabs,
            self.config.tui.layout_search.max(2),
            self.config.tui.layout_results_min.max(4),
            self.filter_draft.is_some(),
        );
        reg.results.height.saturating_sub(2) as usize
    }

    pub(super) fn page_list(&mut self, delta: isize) {
        let len = self.view_len();
        if len == 0 {
            return;
        }
        let page = self.list_page_rows().max(1) as isize;
        let cur = self.list_state.selected().unwrap_or(0) as isize;
        let next = (cur + delta * page).clamp(0, (len - 1) as isize) as usize;
        self.list_state.select(Some(next));
    }

    pub(super) fn select_next(&mut self) {
        let len = self.view_len();
        if len == 0 {
            return;
        }
        let i = match self.list_state.selected() {
            Some(i) => (i + 1) % len,
            None => 0,
        };
        self.list_state.select(Some(i));
    }

    /// The row under the focus cursor, if any — the preview pane's handler
    /// reads this every frame (phase 4); no extra state, selection IS the
    /// pane's instruction. v0.10.1 phase 3: the cursor addresses the
    /// projected view, so the package resolves through the lens.
    pub fn selected_package(&self) -> Option<&Package> {
        let i = self.list_state.selected()?;
        self.view_package(i)
    }

    // -----------------------------------------------------------------
    // v0.10.1 phase 3: the results view lens (`F` quick filter)
    // -----------------------------------------------------------------

    /// The active lens needle, if any: the open line's live draft wins,
    /// the armed sticky filter otherwise; empty text never filters.
    pub fn active_filter(&self) -> Option<&str> {
        let text = self
            .filter_draft
            .as_ref()
            .map(|inp| inp.value())
            .or(self.filter_armed.as_deref());
        text.filter(|t| !t.is_empty())
    }

    /// The lens fingerprint (S2): a cheap composite hash naming every
    /// input the projection consults — packages identity (epoch + len;
    /// the len term also keeps out-of-band fills, as in tests, off the
    /// stale path), the active needle (draft wins / armed sticky), the
    /// sort ring position. NOT inputs: selection, focus, loading state —
    /// selection moves and redraws must cache-hit.
    pub(super) fn lens_fingerprint(&self) -> u64 {
        use std::collections::hash_map::DefaultHasher;
        use std::hash::{Hash, Hasher};
        let mut h = DefaultHasher::new();
        self.packages_epoch.hash(&mut h);
        self.packages.len().hash(&mut h);
        self.active_filter().hash(&mut h);
        (self.sort as u8).hash(&mut h);
        h.finish()
    }

    /// The lens: indices into `self.packages` the list widget renders.
    /// Absent filter = the identity view (byte-equal to the pre-lens
    /// render); a needle narrows case-insensitively over the NAME
    /// (exact-fold, CJK-safe) — the list itself is never reordered.
    /// S2 memoization: the recomputation runs only when the fingerprint
    /// moves; hits serve a clone by value (no borrowed escape).
    pub fn view_indices(&self) -> Vec<usize> {
        let fp = self.lens_fingerprint();
        if let Some((f, view)) = &*self.view_cache.borrow()
            && *f == fp
        {
            return view.clone();
        }
        let view = self.compute_view_indices();
        *self.view_cache.borrow_mut() = Some((fp, view.clone()));
        view
    }

    /// The pure projection (the pre-S2 `view_indices` body — kept intact
    /// as the cache-miss path): filter → sort → render.
    fn compute_view_indices(&self) -> Vec<usize> {
        let mut view: Vec<usize> = match self.active_filter() {
            None => (0..self.packages.len()).collect(),
            Some(needle) => {
                let needle = needle.to_lowercase();
                self.packages
                    .iter()
                    .enumerate()
                    .filter(|(_, p)| p.name.to_lowercase().contains(&needle))
                    .map(|(i, _)| i)
                    .collect()
            }
        };
        // Phase 4: the lens composes filter → sort → render. The sort
        // orders the FILTERED survivors; `self.packages` itself is
        // untouched in every branch (reset = arrival order).
        match self.sort {
            SortCycle::Arrival => {}
            SortCycle::NameAsc => view.sort_by(|&l, &r| {
                let (a, b) = (&self.packages[l], &self.packages[r]);
                a.name
                    .to_lowercase()
                    .cmp(&b.name.to_lowercase())
                    .then_with(|| a.name.cmp(&b.name))
            }),
            SortCycle::RepoAsc => view.sort_by(|&l, &r| {
                let (a, b) = (&self.packages[l], &self.packages[r]);
                a.repo
                    .to_lowercase()
                    .cmp(&b.repo.to_lowercase())
                    .then_with(|| a.name.to_lowercase().cmp(&b.name.to_lowercase()))
                    .then_with(|| a.name.cmp(&b.name))
            }),
            SortCycle::VersionDesc => view.sort_by(|&l, &r| {
                let (a, b) = (&self.packages[l], &self.packages[r]);
                // Segment-aware desc (vercmp: 1.10 > 1.9, epoch-aware);
                // equal versions tie-break by folded name asc so the
                // cycle is total and deterministic.
                alpm::vercmp(b.version.as_str(), a.version.as_str()).then_with(|| {
                    a.name
                        .to_lowercase()
                        .cmp(&b.name.to_lowercase())
                        .then_with(|| a.name.cmp(&b.name))
                })
            }),
            SortCycle::VotesDesc => view.sort_by(|&l, &r| {
                let (a, b) = (&self.packages[l], &self.packages[r]);
                b.votes
                    .unwrap_or(i32::MIN)
                    .cmp(&a.votes.unwrap_or(i32::MIN))
                    .then_with(|| {
                        a.name
                            .to_lowercase()
                            .cmp(&b.name.to_lowercase())
                            .then_with(|| a.name.cmp(&b.name))
                    })
            }),
        }
        view
    }

    /// View-projected row: the package a list-selection index addresses.
    pub fn view_package(&self, i: usize) -> Option<&Package> {
        self.view_indices()
            .into_iter()
            .nth(i)
            .and_then(|pi| self.packages.get(pi))
    }

    /// View length (the list-census denominator and wrap bound).
    pub fn view_len(&self) -> usize {
        self.view_indices().len()
    }

    /// Re-seat the selection inside the current view after a lens change:
    /// the focused row keeps its place by NAME; a row outside the lens
    /// falls back to the top row (the same reset `apply_results` uses)
    /// and an empty view de-selects.
    pub fn resync_after_view_change(&mut self) {
        let keep = self
            .list_state
            .selected()
            .and_then(|i| self.view_package(i))
            .map(|p| p.name.clone());
        self.resync_keeping_row(keep);
    }

    /// The shared seat logic over a CAPTURED name (resync calls it with
    /// the current seat's name; the sort cycle captures BEFORE mutating
    /// the ordering, so the seat reads the pre-sort view).
    pub(super) fn resync_keeping_row(&mut self, keep: Option<String>) {
        let view = self.view_indices();
        self.list_state.select(if view.is_empty() {
            None
        } else {
            keep.and_then(|name| view.iter().position(|&pi| self.packages[pi].name == name))
                .or(Some(0))
        });
        self.dirty = true;
    }

    /// `F` (list focus): toggles the filter machinery. Fully off → opens
    /// the line (empty draft); the line open → cancels everything
    /// (clears the live draft; nothing can be armed while open — the
    /// invariant `Some(draft) ⇒ armed.is_none()`); armed sticky → off.
    pub(super) fn toggle_filter(&mut self) {
        if self.filter_draft.take().is_some() {
            self.filter_armed = None;
        } else if self.filter_armed.take().is_some() {
            // armed → off (second-F toggle)
        } else {
            self.filter_draft = Some(tui_input::Input::default());
        }
        self.resync_after_view_change();
    }

    /// Phase 4 selection memory capture: keep the focused row's *name* for
    /// the next population swap. Sticky — only a real focus overwrites, so
    /// a sweep over an already-cleared list cannot erase what a previous
    /// selection remembered (rapid double-Tab keeps the intent).
    pub(super) fn remember_focus_row(&mut self) {
        if let Some(name) = self
            .list_state
            .selected()
            .and_then(|i| self.view_package(i))
            .map(|p| p.name.clone())
        {
            self.selected_remembered = Some(name);
        }
    }

    pub(super) fn select_prev(&mut self) {
        let len = self.view_len();
        if len == 0 {
            return;
        }
        let i = match self.list_state.selected() {
            Some(i) => i.checked_sub(1).unwrap_or(len - 1),
            None => 0,
        };
        self.list_state.select(Some(i));
    }
}
