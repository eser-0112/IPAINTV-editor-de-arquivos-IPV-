// SPDX-License-Identifier: AGPL-3.0-only
//! Pincéis do ibisPaint: lê o QR (IPBZ) de um print e guarda na pasta dos pincéis.
//! O QR traz só os números do pincel; o desenho da ponta não vem nele, então
//! pode ser dado à parte, por uma imagem (que também serve pra criar um pincel).
const std = @import("std");
const paint = @import("paint.zig");
const c = @import("stb");

pub const max_payload = 4096;

pub const Brush = struct {
    id: [32]u8, // UUID do pincel em hexadecimal (nome do arquivo)
    name_buf: [64]u8 = undefined,
    name_len: u8 = 0,
    set: paint.Settings,
    qr: bool = true, // veio de um QR (senão, só de uma imagem)
    mask: []u8 = &.{}, // ponta desenhada; `set.mask` aponta pra cá

    fn useMask(self: *Brush, a: std.mem.Allocator, mask: []u8, side: u32) void {
        a.free(self.mask);
        self.mask = mask;
        self.set.mask = mask;
        self.set.mask_side = side;
    }

    pub fn name(self: *const Brush) []const u8 {
        return self.name_buf[0..self.name_len];
    }
};

fn float(d: []const u8, at: usize, lo: f32, hi: f32, fallback: f32) f32 {
    const v: f32 = @bitCast(std.mem.readInt(u32, d[at..][0..4], .big));
    return if (std.math.isFinite(v)) std.math.clamp(v, lo, hi) else fallback;
}

/// A fonte da interface só tem Latin-1: emojis e afins ficam de fora.
/// Os bytes podem vir em CESU-8, então nada aqui exige UTF-8 válido.
fn readName(out: *[64]u8, raw: []const u8) u8 {
    var n: usize = 0;
    var i: usize = 0;
    while (i < raw.len) {
        const b = raw[i];
        const len: usize = if (b < 0x80) 1 else if (b & 0xe0 == 0xc0) 2 else if (b & 0xf0 == 0xe0) 3 else if (b & 0xf8 == 0xf0) 4 else 1;
        if (i + len > raw.len) break;
        const keep = (len == 1 and b >= 32 and b < 127) or (len == 2 and (b == 0xc2 or b == 0xc3) and raw[i + 1] & 0xc0 == 0x80);
        if (keep and n + len <= out.len) {
            @memcpy(out[n..][0..len], raw[i..][0..len]);
            n += len;
        }
        i += len;
    }
    const trimmed = std.mem.trimEnd(u8, out[0..n], " ");
    return @intCast(trimmed.len);
}

/// Bytes crus do QR -> pincel.
pub fn parse(raw: []const u8) !Brush {
    if (raw.len < 9 or !std.mem.eql(u8, raw[0..4], "IPBZ")) return error.NotABrush;
    var d: [max_payload]u8 = undefined;
    const got = c.stbi_zlib_decode_noheader_buffer(&d, d.len, raw.ptr + 8, @intCast(raw.len - 8));
    if (got < 198) return error.BadBrush;
    const p = d[0..@intCast(got)];
    if (!std.mem.eql(u8, p[0..4], &.{ 1, 0, 2, 2 }) or std.mem.readInt(u32, p[156..160], .big) != 16) return error.BadBrush;
    const name_len = std.mem.readInt(u16, p[196..198], .big);
    if (198 + @as(usize, name_len) > p.len) return error.BadBrush;
    var brush = Brush{
        .id = std.fmt.bytesToHex(p[160..176].*, .lower),
        .set = .{
            .tip = .pen,
            .size = float(p, 20, 1, 1000, 20),
            .opacity = float(p, 36, 0.02, 1, 1),
            .angle = float(p, 44, -360, 360, 0),
            .spacing = float(p, 48, 0.01, 10, 0.1),
            .flow = float(p, 52, 0.01, 1, 1),
        },
    };
    brush.name_len = readName(&brush.name_buf, p[198..][0..name_len]);
    if (brush.name_len == 0) {
        const s = std.fmt.bufPrint(&brush.name_buf, "Sem nome {s}", .{brush.id[0..4]}) catch unreachable;
        brush.name_len = @intCast(s.len);
    }
    return brush;
}

/// Todos os QRs de pincel de uma imagem. Cada item é o conteúdo cru do QR.
/// Tenta alguns contrastes e tamanhos, porque prints com fundo escuro
/// enganam o ajuste automático.
pub fn scan(a: std.mem.Allocator, file: []const u8, out: *std.ArrayList([]u8)) !void {
    var w: c_int = 0;
    var h: c_int = 0;
    var n: c_int = 0;
    const img = c.stbi_load_from_memory(file.ptr, @intCast(file.len), &w, &h, &n, 1) orelse return error.InvalidPng;
    defer c.stbi_image_free(img);
    const iw: usize = @intCast(w);
    const ih: usize = @intCast(h);
    const code = try a.create(c.struct_quirc_code);
    defer a.destroy(code);
    const data = try a.create(c.struct_quirc_data);
    defer a.destroy(data);
    for ([_]u8{ 0, 128, 90, 180 }) |threshold| {
        for ([_]usize{ 1, 2 }) |k| {
            if (iw * ih * k * k > 40_000_000) continue;
            const q = c.quirc_new() orelse return error.OutOfMemory;
            defer c.quirc_destroy(q);
            if (c.quirc_resize(q, @intCast(iw * k), @intCast(ih * k)) < 0) return error.OutOfMemory;
            const buf = c.quirc_begin(q, null, null);
            for (0..ih * k) |y| {
                for (0..iw * k) |x| {
                    const g = img[(y / k) * iw + x / k];
                    buf[y * iw * k + x] = if (threshold == 0) g else if (g > threshold) 255 else 0;
                }
            }
            c.quirc_end(q);
            var i: c_int = 0;
            while (i < c.quirc_count(q)) : (i += 1) {
                c.quirc_extract(q, i, code);
                var err = c.quirc_decode(code, data);
                if (err == c.QUIRC_ERROR_DATA_ECC) { // QR espelhado
                    c.quirc_flip(code);
                    err = c.quirc_decode(code, data);
                }
                if (err != c.QUIRC_SUCCESS) continue;
                const raw = data.payload[0..@intCast(data.payload_len)];
                if (!std.mem.startsWith(u8, raw, "IPBZ")) continue;
                for (out.items) |seen| {
                    if (std.mem.eql(u8, seen, raw)) break;
                } else {
                    const copy = try a.dupe(u8, raw);
                    out.append(a, copy) catch |e| {
                        a.free(copy);
                        return e;
                    };
                }
            }
        }
    }
}

fn path(buf: []u8, dir: []const u8, id: []const u8, ext: []const u8) ![]u8 {
    return std.fmt.bufPrint(buf, "{s}/{s}{s}", .{ dir, id, ext });
}

fn find(list: []const Brush, id: []const u8) ?usize {
    for (list, 0..) |*b, i| if (std.mem.eql(u8, &b.id, id)) return i;
    return null;
}

/// Importa os pincéis de uma imagem. Devolve quantos vieram e onde está o primeiro.
pub fn importImage(a: std.mem.Allocator, io: std.Io, dir: []const u8, from: []const u8, list: *std.ArrayList(Brush)) !struct { count: usize, first: usize } {
    const cwd = std.Io.Dir.cwd();
    const file = try cwd.readFileAlloc(io, from, a, .limited(64 * 1024 * 1024));
    defer a.free(file);
    var found: std.ArrayList([]u8) = .empty;
    defer {
        for (found.items) |f| a.free(f);
        found.deinit(a);
    }
    try scan(a, file, &found);
    var count: usize = 0;
    var first: usize = 0;
    for (found.items) |raw| {
        var brush = parse(raw) catch continue;
        try cwd.createDirPath(io, dir);
        var buf: [1024]u8 = undefined;
        try cwd.writeFile(io, .{ .sub_path = try path(&buf, dir, &brush.id, ".ipbz"), .data = raw });
        const at = find(list.items, &brush.id) orelse list.items.len;
        if (at == list.items.len) try list.append(a, brush) else {
            const old = list.items[at];
            brush.set.tip = old.set.tip;
            brush.mask = old.mask;
            brush.set.mask = old.mask;
            brush.set.mask_side = old.set.mask_side;
        }
        list.items[at] = brush;
        if (count == 0) first = at;
        count += 1;
    }
    return .{ .count = count, .first = first };
}

pub fn saveTip(io: std.Io, dir: []const u8, brush: *const Brush) !void {
    var buf: [1024]u8 = undefined;
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = try path(&buf, dir, &brush.id, ".tip"), .data = @tagName(brush.set.tip) });
}

fn less(_: void, x: Brush, y: Brush) bool {
    return std.ascii.lessThanIgnoreCase(x.name(), y.name());
}

const Mask = struct { px: []u8, side: u32 };

/// Imagem -> ponta: usa a transparência; sem ela, o que for escuro pinta.
/// Corta a sobra em volta e deixa quadrada, com no máximo 256 de lado.
pub fn makeMask(a: std.mem.Allocator, file: []const u8) !Mask {
    var w: c_int = 0;
    var h: c_int = 0;
    var n: c_int = 0;
    const img = c.stbi_load_from_memory(file.ptr, @intCast(file.len), &w, &h, &n, 4) orelse return error.InvalidPng;
    defer c.stbi_image_free(img);
    const iw: usize = @intCast(w);
    const ih: usize = @intCast(h);
    var see_through = false;
    for (0..iw * ih) |i| see_through = see_through or img[i * 4 + 3] < 250;
    const ink = struct {
        fn at(p: [*]const u8, alpha: bool) u8 {
            if (alpha) return p[3];
            return 255 - @as(u8, @intCast((@as(u32, p[0]) * 299 + @as(u32, p[1]) * 587 + @as(u32, p[2]) * 114) / 1000));
        }
    }.at;
    var x0 = iw;
    var y0 = ih;
    var x1: usize = 0;
    var y1: usize = 0;
    for (0..ih) |y| {
        for (0..iw) |x| {
            if (ink(img + (y * iw + x) * 4, see_through) < 8) continue;
            x0 = @min(x0, x);
            y0 = @min(y0, y);
            x1 = @max(x1, x + 1);
            y1 = @max(y1, y + 1);
        }
    }
    if (x1 == 0) return error.EmptyTip;
    const square = @max(x1 - x0, y1 - y0);
    const side: usize = @min(square, 256);
    const px = try a.alloc(u8, side * side);
    const left = @as(isize, @intCast(x0 + x1)) - @as(isize, @intCast(square));
    const top = @as(isize, @intCast(y0 + y1)) - @as(isize, @intCast(square));
    for (0..side) |y| {
        for (0..side) |x| {
            var sum: u64 = 0;
            var count: u64 = 0;
            for (y * square / side..(y + 1) * square / side) |v| {
                for (x * square / side..(x + 1) * square / side) |u| {
                    count += 1;
                    const sx = @divFloor(left, 2) + @as(isize, @intCast(u));
                    const sy = @divFloor(top, 2) + @as(isize, @intCast(v));
                    if (sx < 0 or sy < 0 or sx >= iw or sy >= ih) continue;
                    sum += ink(img + (@as(usize, @intCast(sy)) * iw + @as(usize, @intCast(sx))) * 4, see_through);
                }
            }
            px[y * side + x] = @intCast(sum / @max(1, count));
        }
    }
    return .{ .px = px, .side = @intCast(side) };
}

fn put(io: std.Io, dir: []const u8, id: []const u8, ext: []const u8, data: []const u8) !void {
    var buf: [1024]u8 = undefined;
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = try path(&buf, dir, id, ext), .data = data });
}

fn get(a: std.mem.Allocator, io: std.Io, dir: []const u8, id: []const u8, ext: []const u8, limit: usize) ?[]u8 {
    var buf: [1024]u8 = undefined;
    const p = path(&buf, dir, id, ext) catch return null;
    return std.Io.Dir.cwd().readFileAlloc(io, p, a, .limited(limit)) catch null;
}

const image_limit = 64 * 1024 * 1024;

/// Usa a imagem `from` como ponta do pincel `at`; sem `at`, cria um pincel novo.
pub fn setTip(a: std.mem.Allocator, io: std.Io, dir: []const u8, from: []const u8, list: *std.ArrayList(Brush), at: ?usize) !usize {
    const file = try std.Io.Dir.cwd().readFileAlloc(io, from, a, .limited(image_limit));
    defer a.free(file);
    const mask = try makeMask(a, file);
    errdefer a.free(mask.px);
    try std.Io.Dir.cwd().createDirPath(io, dir);
    if (at) |i| {
        try put(io, dir, &list.items[i].id, ".img", file);
        list.items[i].useMask(a, mask.px, mask.side);
        return i;
    }
    var digest: [16]u8 = undefined;
    std.crypto.hash.Md5.hash(file, &digest, .{});
    var brush = Brush{ .id = std.fmt.bytesToHex(digest, .lower), .qr = false, .set = .{ .tip = .pen, .size = 40, .spacing = 1 } };
    var stem = std.fs.path.stem(from);
    if (stem.len > 60) stem = stem[0..60];
    brush.name_len = readName(&brush.name_buf, stem);
    if (brush.name_len == 0) brush.name_len = readName(&brush.name_buf, "Pincel");
    try put(io, dir, &brush.id, ".img", file);
    try put(io, dir, &brush.id, ".name", brush.name());
    const found = find(list.items, &brush.id);
    if (found == null) try list.ensureUnusedCapacity(a, 1);
    brush.useMask(a, mask.px, mask.side);
    if (found) |i| {
        a.free(list.items[i].mask);
        list.items[i] = brush;
        return i;
    }
    list.appendAssumeCapacity(brush);
    return list.items.len - 1;
}

/// Tira a ponta desenhada de um pincel que veio de QR.
pub fn dropTip(a: std.mem.Allocator, brush: *Brush) void {
    brush.useMask(a, &.{}, 0);
}

pub fn deinit(a: std.mem.Allocator, list: *std.ArrayList(Brush)) void {
    for (list.items) |b| a.free(b.mask);
    list.deinit(a);
}

fn loadMask(a: std.mem.Allocator, io: std.Io, dir: []const u8, brush: *Brush) void {
    const file = get(a, io, dir, &brush.id, ".img", image_limit) orelse return;
    defer a.free(file);
    const mask = makeMask(a, file) catch return;
    brush.useMask(a, mask.px, mask.side);
}

/// Lê os pincéis guardados. Pasta que não existe = nenhum pincel.
pub fn load(a: std.mem.Allocator, io: std.Io, dir: []const u8, list: *std.ArrayList(Brush)) !void {
    for (list.items) |b| a.free(b.mask);
    list.clearRetainingCapacity();
    var d = std.Io.Dir.cwd().openDir(io, dir, .{ .iterate = true }) catch return;
    defer d.close(io);
    var it = d.iterate();
    while (try it.next(io)) |e| {
        if (e.kind != .file) continue;
        var brush: Brush = undefined;
        if (std.mem.endsWith(u8, e.name, ".ipbz")) {
            const raw = d.readFileAlloc(io, e.name, a, .limited(max_payload)) catch continue;
            defer a.free(raw);
            brush = parse(raw) catch continue;
            if (get(a, io, dir, &brush.id, ".tip", 32)) |t| {
                defer a.free(t);
                if (std.meta.stringToEnum(paint.Tip, t)) |v| brush.set.tip = v;
            }
        } else if (e.name.len == 36 and std.mem.endsWith(u8, e.name, ".img")) {
            // imagem sem QR do lado = pincel criado só pela imagem
            const id = e.name[0..32];
            if (get(a, io, dir, id, ".ipbz", max_payload)) |raw| {
                a.free(raw);
                continue;
            }
            brush = .{ .id = id.*, .qr = false, .set = .{ .tip = .pen, .size = 40, .spacing = 1 } };
            const stored = get(a, io, dir, id, ".name", 256);
            defer if (stored) |s| a.free(s);
            brush.name_len = readName(&brush.name_buf, stored orelse "Pincel");
        } else continue;
        loadMask(a, io, dir, &brush);
        list.append(a, brush) catch |err| {
            a.free(brush.mask);
            return err;
        };
    }
    std.mem.sort(Brush, list.items, {}, less);
}
