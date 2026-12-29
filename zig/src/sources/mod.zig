//! Flatpak source surface (mirrors `src/sources/mod.rs`).
pub const flatpak = @import("flatpak.zig");

pub const hasFlatpak = flatpak.hasFlatpak;
pub const flatpakRemoteExists = flatpak.flatpakRemoteExists;
pub const listInstalled = flatpak.listInstalled;
pub const listInstalledCached = flatpak.listInstalledCached;
pub const invalidateFlatpakListMemo = flatpak.invalidateFlatpakListMemo;
pub const validateAppId = flatpak.validateAppId;
pub const isFlatpakInstalled = flatpak.isFlatpakInstalled;
pub const installFlatpakPackage = flatpak.installFlatpakPackage;
pub const removeFlatpakPackage = flatpak.removeFlatpakPackage;
pub const cleanUnusedFlatpak = flatpak.cleanUnusedFlatpak;
pub const searchFlatpakWithConfig = flatpak.searchFlatpakWithConfig;
pub const updateFlatpakPackage = flatpak.updateFlatpakPackage;
pub const updateAllFlatpak = flatpak.updateAllFlatpak;
pub const checkFlatpakUpdatesWithConfig = flatpak.checkFlatpakUpdatesWithConfig;
pub const checkFlatpakUpdatesFor = flatpak.checkFlatpakUpdatesFor;
pub const checkFlatpakUpdatesCached = flatpak.checkFlatpakUpdatesCached;
pub const checkFlatpakUpdatesCachedFor = flatpak.checkFlatpakUpdatesCachedFor;
pub const invalidateFlatpakMemo = flatpak.invalidateFlatpakMemo;

test {
    _ = flatpak;
}
