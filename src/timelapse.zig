// SPDX-License-Identifier: AGPL-3.0-only
//! Vídeo do timelapse: revela o desenho final na ordem dos traços e baldes
//! gravados no .ipv. Não refaz cada operação do ibisPaint (camadas, borracha e
//! transformações não são interpretadas), por isso o fim é sempre fiel.
const std = @import("std");
const Trace = @import("trace.zig").Trace;

const tag = "\x02\x00\x03\x01\x00\x00\x00\x10";
const brush_marker = "\x01\x01\x00\x02\x02\x00\x00\x01\x70\x00\x02";

pub const Step = struct { points: []const [2]f32, size: f32, fill: bool };

fn word(b: []const u8) u32 {
    return std.mem.readInt(u32, b[0..4], .big);
}

fn point(b: []const u8) ?[2]f32 {
    const x: f32 = @bitCast(word(b));
    const y: f32 = @bitCast(word(b[4..]));
    if (!std.math.isFinite(x) or !std.math.isFinite(y) or @abs(x) > 100000 or @abs(y) > 100000) return null;
    return .{ x, y };
}

/// Passos do histórico de um .ipv, na ordem. Tudo é alocado em `a` (use arena).
pub fn parse(a: std.mem.Allocator, data: []const u8) ![]Step {
    var steps: std.ArrayList(Step) = .empty;
    var p: usize = 0;
    while (data.len - p >= 12) {
        const kind = word(data[p..]);
        const n: usize = word(data[p + 4 ..]);
        if (n > data.len - p - 12) break;
        const b = data[p + 8 ..][0..n];
        p += 12 + n;
        if (kind == 0x02000300 and b.len >= 40) {
            const count: usize = word(b[36..]);
            if (count == 0 or count > (b.len - 40) / 28) continue;
            var pts: std.ArrayList([2]f32) = .empty;
            for (0..count) |i| {
                const r = b[40 + i * 28 ..][0..28];
                if (!std.mem.eql(u8, r[0..8], tag)) break;
                if (point(r[16..24])) |q| try pts.append(a, q);
            }
            var size: f32 = 4;
            if (std.mem.find(u8, b[40 + count * 28 ..], brush_marker)) |k| {
                const at = 40 + count * 28 + k + 21;
                if (at + 4 <= b.len) size = @bitCast(word(b[at..]));
            }
            if (!(size >= 0 and size < 4000)) size = 4;
            if (pts.items.len > 0) try steps.append(a, .{ .points = pts.items, .size = size, .fill = false });
        } else if (kind == 0x02000400) {
            const k = std.mem.find(u8, b, tag) orelse continue;
            if (k + 24 > b.len) continue;
            const q = point(b[k + 16 ..][0..8]) orelse continue;
            const one = try a.dupe([2]f32, &.{q});
            try steps.append(a, .{ .points = one, .size = 0, .fill = true });
        }
    }
    return steps.toOwnedSlice(a);
}

pub fn fromTraces(a: std.mem.Allocator, steps: []const Step, traces: []const Trace) ![]Step {
    var out: std.ArrayList(Step) = .empty;
    try out.appendSlice(a, steps);
    for (traces) |t| try out.append(a, .{ .points = t.points.items, .size = t.size, .fill = false });
    return out.toOwnedSlice(a);
}

/// Quadros RGBA do vídeo, um por vez.
pub const Player = struct {
    frame: []u8,
    final: []const u8,
    w: u32,
    h: u32,
    scale: f32,
    steps: []const Step,
    step: usize = 0,
    index: usize = 0,
    done: usize = 0,
    total: usize,
    seen: []bool,
    stack: std.ArrayList(u32) = .empty,

    const fill_cost = 40;

    /// `final` é a imagem pronta (RGBA opaca), já no tamanho do vídeo; `scale`
    /// converte coordenadas da tela pras do vídeo.
    pub fn init(a: std.mem.Allocator, final: []const u8, w: u32, h: u32, scale: f32, steps: []const Step) !Player {
        const frame = try a.alloc(u8, final.len);
        @memset(frame, 255);
        const seen = try a.alloc(bool, @as(usize, w) * h);
        var total: usize = 0;
        for (steps) |s| total += if (s.fill) fill_cost else s.points.len;
        return .{ .frame = frame, .final = final, .w = w, .h = h, .scale = scale, .steps = steps, .total = total, .seen = seen };
    }

    fn reveal(self: *Player, x: i64, y: i64) void {
        if (x < 0 or y < 0 or x >= self.w or y >= self.h) return;
        const i = (@as(usize, @intCast(y)) * self.w + @as(usize, @intCast(x))) * 4;
        @memcpy(self.frame[i..][0..4], self.final[i..][0..4]);
    }

    fn disk(self: *Player, p: [2]f32, r: f32) void {
        const cx = p[0] * self.scale;
        const cy = p[1] * self.scale;
        if (cx < -r or cy < -r or cx > @as(f32, @floatFromInt(self.w)) + r or cy > @as(f32, @floatFromInt(self.h)) + r) return;
        const n: i64 = @intFromFloat(@ceil(r));
        const ix: i64 = @intFromFloat(@floor(cx));
        const iy: i64 = @intFromFloat(@floor(cy));
        var y: i64 = -n;
        while (y <= n) : (y += 1) {
            var x: i64 = -n;
            while (x <= n) : (x += 1) {
                if (@as(f32, @floatFromInt(x * x + y * y)) <= r * r + 0.5) self.reveal(ix + x, iy + y);
            }
        }
    }

    /// Balde: revela a área de cor parecida em volta do ponto tocado.
    fn flood(self: *Player, a: std.mem.Allocator, p: [2]f32) !void {
        const x = p[0] * self.scale;
        const y = p[1] * self.scale;
        if (x < 0 or y < 0 or x >= @as(f32, @floatFromInt(self.w)) or y >= @as(f32, @floatFromInt(self.h))) return;
        const start: u32 = @as(u32, @intFromFloat(y)) * self.w + @as(u32, @intFromFloat(x));
        const want = self.final[start * 4 ..][0..3].*;
        @memset(self.seen, false);
        self.stack.clearRetainingCapacity();
        try self.stack.append(a, start);
        self.seen[start] = true;
        while (self.stack.pop()) |at| {
            const cx: i64 = at % self.w;
            const cy: i64 = at / self.w;
            // um pixel a mais em volta, pra cobrir a borda suavizada
            for ([_]i64{ -1, 0, 1 }) |dy| {
                for ([_]i64{ -1, 0, 1 }) |dx| self.reveal(cx + dx, cy + dy);
            }
            const next = [_][2]i64{ .{ cx - 1, cy }, .{ cx + 1, cy }, .{ cx, cy - 1 }, .{ cx, cy + 1 } };
            for (next) |q| {
                if (q[0] < 0 or q[1] < 0 or q[0] >= self.w or q[1] >= self.h) continue;
                const i: u32 = @intCast(q[1] * self.w + q[0]);
                if (self.seen[i]) continue;
                const c = self.final[i * 4 ..][0..3];
                var diff: u32 = 0;
                for (c, want) |u, v| diff = @max(diff, @abs(@as(i32, u) - v));
                if (diff > 24) continue;
                self.seen[i] = true;
                try self.stack.append(a, i);
            }
        }
    }

    /// Avança até a fração `t` (0..1) do histórico.
    pub fn advance(self: *Player, a: std.mem.Allocator, t: f64) !void {
        const goal: usize = @intFromFloat(@as(f64, @floatFromInt(self.total)) * std.math.clamp(t, 0, 1));
        while (self.done < goal and self.step < self.steps.len) {
            const s = self.steps[self.step];
            if (s.fill) {
                try self.flood(a, s.points[0]);
                self.done += fill_cost;
                self.step += 1;
                continue;
            }
            const r = @max(s.size * self.scale / 2, 0.8) + 0.8;
            const q = s.points[self.index];
            const from = if (self.index == 0) q else s.points[self.index - 1];
            const dist = std.math.hypot(q[0] - from[0], q[1] - from[1]) * self.scale;
            const n: u32 = @intFromFloat(std.math.clamp(@ceil(dist / @max(r / 2, 1)), 1, 4000));
            for (1..n + 1) |i| {
                const u = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(n));
                self.disk(.{ from[0] + (q[0] - from[0]) * u, from[1] + (q[1] - from[1]) * u }, r);
            }
            self.done += 1;
            self.index += 1;
            if (self.index >= s.points.len) {
                self.step += 1;
                self.index = 0;
            }
        }
    }

    /// Mistura com a imagem pronta (0 = como está, 1 = pronta).
    pub fn settle(self: *Player, t: f32) void {
        const k: u32 = @intFromFloat(std.math.clamp(t, 0, 1) * 255);
        for (self.frame, self.final) |*f, g| f.* = @intCast((@as(u32, f.*) * (255 - k) + @as(u32, g) * k + 127) / 255);
    }
};
