//! ELF64 little-endian AppImage Type 2 layout validator.
//! Computes `max(e_shoff + e_shnum * e_shentsize, last_section.sh_offset + sh_size)`
//! with checked arithmetic and verifies the `hsqs` squashfs superblock without
//! executing anything. Mirrors `src/appimage/elf.rs` 1:1.
const std = @import("std");
const elf = std.elf;
const linux = std.os.linux;

pub const AppImageLayout = struct {
    fs_offset: u64,
};

const elf_header_len: usize = @sizeOf(elf.Elf64_Ehdr); // 64
const shdr_len: u64 = @sizeOf(elf.Elf64_Shdr); // 64
const shdr_offset_field: usize = 0x18;
const shdr_size_field: usize = 0x20;

pub const InspectResult = union(enum) {
    ok: AppImageLayout,
    err: []const u8,
};

fn readU16Le(bytes: []const u8, at: usize) u16 {
    return std.mem.readInt(u16, bytes[at..][0..2], .little);
}

fn readU64Le(bytes: []const u8, at: usize) u64 {
    return std.mem.readInt(u64, bytes[at..][0..8], .little);
}

const Reader = union(enum) {
    slice: []const u8,
    fd: linux.fd_t,

    fn readAt(self: Reader, offset: u64, buf: []u8) bool {
        switch (self) {
            .slice => |data| {
                if (offset > data.len) return false;
                const off: usize = @intCast(offset);
                if (buf.len > data.len - off) return false;
                @memcpy(buf, data[off .. off + buf.len]);
                return true;
            },
            .fd => |fd| {
                var filled: usize = 0;
                while (filled < buf.len) {
                    const pos = std.math.add(u64, offset, filled) catch return false;
                    if (pos > std.math.maxInt(i64)) return false;
                    const rc = linux.pread(fd, buf.ptr + filled, buf.len - filled, @intCast(pos));
                    const e = linux.errno(rc);
                    if (e == .INTR) continue;
                    if (e != .SUCCESS or rc == 0) return false;
                    filled += rc;
                }
                return true;
            },
        }
    }
};

pub fn inspectSlice(bytes: []const u8) InspectResult {
    return inspectReader(.{ .slice = bytes }, @intCast(bytes.len));
}

pub fn inspectFd(fd: linux.fd_t, file_len: u64) InspectResult {
    return inspectReader(.{ .fd = fd }, file_len);
}

fn inspectReader(reader: Reader, file_len: u64) InspectResult {
    if (file_len < elf_header_len) {
        return .{ .err = "truncated ELF header" };
    }
    var header: [elf_header_len]u8 = undefined;
    if (!reader.readAt(0, &header)) {
        return .{ .err = "cannot read ELF header" };
    }
    if (!std.mem.eql(u8, header[0..4], elf.MAGIC)) {
        return .{ .err = "not an ELF file" };
    }
    if (header[4] != elf.ELFCLASS64) {
        return .{ .err = "only 64-bit AppImages are supported" };
    }
    if (header[5] != elf.ELFDATA2LSB) {
        return .{ .err = "only little-endian AppImages are supported" };
    }
    if (header[8] == 0x41 and header[9] == 0x49 and header[10] == 0x02) {
        // Type 2 AppImage
    } else if (header[8] == 0x41 and header[9] == 0x49 and header[10] == 0x01) {
        return .{ .err = "type 1 AppImages are not supported" };
    } else {
        return .{ .err = "not a type 2 AppImage" };
    }

    const shoff = readU64Le(&header, 0x28);
    const shentsize = readU16Le(&header, 0x3a);
    const shnum = readU16Le(&header, 0x3c);
    if (shoff == 0 or shnum == 0) {
        return .{ .err = "ELF has no section header table" };
    }
    if (@as(u64, shentsize) != shdr_len) {
        return .{ .err = "unsupported ELF section header entry size" };
    }
    const shnum64: u64 = shnum;
    const sht_size = std.math.mul(u64, @as(u64, shentsize), shnum64) catch
        return .{ .err = "ELF section header table overflow" };
    const sht_end = std.math.add(u64, shoff, sht_size) catch
        return .{ .err = "ELF section header table overflow" };
    if (sht_end > file_len) {
        return .{ .err = "ELF section header table extends past end of file" };
    }

    const last_off = std.math.mul(u64, @as(u64, shentsize), shnum64 - 1) catch
        return .{ .err = "ELF section header offset overflow" };
    const last_header = std.math.add(u64, shoff, last_off) catch
        return .{ .err = "ELF section header offset overflow" };
    const last_end = std.math.add(u64, last_header, shdr_len) catch
        return .{ .err = "ELF section header offset overflow" };
    if (last_end > file_len) {
        return .{ .err = "ELF section header extends past end of file" };
    }

    var shdr: [shdr_len]u8 = undefined;
    if (!reader.readAt(last_header, &shdr)) {
        return .{ .err = "cannot read the last ELF section header" };
    }
    const section_offset = readU64Le(&shdr, shdr_offset_field);
    const section_size = readU64Le(&shdr, shdr_size_field);
    const last_section_end = std.math.add(u64, section_offset, section_size) catch
        return .{ .err = "ELF section end overflow" };

    const fs_offset = @max(sht_end, last_section_end);
    const magic_end = std.math.add(u64, fs_offset, 4) catch
        return .{ .err = "squashfs offset overflow" };
    if (magic_end > file_len) {
        return .{ .err = "squashfs offset lies past the end of the file" };
    }

    var magic: [4]u8 = undefined;
    if (!reader.readAt(fs_offset, &magic)) {
        return .{ .err = "cannot read the squashfs superblock" };
    }
    if (!std.mem.eql(u8, &magic, "hsqs")) {
        return .{ .err = "no squashfs superblock at the declared offset" };
    }
    return .{ .ok = .{ .fs_offset = fs_offset } };
}

fn buildTestImage(
    allocator: std.mem.Allocator,
    shoff: u64,
    shnum: u16,
    shentsize: u16,
    last_sec_off: u64,
    last_sec_size: u64,
    fs_offset: u64,
) ![]u8 {
    const table_end = shoff + @as(u64, shentsize) * @as(u64, shnum);
    const end: usize = @intCast(@max(fs_offset + 4, table_end));
    const bytes = try allocator.alloc(u8, end);
    @memset(bytes, 0);
    @memcpy(bytes[0..4], "\x7fELF");
    bytes[4] = 2;
    bytes[5] = 1;
    bytes[8] = 0x41;
    bytes[9] = 0x49;
    bytes[10] = 0x02;
    std.mem.writeInt(u64, bytes[0x28..0x30], shoff, .little);
    std.mem.writeInt(u16, bytes[0x3a..0x3c], shentsize, .little);
    std.mem.writeInt(u16, bytes[0x3c..0x3e], shnum, .little);
    if (shnum > 0 and shentsize == 64) {
        const last = shoff + 64 * @as(u64, shnum - 1);
        if (last + 64 <= bytes.len) {
            const at: usize = @intCast(last);
            std.mem.writeInt(u64, bytes[at + 0x18 ..][0..8], last_sec_off, .little);
            std.mem.writeInt(u64, bytes[at + 0x20 ..][0..8], last_sec_size, .little);
        }
    }
    const fo: usize = @intCast(fs_offset);
    @memcpy(bytes[fo .. fo + 4], "hsqs");
    return bytes;
}

test "elf inspect accepts valid type-2 layouts and rejects malformed/overflow/type-1 images" {
    const gpa = std.testing.allocator;

    // Standard table-end layout
    {
        const img = try buildTestImage(gpa, 4096, 1, 64, 0, 0, 4160);
        defer gpa.free(img);
        try std.testing.expectEqual(@as(u64, 4160), inspectSlice(img).ok.fs_offset);
    }
    // Last section ending after table
    {
        const img = try buildTestImage(gpa, 4096, 2, 64, 4160, 100, 4260);
        defer gpa.free(img);
        try std.testing.expectEqual(@as(u64, 4260), inspectSlice(img).ok.fs_offset);
    }
    // Empty & non-ELF
    try std.testing.expectEqualStrings("truncated ELF header", inspectSlice("").err);
    {
        const img = try buildTestImage(gpa, 4096, 2, 64, 0, 0, 4160);
        defer gpa.free(img);
        img[1] = 'X';
        try std.testing.expectEqualStrings("not an ELF file", inspectSlice(img).err);
    }
    // Type 1 & unknown magic
    {
        const img = try buildTestImage(gpa, 4096, 2, 64, 0, 0, 4160);
        defer gpa.free(img);
        img[10] = 0x01;
        try std.testing.expectEqualStrings("type 1 AppImages are not supported", inspectSlice(img).err);
        img[10] = 0x03;
        try std.testing.expectEqualStrings("not a type 2 AppImage", inspectSlice(img).err);
    }
    // 32-bit and big-endian
    {
        const img = try buildTestImage(gpa, 4096, 2, 64, 0, 0, 4160);
        defer gpa.free(img);
        img[4] = 1;
        try std.testing.expectEqualStrings("only 64-bit AppImages are supported", inspectSlice(img).err);
        img[4] = 2;
        img[5] = 2;
        try std.testing.expectEqualStrings("only little-endian AppImages are supported", inspectSlice(img).err);
    }
    // Section overflow
    {
        const img = try buildTestImage(gpa, 4096, 2, 64, std.math.maxInt(u64), 1, 8192);
        defer gpa.free(img);
        try std.testing.expectEqualStrings("ELF section end overflow", inspectSlice(img).err);
    }
    // Missing hsqs superblock
    {
        const img = try buildTestImage(gpa, 4096, 2, 64, 0, 0, 4224);
        defer gpa.free(img);
        @memcpy(img[4224..4228], "nope");
        try std.testing.expectEqualStrings("no squashfs superblock at the declared offset", inspectSlice(img).err);
    }
}
