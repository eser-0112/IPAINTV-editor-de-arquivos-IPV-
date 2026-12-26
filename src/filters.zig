// SPDX-License-Identifier: AGPL-3.0-only
//! Filtros. `value` vai de -1 a 1.
const std = @import("std");
const paint = @import("paint.zig");
const byte = paint.byte;

pub const Filter = enum { brightness, contrast, saturation, hue, invert, grayscale, sepia, threshold, posterize, blur, sharpen, pixelate, noise, outline, levels, curves, fisheye, polar, emboss, chrome, ripple, channels };

/// Ajustes extras: níveis = preto, branco, gama; curva = sombras, meios, luzes.
pub const Params = struct {
    levels: [3]f32 = .{ 0, 1, 1 },
    curve: [3]f32 = .{ 0.25, 0.5, 0.75 },
};

pub const Adjust = struct { filter: Filter, value: f32 = 0, params: Params = .{} };

/// Filtros que mexem um pixel por vez (servem de camada de ajuste).
pub fn perPixel(f: Filter) bool {
    return switch (f) {
        .brightness, .contrast, .saturation, .hue, .invert, .grayscale, .sepia, .threshold, .posterize, .levels, .curves, .chrome => true,
        else => false,
    };
}

/// Curva suave que passa por (0,0), (.25,a), (.5,b), (.75,c) e (1,1).
pub fn curveAt(c: [3]f32, x: f32) f32 {
    const ys = [5]f32{ 0, c[0], c[1], c[2], 1 };
    const t = std.math.clamp(x, 0, 1) * 4;
    const i: usize = @min(3, @as(usize, @intFromFloat(t)));
    const u = t - @as(f32, @floatFromInt(i));
    const p0 = if (i == 0) 2 * ys[0] - ys[1] else ys[i - 1]; // pontas em linha reta
    const p1 = ys[i];
    const p2 = ys[i + 1];
    const p3 = if (i == 3) 2 * ys[4] - ys[3] else ys[i + 2];
    const v = 0.5 * (2 * p1 + (p2 - p0) * u + (2 * p0 - 5 * p1 + 4 * p2 - p3) * u * u + (3 * p1 - p0 - 3 * p2 + p3) * u * u * u);
    return std.math.clamp(v, 0, 1);
}

pub fn pixel(f: Filter, value: f32, params: Params, p: [3]u8) [3]u8 {
    const r: f32 = @floatFromInt(p[0]);
    const g: f32 = @floatFromInt(p[1]);
    const b: f32 = @floatFromInt(p[2]);
    const l = 0.299 * r + 0.587 * g + 0.114 * b;
    var out = [3]f32{ r, g, b };
    switch (f) {
        .brightness => for (&out) |*v| {
            v.* += value * 255;
        },
        .contrast => for (&out) |*v| {
            v.* = (v.* - 128) * (1 + value) + 128;
        },
        .saturation => for (&out) |*v| {
            v.* = l + (v.* - l) * (1 + value);
        },
        .hue => {
            const c = paint.toHsv(.{ p[0], p[1], p[2], 255 });
            const n = paint.hsv(@mod(c[0] + value * 180 + 360, 360), c[1], c[2]);
            return n[0..3].*;
        },
        .invert => for (&out) |*v| {
            v.* = 255 - v.*;
        },
        .grayscale => out = .{ l, l, l },
        .sepia => out = .{ l * 1.07 + 20, l * 0.89 + 10, l * 0.69 },
        .threshold => out = @splat(if (l > 128 - value * 127) 255 else 0),
        .posterize => for (&out) |*v| {
            const steps = 2 + @round((1 - @abs(value)) * 6);
            v.* = @round(v.* / 255 * (steps - 1)) * 255 / (steps - 1);
        },
        .levels => for (&out) |*v| {
            const lo = params.levels[0];
            const span = @max(0.01, params.levels[1] - lo);
            const t = std.math.clamp((v.* / 255 - lo) / span, 0, 1);
            v.* = std.math.pow(f32, t, 1 / @max(0.1, params.levels[2])) * 255;
        },
        .curves => for (&out) |*v| {
            v.* = curveAt(params.curve, v.* / 255) * 255;
        },
        .chrome => {
            const waves = 2 + @abs(value) * 6;
            const v = (0.5 - 0.5 * @cos(l / 255 * std.math.pi * waves)) * 255;
            out = .{ v, v, v };
        },
        else => {},
    }
    return .{ byte(out[0]), byte(out[1]), byte(out[2]) };
}

/// Cor no ponto (x, y) com interpolação; fora da imagem = transparente.
fn sample(src: []const u8, w: usize, h: usize, x: f32, y: f32) [4]u8 {
    const fx = x - 0.5;
    const fy = y - 0.5;
    const x0 = @floor(fx);
    const y0 = @floor(fy);
    var sum: [4]f32 = @splat(0);
    for (0..4) |k| {
        const cx = x0 + @as(f32, @floatFromInt(k % 2));
        const cy = y0 + @as(f32, @floatFromInt(k / 2));
        if (cx < 0 or cy < 0 or cx >= @as(f32, @floatFromInt(w)) or cy >= @as(f32, @floatFromInt(h))) continue;
        const wx = 1 - @abs(fx - cx);
        const wy = 1 - @abs(fy - cy);
        const s = paint.premul(src[(@as(usize, @intFromFloat(cy)) * w + @as(usize, @intFromFloat(cx))) * 4 ..][0..4].*);
        for (0..4) |d| sum[d] += s[d] * wx * wy;
    }
    return paint.unpremul(sum);
}

/// Olho de peixe (valor > 0 estufa, < 0 aperta) e coordenadas polares
/// (valor >= 0 enrola em círculo, < 0 desenrola).
fn warp(f: Filter, value: f32, src: []const u8, dst: []u8, w: usize, h: usize) void {
    const wf: f32 = @floatFromInt(w);
    const hf: f32 = @floatFromInt(h);
    const cx = wf / 2;
    const cy = hf / 2;
    const radius = @min(cx, cy);
    const power = @max(0.25, 1 + value);
    for (0..h) |y| {
        for (0..w) |x| {
            const px = @as(f32, @floatFromInt(x)) + 0.5;
            const py = @as(f32, @floatFromInt(y)) + 0.5;
            var sx = px;
            var sy = py;
            if (f == .fisheye) {
                const r = std.math.hypot(px - cx, py - cy) / radius;
                if (r < 1 and r > 0.0001) {
                    const k = std.math.pow(f32, r, power) / r;
                    sx = cx + (px - cx) * k;
                    sy = cy + (py - cy) * k;
                }
            } else if (value >= 0) {
                const turn = @mod(std.math.atan2(py - cy, px - cx) + std.math.pi / 2.0, std.math.tau) / std.math.tau;
                const r = std.math.hypot(px - cx, py - cy) / radius;
                sx = turn * wf;
                sy = if (r <= 1) r * hf else -10;
            } else {
                const angle = px / wf * std.math.tau - std.math.pi / 2.0;
                const r = py / hf * radius;
                sx = cx + r * @cos(angle);
                sy = cy + r * @sin(angle);
            }
            dst[(y * w + x) * 4 ..][0..4].* = sample(src, w, h, sx, sy);
        }
    }
}

/// Luz vinda de um canto: a diferença entre os vizinhos vira claro e escuro.
fn emboss(value: f32, src: []const u8, dst: []u8, w: usize, h: usize) void {
    const gain = 0.5 + @abs(value) * 2.5;
    for (0..h) |y| {
        for (0..w) |x| {
            const up = (y -| 1) * w + (x -| 1);
            const down = @min(h - 1, y + 1) * w + @min(w - 1, x + 1);
            var diff = luma(src[up * 4 ..][0..4].*) - luma(src[down * 4 ..][0..4].*);
            if (value < 0) diff = -diff;
            const v = byte(128 + diff * gain);
            dst[(y * w + x) * 4 ..][0..3].* = .{ v, v, v };
        }
    }
}

/// Claridade do pixel visto sobre branco.
fn luma(p: [4]u8) f32 {
    const l = 0.299 * @as(f32, @floatFromInt(p[0])) + 0.587 * @as(f32, @floatFromInt(p[1])) + 0.114 * @as(f32, @floatFromInt(p[2]));
    return 255 + (l - 255) * @as(f32, @floatFromInt(p[3])) / 255;
}

/// Ondas em círculo a partir do meio, mais fracas perto da borda.
fn ripple(value: f32, src: []const u8, dst: []u8, w: usize, h: usize) void {
    const cx = @as(f32, @floatFromInt(w)) / 2;
    const cy = @as(f32, @floatFromInt(h)) / 2;
    const far = std.math.hypot(cx, cy);
    const wave = @max(8, @min(cx, cy) / 5);
    for (0..h) |y| {
        for (0..w) |x| {
            const dx = @as(f32, @floatFromInt(x)) + 0.5 - cx;
            const dy = @as(f32, @floatFromInt(y)) + 0.5 - cy;
            const r = std.math.hypot(dx, dy);
            const push = @sin(r / wave * std.math.tau) * value * wave * 0.4 * (1 - r / far);
            const k = if (r > 0.001) (r + push) / r else 1;
            dst[(y * w + x) * 4 ..][0..4].* = sample(src, w, h, cx + dx * k, cy + dy * k);
        }
    }
}

/// Vermelho vai pra um lado, azul pro outro.
fn shiftChannels(value: f32, src: []const u8, dst: []u8, w: usize, h: usize) void {
    const shift: isize = @intFromFloat(@round(value * 40));
    for (0..h) |y| {
        for (0..w) |x| {
            var colour: [3]f32 = undefined; // o que se veria sobre branco
            var alpha: f32 = 0;
            for ([3]isize{ shift, 0, -shift }, 0..) |d, c| {
                const sx: usize = @intCast(std.math.clamp(@as(isize, @intCast(x)) - d, 0, @as(isize, @intCast(w - 1))));
                const p = src[(y * w + sx) * 4 ..][0..4];
                const al = @as(f32, @floatFromInt(p[3])) / 255;
                colour[c] = 255 + (@as(f32, @floatFromInt(p[c])) - 255) * al;
                alpha = @max(alpha, al);
            }
            const out = dst[(y * w + x) * 4 ..][0..4];
            out[3] = byte(alpha * 255);
            for (0..3) |c| out[c] = if (alpha > 0) byte((colour[c] - 255 * (1 - alpha)) / alpha) else 0;
        }
    }
}

pub fn name(f: Filter) []const u8 {
    return switch (f) {
        .brightness => "Brilho",
        .contrast => "Contraste",
        .saturation => "Saturação",
        .hue => "Matiz",
        .invert => "Inverter",
        .grayscale => "Cinza",
        .sepia => "Sépia",
        .threshold => "Limiar P&B",
        .posterize => "Posterizar",
        .blur => "Desfoque",
        .sharpen => "Nitidez",
        .pixelate => "Mosaico",
        .noise => "Ruído",
        .outline => "Contorno",
        .levels => "Níveis",
        .curves => "Curvas",
        .fisheye => "Olho peixe",
        .polar => "Polar",
        .emboss => "Relevo",
        .chrome => "Chrome",
        .ripple => "Gota d'água",
        .channels => "Canais",
    };
}

/// Desfoque de caixa em duas passadas, repetido (parece gaussiano).
fn blur(a: std.mem.Allocator, px: []u8, w: usize, h: usize, radius: usize) !void {
    if (radius == 0) return;
    const buf = try a.alloc([4]f32, w * h);
    defer a.free(buf);
    for (buf, 0..) |*v, i| v.* = paint.premul(px[i * 4 ..][0..4].*);
    const line = try a.alloc([4]f32, @max(w, h));
    defer a.free(line);
    for (0..3) |_| {
        for ([_]bool{ true, false }) |horizontal| {
            const outer = if (horizontal) h else w;
            const inner = if (horizontal) w else h;
            for (0..outer) |o| {
                for (0..inner) |i| line[i] = buf[if (horizontal) o * w + i else i * w + o];
                var sum: [4]f32 = @splat(0);
                var k: isize = -@as(isize, @intCast(radius));
                while (k <= radius) : (k += 1) {
                    const s = line[@intCast(std.math.clamp(k, 0, @as(isize, @intCast(inner - 1))))];
                    for (0..4) |d| sum[d] += s[d];
                }
                const n: f32 = @floatFromInt(radius * 2 + 1);
                for (0..inner) |i| {
                    const at = if (horizontal) o * w + i else i * w + o;
                    for (0..4) |d| buf[at][d] = @max(0, sum[d] / n);
                    const add = line[@min(i + radius + 1, inner - 1)];
                    const sub = line[i -| radius];
                    for (0..4) |d| sum[d] += add[d] - sub[d];
                }
            }
        }
    }
    for (buf, 0..) |v, i| px[i * 4 ..][0..4].* = paint.unpremul(v);
}

/// Lê `src`, escreve `dst`, respeitando a seleção.
pub fn apply(a: std.mem.Allocator, f: Filter, value: f32, params: Params, src: []const u8, dst: []u8, width: u32, height: u32, selection: []const u8) !void {
    const w: usize = width;
    const h: usize = height;
    @memcpy(dst, src);
    const amount = @abs(value);
    switch (f) {
        .blur => try blur(a, dst, w, h, @intFromFloat(amount * 20)),
        .sharpen => {
            try blur(a, dst, w, h, 2);
            for (0..w * h) |i| {
                for (0..3) |d| {
                    const s: f32 = @floatFromInt(src[i * 4 + d]);
                    dst[i * 4 + d] = byte(s + (s - @as(f32, @floatFromInt(dst[i * 4 + d]))) * amount * 3);
                }
                dst[i * 4 + 3] = src[i * 4 + 3];
            }
        },
        .pixelate => {
            const n: usize = 2 + @as(usize, @intFromFloat(amount * 40));
            for (0..h) |y| {
                for (0..w) |x| {
                    const sx = @min(w - 1, x / n * n + n / 2);
                    const sy = @min(h - 1, y / n * n + n / 2);
                    @memcpy(dst[(y * w + x) * 4 ..][0..4], src[(sy * w + sx) * 4 ..][0..4]);
                }
            }
        },
        .outline => { // borda preta em volta do que está pintado
            const n: isize = 1 + @as(isize, @intFromFloat(amount * 7));
            for (0..h) |y| {
                for (0..w) |x| {
                    const i = (y * w + x) * 4;
                    if (src[i + 3] == 255) continue;
                    var best: u8 = 0;
                    var dy: isize = -n;
                    while (dy <= n) : (dy += 1) {
                        var dx: isize = -n;
                        while (dx <= n) : (dx += 1) {
                            if (dx * dx + dy * dy > n * n) continue;
                            const sx = @as(isize, @intCast(x)) + dx;
                            const sy = @as(isize, @intCast(y)) + dy;
                            if (sx < 0 or sy < 0 or sx >= w or sy >= h) continue;
                            best = @max(best, src[(@as(usize, @intCast(sy)) * w + @as(usize, @intCast(sx))) * 4 + 3]);
                        }
                    }
                    var out: [4]u8 = .{ 0, 0, 0, best };
                    @import("canvas.zig").over(&out, src[i..][0..4].*, 255);
                    dst[i..][0..4].* = out;
                }
            }
        },
        .fisheye, .polar => warp(f, value, src, dst, w, h),
        .emboss => emboss(value, src, dst, w, h),
        .ripple => ripple(value, src, dst, w, h),
        .channels => shiftChannels(value, src, dst, w, h),
        else => {
            var rng = std.Random.DefaultPrng.init(7);
            for (0..w * h) |i| {
                const p = dst[i * 4 ..][0..4];
                if (p[3] == 0) continue;
                if (f == .noise) {
                    const k = (rng.random().float(f32) - 0.5) * amount * 160;
                    for (p[0..3]) |*v| v.* = byte(@as(f32, @floatFromInt(v.*)) + k);
                } else p[0..3].* = pixel(f, value, params, p[0..3].*);
            }
        },
    }
    if (selection.len != 0) {
        for (selection, 0..) |m, i| {
            if (m == 255) continue;
            for (0..4) |d| {
                const x: u32 = dst[i * 4 + d];
                const y: u32 = src[i * 4 + d];
                dst[i * 4 + d] = @intCast((x * m + y * (255 - m)) / 255);
            }
        }
    }
}
