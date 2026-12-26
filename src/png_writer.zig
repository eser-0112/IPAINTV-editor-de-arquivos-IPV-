// SPDX-License-Identifier: AGPL-3.0-only
//! Grava PNG RGBA usando o zlib da própria std.
const std = @import("std");
const flate = std.compress.flate;

pub fn encode(allocator: std.mem.Allocator, w: u32, h: u32, rgba: []const u8) ![]u8 {
    const stride = @as(usize, w) * 4;
    std.debug.assert(rgba.len == stride * h);

    var zout: std.Io.Writer.Allocating = try .initCapacity(allocator, 4096);
    defer zout.deinit();
    const window = try allocator.alloc(u8, flate.max_window_len);
    defer allocator.free(window);
    var comp = try flate.Compress.init(&zout.writer, window, .zlib, .default);
    for (0..h) |row| {
        try comp.writer.writeByte(0); // filtro "nenhum"
        try comp.writer.writeAll(rgba[row * stride ..][0..stride]);
    }
    try comp.finish();

    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    try out.writer.writeAll("\x89PNG\r\n\x1a\n");
    var ihdr: [13]u8 = .{ 0, 0, 0, 0, 0, 0, 0, 0, 8, 6, 0, 0, 0 };
    std.mem.writeInt(u32, ihdr[0..4], w, .big);
    std.mem.writeInt(u32, ihdr[4..8], h, .big);
    try chunk(&out.writer, "IHDR", &ihdr);
    try chunk(&out.writer, "IDAT", zout.written());
    try chunk(&out.writer, "IEND", "");
    return out.toOwnedSlice();
}

fn chunk(w: *std.Io.Writer, kind: *const [4]u8, data: []const u8) !void {
    try w.writeInt(u32, @intCast(data.len), .big);
    try w.writeAll(kind);
    try w.writeAll(data);
    var crc = std.hash.Crc32.init();
    crc.update(kind);
    crc.update(data);
    try w.writeInt(u32, crc.final(), .big);
}
