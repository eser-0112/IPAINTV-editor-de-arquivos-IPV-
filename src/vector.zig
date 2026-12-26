// SPDX-License-Identifier: AGPL-3.0-only
//! Desenho vetorial: as formas ficam guardadas e são redesenhadas, então dá pra
//! mover pontos e redimensionar sem perder nitidez. Os quadrinhos (moldura) são
//! formas do tipo `panel`.
const std = @import("std");
const canvas = @import("canvas.zig");
const select = @import("select.zig");

pub const Point = [2]f32;
pub const max_points = 64;
pub const Kind = enum(u8) { line, rect, ellipse, curve, panel, poly, polyline };

pub const Shape = struct {
    kind: Kind,
    pts: [max_points]Point = @splat(.{ 0, 0 }),
    n: u32 = 0,
    width: f32 = 6,
    color: [4]u8 = .{ 0, 0, 0, 255 },
    filled: bool = false,

    pub fn add(self: *Shape, p: Point) void {
        if (self.n < max_points) {
            self.pts[self.n] = p;
            self.n += 1;
        }
    }

    /// Contorno como polilinha.
    pub fn outline(self: *const Shape, out: *std.ArrayList(Point), a: std.mem.Allocator) !void {
        out.clearRetainingCapacity();
        const p = self.pts[0..self.n];
        if (p.len < 2) {
            if (p.len == 1) try out.appendSlice(a, &.{ p[0], p[0] });
            return;
        }
        switch (self.kind) {
            .line => try out.appendSlice(a, p[0..2]),
            .rect => try out.appendSlice(a, &.{ p[0], .{ p[1][0], p[0][1] }, p[1], .{ p[0][0], p[1][1] }, p[0] }),
            .ellipse => {
                const cx = (p[0][0] + p[1][0]) / 2;
                const cy = (p[0][1] + p[1][1]) / 2;
                const rx = @abs(p[1][0] - p[0][0]) / 2;
                const ry = @abs(p[1][1] - p[0][1]) / 2;
                for (0..97) |i| {
                    const t = @as(f32, @floatFromInt(i)) / 96.0 * std.math.tau;
                    try out.append(a, .{ cx + rx * @cos(t), cy + ry * @sin(t) });
                }
            },
            .panel, .poly => {
                try out.appendSlice(a, p);
                try out.append(a, p[0]);
            },
            .polyline => try out.appendSlice(a, p),
            .curve => { // Catmull-Rom: passa por todos os pontos
                for (0..p.len - 1) |i| {
                    const p0 = p[if (i == 0) 0 else i - 1];
                    const p1 = p[i];
                    const p2 = p[i + 1];
                    const p3 = p[@min(i + 2, p.len - 1)];
                    for (0..16) |k| {
                        const t = @as(f32, @floatFromInt(k)) / 16.0;
                        var q: Point = undefined;
                        for (0..2) |d| q[d] = 0.5 * (2 * p1[d] + (p2[d] - p0[d]) * t +
                            (2 * p0[d] - 5 * p1[d] + 4 * p2[d] - p3[d]) * t * t +
                            (3 * p1[d] - p0[d] - 3 * p2[d] + p3[d]) * t * t * t);
                        try out.append(a, q);
                    }
                }
                try out.append(a, p[p.len - 1]);
            },
        }
    }
};

/// Polígono regular com um vértice em `edge`.
pub fn regular(s: *Shape, center: Point, edge: Point, sides: u32) void {
    const n = std.math.clamp(sides, 3, max_points);
    const r = std.math.hypot(edge[0] - center[0], edge[1] - center[1]);
    const start = std.math.atan2(edge[1] - center[1], edge[0] - center[0]);
    s.n = 0;
    for (0..n) |i| {
        const a = start + std.math.tau * @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(n));
        s.add(.{ center[0] + r * @cos(a), center[1] + r * @sin(a) });
    }
}

/// Risca uma polilinha grossa e suave em `mask` (máximo com o que já havia).
pub fn strokeMask(mask: []u8, w: u32, h: u32, line: []const Point, width: f32) void {
    const half = width / 2;
    if (line.len < 2) return;
    for (line[0 .. line.len - 1], line[1..]) |a, b| {
        const r = canvas.Rect.clamp(@min(a[0], b[0]) - half - 1, @min(a[1], b[1]) - half - 1, @max(a[0], b[0]) + half + 1, @max(a[1], b[1]) + half + 1, w, h) orelse continue;
        const dx = b[0] - a[0];
        const dy = b[1] - a[1];
        const len2 = dx * dx + dy * dy;
        var y = r.y0;
        while (y < r.y1) : (y += 1) {
            var x = r.x0;
            while (x < r.x1) : (x += 1) {
                const px = @as(f32, @floatFromInt(x)) + 0.5 - a[0];
                const py = @as(f32, @floatFromInt(y)) + 0.5 - a[1];
                const t = if (len2 > 0) std.math.clamp((px * dx + py * dy) / len2, 0, 1) else 0;
                const ex = px - dx * t;
                const ey = py - dy * t;
                const cov = std.math.clamp(half + 0.5 - @sqrt(ex * ex + ey * ey), 0, 1);
                const i = @as(usize, y) * w + x;
                mask[i] = @max(mask[i], @as(u8, @intFromFloat(cov * 255)));
            }
        }
    }
}

fn paintMask(pixels: []u8, mask: []const u8, color: [4]u8) void {
    for (mask, 0..) |m, p| {
        if (m != 0) canvas.over(pixels[p * 4 ..][0..4], color, m);
    }
}

/// Redesenha a camada vetorial inteira.
pub fn render(a: std.mem.Allocator, pixels: []u8, w: u32, h: u32, shapes: []const Shape) !void {
    const mask = try a.alloc(u8, @as(usize, w) * h);
    defer a.free(mask);
    var line: std.ArrayList(Point) = .empty;
    defer line.deinit(a);
    @memset(pixels, 0);

    var has_panel = false;
    for (shapes) |s| has_panel = has_panel or s.kind == .panel;
    if (has_panel) { // papel branco com "janelas" transparentes nos quadros
        @memset(pixels, 255);
        for (shapes) |*s| {
            if (s.kind != .panel) continue;
            try s.outline(&line, a);
            @memset(mask, 0);
            try select.polygon(a, mask, w, h, line.items);
            for (mask, 0..) |m, p| {
                if (m != 0) pixels[p * 4 + 3] = 255 - m;
            }
        }
    }
    for (shapes) |*s| {
        try s.outline(&line, a);
        @memset(mask, 0);
        if (s.filled and s.kind != .panel and s.kind != .line) {
            try select.polygon(a, mask, w, h, line.items);
        }
        strokeMask(mask, w, h, line.items, s.width);
        paintMask(pixels, mask, s.color);
    }
}

/// Divide os quadros cortados pela linha a-b, deixando `gap` pixels entre eles.
pub fn cutPanels(a_: std.mem.Allocator, shapes: *std.ArrayList(Shape), a: Point, b: Point, gap: f32) !bool {
    const len = std.math.hypot(b[0] - a[0], b[1] - a[1]);
    if (len < 8) return false;
    const nx = -(b[1] - a[1]) / len;
    const ny = (b[0] - a[0]) / len;
    const mid: Point = .{ (a[0] + b[0]) / 2, (a[1] + b[1]) / 2 };
    var changed = false;
    const count = shapes.items.len;
    var i: usize = 0;
    while (i < count) : (i += 1) {
        const s = shapes.items[i];
        if (s.kind != .panel or !inside(&s, mid)) continue;
        const one = clipHalf(&s, a, nx, ny, gap / 2);
        const two = clipHalf(&s, a, -nx, -ny, gap / 2);
        if (one.n < 3 or two.n < 3) continue;
        shapes.items[i] = one;
        try shapes.append(a_, two);
        changed = true;
    }
    return changed;
}

fn inside(s: *const Shape, p: Point) bool {
    var in = false;
    var j: usize = s.n - 1;
    for (0..s.n) |i| {
        const a = s.pts[i];
        const b = s.pts[j];
        if ((a[1] > p[1]) != (b[1] > p[1]) and p[0] < (b[0] - a[0]) * (p[1] - a[1]) / (b[1] - a[1]) + a[0]) in = !in;
        j = i;
    }
    return in;
}

/// Fica com a parte do polígono onde (p - o)·n >= off.
fn clipHalf(s: *const Shape, o: Point, nx: f32, ny: f32, off: f32) Shape {
    var out = s.*;
    out.n = 0;
    for (0..s.n) |i| {
        const p = s.pts[i];
        const q = s.pts[(i + 1) % s.n];
        const dp = (p[0] - o[0]) * nx + (p[1] - o[1]) * ny - off;
        const dq = (q[0] - o[0]) * nx + (q[1] - o[1]) * ny - off;
        if (dp >= 0) out.add(p);
        if ((dp >= 0) != (dq >= 0)) {
            const t = dp / (dp - dq);
            out.add(.{ p[0] + (q[0] - p[0]) * t, p[1] + (q[1] - p[1]) * t });
        }
    }
    return out;
}
