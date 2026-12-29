//! AppImage integration module (v0.12.0): ELF Type-2 validator, bounded HTTPS
//! download with SHA-256 + private-host redirect guard, `unsquashfs` metadata
//! extraction, desktop sanitizer, flock-serialized store, service, and CLI dispatch.
pub const elf = @import("elf.zig");
pub const scratch = @import("scratch.zig");
pub const desktop = @import("desktop.zig");
pub const download = @import("download.zig");
pub const extract = @import("extract.zig");
pub const store = @import("store.zig");
pub const service = @import("service.zig");
pub const command = @import("command.zig");

pub const AppImageLayout = elf.AppImageLayout;
pub const Entry = store.Entry;

test {
    _ = elf;
    _ = scratch;
    _ = desktop;
    _ = download;
    _ = extract;
    _ = store;
}
