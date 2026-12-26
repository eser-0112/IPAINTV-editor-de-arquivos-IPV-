// SPDX-License-Identifier: AGPL-3.0-only
//! Fonte TrueType do sistema (interface e ferramenta Texto). Sem fonte, a
//! interface cai pro desenho 5x7 do font.zig.
const std = @import("std");
const c = @import("stb");

pub const font_paths = [_][]const u8{
    "assets/font.ttf",
    "/usr/share/fonts/noto/NotoSans-Regular.ttf",
    "/usr/share/fonts/TTF/DejaVuSans.ttf",
    "/usr/share/fonts/cantarell/Cantarell-VF.otf",
    "/usr/share/fonts/liberation/LiberationSans-Regular.ttf",
    "/usr/share/fonts/TTF/OpenSans-Regular.ttf",
    "/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf",
    "/usr/share/fonts/truetype/noto/NotoSans-Regular.ttf",
    "/usr/share/fonts/truetype/liberation/LiberationSans-Regular.ttf",
    "C:/Windows/Fonts/segoeui.ttf",
};

pub const Font = struct {
    data: []u8,
    info: c.stbtt_fontinfo,

    pub fn loadFile(a: std.mem.Allocator, io: std.Io, path: []const u8) ?Font {
        const data = std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(32 * 1024 * 1024)) catch return null;
        var info: c.stbtt_fontinfo = undefined;
        const offset = c.stbtt_GetFontOffsetForIndex(data.ptr, 0);
        if (offset >= 0 and c.stbtt_InitFont(&info, data.ptr, offset) != 0) return .{ .data = data, .info = info };
        a.free(data);
        return null;
    }

    pub fn load(a: std.mem.Allocator, io: std.Io) ?Font {
        for (font_paths) |path| {
            if (loadFile(a, io, path)) |f| return f;
        }
        return null;
    }

    pub fn deinit(self: *Font, a: std.mem.Allocator) void {
        a.free(self.data);
    }

    /// Desenha o texto como cobertura em `mask`, com o canto de cima em (x, y).
    /// Devolve a largura da linha mais longa.
    pub fn draw(self: *const Font, a: std.mem.Allocator, mask: []u8, w: u32, h: u32, x: f32, y: f32, size: f32, str: []const u8, vertical: bool) !f32 {
        const info = &self.info;
        const scale = c.stbtt_ScaleForPixelHeight(info, size);
        var ascent: c_int = 0;
        var descent: c_int = 0;
        var gap: c_int = 0;
        c.stbtt_GetFontVMetrics(info, &ascent, &descent, &gap);
        var pen = x;
        var base = y + @as(f32, @floatFromInt(ascent)) * scale;
        var widest: f32 = 0;
        // vertical (mangá): letras de cima pra baixo, colunas da direita pra esquerda
        var column = x;
        const top_base = base;
        var it = (std.unicode.Utf8View.init(str) catch return 0).iterator();
        while (it.nextCodepoint()) |cp| {
            if (cp == '\n') {
                if (vertical) {
                    column -= size * 1.15;
                    base = top_base;
                } else {
                    pen = x;
                    base += size;
                }
                continue;
            }
            var adv: c_int = 0;
            var lsb: c_int = 0;
            c.stbtt_GetCodepointHMetrics(info, @intCast(cp), &adv, &lsb);
            if (vertical) pen = column - @as(f32, @floatFromInt(adv)) * scale / 2;
            var x0: c_int = 0;
            var y0: c_int = 0;
            var x1: c_int = 0;
            var y1: c_int = 0;
            c.stbtt_GetCodepointBitmapBox(info, @intCast(cp), scale, scale, &x0, &y0, &x1, &y1);
            const gw = x1 - x0;
            const gh = y1 - y0;
            if (gw > 0 and gh > 0) {
                const glyph = try a.alloc(u8, @intCast(gw * gh));
                defer a.free(glyph);
                c.stbtt_MakeCodepointBitmap(info, glyph.ptr, gw, gh, gw, scale, scale, @intCast(cp));
                const left: i64 = @as(i64, @intFromFloat(@round(std.math.clamp(pen, -1e6, 1e6)))) + x0;
                const top: i64 = @as(i64, @intFromFloat(@round(std.math.clamp(base, -1e6, 1e6)))) + y0;
                for (0..@intCast(gh)) |j| {
                    for (0..@intCast(gw)) |i| {
                        const px = left + @as(i64, @intCast(i));
                        const py = top + @as(i64, @intCast(j));
                        if (px < 0 or py < 0 or px >= w or py >= h) continue;
                        const at: usize = @intCast(py * w + px);
                        mask[at] = @max(mask[at], glyph[j * @as(usize, @intCast(gw)) + i]);
                    }
                }
            }
            if (vertical) {
                base += size;
                widest = @max(widest, x - column + size);
            } else {
                pen += @as(f32, @floatFromInt(adv)) * scale;
                widest = @max(widest, pen - x);
            }
        }
        return widest;
    }
};

/// Letras pré-desenhadas pra interface.
fn lessPath(_: void, x: []u8, y: []u8) bool {
    return std.ascii.lessThanIgnoreCase(std.fs.path.basename(x), std.fs.path.basename(y));
}

/// Caminhos das fontes instaladas (assets/, do sistema e do usuário).
pub fn listFonts(a: std.mem.Allocator, io: std.Io, home: ?[]const u8, out: *std.ArrayList([]u8)) void {
    var buf: [1024]u8 = undefined;
    var roots: [4]?[]const u8 = .{ "assets", "/usr/share/fonts", null, null };
    var buf2: [1024]u8 = undefined;
    if (home) |h| {
        roots[2] = std.fmt.bufPrint(&buf, "{s}/.local/share/fonts", .{h}) catch null;
        roots[3] = std.fmt.bufPrint(&buf2, "{s}/.fonts", .{h}) catch null;
    }
    for (roots) |maybe| {
        const root = maybe orelse continue;
        var dir = std.Io.Dir.cwd().openDir(io, root, .{ .iterate = true }) catch continue;
        defer dir.close(io);
        var walker = dir.walk(a) catch continue;
        defer walker.deinit();
        while (walker.next(io) catch null) |e| {
            if (out.items.len >= 2000) break;
            if (!std.ascii.endsWithIgnoreCase(e.basename, ".ttf") and !std.ascii.endsWithIgnoreCase(e.basename, ".otf")) continue;
            const path = std.fs.path.join(a, &.{ root, e.path }) catch continue;
            out.append(a, path) catch a.free(path);
        }
    }
    std.mem.sort([]u8, out.items, {}, lessPath);
}

pub const Atlas = struct {
    pub const side = 512;
    glyphs: [224]c.stbtt_bakedchar = undefined,
    size: f32,

    pub fn bake(a: std.mem.Allocator, font: *const Font, size: f32) !struct { atlas: Atlas, rgba: []u8 } {
        var atlas = Atlas{ .size = size };
        const gray = try a.alloc(u8, side * side);
        defer a.free(gray);
        _ = c.stbtt_BakeFontBitmap(font.data.ptr, c.stbtt_GetFontOffsetForIndex(font.data.ptr, 0), size, gray.ptr, side, side, 32, 224, &atlas.glyphs);
        const rgba = try a.alloc(u8, side * side * 4);
        for (gray, 0..) |v, i| rgba[i * 4 ..][0..4].* = .{ 255, 255, 255, v };
        return .{ .atlas = atlas, .rgba = rgba };
    }
};
