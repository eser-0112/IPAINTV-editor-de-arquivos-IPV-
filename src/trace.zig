// SPDX-License-Identifier: AGPL-3.0-only
//! Traços do pincel guardados pro timelapse do .ipv.
const std = @import("std");

pub const Trace = struct {
    points: std.ArrayList([2]f32) = .empty,
    color: [3]u8,
    size: f32,

    /// Junta um ponto, preenchendo saltos grandes pra o replay não pular.
    pub fn add(self: *Trace, a: std.mem.Allocator, p: [2]f32) !void {
        if (self.points.items.len > 0) {
            const q = self.points.items[self.points.items.len - 1];
            const dist = std.math.hypot(p[0] - q[0], p[1] - q[1]);
            if (dist == 0) return;
            const n: u32 = @intFromFloat(std.math.clamp(@ceil(dist / 3), 1, 4000));
            for (1..n) |i| {
                const t = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(n));
                try self.points.append(a, .{ q[0] + (p[0] - q[0]) * t, q[1] + (p[1] - q[1]) * t });
            }
        }
        try self.points.append(a, p);
    }

    pub fn deinit(self: *Trace, a: std.mem.Allocator) void {
        self.points.deinit(a);
    }
};
