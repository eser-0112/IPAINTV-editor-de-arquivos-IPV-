// SPDX-License-Identifier: AGPL-3.0-only
//! Histórico do timelapse dentro do .ptv. Fica no fim do arquivo:
//! seção, tamanho da seção (u32) e "HIST". Versões antigas ignoram.
const std = @import("std");
const Trace = @import("trace.zig").Trace;
const Step = @import("timelapse.zig").Step;

const mark = "HIST";

/// Passos que vieram do .ipv aberto e traços feitos no editor.
pub const Loaded = struct {
    past: []Step, // alocado em `arena`
    traces: []Trace, // alocados em `a`; quem chama fica dono
};

/// Devolve `project` com o histórico no fim. Sem histórico, uma cópia igual.
pub fn append(a: std.mem.Allocator, project: []const u8, past: []const Step, traces: []const Trace) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    errdefer out.deinit();
    const w = &out.writer;
    try w.writeAll(project);
    if (past.len + traces.len > 0) {
        try w.writeInt(u32, @intCast(past.len + traces.len), .little);
        for (past) |s| try entry(w, if (s.fill) 1 else 0, .{ 0, 0, 0 }, s.size, s.points);
        for (traces) |t| try entry(w, 2, t.color, t.size, t.points.items);
        const len: u32 = @intCast(out.written().len - project.len);
        try w.writeInt(u32, len, .little);
        try w.writeAll(mark);
    }
    return out.toOwnedSlice();
}

fn entry(w: *std.Io.Writer, kind: u8, color: [3]u8, size: f32, points: []const [2]f32) !void {
    try w.writeByte(kind);
    try w.writeAll(&color);
    try w.writeInt(u32, @bitCast(size), .little);
    try w.writeInt(u32, @intCast(points.len), .little);
    for (points) |p| {
        for (p) |v| try w.writeInt(u32, @bitCast(v), .little);
    }
}

/// Lê o histórico de um .ptv. Sem a seção (ou estragada), devolve vazio.
pub fn read(a: std.mem.Allocator, arena: std.mem.Allocator, data: []const u8) !Loaded {
    const empty: Loaded = .{ .past = &.{}, .traces = &.{} };
    if (data.len < 8 or !std.mem.eql(u8, data[data.len - 4 ..], mark)) return empty;
    const len = std.mem.readInt(u32, data[data.len - 8 ..][0..4], .little);
    if (len < 4 or len > data.len - 8) return empty;
    var rest = data[data.len - 8 - len .. data.len - 8];
    const count = std.mem.readInt(u32, rest[0..4], .little);
    rest = rest[4..];

    var past: std.ArrayList(Step) = .empty;
    var traces: std.ArrayList(Trace) = .empty;
    errdefer {
        for (traces.items) |*t| t.deinit(a);
        traces.deinit(a);
    }
    for (0..count) |_| {
        if (rest.len < 12) break;
        const kind = rest[0];
        const color = rest[1..4].*;
        const size: f32 = @bitCast(std.mem.readInt(u32, rest[4..8], .little));
        const n: usize = std.mem.readInt(u32, rest[8..12], .little);
        rest = rest[12..];
        if (n == 0 or n > rest.len / 8 or kind > 2 or !(size >= 0 and size < 4000)) break;
        const points = try arena.alloc([2]f32, n);
        var ok = true;
        for (points, 0..) |*p, i| {
            for (p, 0..) |*v, k| {
                v.* = @bitCast(std.mem.readInt(u32, rest[i * 8 + k * 4 ..][0..4], .little));
                if (!(@abs(v.*) <= 100000)) ok = false;
            }
        }
        rest = rest[n * 8 ..];
        if (!ok) break;
        if (kind == 2) {
            var t: Trace = .{ .color = color, .size = size };
            errdefer t.deinit(a);
            try t.points.appendSlice(a, points);
            try traces.append(a, t);
        } else try past.append(arena, .{ .points = points, .size = size, .fill = kind == 1 });
    }
    return .{ .past = past.items, .traces = try traces.toOwnedSlice(a) };
}
