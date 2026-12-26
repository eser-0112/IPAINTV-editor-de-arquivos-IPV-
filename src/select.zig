// SPDX-License-Identifier: AGPL-3.0-only
//! Máscaras (seleção e preenchimento). 0 = fora, 255 = dentro.
const std = @import("std");
const canvas = @import("canvas.zig");

pub const Point = [2]f32;
pub const Combine = enum { replace, add, subtract };

/// Preenche um polígono (regra par-ímpar) com 3 amostras por linha.
pub fn polygon(a: std.mem.Allocator, mask: []u8, w: u32, h: u32, pts: []const Point) !void {
    if (pts.len < 3) return;
    var lo = pts[0][1];
    var hi = pts[0][1];
    for (pts) |p| {
        lo = @min(lo, p[1]);
        hi = @max(hi, p[1]);
    }
    const r = canvas.Rect.clamp(0, lo, @floatFromInt(w), hi + 1, w, h) orelse return;
    var xs: std.ArrayList(f32) = .empty;
    defer xs.deinit(a);
    const acc = try a.alloc(u16, w);
    defer a.free(acc);
    var y = r.y0;
    while (y < r.y1) : (y += 1) {
        @memset(acc, 0);
        for (0..3) |sub| {
            const sy = @as(f32, @floatFromInt(y)) + (@as(f32, @floatFromInt(sub)) + 0.5) / 3.0;
            xs.clearRetainingCapacity();
            var j = pts.len - 1;
            for (pts, 0..) |p, i| {
                const q = pts[j];
                if ((p[1] > sy) != (q[1] > sy)) try xs.append(a, p[0] + (sy - p[1]) / (q[1] - p[1]) * (q[0] - p[0]));
                j = i;
            }
            std.mem.sort(f32, xs.items, {}, std.sort.asc(f32));
            var k: usize = 0;
            while (k + 1 < xs.items.len) : (k += 2) {
                const x0 = std.math.clamp(xs.items[k], 0, @as(f32, @floatFromInt(w)));
                const x1 = std.math.clamp(xs.items[k + 1], 0, @as(f32, @floatFromInt(w)));
                var x: usize = @intFromFloat(x0);
                while (x < w and @as(f32, @floatFromInt(x)) < x1) : (x += 1) {
                    const fx: f32 = @floatFromInt(x);
                    const cov = @min(x1, fx + 1) - @max(x0, fx);
                    if (cov > 0) acc[x] += @intFromFloat(cov * 85);
                }
            }
        }
        for (acc, 0..) |v, x| {
            const i = @as(usize, y) * w + x;
            mask[i] = @max(mask[i], @as(u8, @intCast(@min(v, 255))));
        }
    }
}

pub fn rectangle(mask: []u8, w: u32, h: u32, a: Point, b: Point) void {
    const r = canvas.Rect.clamp(@round(@min(a[0], b[0])), @round(@min(a[1], b[1])), @round(@max(a[0], b[0])), @round(@max(a[1], b[1])), w, h) orelse return;
    var y = r.y0;
    while (y < r.y1) : (y += 1) @memset(mask[@as(usize, y) * w + r.x0 ..][0 .. r.x1 - r.x0], 255);
}

pub fn ellipse(mask: []u8, w: u32, h: u32, a: Point, b: Point) void {
    const cx = (a[0] + b[0]) / 2;
    const cy = (a[1] + b[1]) / 2;
    const rx = @abs(b[0] - a[0]) / 2;
    const ry = @abs(b[1] - a[1]) / 2;
    if (rx < 0.5 or ry < 0.5) return;
    const r = canvas.Rect.clamp(cx - rx, cy - ry, cx + rx, cy + ry, w, h) orelse return;
    var y = r.y0;
    while (y < r.y1) : (y += 1) {
        var x = r.x0;
        while (x < r.x1) : (x += 1) {
            const dx = (@as(f32, @floatFromInt(x)) + 0.5 - cx) / rx;
            const dy = (@as(f32, @floatFromInt(y)) + 0.5 - cy) / ry;
            const d = (1.0 - @sqrt(dx * dx + dy * dy)) * @min(rx, ry) + 0.5;
            if (d > 0) {
                const i = @as(usize, y) * w + x;
                mask[i] = @max(mask[i], @as(u8, @intFromFloat(@min(d, 1) * 255)));
            }
        }
    }
}

fn close(a: [4]u8, b: [4]u8, tol: i32) bool {
    if (a[3] == 0 and b[3] == 0) return true;
    for (0..4) |i| {
        if (@abs(@as(i32, a[i]) - b[i]) > tol) return false;
    }
    return true;
}

/// Varinha/balde: marca pixels parecidos com o clicado. `contiguous` = só os ligados.
pub fn flood(a: std.mem.Allocator, mask: []u8, rgba: []const u8, w: u32, h: u32, x: u32, y: u32, tol: i32, contiguous: bool) !void {
    const start = @as(usize, y) * w + x;
    const ref: [4]u8 = rgba[start * 4 ..][0..4].*;
    if (!contiguous) {
        for (mask, 0..) |*m, p| {
            if (close(rgba[p * 4 ..][0..4].*, ref, tol)) m.* = 255;
        }
        return;
    }
    var stack: std.ArrayList(u32) = .empty;
    defer stack.deinit(a);
    try stack.append(a, @intCast(start));
    mask[start] = 255;
    while (stack.pop()) |p| {
        const px = p % w;
        const py = p / w;
        const next = [4]?u32{
            if (px > 0) p - 1 else null,
            if (px + 1 < w) p + 1 else null,
            if (py > 0) p - w else null,
            if (py + 1 < h) p + w else null,
        };
        for (next) |n| {
            const q = n orelse continue;
            if (mask[q] != 0 or !close(rgba[@as(usize, q) * 4 ..][0..4].*, ref, tol)) continue;
            mask[q] = 255;
            try stack.append(a, q);
        }
    }
}

/// Varinha/balde que não vaza por vãos de até ~2*`gap` pixels no contorno:
/// engrossa o contorno, preenche, e devolve a borda até o traço original.
pub fn floodGap(a: std.mem.Allocator, mask: []u8, rgba: []const u8, w: u32, h: u32, x: u32, y: u32, tol: i32, gap: u32) !void {
    const wu: usize = w;
    const hu: usize = h;
    const start = @as(usize, y) * w + x;
    const ref: [4]u8 = rgba[start * 4 ..][0..4].*;
    const open = try a.alloc(u8, mask.len); // 255 = parecido com o ponto clicado
    defer a.free(open);
    for (open, 0..) |*v, p| v.* = if (close(rgba[p * 4 ..][0..4].*, ref, tol)) 255 else 0;
    const wall = try a.alloc(u8, mask.len);
    defer a.free(wall);
    const tmp = try a.alloc(u8, mask.len);
    defer a.free(tmp);
    for (0..hu) |row| { // engrossa na horizontal, depois na vertical
        for (0..wu) |col| {
            var hit: u8 = 0;
            for (col -| gap..@min(wu, col + gap + 1)) |i| hit |= 255 - open[row * wu + i];
            tmp[row * wu + col] = hit;
        }
    }
    for (0..hu) |row| {
        for (0..wu) |col| {
            var hit: u8 = 0;
            for (row -| gap..@min(hu, row + gap + 1)) |i| hit |= tmp[i * wu + col];
            wall[row * wu + col] = hit;
        }
    }
    // clicou colado no traço: não tem miolo pra partir, usa o normal
    if (wall[start] != 0) return flood(a, mask, rgba, w, h, x, y, tol, true);

    var now: std.ArrayList(u32) = .empty;
    defer now.deinit(a);
    var next: std.ArrayList(u32) = .empty;
    defer next.deinit(a);
    var edge: std.ArrayList(u32) = .empty;
    defer edge.deinit(a);
    try now.append(a, @intCast(start));
    mask[start] = 255;
    while (now.pop()) |p| {
        for (around(p, w, h)) |n| {
            const q = n orelse continue;
            if (mask[q] != 0) continue;
            if (wall[q] != 0) {
                try edge.append(a, p);
                continue;
            }
            mask[q] = 255;
            try now.append(a, q);
        }
    }
    // recupera a faixa que a parede grossa tinha comido
    for (0..gap) |_| {
        next.clearRetainingCapacity();
        for (edge.items) |p| {
            // 8 vizinhos (a parede grossa é quadrada), sem pular linha na diagonal
            const side = around(p, w, h);
            for (side) |m| {
                const q = m orelse continue;
                if (mask[q] != 0 or open[q] == 0) continue;
                mask[q] = 255;
                try next.append(a, q);
            }
            for (side[0..2]) |across| {
                for (side[2..]) |down| {
                    const x1 = across orelse continue;
                    const y1 = down orelse continue;
                    const q = x1 + y1 - p; // a soma dos dois passos
                    if (mask[q] != 0 or open[q] == 0 or (open[x1] == 0 and open[y1] == 0)) continue;
                    mask[q] = 255;
                    try next.append(a, q);
                }
            }
        }
        std.mem.swap(std.ArrayList(u32), &edge, &next);
    }
}

fn around(p: u32, w: u32, h: u32) [4]?u32 {
    return .{
        if (p % w > 0) p - 1 else null,
        if (p % w + 1 < w) p + 1 else null,
        if (p / w > 0) p - w else null,
        if (p / w + 1 < h) p + w else null,
    };
}

/// Aumenta a área em `n` pixels (tira o "fiapo branco" do balde junto da linha).
pub fn grow(a: std.mem.Allocator, mask: []u8, w: u32, h: u32, n: u32) !void {
    if (n == 0) return;
    const tmp = try a.alloc(u8, mask.len);
    defer a.free(tmp);
    for (0..n) |_| {
        @memcpy(tmp, mask);
        for (0..h) |y| {
            for (0..w) |x| {
                const p = y * w + x;
                if (tmp[p] == 255) continue;
                var v = tmp[p];
                if (x > 0) v = @max(v, tmp[p - 1]);
                if (x + 1 < w) v = @max(v, tmp[p + 1]);
                if (y > 0) v = @max(v, tmp[p - w]);
                if (y + 1 < h) v = @max(v, tmp[p + w]);
                mask[p] = v;
            }
        }
    }
}

/// Engorda a área em `radius` pixels com cantos redondos (contorno de texto).
pub fn dilate(mask: []const u8, out: []u8, w: u32, h: u32, radius: f32) void {
    @memcpy(out, mask);
    const n: isize = @intFromFloat(@ceil(radius));
    if (n <= 0) return;
    for (0..h) |y| {
        for (0..w) |x| {
            const p = y * w + x;
            const v: f32 = @floatFromInt(mask[p]);
            if (v == 0) continue;
            // só a borda precisa carimbar
            if (mask[p] == 255 and x > 0 and x + 1 < w and y > 0 and y + 1 < h and
                mask[p - 1] == 255 and mask[p + 1] == 255 and mask[p - w] == 255 and mask[p + w] == 255) continue;
            var dy: isize = -n;
            while (dy <= n) : (dy += 1) {
                var dx: isize = -n;
                while (dx <= n) : (dx += 1) {
                    const sx = @as(isize, @intCast(x)) + dx;
                    const sy = @as(isize, @intCast(y)) + dy;
                    if (sx < 0 or sy < 0 or sx >= w or sy >= h) continue;
                    const fx: f32 = @floatFromInt(dx);
                    const fy: f32 = @floatFromInt(dy);
                    const cover = std.math.clamp(radius + 0.5 - @sqrt(fx * fx + fy * fy), 0, 1);
                    const q = @as(usize, @intCast(sy)) * w + @as(usize, @intCast(sx));
                    out[q] = @max(out[q], @as(u8, @intFromFloat(v * cover)));
                }
            }
        }
    }
}

pub fn combine(dst: []u8, src: []const u8, mode: Combine) void {
    for (dst, src) |*d, s| d.* = switch (mode) {
        .replace => s,
        .add => @max(d.*, s),
        .subtract => @min(d.*, 255 - s),
    };
}

pub fn bounds(mask: []const u8, w: u32, h: u32) ?canvas.Rect {
    var out: ?canvas.Rect = null;
    for (0..h) |y| {
        const row = mask[y * w ..][0..w];
        var x0: usize = 0;
        while (x0 < w and row[x0] == 0) x0 += 1;
        if (x0 == w) continue;
        var x1: usize = w;
        while (row[x1 - 1] == 0) x1 -= 1;
        out = canvas.Rect.join(out, .{ .x0 = @intCast(x0), .y0 = @intCast(y), .x1 = @intCast(x1), .y1 = @intCast(y + 1) });
    }
    return out;
}
