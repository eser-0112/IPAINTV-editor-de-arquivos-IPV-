// SPDX-License-Identifier: AGPL-3.0-only
//! Projeto próprio (.ipvp): guarda camadas, quadros, vetores e áudio.
const std = @import("std");
const c = @import("stb");
const reader = @import("ipv_reader.zig");
const png = @import("png_writer.zig");
const vector = @import("vector.zig");

const magic = "IPVP4";
const magic_3 = "IPVP3"; // sem pastas nem ajustes do áudio
const magic_2 = "IPVP2"; // sem nome de camada
const magic_old = "IPVP1";
const filters = @import("filters.zig");

pub fn encode(a: std.mem.Allocator, doc: reader.Document) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    errdefer out.deinit();
    const w = &out.writer;
    try w.writeAll(magic);
    for ([_]u32{ doc.canvas_width, doc.canvas_height, @intCast(doc.layers.items.len), doc.frame_count, doc.fps, @intFromBool(doc.is_animation) }) |v| try w.writeInt(u32, v, .little);
    for (doc.layers.items) |l| {
        try w.writeAll(&.{ @intFromBool(l.visible), l.opacity, @intFromEnum(l.blend), @intFromBool(l.clip) });
        try w.writeInt(u32, l.frame, .little);
        if (l.adjust) |x| {
            try w.writeByte(@intFromEnum(x.filter));
            for ([_]f32{x.value} ++ x.params.levels ++ x.params.curve) |v| try w.writeInt(u32, @bitCast(v), .little);
        } else try w.writeByte(255);
        try w.writeByte(l.name_len);
        try w.writeAll(l.name[0..l.name_len]);
        try w.writeInt(u16, l.folder, .little);
        try w.writeInt(u32, @intCast(l.shapes.items.len), .little);
        for (l.shapes.items) |s| {
            try w.writeAll(&.{ @intFromEnum(s.kind), @intFromBool(s.filled) });
            try w.writeAll(&s.color);
            try w.writeInt(u32, @bitCast(s.width), .little);
            try w.writeInt(u32, s.n, .little);
            for (s.pts[0..s.n]) |p| {
                for (p) |v| try w.writeInt(u32, @bitCast(v), .little);
            }
        }
        const data = try png.encode(a, doc.canvas_width, doc.canvas_height, l.pixels);
        defer a.free(data);
        try w.writeInt(u32, @intCast(data.len), .little);
        try w.writeAll(data);
    }
    const audio_name: []const u8 = if (doc.audio) |x| x.name else "";
    const audio_data: []const u8 = if (doc.audio) |x| x.data else "";
    for ([_][]const u8{ audio_name, audio_data }) |part| {
        try w.writeInt(u32, @intCast(part.len), .little);
        try w.writeAll(part);
    }
    const sound = doc.audio orelse reader.Audio{ .name = &.{}, .data = &.{} };
    for ([_]u32{ @bitCast(sound.offset_ms), sound.head_ms, sound.tail_ms, sound.volume, @intCast(doc.folders.items.len) }) |v| try w.writeInt(u32, v, .little);
    for (doc.folders.items) |f| {
        try w.writeInt(u16, f.parent, .little);
        try w.writeAll(&.{ @intFromBool(f.visible), f.opacity, @intFromBool(f.open), f.name_len });
        try w.writeAll(f.name[0..f.name_len]);
    }
    return out.toOwnedSlice();
}

const Cursor = struct {
    data: []const u8,
    at: usize = 0,
    fn take(self: *Cursor, n: usize) ![]const u8 {
        if (n > self.data.len - self.at) return error.CorruptedBlock;
        defer self.at += n;
        return self.data[self.at..][0..n];
    }
    fn int(self: *Cursor) !u32 {
        return std.mem.readInt(u32, (try self.take(4))[0..4], .little);
    }
};

pub fn decode(a: std.mem.Allocator, data: []const u8) !reader.Document {
    var r = Cursor{ .data = data };
    const found = try r.take(magic.len);
    const old = std.mem.eql(u8, found, magic_old);
    const v4 = std.mem.eql(u8, found, magic);
    const named = v4 or std.mem.eql(u8, found, magic_3);
    if (!old and !named and !std.mem.eql(u8, found, magic_2)) return error.InvalidHeader;
    const w = try r.int();
    const h = try r.int();
    const count = try r.int();
    if (w == 0 or h == 0 or w > 16384 or h > 16384 or count == 0 or count > 4096) return error.InvalidHeader;
    if (@as(u64, w) * h * 4 * count > 1536 * 1024 * 1024) return error.TooManyPixels;
    var doc = reader.Document{ .canvas_width = w, .canvas_height = h, .allocator = a };
    errdefer doc.deinit();
    doc.frame_count = try r.int();
    doc.fps = std.math.clamp(try r.int(), 1, 60);
    doc.is_animation = try r.int() != 0;
    for (0..count) |_| {
        const head = try r.take(4);
        var layer = reader.Layer{ .pixels = &.{}, .visible = head[0] != 0, .opacity = head[1], .blend = std.enums.fromInt(@TypeOf(@as(reader.Layer, undefined).blend), head[2]) orelse .normal, .clip = head[3] != 0 };
        errdefer layer.deinit(a);
        layer.frame = try r.int();
        if (layer.frame >= count) return error.CorruptedBlock;
        if (!old) {
            const kind = (try r.take(1))[0];
            if (kind != 255) {
                var x = filters.Adjust{ .filter = std.enums.fromInt(filters.Filter, kind) orelse return error.CorruptedBlock };
                x.value = @bitCast(try r.int());
                for (&x.params.levels) |*v| v.* = @bitCast(try r.int());
                for (&x.params.curve) |*v| v.* = @bitCast(try r.int());
                layer.adjust = x;
            }
        }
        if (named) layer.setName(try r.take((try r.take(1))[0]));
        if (v4) layer.folder = std.mem.readInt(u16, (try r.take(2))[0..2], .little);
        const shapes = try r.int();
        for (0..shapes) |_| {
            const s = try r.take(6);
            var shape = vector.Shape{ .kind = std.enums.fromInt(vector.Kind, s[0]) orelse return error.CorruptedBlock, .filled = s[1] != 0, .color = s[2..6].* };
            shape.width = @bitCast(try r.int());
            const n = try r.int();
            if (n > vector.max_points) return error.CorruptedBlock;
            for (0..n) |_| {
                const x: f32 = @bitCast(try r.int());
                const y: f32 = @bitCast(try r.int());
                shape.add(.{ x, y });
            }
            try layer.shapes.append(a, shape);
        }
        const bytes = try r.take(try r.int());
        var pw: c_int = 0;
        var ph: c_int = 0;
        var n: c_int = 0;
        const px = c.stbi_load_from_memory(bytes.ptr, @intCast(bytes.len), &pw, &ph, &n, 4) orelse return error.InvalidPng;
        defer c.stbi_image_free(px);
        if (pw != w or ph != h) return error.InvalidPng;
        layer.pixels = try a.dupe(u8, px[0 .. @as(usize, w) * h * 4]);
        try doc.layers.append(a, layer);
    }
    if (!old) {
        const name = try r.take(try r.int());
        const sound = try r.take(try r.int());
        if (sound.len > 0) {
            const n = try a.dupe(u8, name);
            errdefer a.free(n);
            doc.audio = .{ .name = n, .data = try a.dupe(u8, sound) };
        }
    }
    if (v4) {
        var set: [4]u32 = undefined;
        for (&set) |*v| v.* = try r.int();
        if (doc.audio) |*x| {
            x.offset_ms = @bitCast(set[0]);
            x.head_ms = set[1];
            x.tail_ms = set[2];
            x.volume = @min(set[3], 200);
        }
        const total = try r.int();
        if (total > 4096) return error.CorruptedBlock;
        for (0..total) |i| {
            var folder = reader.Folder{ .parent = std.mem.readInt(u16, (try r.take(2))[0..2], .little) };
            const f = try r.take(4);
            // a de fora sempre vem antes, então não tem como dar volta
            if (folder.parent > i) return error.CorruptedBlock;
            folder.visible = f[0] != 0;
            folder.opacity = f[1];
            folder.open = f[2] != 0;
            folder.setName(try r.take(f[3]));
            try doc.folders.append(a, folder);
        }
        for (doc.layers.items) |l| {
            if (l.folder > total) return error.CorruptedBlock;
        }
    }
    return doc;
}
