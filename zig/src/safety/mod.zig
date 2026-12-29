//! Shared safety boundaries (fs, names, net, text, url).
//! Mirrors `src/safety/mod.rs`.
pub const fs = @import("fs.zig");
pub const names = @import("names.zig");
pub const net = @import("net.zig");
pub const text = @import("text.zig");
pub const url = @import("url.zig");

test {
    _ = fs;
    _ = names;
    _ = net;
    _ = text;
    _ = url;
}
