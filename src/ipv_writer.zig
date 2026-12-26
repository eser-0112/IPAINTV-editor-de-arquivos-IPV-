// SPDX-License-Identifier: AGPL-3.0-only
//! Grava .ipv do ibisPaint X (experimental). Sai só o estado final: camadas,
//! imagem composta e tabela; o histórico de desenho fica de fora. O que não foi
//! decifrado vem de modelos tirados de arquivos reais (src/ipvtpl).
const std = @import("std");
const reader = @import("ipv_reader.zig");
const png = @import("png_writer.zig");
const Trace = @import("trace.zig").Trace;

const Allocator = std.mem.Allocator;
const Bytes = std.ArrayList(u8);

const Template = struct { head: []const u8, session: []const u8, tail: []const u8 };
const still = Template{
    .head = @embedFile("ipvtpl/still_head.bin"),
    .session = @embedFile("ipvtpl/still_session.bin"),
    .tail = @embedFile("ipvtpl/still_tail.bin"),
};
const animation = Template{
    .head = @embedFile("ipvtpl/anim_head.bin"),
    .session = @embedFile("ipvtpl/anim_session.bin"),
    .tail = @embedFile("ipvtpl/anim_tail.bin"),
};

// timelapse: os blocos de um arquivo real de um traço, com os traços trocados
const hist_head = @embedFile("ipvtpl/hist_head.bin");
const hist_stroke = @embedFile("ipvtpl/hist_stroke.bin");
const hist_tail = @embedFile("ipvtpl/hist_tail.bin");

/// Regrava registros prontos com a hora nova.
fn stamped(a: Allocator, o: *Bytes, records: []const u8, time: f64) !void {
    var p: usize = 0;
    while (p + 12 <= records.len) {
        const kind = std.mem.readInt(u32, records[p..][0..4], .big);
        const n = std.mem.readInt(u32, records[p + 4 ..][0..4], .big);
        const body = try a.dupe(u8, records[p + 8 ..][0..n]);
        defer a.free(body);
        std.mem.writeInt(u64, body[0..8], @bitCast(time), .big);
        try record(a, o, kind, body);
        p += 12 + n;
    }
}

fn history(a: Allocator, o: *Bytes, traces: []const Trace, time: f64) !void {
    try stamped(a, o, hist_head, time);
    var point_time: f64 = @bitCast(std.mem.readInt(u64, hist_stroke[48..56], .big));
    var at = time;
    const marker = "\x00\x00\x27\x22\x00\x00\x00\x01";
    var body: Bytes = .empty;
    defer body.deinit(a);
    for (traces) |t| {
        if (t.points.items.len == 0) continue;
        const end = at + @as(f64, @floatFromInt(t.points.items.len)) * 0.016;
        body.clearRetainingCapacity();
        try float(a, &body, at);
        try float(a, &body, end);
        try body.appendSlice(a, hist_stroke[16..28]);
        try body.appendSlice(a, &.{ t.color[0], t.color[1], t.color[2], 255 });
        try body.appendSlice(a, hist_stroke[32..36]);
        try int(a, &body, u32, @intCast(t.points.items.len));
        for (t.points.items) |p| {
            try body.appendSlice(a, "\x02\x00\x03\x01\x00\x00\x00\x10");
            try float(a, &body, point_time);
            try int(a, &body, u32, @bitCast(p[0]));
            try int(a, &body, u32, @bitCast(p[1]));
            try int(a, &body, i32, -24);
            point_time += 0.016;
        }
        const tail_at = body.items.len;
        try body.appendSlice(a, hist_stroke[hist_stroke.len - 526 ..]);
        const k = std.mem.find(u8, body.items[tail_at..], marker) orelse return error.BadTemplate;
        std.mem.writeInt(u32, body.items[tail_at + k + 8 ..][0..4], @bitCast(t.size), .big);
        try record(a, o, 0x02000300, body.items);
        at = end + 0.1;
    }
    try stamped(a, o, hist_tail, at);
}

pub const Info = struct {
    /// Traços do pincel, na ordem, pro timelapse (vazio = sem histórico).
    traces: []const Trace = &.{},
    title: []const u8,
    /// Segundos desde 1970.
    time: f64,
    seed: u64,
    /// Quadro que aparece na miniatura e fica selecionado.
    frame: u32 = 0,
};

fn int(a: Allocator, o: *Bytes, comptime T: type, v: T) !void {
    var b: [@divExact(@typeInfo(T).int.bits, 8)]u8 = undefined;
    std.mem.writeInt(T, &b, v, .big);
    try o.appendSlice(a, &b);
}

fn float(a: Allocator, o: *Bytes, v: f64) !void {
    try int(a, o, u64, @bitCast(v));
}

fn str(a: Allocator, o: *Bytes, s: []const u8) !void {
    try int(a, o, u16, @intCast(s.len));
    try o.appendSlice(a, s);
}

fn record(a: Allocator, o: *Bytes, kind: u32, body: []const u8) !void {
    try int(a, o, u32, kind);
    try int(a, o, u32, @intCast(body.len));
    try o.appendSlice(a, body);
    try int(a, o, i32, -@as(i32, @intCast(body.len + 8)));
}

/// Camada no formato RPNG: só a caixa pintada, com as linhas de baixo pra cima.
/// Camada vazia = nada.
fn block(a: Allocator, o: *Bytes, w: u32, h: u32, pixels: []const u8) !void {
    var x0: u32 = w;
    var y0: u32 = h;
    var x1: u32 = 0;
    var y1: u32 = 0;
    for (0..h) |y| {
        for (0..w) |x| {
            if (pixels[(y * w + x) * 4 + 3] == 0) continue;
            x0 = @min(x0, @as(u32, @intCast(x)));
            y0 = @min(y0, @as(u32, @intCast(y)));
            x1 = @max(x1, @as(u32, @intCast(x + 1)));
            y1 = @max(y1, @as(u32, @intCast(y + 1)));
        }
    }
    if (x1 == 0) return;
    const bw = x1 - x0;
    const bh = y1 - y0;

    var runs: std.ArrayList(u16) = .empty;
    defer runs.deinit(a);
    var painted: Bytes = .empty;
    defer painted.deinit(a);

    // trechos alternados: pula, pinta, pula, pinta...
    var lengths = [2]u32{ 0, 0 };
    var painting = false;
    var y = y1;
    while (y > y0) {
        y -= 1;
        for (x0..x1) |x| {
            const p = pixels[(@as(usize, y) * w + x) * 4 ..][0..4];
            const on = p[3] != 0;
            if (painting and !on) {
                try pair(a, &runs, lengths);
                lengths = .{ 0, 0 };
            }
            painting = on;
            lengths[@intFromBool(on)] += 1;
            if (on) try painted.appendSlice(a, p);
        }
    }
    try pair(a, &runs, lengths);

    const n: u32 = @intCast(painted.items.len / 4);
    var side: u32 = @intFromFloat(@ceil(@sqrt(@as(f64, @floatFromInt(n)))));
    side = (side + 7) / 8 * 8;
    const rows = (n + side - 1) / side;
    const image = try a.alloc(u8, @as(usize, side) * rows * 4);
    defer a.free(image);
    @memset(image, 0);
    const stride = @as(usize, side) * 4;
    for (0..rows) |r| {
        const from = r * stride;
        const len = @min(stride, painted.items.len - from);
        // o PNG fica de cabeça pra baixo
        @memcpy(image[(rows - 1 - r) * stride ..][0..len], painted.items[from..][0..len]);
    }
    const data = try png.encode(a, side, rows, image);
    defer a.free(data);

    try o.appendSlice(a, "RPNG");
    try int(a, o, u32, 45);
    try int(a, o, u32, 0);
    try o.append(a, 0);
    for ([_]u32{ w, h, bw, bh, x0, h - y1, side, rows, side * rows - n }) |v| try int(a, o, u32, v);
    try int(a, o, u32, 0);
    try int(a, o, u32, @intCast(runs.items.len * 2));
    for (runs.items) |v| try int(a, o, u16, v);
    try int(a, o, u32, @intCast(data.len));
    try o.appendSlice(a, data);
}

/// Um par (pula, pinta), quebrando o que não cabe em 16 bits.
fn pair(a: Allocator, runs: *std.ArrayList(u16), lengths: [2]u32) !void {
    var skip = lengths[0];
    var paint = lengths[1];
    while (skip > 65535) : (skip -= 65535) try runs.appendSlice(a, &.{ 65535, 0 });
    while (paint > 65535) : (paint -= 65535) {
        try runs.appendSlice(a, &.{ @intCast(skip), 65535 });
        skip = 0;
    }
    try runs.appendSlice(a, &.{ @intCast(skip), @intCast(paint) });
}

fn layerImage(a: Allocator, o: *Bytes, time: f64, id: i32, w: u32, h: u32, pixels: ?[]const u8) !void {
    var body: Bytes = .empty;
    defer body.deinit(a);
    var rpng: Bytes = .empty;
    defer rpng.deinit(a);
    if (pixels) |p| try block(a, &rpng, w, h, p);
    try float(a, &body, time);
    try int(a, &body, i32, id);
    try int(a, &body, u32, 1);
    try body.appendSlice(a, &.{ 4, 0 });
    // o tamanho fica na posição 18; um byte antes e o ibisPaint não abre
    try int(a, &body, u32, @intCast(rpng.items.len));
    try body.appendSlice(a, rpng.items);
    try record(a, o, 0x01000500, body.items);
}

fn layerEntry(a: Allocator, o: *Bytes, id: i32, flags: u8, opacity: u8, blend: u32, name: []const u8, parent: i32) !void {
    var body: Bytes = .empty;
    defer body.deinit(a);
    try int(a, &body, i32, id);
    try body.append(a, flags);
    try int(a, &body, u32, @bitCast(@as(f32, @floatFromInt(opacity)) / 255));
    try int(a, &body, u32, blend);
    try int(a, &body, u32, 0xffffffff);
    try int(a, &body, u32, 0x80000000);
    try str(a, &body, name);
    for ([_]u32{ 0xffffffff, 0, @bitCast(parent), 0, 0x80000000, 0xffffffff }) |v| try int(a, &body, u32, v);
    try record(a, o, 0x03000402, body.items);
}

fn folderEntry(a: Allocator, o: *Bytes, id: i32, child: i32, parent: i32, folder: reader.Folder) !void {
    var body: Bytes = .empty;
    defer body.deinit(a);
    try int(a, &body, i32, id);
    try body.append(a, @intFromBool(folder.visible));
    const opacity: u32 = @bitCast(@as(f32, @floatFromInt(folder.opacity)) / 255);
    for ([_]u32{ opacity, 0, 0xffffffff, 0x80000000 }) |v| try int(a, &body, u32, v);
    try str(a, &body, folder.name[0..folder.name_len]);
    for ([_]u32{ 0xffffffff, 0x200, @bitCast(parent), 0, @bitCast(child), 1 }) |v| try int(a, &body, u32, v);
    try record(a, o, 0x03000403, body.items);
}

fn uuid(random: std.Random, out: *[36]u8) void {
    for (out, 0..) |*ch, i| {
        ch.* = if (i == 8 or i == 13 or i == 18 or i == 23) '-' else "0123456789abcdef"[random.uintLessThan(u8, 16)];
    }
}

const Open = struct { folder: u16, id: i32, child: i32 = 0 };
const Tree = struct { folders: u32 = 0, selected: u32 = 0 };

/// Camadas e pastas de baixo pra cima; cada pasta vem depois do que tem dentro.
fn writeTable(a: Allocator, o: *Bytes, doc: reader.Document, selected: u32) !Tree {
    const layers = doc.layers.items;
    const animated = doc.is_animation;
    var tree = Tree{};
    var open: [reader.max_depth]Open = undefined;
    var depth: usize = 0;
    var frame: Open = .{ .folder = 0, .id = -5 };
    for (layers, 0..) |l, i| {
        if (animated and (i == 0 or layers[i - 1].frame != l.frame)) {
            frame.id = @intCast(layers.len + tree.folders);
            tree.folders += 1;
            if (l.frame == selected) tree.selected = @intCast(frame.id);
        }
        var buf: [reader.max_depth]u16 = undefined;
        const chain = doc.chain(l.folder, &buf);
        var same: usize = 0;
        while (same < depth and same < chain.len and open[same].folder == chain[same]) same += 1;
        while (depth > same) : (depth -= 1) try closeFolder(a, o, doc, open[0..depth], frame.id);
        while (depth < chain.len) : (depth += 1) {
            open[depth] = .{ .folder = chain[depth], .id = @intCast(layers.len + tree.folders) };
            tree.folders += 1;
        }
        const parent = if (depth > 0) open[depth - 1].id else frame.id;
        if (depth > 0) open[depth - 1].child = @intCast(i);
        frame.child = @intCast(i);
        const flags: u8 = @as(u8, @intFromBool(l.visible)) | (@as(u8, @intFromBool(l.clip)) << 1);
        try layerEntry(a, o, @intCast(i), flags, l.opacity, reader.blendCode(l.blend), l.name[0..l.name_len], parent);
        const last = i + 1 == layers.len or (animated and layers[i + 1].frame != l.frame);
        if (last) {
            while (depth > 0) : (depth -= 1) try closeFolder(a, o, doc, open[0..depth], frame.id);
            if (animated) try folderEntry(a, o, frame.id, frame.child, -5, .{});
        }
    }
    return tree;
}

fn closeFolder(a: Allocator, o: *Bytes, doc: reader.Document, open: []Open, frame: i32) !void {
    const top = open[open.len - 1];
    const parent = if (open.len > 1) open[open.len - 2].id else frame;
    if (open.len > 1) open[open.len - 2].child = top.id;
    try folderEntry(a, o, top.id, top.child, parent, doc.folders.items[top.folder - 1]);
}

/// `composite` é a imagem inteira (opaca) do quadro `info.frame`. Camadas de
/// ajuste têm que vir já aplicadas.
pub fn encode(a: Allocator, doc: reader.Document, composite: []const u8, info: Info) ![]u8 {
    const layers = doc.layers.items;
    const w = doc.canvas_width;
    const h = doc.canvas_height;
    const animated = doc.is_animation;
    const t = if (animated) animation else still;

    var prng: std.Random.DefaultPrng = .init(info.seed);
    const random = prng.random();
    var project_id: [10]u8 = undefined;
    for (&project_id) |*ch| ch.* = "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789"[random.uintLessThan(u8, 36)];

    var o: Bytes = .empty;
    errdefer o.deinit(a);
    var body: Bytes = .empty;
    defer body.deinit(a);

    try float(a, &body, info.time);
    try int(a, &body, u32, w);
    try int(a, &body, u32, h);
    try int(a, &body, u16, 10);
    try body.appendSlice(a, &project_id);
    try body.append(a, @intFromBool(animated));
    try record(a, &o, 0x01000100, body.items);

    body.clearRetainingCapacity();
    try body.appendSlice(a, t.session);
    std.mem.writeInt(u64, body.items[4..12], @bitCast(info.time), .big);
    try record(a, &o, 0x01000200, body.items);
    if (info.traces.len > 0 and !animated) try history(a, &o, info.traces, info.time);

    // ids: camadas de 0 a n-1, pastas (e quadros) depois
    for (layers, 0..) |l, i| try layerImage(a, &o, info.time, @intCast(i), w, h, l.pixels);
    var table: Bytes = .empty;
    defer table.deinit(a);
    const tree = try writeTable(a, &table, doc, info.frame);
    try layerImage(a, &o, info.time, -1, w, h, null);

    const flat = try png.encode(a, w, h, composite);
    defer a.free(flat);
    body.clearRetainingCapacity();
    try float(a, &body, info.time);
    try int(a, &body, u32, 0xffffffff);
    try int(a, &body, u32, 0);
    try body.appendSlice(a, &.{ 0, 0 });
    try int(a, &body, u32, @intCast(flat.len));
    try body.appendSlice(a, flat);
    try record(a, &o, 0x01000500, body.items);

    // trailer: cabeça, tabela de camadas e cauda
    const head = t.head;
    const old_id_len = std.mem.readInt(u16, head[4..6], .big);
    var at: usize = 6 + old_id_len;
    const old_title = head[at + 2 ..][0..std.mem.readInt(u16, head[at..][0..2], .big)];
    at += 2 + old_title.len;
    const old_size = at + 16 + 24 + 10;

    var title = info.title[0..@min(info.title.len, 120)];
    while (title.len > 0 and !std.unicode.utf8ValidateSlice(title)) title = title[0 .. title.len - 1];

    body.clearRetainingCapacity();
    try body.appendSlice(a, head[0..4]);
    try str(a, &body, &project_id);
    try str(a, &body, title);
    try body.appendSlice(a, head[at..][0..16]);
    for (0..3) |_| try float(a, &body, info.time);
    try body.appendSlice(a, head[at + 40 ..][0..10]);
    try int(a, &body, u32, w);
    try int(a, &body, u32, h);
    try body.appendSlice(a, head[old_size + 8 .. head.len - 8]);
    try int(a, &body, u32, @intCast(layers.len + tree.folders));
    try int(a, &body, u32, @intCast(layers.len + tree.folders + 1));
    try body.appendSlice(a, table.items);

    const tail = try a.dupe(u8, t.tail);
    defer a.free(tail);
    var size: [12]u8 = undefined;
    @memcpy(size[0..4], head[0..4]);
    @memcpy(size[4..12], head[old_size..][0..8]);
    const s = std.mem.find(u8, tail, &size) orelse return error.BadTemplate;
    std.mem.writeInt(u32, tail[s + 4 ..][0..4], w, .big);
    std.mem.writeInt(u32, tail[s + 8 ..][0..4], h, .big);
    var k: usize = 0;
    while (std.mem.findPos(u8, tail, k, "\x00\x24")) |u| : (k = u + 1) {
        if (u + 38 <= tail.len and tail[u + 10] == '-' and tail[u + 15] == '-') {
            uuid(random, tail[u + 2 ..][0..36]);
            break;
        }
    }
    if (animated) {
        const r = std.mem.find(u8, tail, "\x01\x00\x06\x04") orelse return error.BadTemplate;
        std.mem.writeInt(u32, tail[r + 12 ..][0..4], doc.fps, .big);
        std.mem.writeInt(u32, tail[r + 44 ..][0..4], tree.selected, .big);
    }
    const n = std.mem.find(u8, tail, old_title) orelse return error.BadTemplate;
    try body.appendSlice(a, tail[0 .. n - 2]);
    try str(a, &body, title);
    try body.appendSlice(a, tail[n + old_title.len ..]);
    try record(a, &o, 0x01000600, body.items);

    return o.toOwnedSlice(a);
}
