// SPDX-License-Identifier: AGPL-3.0-only
//! Transformação por 4 cantos: mover, girar, escalar e distorcer são só jeitos
//! diferentes de mexer nos cantos.
const std = @import("std");
const canvas = @import("canvas.zig");
const paint = @import("paint.zig");
const Rect = canvas.Rect;

pub const Point = [2]f32;

pub const Floating = struct {
    before: []u8, // camada original
    base: []u8, // camada sem o pedaço que está flutuando
    cut: []u8, // o pedaço recortado (w x h)
    w: u32,
    h: u32,
    origin: Point,
    corners: [4]Point, // cima-esq, cima-dir, baixo-dir, baixo-esq
    mesh: ?[16]Point = null, // malha 4x4, linha por linha; substitui os cantos
    done: []u8 = &.{}, // pixels já pintados pela malha (um por pixel da tela)

    pub fn begin(a: std.mem.Allocator, layer: []const u8, width: u32, rect: Rect, selection: []const u8) !Floating {
        const before = try a.dupe(u8, layer);
        errdefer a.free(before);
        const base = try a.dupe(u8, layer);
        errdefer a.free(base);
        const w = rect.x1 - rect.x0;
        const h = rect.y1 - rect.y0;
        const cut = try a.alloc(u8, @as(usize, w) * h * 4);
        for (0..h) |y| {
            for (0..w) |x| {
                const p = (rect.y0 + y) * width + rect.x0 + x;
                const m: u32 = if (selection.len == 0) 255 else selection[p];
                var px: [4]u8 = layer[p * 4 ..][0..4].*;
                const al: u32 = px[3];
                base[p * 4 + 3] = @intCast(al * (255 - m) / 255);
                px[3] = @intCast(al * m / 255);
                cut[(y * w + x) * 4 ..][0..4].* = px;
            }
        }
        const x0: f32 = @floatFromInt(rect.x0);
        const y0: f32 = @floatFromInt(rect.y0);
        const x1: f32 = @floatFromInt(rect.x1);
        const y1: f32 = @floatFromInt(rect.y1);
        return .{ .before = before, .base = base, .cut = cut, .w = w, .h = h, .origin = .{ x0, y0 }, .corners = .{ .{ x0, y0 }, .{ x1, y0 }, .{ x1, y1 }, .{ x0, y1 } } };
    }

    pub fn deinit(self: *Floating, a: std.mem.Allocator) void {
        a.free(self.before);
        a.free(self.base);
        a.free(self.cut);
        a.free(self.done);
    }

    pub fn meshOn(self: *Floating, a: std.mem.Allocator, pixels: usize) !void {
        if (self.mesh != null) return;
        if (self.done.len != pixels) {
            a.free(self.done);
            self.done = &.{};
            self.done = try a.alloc(u8, pixels);
        }
        var m: [16]Point = undefined;
        const q = self.corners;
        for (&m, 0..) |*p, i| {
            const u = @as(f32, @floatFromInt(i % 4)) / 3;
            const v = @as(f32, @floatFromInt(i / 4)) / 3;
            for (0..2) |d| {
                const top = q[0][d] + (q[1][d] - q[0][d]) * u;
                const low = q[3][d] + (q[2][d] - q[3][d]) * u;
                p[d] = top + (low - top) * v;
            }
        }
        self.mesh = m;
    }

    pub fn center(self: *const Floating) Point {
        var c: Point = .{ 0, 0 };
        for (self.corners) |p| {
            c[0] += p[0] / 4;
            c[1] += p[1] / 4;
        }
        return c;
    }

    pub fn translate(self: *Floating, d: Point) void {
        for (&self.corners) |*p| {
            p[0] += d[0];
            p[1] += d[1];
        }
        if (self.mesh) |*m| {
            for (m) |*p| {
                p[0] += d[0];
                p[1] += d[1];
            }
        }
    }

    pub fn scaleRotate(self: *Floating, scale: f32, angle: f32) void {
        const c = self.center();
        for (&self.corners) |*p| {
            const dx = (p[0] - c[0]) * scale;
            const dy = (p[1] - c[1]) * scale;
            p.* = .{ c[0] + dx * @cos(angle) - dy * @sin(angle), c[1] + dx * @sin(angle) + dy * @cos(angle) };
        }
    }

    pub fn flip(self: *Floating, horizontal: bool) void {
        if (self.mesh) |m| {
            for (0..16) |i| self.mesh.?[i] = m[if (horizontal) i / 4 * 4 + 3 - i % 4 else (3 - i / 4) * 4 + i % 4];
        }
        const q = self.corners;
        self.corners = if (horizontal) .{ q[1], q[0], q[3], q[2] } else .{ q[3], q[2], q[1], q[0] };
    }

    /// Desenha o resultado em `layer`.
    pub fn render(self: *const Floating, layer: []u8, width: u32, height: u32) void {
        @memcpy(layer, self.base);
        if (self.mesh) |m| return self.renderMesh(m, layer, width, height);
        const wf: f32 = @floatFromInt(self.w);
        const hf: f32 = @floatFromInt(self.h);
        const m = homography(self.corners, .{ .{ 0, 0 }, .{ wf, 0 }, .{ wf, hf }, .{ 0, hf } }) orelse return;
        var lo = self.corners[0];
        var hi = self.corners[0];
        for (self.corners) |p| {
            for (0..2) |d| {
                lo[d] = @min(lo[d], p[d]);
                hi[d] = @max(hi[d], p[d]);
            }
        }
        const box = Rect.clamp(lo[0], lo[1], hi[0], hi[1], width, height) orelse return;
        var y = box.y0;
        while (y < box.y1) : (y += 1) {
            var x = box.x0;
            while (x < box.x1) : (x += 1) {
                const X = @as(f32, @floatFromInt(x)) + 0.5;
                const Y = @as(f32, @floatFromInt(y)) + 0.5;
                const den = m[6] * X + m[7] * Y + 1;
                const u = (m[0] * X + m[1] * Y + m[2]) / den;
                const v = (m[3] * X + m[4] * Y + m[5]) / den;
                if (!(u >= -0.5 and v >= -0.5 and u <= wf + 0.5 and v <= hf + 0.5)) continue;
                const s = self.sample(u - 0.5, v - 0.5);
                canvas.over(layer[(@as(usize, y) * width + x) * 4 ..][0..4], s, 255);
            }
        }
    }

    /// Superfície suave (Catmull-Rom) que passa pelos 16 pontos; s e t vão de 0 a 3.
    pub fn surface(m: [16]Point, s: f32, t: f32) Point {
        var column: [4]Point = undefined;
        for (0..4) |row| column[row] = spline(m[row * 4 ..][0..4].*, s);
        return spline(column, t);
    }

    fn spline(p: [4]Point, t: f32) Point {
        const i: usize = @min(2, @as(usize, @intFromFloat(@max(0, t))));
        const u = t - @as(f32, @floatFromInt(i));
        var out: Point = undefined;
        for (0..2) |d| {
            const p1 = p[i][d];
            const p2 = p[i + 1][d];
            const p0 = if (i == 0) 2 * p1 - p2 else p[i - 1][d]; // pontas em linha reta
            const p3 = if (i == 2) 2 * p2 - p1 else p[i + 2][d];
            out[d] = 0.5 * (2 * p1 + (p2 - p0) * u + (2 * p0 - 5 * p1 + 4 * p2 - p3) * u * u + (3 * p1 - p0 - 3 * p2 + p3) * u * u * u);
        }
        return out;
    }

    fn renderMesh(self: *const Floating, m: [16]Point, layer: []u8, width: u32, height: u32) void {
        @memset(self.done, 0);
        const n = 36; // 12 pedaços por célula
        const wf: f32 = @floatFromInt(self.w);
        const hf: f32 = @floatFromInt(self.h);
        for (0..n) |j| {
            for (0..n) |i| {
                var p: [4]Point = undefined;
                var uv: [4]Point = undefined;
                for (0..4) |k| {
                    const fx = @as(f32, @floatFromInt(i + @intFromBool(k == 1 or k == 2))) / n;
                    const fy = @as(f32, @floatFromInt(j + @intFromBool(k >= 2))) / n;
                    p[k] = surface(m, fx * 3, fy * 3);
                    uv[k] = .{ fx * wf, fy * hf };
                }
                self.triangle(.{ p[0], p[1], p[2] }, .{ uv[0], uv[1], uv[2] }, layer, width, height);
                self.triangle(.{ p[0], p[2], p[3] }, .{ uv[0], uv[2], uv[3] }, layer, width, height);
            }
        }
    }

    fn triangle(self: *const Floating, p: [3]Point, uv: [3]Point, layer: []u8, width: u32, height: u32) void {
        const area = (p[1][0] - p[0][0]) * (p[2][1] - p[0][1]) - (p[2][0] - p[0][0]) * (p[1][1] - p[0][1]);
        if (!(@abs(area) > 1e-6)) return;
        const box = Rect.clamp(@min(p[0][0], p[1][0], p[2][0]), @min(p[0][1], p[1][1], p[2][1]), @max(p[0][0], p[1][0], p[2][0]), @max(p[0][1], p[1][1], p[2][1]), width, height) orelse return;
        var y = box.y0;
        while (y < box.y1) : (y += 1) {
            var x = box.x0;
            while (x < box.x1) : (x += 1) {
                const at = @as(usize, y) * width + x;
                if (self.done[at] != 0) continue;
                const X = @as(f32, @floatFromInt(x)) + 0.5;
                const Y = @as(f32, @floatFromInt(y)) + 0.5;
                const b = ((X - p[0][0]) * (p[2][1] - p[0][1]) - (p[2][0] - p[0][0]) * (Y - p[0][1])) / area;
                const c = ((p[1][0] - p[0][0]) * (Y - p[0][1]) - (X - p[0][0]) * (p[1][1] - p[0][1])) / area;
                if (b < -0.001 or c < -0.001 or b + c > 1.001) continue;
                const u = uv[0][0] + (uv[1][0] - uv[0][0]) * b + (uv[2][0] - uv[0][0]) * c;
                const v = uv[0][1] + (uv[1][1] - uv[0][1]) * b + (uv[2][1] - uv[0][1]) * c;
                // onde a malha dobra, um pedaço transparente não pode tapar o desenho
                const colour = self.sample(u - 0.5, v - 0.5);
                if (colour[3] == 0) continue;
                self.done[at] = 1;
                canvas.over(layer[at * 4 ..][0..4], colour, 255);
            }
        }
    }

    fn sample(self: *const Floating, u: f32, v: f32) [4]u8 {
        const fx = @floor(u);
        const fy = @floor(v);
        const tx = u - fx;
        const ty = v - fy;
        var sum: [4]f32 = @splat(0);
        for (0..2) |j| {
            for (0..2) |i| {
                const x = @as(i64, @intFromFloat(fx)) + @as(i64, @intCast(i));
                const y = @as(i64, @intFromFloat(fy)) + @as(i64, @intCast(j));
                if (x < 0 or y < 0 or x >= self.w or y >= self.h) continue;
                const k = (if (i == 0) 1 - tx else tx) * (if (j == 0) 1 - ty else ty);
                const p = paint.premul(self.cut[@as(usize, @intCast(y * self.w + x)) * 4 ..][0..4].*);
                for (0..4) |d| sum[d] += p[d] * k;
            }
        }
        return paint.unpremul(sum);
    }
};

/// Matriz (8 números) que leva os 4 pontos `from` nos pontos `to`.
pub fn homography(from: [4]Point, to: [4]Point) ?[8]f32 {
    var m: [8][9]f64 = undefined;
    for (from, to, 0..) |f, t, i| {
        const x: f64 = f[0];
        const y: f64 = f[1];
        const u: f64 = t[0];
        const v: f64 = t[1];
        m[i * 2] = .{ x, y, 1, 0, 0, 0, -u * x, -u * y, u };
        m[i * 2 + 1] = .{ 0, 0, 0, x, y, 1, -v * x, -v * y, v };
    }
    for (0..8) |col| {
        var pivot = col;
        for (col + 1..8) |row| {
            if (@abs(m[row][col]) > @abs(m[pivot][col])) pivot = row;
        }
        if (@abs(m[pivot][col]) < 1e-9) return null;
        std.mem.swap([9]f64, &m[col], &m[pivot]);
        for (0..8) |row| {
            if (row == col) continue;
            const k = m[row][col] / m[col][col];
            for (col..9) |c| m[row][c] -= k * m[col][c];
        }
    }
    var out: [8]f32 = undefined;
    for (0..8) |i| out[i] = @floatCast(m[i][8] / m[i][i]);
    return out;
}
