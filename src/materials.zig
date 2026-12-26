// SPDX-License-Identifier: AGPL-3.0-only
//! Materiais prontos (retículas e texturas geradas na hora).
const std = @import("std");

pub const Material = enum { dots, dots_dense, lines, diagonal, crosshatch, grid, checker, noise, paper, bricks, waves, speed };

pub fn name(m: Material) []const u8 {
    return switch (m) {
        .dots => "Retícula",
        .dots_dense => "Retícula forte",
        .lines => "Linhas",
        .diagonal => "Diagonais",
        .crosshatch => "Hachura",
        .grid => "Grade",
        .checker => "Xadrez",
        .noise => "Granulado",
        .paper => "Papel",
        .bricks => "Tijolos",
        .waves => "Ondas",
        .speed => "Velocidade",
    };
}

fn hash(x: u32, y: u32) u32 {
    var h = x *% 374761393 +% y *% 668265263;
    h = (h ^ (h >> 13)) *% 1274126177;
    return (h ^ (h >> 16)) & 255;
}

/// Quanto de tinta (0..255) no pixel. `s` = tamanho do padrão.
pub fn value(m: Material, x: u32, y: u32, s: u32, w: u32, h: u32) u8 {
    const n = @max(s, 4);
    const fx: f32 = @floatFromInt(x);
    const fy: f32 = @floatFromInt(y);
    const nf: f32 = @floatFromInt(n);
    const line = @max(1, n / 6);
    return switch (m) {
        .dots, .dots_dense => blk: {
            const u = @mod((fx + fy) * 0.7071, nf) - nf / 2;
            const v = @mod((fx - fy) * 0.7071, nf) - nf / 2;
            const r = nf * @as(f32, if (m == .dots) 0.25 else 0.42);
            break :blk @intFromFloat(std.math.clamp(r - @sqrt(u * u + v * v) + 0.5, 0, 1) * 255);
        },
        .lines => if (y % n < line) 255 else 0,
        .diagonal => if ((x + y) % n < line) 255 else 0,
        .crosshatch => if ((x + y) % n < line or (x + h - y) % n < line) 255 else 0,
        .grid => if (x % n < line or y % n < line) 255 else 0,
        .checker => if ((x / n + y / n) % 2 == 0) 255 else 0,
        .noise => @intCast(hash(x, y) / 2),
        .paper => @intCast((hash(x / 2, y / 2) + hash(x / 7, y / 7)) / 12),
        .bricks => blk: {
            const row = y / n;
            const off = if (row % 2 == 0) 0 else n;
            break :blk if (y % n < line or (x + off) % (n * 2) < line) 255 else 0;
        },
        .waves => if (@mod(fy + @sin(fx / nf * 2) * nf / 3, nf) < @as(f32, @floatFromInt(line))) 255 else 0,
        .speed => blk: { // linhas de ação saindo do centro
            const dx = fx - @as(f32, @floatFromInt(w)) / 2;
            const dy = fy - @as(f32, @floatFromInt(h)) / 2;
            const ang: u32 = @intFromFloat((std.math.atan2(dy, dx) + std.math.pi) * 60);
            const d = std.math.hypot(dx / @as(f32, @floatFromInt(w)), dy / @as(f32, @floatFromInt(h)));
            break :blk if (hash(ang, 3) < 70 and d > 0.22 + @as(f32, @floatFromInt(hash(ang, 9))) / 1800) 255 else 0;
        },
    };
}
