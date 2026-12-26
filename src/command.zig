// SPDX-License-Identifier: AGPL-3.0-only
//! Desfazer/refazer. Todo comando é "uma troca": aplicar de novo desfaz.
const std = @import("std");
const reader = @import("ipv_reader.zig");
const Document = reader.Document;
const Layer = reader.Layer;
const vector = @import("vector.zig");
const Trace = @import("trace.zig").Trace;
const Rect = @import("canvas.zig").Rect;

pub const Change = union(enum) {
    /// Só o retângulo que mudou.
    pixels: struct { layer: usize, rect: Rect, saved: []u8 },
    /// Camada que entra (`held` preenchido) ou sai.
    presence: struct { index: usize, held: ?Layer, new_frame: bool },
    /// Troca duas camadas de lugar.
    swap: struct { a: usize, b: usize },
    shapes: struct { layer: usize, saved: std.ArrayList(vector.Shape) },
    /// Camada que muda de pasta.
    folder: struct { layer: usize, saved: u16 },
    name: struct { layer: usize, saved: [63]u8, len: u8 },

    pub fn deinit(self: *Change, a: std.mem.Allocator) void {
        switch (self.*) {
            .pixels => |p| a.free(p.saved),
            .presence => |*p| if (p.held) |*l| l.deinit(a),
            .shapes => |*s| s.saved.deinit(a),
            .swap, .folder, .name => {},
        }
    }

    /// Aplica a troca. Devolve a camada afetada.
    fn apply(self: *Change, a: std.mem.Allocator, doc: *Document) !usize {
        const layers = &doc.layers;
        switch (self.*) {
            .pixels => |p| {
                const pixels = layers.items[p.layer].pixels;
                const row = @as(usize, p.rect.x1 - p.rect.x0) * 4;
                for (0..p.rect.y1 - p.rect.y0) |i| {
                    const at = ((@as(usize, p.rect.y0) + i) * doc.canvas_width + p.rect.x0) * 4;
                    for (pixels[at..][0..row], p.saved[i * row ..][0..row]) |*x, *y| std.mem.swap(u8, x, y);
                }
                return p.layer;
            },
            .presence => |*p| {
                if (p.held) |l| {
                    try layers.ensureUnusedCapacity(a, 1);
                    if (p.new_frame) {
                        for (layers.items) |*o| {
                            if (o.frame >= l.frame) o.frame += 1;
                        }
                        doc.frame_count += 1;
                    }
                    layers.insertAssumeCapacity(p.index, l);
                    p.held = null;
                    return p.index;
                }
                const l = layers.orderedRemove(p.index);
                if (p.new_frame) {
                    for (layers.items) |*o| {
                        if (o.frame > l.frame) o.frame -= 1;
                    }
                    doc.frame_count -= 1;
                }
                p.held = l;
                return @min(p.index, layers.items.len - 1);
            },
            .swap => |s| {
                std.mem.swap(Layer, &layers.items[s.a], &layers.items[s.b]);
                return s.b;
            },
            .shapes => |*s| {
                std.mem.swap(std.ArrayList(vector.Shape), &s.saved, &layers.items[s.layer].shapes);
                return s.layer;
            },
            .name => |*s| {
                std.mem.swap([63]u8, &s.saved, &layers.items[s.layer].name);
                std.mem.swap(u8, &s.len, &layers.items[s.layer].name_len);
                return s.layer;
            },
            .folder => |*s| {
                std.mem.swap(u16, &s.saved, &layers.items[s.layer].folder);
                return s.layer;
            },
        }
    }
};

/// Copia a região `rect` (pra guardar o "antes").
pub fn capture(a: std.mem.Allocator, layer: usize, rect: Rect, source: []const u8, width: u32) !Change {
    const row = @as(usize, rect.x1 - rect.x0) * 4;
    const saved = try a.alloc(u8, row * (rect.y1 - rect.y0));
    for (0..rect.y1 - rect.y0) |i| {
        const at = ((@as(usize, rect.y0) + i) * width + rect.x0) * 4;
        @memcpy(saved[i * row ..][0..row], source[at..][0..row]);
    }
    return .{ .pixels = .{ .layer = layer, .rect = rect, .saved = saved } };
}

/// `chain` = desfaz junto com o anterior.
const Entry = struct {
    change: Change,
    chain: bool,
    trace: ?Trace = null,

    fn deinit(self: *Entry, a: std.mem.Allocator) void {
        self.change.deinit(a);
        if (self.trace) |*t| t.deinit(a);
    }
};

pub const History = struct {
    undo_list: std.ArrayList(Entry) = .empty,
    redo_list: std.ArrayList(Entry) = .empty,
    max_size: usize = 60,
    /// Traços de entradas antigas que já saíram do desfazer.
    old_traces: std.ArrayList(Trace) = .empty,

    /// Prende o traço na última mudança (desfazer leva o traço junto).
    pub fn attach(self: *History, a: std.mem.Allocator, trace: Trace) void {
        var t = trace;
        const n = self.undo_list.items.len;
        if (n == 0 or self.undo_list.items[n - 1].trace != null) return t.deinit(a);
        self.undo_list.items[n - 1].trace = t;
    }

    /// Traços que valem agora, do mais antigo ao mais novo. Só a lista é do chamador.
    pub fn traces(self: *const History, a: std.mem.Allocator) ![]Trace {
        var out: std.ArrayList(Trace) = .empty;
        errdefer out.deinit(a);
        try out.appendSlice(a, self.old_traces.items);
        for (self.undo_list.items) |e| {
            if (e.trace) |t| try out.append(a, t);
        }
        return out.toOwnedSlice(a);
    }

    fn drop(self: *History, a: std.mem.Allocator) void {
        var old = self.undo_list.orderedRemove(0);
        if (old.trace) |t| {
            if (self.old_traces.append(a, t)) |_| {
                old.trace = null;
            } else |_| {}
        }
        old.deinit(a);
    }

    /// Fica dono de `change`, inclusive se der erro.
    pub fn push(self: *History, a: std.mem.Allocator, change: Change, chain: bool) !void {
        var owned = change;
        errdefer owned.deinit(a);
        try self.undo_list.ensureUnusedCapacity(a, 1);
        clear(a, &self.redo_list);
        while (self.undo_list.items.len >= self.max_size) {
            self.drop(a);
            // não deixa sobrar metade de um grupo
            while (self.undo_list.items.len > 0 and self.undo_list.items[0].chain) {
                self.drop(a);
            }
        }
        self.undo_list.appendAssumeCapacity(.{ .change = owned, .chain = chain });
    }

    /// Faz a mudança agora e guarda pra poder desfazer.
    pub fn run(self: *History, a: std.mem.Allocator, doc: *Document, change: Change, chain: bool) !usize {
        var c = change;
        const at = c.apply(a, doc) catch |err| {
            c.deinit(a);
            return err;
        };
        try self.push(a, c, chain);
        return at;
    }

    pub fn undo(self: *History, a: std.mem.Allocator, doc: *Document) ?usize {
        var at: ?usize = null;
        while (self.undo_list.items.len > 0) {
            self.redo_list.ensureUnusedCapacity(a, 1) catch break;
            var e = self.undo_list.pop().?;
            at = e.change.apply(a, doc) catch at;
            self.redo_list.appendAssumeCapacity(e);
            if (!e.chain) break;
        }
        return at;
    }

    pub fn redo(self: *History, a: std.mem.Allocator, doc: *Document) ?usize {
        var at: ?usize = null;
        while (self.redo_list.items.len > 0) {
            self.undo_list.ensureUnusedCapacity(a, 1) catch break;
            var e = self.redo_list.pop().?;
            at = e.change.apply(a, doc) catch at;
            self.undo_list.appendAssumeCapacity(e);
            if (self.redo_list.items.len == 0 or !self.redo_list.items[self.redo_list.items.len - 1].chain) break;
        }
        return at;
    }

    fn clear(a: std.mem.Allocator, list: *std.ArrayList(Entry)) void {
        for (list.items) |*e| e.deinit(a);
        list.clearRetainingCapacity();
    }

    pub fn deinit(self: *History, a: std.mem.Allocator) void {
        clear(a, &self.undo_list);
        clear(a, &self.redo_list);
        for (self.old_traces.items) |*t| t.deinit(a);
        self.old_traces.deinit(a);
        self.undo_list.deinit(a);
        self.redo_list.deinit(a);
    }
};
