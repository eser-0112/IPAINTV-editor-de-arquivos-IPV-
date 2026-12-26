// SPDX-License-Identifier: AGPL-3.0-only
//! Composição das camadas e o retângulo "sujo" (só a parte que mudou).
const std = @import("std");
const filters = @import("filters.zig");

pub const Rect = struct {
    x0: u32,
    y0: u32,
    x1: u32, // exclusivo
    y1: u32,

    pub fn join(a: ?Rect, b: Rect) Rect {
        const r = a orelse return b;
        return .{ .x0 = @min(r.x0, b.x0), .y0 = @min(r.y0, b.y0), .x1 = @max(r.x1, b.x1), .y1 = @max(r.y1, b.y1) };
    }

    pub fn full(w: u32, h: u32) Rect {
        return .{ .x0 = 0, .y0 = 0, .x1 = w, .y1 = h };
    }

    /// Caixa em coordenadas quaisquer, cortada na tela. null = fora.
    pub fn clamp(x0: f32, y0: f32, x1: f32, y1: f32, w: u32, h: u32) ?Rect {
        const r = Rect{ .x0 = coord(@floor(x0), w), .y0 = coord(@floor(y0), h), .x1 = coord(@ceil(x1), w), .y1 = coord(@ceil(y1), h) };
        if (r.x0 >= r.x1 or r.y0 >= r.y1) return null;
        return r;
    }

    fn coord(v: f32, max: u32) u32 {
        if (!(v > 0)) return 0;
        return @intFromFloat(@min(v, @as(f32, @floatFromInt(max))));
    }
};

pub const Blend = enum { normal, multiply, screen, overlay, add, darken, lighten };

fn mix(mode: Blend, s: u32, d: u32) u32 {
    return switch (mode) {
        .normal => s,
        .multiply => s * d / 255,
        .screen => 255 - (255 - s) * (255 - d) / 255,
        .overlay => if (d < 128) 2 * s * d / 255 else 255 - 2 * (255 - s) * (255 - d) / 255,
        .add => @min(255, s + d),
        .darken => @min(s, d),
        .lighten => @max(s, d),
    };
}

/// Desenha `src` por cima de `dst` (RGBA sem alfa pré-multiplicado).
pub fn over(dst: *[4]u8, src: [4]u8, coverage: u32) void {
    blendOver(dst, src, coverage, .normal);
}

pub fn blendOver(dst: *[4]u8, src: [4]u8, coverage: u32, mode: Blend) void {
    const sa: u32 = (@as(u32, src[3]) * coverage + 127) / 255;
    if (sa == 0) return;
    const under: u32 = dst[3];
    const da: u32 = (under * (255 - sa) + 127) / 255;
    const oa = sa + da;
    for (0..3) |i| {
        var s: u32 = src[i];
        if (mode != .normal) s = (s * (255 - under) + mix(mode, s, dst[i]) * under + 127) / 255;
        dst[i] = @intCast((s * sa + @as(u32, dst[i]) * da + oa / 2) / oa);
    }
    dst[3] = @intCast(oa);
}

pub const Source = struct {
    pixels: []const u8,
    opacity: u8 = 255,
    blend: Blend = .normal,
    clip: bool = false,
    adjust: ?filters.Adjust = null,
};

/// Junta uma camada (no pixel `i`) sobre `px`.
pub fn layerOn(px: *[4]u8, s: Source, i: usize, base_alpha: *u32) void {
    var src: [4]u8 = s.pixels[i..][0..4].*;
    if (s.clip) {
        src[3] = @intCast((@as(u32, src[3]) * base_alpha.* + 127) / 255);
    } else if (s.adjust == null) base_alpha.* = src[3];
    const adj = s.adjust orelse return blendOver(px, src, s.opacity, s.blend);
    const k: u32 = (@as(u32, src[3]) * s.opacity + 127) / 255;
    if (k == 0 or px[3] == 0) return;
    const out = filters.pixel(adj.filter, adj.value, adj.params, px[0..3].*);
    for (0..3) |d| px[d] = @intCast((@as(u32, out[d]) * k + @as(u32, px[d]) * (255 - k) + 127) / 255);
}

pub const Options = struct {
    checker: bool = true,
    /// Fora da seleção fica azulado.
    selection: []const u8 = &.{},
};

/// Recompõe a região `r` de `out`.
pub fn compose(out: []u8, width: u32, r: Rect, opts: Options, sources: []const Source) void {
    var adjusted = false;
    for (sources) |s| adjusted = adjusted or s.adjust != null;
    var y = r.y0;
    while (y < r.y1) : (y += 1) {
        var x = r.x0;
        while (x < r.x1) : (x += 1) {
            const p = @as(usize, y) * width + x;
            const i = p * 4;
            const v: u8 = if ((x / 16 + y / 16) % 2 == 0) 196 else 222;
            // com ajustes, o xadrez entra por baixo no fim, pra não ser ajustado junto
            var px: [4]u8 = if (opts.checker and !adjusted) .{ v, v, v, 255 } else .{ 0, 0, 0, 0 };
            var base_alpha: u32 = 255;
            for (sources) |s| layerOn(&px, s, i, &base_alpha);
            if (opts.checker and adjusted) {
                var back = [4]u8{ v, v, v, 255 };
                over(&back, px, 255);
                px = back;
            }
            if (opts.selection.len != 0) {
                const k = (255 - @as(u32, opts.selection[p])) * 90 / 255;
                if (k != 0) over(&px, .{ 40, 110, 230, 255 }, k);
            }
            out[i..][0..4].* = px;
        }
    }
}
