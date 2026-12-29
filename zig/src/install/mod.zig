//! Install, remove, upgrade, refresh, and cache-clean flows (Phase 3).
//! Mirrors `src/install/mod.rs`.
pub const repo = @import("repo.zig");
pub const aur = @import("aur.zig");
pub const remove = @import("remove.zig");
pub const upgrade = @import("upgrade.zig");
pub const refresh = @import("refresh.zig");
pub const clean = @import("clean.zig");

test {
    _ = repo;
    _ = aur;
    _ = remove;
    _ = upgrade;
    _ = refresh;
    _ = clean;
}
