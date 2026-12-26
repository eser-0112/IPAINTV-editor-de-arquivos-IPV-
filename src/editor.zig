// SPDX-License-Identifier: AGPL-3.0-only
//! Estado do editor e o que cada ferramenta faz com o documento.
//! Não depende de janela: dá pra testar sem SDL.
const std = @import("std");
const ipv = @import("ipv_reader.zig");
const canvas = @import("canvas.zig");
const command = @import("command.zig");
const paint = @import("paint.zig");
const select = @import("select.zig");
const filters = @import("filters.zig");
const transform = @import("transform.zig");
const vector = @import("vector.zig");
const materials = @import("materials.zig");
const project = @import("project.zig");
const png = @import("png_writer.zig");
const text = @import("text.zig");
const psd = @import("psd.zig");
const ipv_writer = @import("ipv_writer.zig");
const Trace = @import("trace.zig").Trace;
const timelapse = @import("timelapse.zig");
const history_file = @import("history_file.zig");
const media = @import("media.zig");
const audio = @import("sound.zig");
const c = @import("stb");

pub const Rect = canvas.Rect;
pub const Point = [2]f32;
const Layer = ipv.Layer;

pub const Tool = enum { transform, wand, lasso, filter, brush, eraser, smudge, blur, special, bucket, vector, text, frame, eyedropper, canvas, area };

pub const SelectShape = enum { rect, ellipse };
pub const VectorMode = enum { line, rect, ellipse, curve, polyline, polygon, edit };
pub const max_side = 8192;

/// Medida digitada pelo usuário em pixels. Em cm, usa o DPI.
pub fn sizeToPixels(value: f32, cm: bool, dpi: f32) ?u32 {
    const px = @round(if (cm) value / 2.54 * dpi else value);
    if (!(px >= 1 and px <= max_side)) return null;
    return @intFromFloat(px);
}
pub const BucketMode = enum { flat, linear, radial };
pub const FrameMode = enum { cut, border };

pub const Options = struct {
    brush: paint.Settings = .{},
    eraser: paint.Settings = .{ .size = 24 },
    smudge: paint.Settings = .{ .size = 30, .opacity = 0.8, .hardness = 0.3 },
    blur: paint.Settings = .{ .size = 40, .opacity = 0.8 },
    special: paint.Settings = .{ .tip = .stars, .size = 30 },
    stabilizer: f32 = 0.2,
    ruler: paint.RulerState = .{},
    tolerance: f32 = 32,
    gap: f32 = 0, // balde/varinha: fecha vãos deste tamanho no contorno
    contiguous: bool = true,
    all_layers: bool = true,
    grow: f32 = 1,
    bucket: BucketMode = .flat,
    lasso_polygon: bool = false,
    combine: select.Combine = .replace,
    area: SelectShape = .rect,
    vector: VectorMode = .curve,
    vector_width: f32 = 8,
    vector_fill: bool = false,
    text_size: f32 = 64,
    frame_gap: f32 = 16,
    frame_margin: f32 = 24,
    frame_border: f32 = 6,
    filter: filters.Filter = .brightness,
    filter_value: f32 = 0.3,
    distort: bool = false,
    material_scale: f32 = 16,
    sides: f32 = 6,
    snap: bool = false, // grade magnética
    grid_size: f32 = 64,
    text_vertical: bool = false,
    text_outline: f32 = 0,
    filter_params: filters.Params = .{},
};

const Drag = union(enum) {
    none,
    paint: struct { stroke: paint.Stroke, smooth: Point, target: Point, trace: ?Trace, width_sum: f32, width_count: f32 },
    shape: struct { a: Point, b: Point },
    lasso,
    move: struct { corner: ?usize, rotate: bool, last: Point },
    point: struct { shape: usize, index: usize, saved: std.ArrayList(vector.Shape) },
};

fn writeChunk(ctx: ?*anyopaque, data: ?*anyopaque, size: c_int) callconv(.c) void {
    const w: *std.Io.Writer = @ptrCast(@alignCast(ctx.?));
    const bytes: [*]const u8 = @ptrCast(data.?);
    w.writeAll(bytes[0..@intCast(size)]) catch {};
}

pub const Editor = struct {
    a: std.mem.Allocator,
    io: std.Io,
    font: ?text.Font = null,
    doc: ?ipv.Document = null,
    active: usize = 0,
    history: command.History = .{},
    /// Timelapse que veio do arquivo aberto (os passos moram na arena).
    past: []const timelapse.Step = &.{},
    past_arena: ?std.heap.ArenaAllocator = null,
    opts: Options = .{},
    tool: Tool = .brush,
    color: [4]u8 = .{ 20, 20, 20, 255 },
    color2: [4]u8 = .{ 255, 255, 255, 255 },
    selection: []u8 = &.{},
    preview: []u8 = &.{}, // desenhado logo acima da camada ativa
    has_preview: bool = false,
    drag: Drag = .none,
    pressure: f32 = 1, // força da caneta; 1 = mouse
    points: std.ArrayList(Point) = .empty, // laço / curva em construção
    floating: ?transform.Floating = null,
    filter_before: []u8 = &.{},
    text_at: ?Point = null,
    text_buf: std.ArrayList(u8) = .empty,
    dirty: ?Rect = null,
    onion: bool = false,
    playing: bool = false,
    unsaved: bool = false,
    path: ?[]u8 = null,
    project_path: ?[]u8 = null,
    /// Música já convertida pra tocar (feita na hora que precisa).
    pcm_cache: []u8 = &.{},
    msg_buf: [200]u8 = undefined,
    msg_len: usize = 0,
    msg_age: u32 = 0,

    pub fn deinit(self: *Editor) void {
        self.closeDoc();
        self.points.deinit(self.a);
        self.text_buf.deinit(self.a);
        if (self.font) |*f| f.deinit(self.a);
    }

    pub fn say(self: *Editor, comptime fmt: []const u8, args: anytype) void {
        const m = std.fmt.bufPrint(&self.msg_buf, fmt, args) catch self.msg_buf[0..0];
        self.msg_len = m.len;
        self.msg_age = 0;
    }

    pub fn message(self: *const Editor) []const u8 {
        return self.msg_buf[0..self.msg_len];
    }

    // ---------------------------------------------------------------- documento

    fn closeDoc(self: *Editor) void {
        self.dropDrag();
        self.dropFloating();
        self.dropFilter();
        self.history.deinit(self.a);
        self.history = .{};
        if (self.past_arena) |*x| x.deinit();
        self.past_arena = null;
        self.past = &.{};
        if (self.doc) |*d| d.deinit();
        self.doc = null;
        self.a.free(self.selection);
        self.selection = &.{};
        self.a.free(self.preview);
        self.preview = &.{};
        self.has_preview = false;
        if (self.path) |p| self.a.free(p);
        self.path = null;
        if (self.project_path) |p| self.a.free(p);
        self.project_path = null;
        self.a.free(self.pcm_cache);
        self.pcm_cache = &.{};
        self.text_at = null;
        self.points.clearRetainingCapacity();
        self.text_buf.clearRetainingCapacity();
    }

    /// Fica dono de `doc`.
    fn adopt(self: *Editor, doc: ipv.Document, path: ?[]const u8) !void {
        var d = doc;
        errdefer d.deinit();
        const copy = if (path) |p| try self.a.dupe(u8, p) else null;
        errdefer if (copy) |p| self.a.free(p);
        const preview = try self.a.alloc(u8, @as(usize, d.canvas_width) * d.canvas_height * 4);
        self.closeDoc();
        self.doc = d;
        self.preview = preview;
        self.path = copy;
        self.playing = false;
        self.unsaved = false;
        self.active = d.layers.items.len - 1;
        if (d.is_animation) {
            while (self.active > 0 and d.layers.items[self.active].frame != 0) self.active -= 1;
        }
        self.invalidate();
    }

    pub fn open(self: *Editor, path: []const u8) !void {
        // .ipvp é o nome antigo do projeto: continua abrindo
        const own = std.ascii.endsWithIgnoreCase(path, ".ptv") or std.ascii.endsWithIgnoreCase(path, ".ipvp");
        var doc: ipv.Document = undefined;
        var arena: std.heap.ArenaAllocator = .init(self.a);
        errdefer arena.deinit();
        var saved: history_file.Loaded = .{ .past = &.{}, .traces = &.{} };
        defer {
            for (saved.traces) |*t| t.deinit(self.a);
            self.a.free(saved.traces);
        }
        if (own) {
            const data = try std.Io.Dir.cwd().readFileAlloc(self.io, path, self.a, .limited(512 * 1024 * 1024));
            defer self.a.free(data);
            doc = try project.decode(self.a, data);
            errdefer doc.deinit();
            saved = try history_file.read(self.a, arena.allocator(), data);
        } else {
            doc = try ipv.load(self.a, self.io, path);
            errdefer doc.deinit();
            if (std.ascii.endsWithIgnoreCase(path, ".ipv")) {
                // o histórico é um extra: se não der pra ler, o desenho abre igual
                const a = arena.allocator();
                if (std.Io.Dir.cwd().readFileAlloc(self.io, path, a, .limited(512 << 20))) |data| {
                    saved.past = timelapse.parse(a, data) catch &.{};
                } else |_| {}
            }
        }
        const copy = self.a.dupe(u8, path) catch |err| {
            doc.deinit();
            return err;
        };
        defer self.a.free(copy);
        try self.adopt(doc, copy);
        self.past = saved.past;
        self.past_arena = arena;
        // traços salvos entram como antigos: valem pro vídeo e pro .ipv, sem desfazer
        if (self.history.old_traces.appendSlice(self.a, saved.traces)) |_| {
            self.a.free(saved.traces);
            saved.traces = &.{};
        } else |_| {}
        // projeto .ipvp antigo não é regravado: o próximo salvar cria um .ptv
        if (own and !std.ascii.endsWithIgnoreCase(copy, ".ipvp")) self.project_path = self.a.dupe(u8, copy) catch null;
    }

    pub fn newCanvas(self: *Editor, w: u32, h: u32, animation: bool) !void {
        var doc = ipv.Document{ .canvas_width = w, .canvas_height = h, .allocator = self.a, .frame_count = 1, .is_animation = animation };
        errdefer doc.deinit();
        for ([_]u8{ 255, 0 }) |fill| {
            if (animation and fill == 255) continue;
            var l = try self.blank(w, h);
            @memset(l.pixels, fill);
            doc.layers.append(self.a, l) catch |err| {
                l.deinit(self.a);
                return err;
            };
        }
        try self.adopt(doc, null);
    }

    fn blank(self: *Editor, w: u32, h: u32) !Layer {
        const pixels = try self.a.alloc(u8, @as(usize, w) * h * 4);
        @memset(pixels, 0);
        return .{ .pixels = pixels };
    }

    pub fn layer(self: *Editor) *Layer {
        return &self.doc.?.layers.items[self.active];
    }

    pub fn invalidate(self: *Editor) void {
        const d = self.doc orelse return;
        self.dirty = .full(d.canvas_width, d.canvas_height);
    }

    fn touch(self: *Editor, r: Rect) void {
        self.dirty = Rect.join(self.dirty, r);
    }

    /// Compara com o "antes" e guarda no desfazer só o que mudou.
    fn commit(self: *Editor, index: usize, before: []const u8, chain: bool) void {
        const d = &self.doc.?;
        const now = d.layers.items[index].pixels;
        const w: usize = d.canvas_width;
        var box: ?Rect = null;
        for (0..d.canvas_height) |y| {
            const row_now = now[y * w * 4 ..][0 .. w * 4];
            const row_old = before[y * w * 4 ..][0 .. w * 4];
            if (std.mem.eql(u8, row_now, row_old)) continue;
            var x0: usize = 0;
            while (std.mem.eql(u8, row_now[x0 * 4 ..][0..4], row_old[x0 * 4 ..][0..4])) x0 += 1;
            var x1 = w;
            while (std.mem.eql(u8, row_now[(x1 - 1) * 4 ..][0..4], row_old[(x1 - 1) * 4 ..][0..4])) x1 -= 1;
            box = Rect.join(box, .{ .x0 = @intCast(x0), .y0 = @intCast(y), .x1 = @intCast(x1), .y1 = @intCast(y + 1) });
        }
        const r = box orelse return;
        const change = command.capture(self.a, index, r, before, d.canvas_width) catch return self.say("Sem memória pro desfazer", .{});
        self.history.push(self.a, change, chain) catch return self.say("Sem memória pro desfazer", .{});
        self.unsaved = true;
        self.touch(r);
    }

    fn dupeActive(self: *Editor) ?[]u8 {
        return self.a.dupe(u8, self.layer().pixels) catch {
            self.say("Sem memória", .{});
            return null;
        };
    }

    /// Camada vetorial não aceita pintura direta (seria apagada ao redesenhar).
    fn paintable(self: *Editor) bool {
        if (self.doc == null) return false;
        if (self.doc.?.shown(self.layer().*) == 0) {
            self.say("A camada está escondida", .{});
            return false;
        }
        if (self.layer().shapes.items.len > 0) {
            self.say("Camada vetorial: use Rasterizar na janela de camadas", .{});
            return false;
        }
        return true;
    }

    pub fn undo(self: *Editor, redo: bool) void {
        self.finish();
        const d = &(self.doc orelse return);
        _ = d;
        const at = if (redo) self.history.redo(self.a, &self.doc.?) else self.history.undo(self.a, &self.doc.?);
        const i = at orelse return;
        self.playing = false;
        self.active = @min(i, self.doc.?.layers.items.len - 1);
        self.unsaved = true;
        self.invalidate();
    }

    // ------------------------------------------------------------- ferramentas

    pub fn setTool(self: *Editor, tool: Tool) void {
        if (tool != self.tool) self.finish();
        self.tool = tool;
        self.playing = false;
        if (tool == .transform) self.beginTransform();
        if (tool == .filter) self.previewFilter();
    }

    /// Termina o que estiver pela metade (antes de salvar, desfazer, trocar de camada...).
    pub fn finish(self: *Editor) void {
        if (self.doc == null) return;
        if (self.drag != .none) self.release();
        if (self.floating != null) self.applyTransform();
        self.cancelFilter();
        if (self.text_at != null) self.commitText();
        if (self.points.items.len > 0) self.finishPath();
    }

    fn dropDrag(self: *Editor) void {
        switch (self.drag) {
            .paint => |*p| {
                p.stroke.deinit(self.a);
                if (p.trace) |*t| t.deinit(self.a);
            },
            .point => |*p| p.saved.deinit(self.a),
            else => {},
        }
        self.drag = .none;
    }

    fn settings(self: *Editor) *paint.Settings {
        return switch (self.tool) {
            .eraser => &self.opts.eraser,
            .smudge => &self.opts.smudge,
            .blur => &self.opts.blur,
            .special => &self.opts.special,
            else => &self.opts.brush,
        };
    }

    pub fn brushSettings(self: *Editor) ?*paint.Settings {
        return switch (self.tool) {
            .brush, .eraser, .smudge, .blur, .special => self.settings(),
            else => null,
        };
    }

    /// Botão apertado em cima da tela. `p` em pixels da tela; `tol` = quantos
    /// pixels da tela valem como "perto" de um ponto.
    pub fn press(self: *Editor, p_in: Point, right: bool, shift: bool, alt: bool, tol: f32) void {
        if (self.doc == null or self.drag != .none) return;
        self.playing = false;
        const combine: select.Combine = if (shift) .add else if (alt) .subtract else self.opts.combine;
        var tool = self.tool;
        const raw = p_in;
        const p = if (self.snaps()) self.gridSnap(raw) else raw;
        if (right and (tool == .brush or tool == .special)) tool = .eraser;
        switch (tool) {
            .brush, .eraser, .special, .smudge, .blur => {
                if (!self.paintable()) return;
                const d = self.doc.?;
                const mode: paint.Mode = switch (tool) {
                    .eraser => .erase,
                    .smudge => .smudge,
                    .blur => .blur,
                    else => .paint,
                };
                const set = switch (tool) {
                    .eraser => self.opts.eraser,
                    .smudge => self.opts.smudge,
                    .blur => self.opts.blur,
                    .special => self.opts.special,
                    else => self.opts.brush,
                };
                var stroke = paint.Stroke.begin(self.a, self.layer().pixels, d.canvas_width, d.canvas_height, set, self.color, mode, self.opts.ruler, self.selection, p) catch return;
                stroke.pressure = self.pressure;
                stroke.pressed = self.pressure;
                // só tinta vai pro timelapse; borracha, borrar e desfocar ficam de fora
                var trace: ?Trace = null;
                if (mode == .paint) {
                    trace = .{ .color = self.color[0..3].*, .size = set.size };
                    trace.?.add(self.a, p) catch {};
                }
                self.drag = .{ .paint = .{ .stroke = stroke, .smooth = p, .target = p, .trace = trace, .width_sum = stroke.sizeFor(self.pressure), .width_count = 1 } };
                if (self.drag.paint.stroke.to(self.a, self.layer().pixels, p)) |r| self.touch(r);
            },
            .wand => self.magicWand(p, combine),
            .lasso => {
                if (self.opts.lasso_polygon) {
                    const pts = self.points.items;
                    if (pts.len > 2 and std.math.hypot(p[0] - pts[0][0], p[1] - pts[0][1]) <= tol) return self.finishPath();
                } else {
                    self.points.clearRetainingCapacity();
                    self.drag = .lasso;
                }
                self.points.append(self.a, p) catch {};
            },
            .area => self.drag = .{ .shape = .{ .a = p, .b = p } },
            .frame => self.drag = .{ .shape = .{ .a = p, .b = p } },
            .bucket => if (self.opts.bucket == .flat) self.bucketFill(p) else {
                if (self.paintable()) self.drag = .{ .shape = .{ .a = p, .b = p } };
            },
            .vector => self.vectorPress(p, tol),
            .text => {
                if (self.text_at == null) self.text_buf.clearRetainingCapacity();
                self.text_at = p;
                self.previewText();
            },
            .eyedropper => self.pick(p),
            .transform => self.transformPress(p, tol),
            .filter, .canvas => {},
        }
    }

    fn snaps(self: *const Editor) bool {
        if (!self.opts.snap) return false;
        return switch (self.tool) {
            .area, .frame => true,
            .vector => self.opts.vector != .edit,
            .lasso => self.opts.lasso_polygon,
            .bucket => self.opts.bucket != .flat,
            else => false,
        };
    }

    fn gridSnap(self: *const Editor, p: Point) Point {
        const g = @max(2, @round(self.opts.grid_size));
        return .{ @round(p[0] / g) * g, @round(p[1] / g) * g };
    }

    pub fn move(self: *Editor, p_in: Point) void {
        const p = if (self.snaps()) self.gridSnap(p_in) else p_in;
        switch (self.drag) {
            .none => {},
            .paint => |*s| {
                s.target = p;
                // estabilizador: o pincel "persegue" o mouse
                const k = 1 - std.math.clamp(self.opts.stabilizer, 0, 0.95);
                s.smooth = .{ s.smooth[0] + (p[0] - s.smooth[0]) * k, s.smooth[1] + (p[1] - s.smooth[1]) * k };
                if (s.trace) |*t| t.add(self.a, s.smooth) catch {};
                s.stroke.pressure = self.pressure;
                s.width_sum += s.stroke.sizeFor(self.pressure);
                s.width_count += 1;
                if (s.stroke.follow(self.a, self.layer().pixels, s.smooth)) |r| self.touch(r);
            },
            .shape => |*s| {
                s.b = p;
                if (self.tool == .vector) self.previewShape(s.a, p);
            },
            .lasso => self.points.append(self.a, p) catch {},
            .move => |*m| {
                if (self.floating) |*f| {
                    if (m.corner) |i| {
                        if (f.mesh) |*mesh| {
                            mesh[i] = p;
                        } else if (self.opts.distort) {
                            f.corners[i] = p;
                        } else {
                            const o = f.center();
                            const before = std.math.hypot(m.last[0] - o[0], m.last[1] - o[1]);
                            const after = std.math.hypot(p[0] - o[0], p[1] - o[1]);
                            if (before > 1 and after > 1) f.scaleRotate(after / before, 0);
                        }
                    } else if (m.rotate) {
                        const o = f.center();
                        f.scaleRotate(1, std.math.atan2(p[1] - o[1], p[0] - o[0]) - std.math.atan2(m.last[1] - o[1], m.last[0] - o[0]));
                    } else f.translate(.{ p[0] - m.last[0], p[1] - m.last[1] });
                    m.last = p;
                    self.renderFloating();
                }
            },
            .point => |*m| {
                self.layer().shapes.items[m.shape].pts[m.index] = p;
                self.redrawVector();
            },
        }
    }

    pub fn release(self: *Editor) void {
        if (self.doc == null) return;
        var drag = self.drag;
        self.drag = .none;
        switch (drag) {
            .none => {},
            .paint => |*s| {
                // alcança o ponto final antes de fechar o traço
                if (s.stroke.follow(self.a, self.layer().pixels, s.target)) |r| self.touch(r);
                if (s.stroke.finish(self.a, self.layer().pixels)) |r| self.touch(r);
                if (s.trace) |*t| t.add(self.a, s.target) catch {};
                if (s.stroke.bounds != null) {
                    self.commit(self.active, s.stroke.before, false);
                    // o timelapse guarda uma espessura só por traço: vai a média
                    if (s.trace) |*t| t.size *= s.width_sum / s.width_count;
                    if (s.trace) |t| {
                        self.history.attach(self.a, t);
                        s.trace = null;
                    }
                }
                if (s.trace) |*t| t.deinit(self.a);
                s.stroke.deinit(self.a);
            },
            .shape => |s| self.finishShape(s.a, s.b),
            .lasso => self.finishPath(),
            .move => {},
            .point => |m| {
                self.history.push(self.a, .{ .shapes = .{ .layer = self.active, .saved = m.saved } }, false) catch {};
                self.unsaved = true;
            },
        }
    }

    fn finishShape(self: *Editor, a: Point, b: Point) void {
        switch (self.tool) {
            .area => {
                const mask = self.newMask() orelse return;
                defer self.a.free(mask);
                const d = self.doc.?;
                if (std.math.hypot(b[0] - a[0], b[1] - a[1]) < 2) return self.deselect();
                if (self.opts.area == .rect) select.rectangle(mask, d.canvas_width, d.canvas_height, a, b) else select.ellipse(mask, d.canvas_width, d.canvas_height, a, b);
                self.setSelection(mask, self.opts.combine);
            },
            .frame => self.cutFrame(a, b),
            .bucket => self.gradient(a, b),
            .vector => {
                self.has_preview = false;
                self.invalidate();
                if (std.math.hypot(b[0] - a[0], b[1] - a[1]) < 2) return;
                self.addShape(self.dragShape(a, b));
            },
            else => {},
        }
    }

    /// Fecha o laço, ou a curva vetorial.
    pub fn finishPath(self: *Editor) void {
        defer self.points.clearRetainingCapacity();
        const d = self.doc orelse return;
        if (self.tool == .lasso) {
            if (self.points.items.len < 3) return;
            const mask = self.newMask() orelse return;
            defer self.a.free(mask);
            select.polygon(self.a, mask, d.canvas_width, d.canvas_height, self.points.items) catch return;
            self.setSelection(mask, self.opts.combine);
        } else if (self.tool == .vector) {
            self.has_preview = false;
            self.invalidate();
            if (self.points.items.len < 2) return;
            var s = self.newShape(if (self.opts.vector == .polyline) .polyline else .curve);
            for (self.points.items) |p| s.add(p);
            self.addShape(s);
        }
    }

    // ----------------------------------------------------------------- seleção

    fn newMask(self: *Editor) ?[]u8 {
        const d = self.doc orelse return null;
        const m = self.a.alloc(u8, @as(usize, d.canvas_width) * d.canvas_height) catch return null;
        @memset(m, 0);
        return m;
    }

    fn setSelection(self: *Editor, mask: []const u8, mode: select.Combine) void {
        if (self.selection.len == 0) {
            if (mode == .subtract) return;
            self.selection = self.a.dupe(u8, mask) catch return;
        } else select.combine(self.selection, mask, mode);
        const d = self.doc.?;
        if (select.bounds(self.selection, d.canvas_width, d.canvas_height) == null) self.deselect();
        self.invalidate();
    }

    pub fn deselect(self: *Editor) void {
        self.a.free(self.selection);
        self.selection = &.{};
        self.points.clearRetainingCapacity();
        self.invalidate();
    }

    pub fn selectAll(self: *Editor) void {
        const mask = self.newMask() orelse return;
        defer self.a.free(mask);
        @memset(mask, 255);
        self.setSelection(mask, .replace);
    }

    pub fn invertSelection(self: *Editor) void {
        if (self.selection.len == 0) return self.selectAll();
        for (self.selection) |*v| v.* = 255 - v.*;
        const d = self.doc.?;
        if (select.bounds(self.selection, d.canvas_width, d.canvas_height) == null) self.deselect();
        self.invalidate();
    }

    pub fn deletePixels(self: *Editor) void {
        if (!self.paintable()) return;
        const before = self.dupeActive() orelse return;
        defer self.a.free(before);
        const px = self.layer().pixels;
        for (0..px.len / 4) |i| {
            const m: u32 = if (self.selection.len == 0) 255 else self.selection[i];
            px[i * 4 + 3] = @intCast(@as(u32, px[i * 4 + 3]) * (255 - m) / 255);
        }
        self.commit(self.active, before, false);
    }

    /// Imagem de referência: camada ativa ou tudo que está visível.
    fn reference(self: *Editor) ?[]u8 {
        const d = self.doc.?;
        const out = self.a.dupe(u8, self.layer().pixels) catch return null;
        if (self.opts.all_layers) {
            const list = self.a.alloc(canvas.Source, d.layers.items.len * 2) catch return out;
            defer self.a.free(list);
            canvas.compose(out, d.canvas_width, .full(d.canvas_width, d.canvas_height), .{ .checker = false }, self.sources(list, false));
        }
        return out;
    }

    fn inCanvas(self: *Editor, p: Point) ?[2]u32 {
        const d = self.doc.?;
        if (!(p[0] >= 0 and p[1] >= 0 and p[0] < @as(f32, @floatFromInt(d.canvas_width)) and p[1] < @as(f32, @floatFromInt(d.canvas_height)))) return null;
        return .{ @intFromFloat(p[0]), @intFromFloat(p[1]) };
    }

    fn floodAt(self: *Editor, p: Point) ?[]u8 {
        const at = self.inCanvas(p) orelse return null;
        const d = self.doc.?;
        const ref = self.reference() orelse return null;
        defer self.a.free(ref);
        const mask = self.newMask() orelse return null;
        const tol: i32 = @intFromFloat(self.opts.tolerance);
        const gap: u32 = @intFromFloat(@round(self.opts.gap));
        const done = if (gap > 0 and self.opts.contiguous)
            select.floodGap(self.a, mask, ref, d.canvas_width, d.canvas_height, at[0], at[1], tol, gap)
        else
            select.flood(self.a, mask, ref, d.canvas_width, d.canvas_height, at[0], at[1], tol, self.opts.contiguous);
        done catch {
            self.a.free(mask);
            return null;
        };
        return mask;
    }

    fn magicWand(self: *Editor, p: Point, mode: select.Combine) void {
        const mask = self.floodAt(p) orelse return;
        defer self.a.free(mask);
        self.setSelection(mask, mode);
    }

    // ------------------------------------------------------------------- balde

    fn bucketFill(self: *Editor, p: Point) void {
        if (!self.paintable()) return;
        const mask = self.floodAt(p) orelse return;
        defer self.a.free(mask);
        const d = self.doc.?;
        select.grow(self.a, mask, d.canvas_width, d.canvas_height, @intFromFloat(self.opts.grow)) catch {};
        const before = self.dupeActive() orelse return;
        defer self.a.free(before);
        const px = self.layer().pixels;
        for (mask, 0..) |m, i| {
            if (m == 0) continue;
            const s: u32 = if (self.selection.len == 0) 255 else self.selection[i];
            canvas.over(px[i * 4 ..][0..4], self.color, m * s / 255);
        }
        self.commit(self.active, before, false);
    }

    /// Gradiente da cor principal pra cor secundária, na seleção (ou em tudo).
    fn gradient(self: *Editor, a: Point, b: Point) void {
        const dx = b[0] - a[0];
        const dy = b[1] - a[1];
        const len2 = dx * dx + dy * dy;
        if (len2 < 4) return;
        const before = self.dupeActive() orelse return;
        defer self.a.free(before);
        const d = self.doc.?;
        const px = self.layer().pixels;
        for (0..d.canvas_height) |y| {
            for (0..d.canvas_width) |x| {
                const i = y * d.canvas_width + x;
                const s: u32 = if (self.selection.len == 0) 255 else self.selection[i];
                if (s == 0) continue;
                const u = @as(f32, @floatFromInt(x)) + 0.5 - a[0];
                const v = @as(f32, @floatFromInt(y)) + 0.5 - a[1];
                const t = std.math.clamp(if (self.opts.bucket == .radial) @sqrt((u * u + v * v) / len2) else (u * dx + v * dy) / len2, 0, 1);
                var col: [4]u8 = undefined;
                for (0..4) |k| col[k] = paint.byte(@as(f32, @floatFromInt(self.color[k])) * (1 - t) + @as(f32, @floatFromInt(self.color2[k])) * t);
                canvas.over(px[i * 4 ..][0..4], col, s);
            }
        }
        self.commit(self.active, before, false);
    }

    pub fn pick(self: *Editor, p: Point) void {
        const at = self.inCanvas(p) orelse return;
        const d = self.doc.?;
        const i = (@as(usize, at[1]) * d.canvas_width + at[0]) * 4;
        var px: [4]u8 = .{ 255, 255, 255, 255 };
        const list = self.a.alloc(canvas.Source, d.layers.items.len * 2) catch return;
        defer self.a.free(list);
        var base: u32 = 255;
        for (self.sources(list, false)) |s| canvas.layerOn(&px, s, i, &base);
        self.color = .{ px[0], px[1], px[2], 255 };
    }

    // ----------------------------------------------------------- transformação

    fn beginTransform(self: *Editor) void {
        if (self.doc == null or self.floating != null) return;
        const d = self.doc.?;
        if (self.doc.?.shown(self.layer().*) == 0) return self.say("A camada está escondida", .{});
        const alpha = self.newMask() orelse return;
        defer self.a.free(alpha);
        for (alpha, 0..) |*m, i| {
            const s: u8 = if (self.selection.len == 0) 255 else self.selection[i];
            m.* = @min(self.layer().pixels[i * 4 + 3], s);
        }
        const r = select.bounds(alpha, d.canvas_width, d.canvas_height) orelse return self.say("Nada pra transformar nesta camada", .{});
        const vec = self.layer().shapes.items.len > 0;
        self.floating = transform.Floating.begin(self.a, self.layer().pixels, d.canvas_width, r, if (vec) &.{} else self.selection) catch null;
    }

    fn transformPress(self: *Editor, p: Point, tol: f32) void {
        if (self.floating == null) self.beginTransform();
        const f = &(self.floating orelse return);
        var corner: ?usize = null;
        const handles: []const Point = if (f.mesh) |*m| m else &f.corners;
        for (handles, 0..) |q, i| {
            if (std.math.hypot(p[0] - q[0], p[1] - q[1]) <= tol) corner = i;
        }
        const h = self.rotateHandle(tol) orelse p;
        const rotate = f.mesh == null and corner == null and std.math.hypot(p[0] - h[0], p[1] - h[1]) <= tol;
        self.drag = .{ .move = .{ .corner = corner, .rotate = rotate, .last = p } };
    }

    /// Bolinha de girar, um pouco acima do meio da borda de cima.
    pub fn rotateHandle(self: *const Editor, tol: f32) ?Point {
        const f = self.floating orelse return null;
        if (f.mesh != null) return null;
        const top: Point = .{ (f.corners[0][0] + f.corners[1][0]) / 2, (f.corners[0][1] + f.corners[1][1]) / 2 };
        const o = f.center();
        const len = @max(1, std.math.hypot(top[0] - o[0], top[1] - o[1]));
        return .{ top[0] + (top[0] - o[0]) / len * tol * 2.5, top[1] + (top[1] - o[1]) / len * tol * 2.5 };
    }

    /// Liga ou desliga a malha de 16 pontos da transformação.
    pub fn toggleMesh(self: *Editor) void {
        if (self.doc == null) return;
        if (self.floating == null) self.setTool(.transform);
        const f = &(self.floating orelse return);
        if (f.mesh != null) {
            f.mesh = null;
        } else {
            if (self.layer().shapes.items.len > 0) return self.say("Rasterize a camada vetorial pra usar a malha", .{});
            const d = self.doc.?;
            f.meshOn(self.a, @as(usize, d.canvas_width) * d.canvas_height) catch return self.say("Sem memória pra malha", .{});
        }
        self.renderFloating();
    }

    pub fn renameLayer(self: *Editor, index: usize, name: []const u8) void {
        const d = &(self.doc orelse return);
        if (index >= d.layers.items.len) return;
        var renamed = d.layers.items[index];
        renamed.setName(name);
        _ = self.history.run(self.a, d, .{ .name = .{ .layer = index, .saved = renamed.name, .len = renamed.name_len } }, false) catch return;
        self.unsaved = true;
    }

    /// `id` é índice + 1. Como a opacidade da pasta, não entra no desfazer.
    pub fn renameFolder(self: *Editor, id: u16, name: []const u8) void {
        const d = &(self.doc orelse return);
        if (id == 0 or id > d.folders.items.len) return;
        d.folders.items[id - 1].setName(name);
        self.unsaved = true;
    }

    pub fn renderFloating(self: *Editor) void {
        const f = &(self.floating orelse return);
        const d = self.doc.?;
        f.render(self.layer().pixels, d.canvas_width, d.canvas_height);
        self.invalidate();
    }

    pub fn applyTransform(self: *Editor) void {
        var f = self.floating orelse return;
        self.floating = null;
        self.drag = .none;
        defer f.deinit(self.a);
        if (self.layer().shapes.items.len > 0) return self.transformShapes(&f);
        self.commit(self.active, f.before, false);
        // a seleção acompanharia o conteúdo; é mais claro tirar
        if (self.selection.len != 0) self.deselect();
    }

    /// Camada vetorial: move os pontos em vez de esticar pixels.
    fn transformShapes(self: *Editor, f: *transform.Floating) void {
        const d = self.doc.?;
        @memcpy(self.layer().pixels, f.before);
        self.invalidate();
        const x0 = f.origin[0];
        const y0 = f.origin[1];
        const x1 = x0 + @as(f32, @floatFromInt(f.w));
        const y1 = y0 + @as(f32, @floatFromInt(f.h));
        const m = transform.homography(.{ .{ x0, y0 }, .{ x1, y0 }, .{ x1, y1 }, .{ x0, y1 } }, f.corners) orelse return;
        var saved = self.layer().shapes.clone(self.a) catch return;
        const scale = std.math.hypot(f.corners[1][0] - f.corners[0][0], f.corners[1][1] - f.corners[0][1]) / @max(1, x1 - x0);
        const axis = @abs(f.corners[0][1] - f.corners[1][1]) < 0.01 and @abs(f.corners[0][0] - f.corners[3][0]) < 0.01;
        for (self.layer().shapes.items) |*s| {
            if (!axis and (s.kind == .rect or s.kind == .ellipse)) toPolygon(self.a, s) catch {};
            for (s.pts[0..s.n]) |*p| {
                const den = m[6] * p[0] + m[7] * p[1] + 1;
                p.* = .{ (m[0] * p[0] + m[1] * p[1] + m[2]) / den, (m[3] * p[0] + m[4] * p[1] + m[5]) / den };
            }
            s.width = @max(1, s.width * scale);
        }
        vector.render(self.a, self.layer().pixels, d.canvas_width, d.canvas_height, self.layer().shapes.items) catch {};
        self.history.push(self.a, .{ .shapes = .{ .layer = self.active, .saved = saved } }, false) catch saved.deinit(self.a);
        self.commit(self.active, f.before, true);
    }

    fn toPolygon(a: std.mem.Allocator, s: *vector.Shape) !void {
        var line: std.ArrayList(Point) = .empty;
        defer line.deinit(a);
        try s.outline(&line, a);
        const total = line.items.len - 1;
        const count = @min(total, 48);
        s.kind = .poly;
        s.n = 0;
        for (0..count) |i| s.add(line.items[i * total / count]);
    }

    pub fn cancelTransform(self: *Editor) void {
        if (self.floating == null) return;
        const f = &self.floating.?;
        @memcpy(self.layer().pixels, f.before);
        self.dropFloating();
        self.invalidate();
    }

    fn dropFloating(self: *Editor) void {
        if (self.floating) |*f| f.deinit(self.a);
        self.floating = null;
    }

    // ----------------------------------------------------------------- filtros

    pub fn previewFilter(self: *Editor) void {
        if (self.tool != .filter or self.doc == null or !self.paintable()) return;
        if (self.filter_before.len == 0) self.filter_before = self.dupeActive() orelse return;
        const d = self.doc.?;
        filters.apply(self.a, self.opts.filter, self.opts.filter_value, self.opts.filter_params, self.filter_before, self.layer().pixels, d.canvas_width, d.canvas_height, self.selection) catch self.say("Sem memória pro filtro", .{});
        self.invalidate();
    }

    pub fn applyFilter(self: *Editor) void {
        if (self.filter_before.len == 0) return;
        self.commit(self.active, self.filter_before, false);
        self.dropFilter();
        self.tool = .brush;
    }

    pub fn cancelFilter(self: *Editor) void {
        if (self.filter_before.len == 0) return;
        @memcpy(self.layer().pixels, self.filter_before);
        self.dropFilter();
        self.invalidate();
    }

    fn dropFilter(self: *Editor) void {
        self.a.free(self.filter_before);
        self.filter_before = &.{};
    }

    /// Camada de ajuste com o filtro escolhido, acima da atual. O que estiver
    /// selecionado vira a máscara.
    pub fn addAdjustment(self: *Editor) void {
        if (self.doc == null) return;
        const f = self.opts.filter;
        if (!filters.perPixel(f)) return self.say("Esse filtro não funciona como camada de ajuste", .{});
        self.cancelFilter();
        self.finish();
        if (!self.addLayer()) return;
        const l = self.layer();
        l.adjust = .{ .filter = f, .value = self.opts.filter_value, .params = self.opts.filter_params };
        for (0..l.pixels.len / 4) |i| {
            l.pixels[i * 4 ..][0..4].* = .{ 255, 255, 255, if (self.selection.len == 0) 255 else self.selection[i] };
        }
        self.tool = .brush;
        self.invalidate();
        self.say("Camada de ajuste: {s} (a borracha apaga o efeito)", .{filters.name(f)});
    }

    // ------------------------------------------------------------------- vetor

    fn newShape(self: *Editor, kind: vector.Kind) vector.Shape {
        return .{ .kind = kind, .color = self.color, .width = self.opts.vector_width, .filled = self.opts.vector_fill };
    }

    fn redrawVector(self: *Editor) void {
        const d = self.doc.?;
        vector.render(self.a, self.layer().pixels, d.canvas_width, d.canvas_height, self.layer().shapes.items) catch return;
        self.invalidate();
    }

    /// Camada vetorial pronta pra receber formas (cria uma se precisar).
    fn vectorLayer(self: *Editor) bool {
        if (self.layer().shapes.items.len > 0) return true;
        const px = self.layer().pixels;
        var i: usize = 3;
        while (i < px.len) : (i += 4) {
            if (px[i] != 0) return self.addLayer();
        }
        return true;
    }

    fn addShape(self: *Editor, s: vector.Shape) void {
        const chain_from = self.history.undo_list.items.len;
        if (!self.vectorLayer()) return;
        const added = self.history.undo_list.items.len != chain_from;
        var saved = self.layer().shapes.clone(self.a) catch return;
        self.layer().shapes.append(self.a, s) catch return saved.deinit(self.a);
        self.history.push(self.a, .{ .shapes = .{ .layer = self.active, .saved = saved } }, added) catch {};
        self.unsaved = true;
        self.redrawVector();
    }

    fn vectorPress(self: *Editor, p: Point, tol: f32) void {
        switch (self.opts.vector) {
            .edit => {
                for (self.layer().shapes.items, 0..) |*s, i| {
                    for (s.pts[0..s.n], 0..) |q, k| {
                        if (std.math.hypot(p[0] - q[0], p[1] - q[1]) <= tol) {
                            const saved = self.layer().shapes.clone(self.a) catch return;
                            self.drag = .{ .point = .{ .shape = i, .index = k, .saved = saved } };
                            return;
                        }
                    }
                }
            },
            .curve, .polyline => {
                const pts = self.points.items;
                if (pts.len > 1 and std.math.hypot(p[0] - pts[pts.len - 1][0], p[1] - pts[pts.len - 1][1]) <= tol) return self.finishPath();
                if (pts.len >= vector.max_points) return;
                self.points.append(self.a, p) catch return;
                self.previewCurve();
            },
            else => self.drag = .{ .shape = .{ .a = p, .b = p } },
        }
    }

    fn showPreview(self: *Editor, s: vector.Shape) void {
        const d = self.doc.?;
        vector.render(self.a, self.preview, d.canvas_width, d.canvas_height, &.{s}) catch return;
        self.has_preview = true;
        self.invalidate();
    }

    fn dragShape(self: *Editor, a: Point, b: Point) vector.Shape {
        var s = self.newShape(switch (self.opts.vector) {
            .line => .line,
            .rect => .rect,
            .polygon => .poly,
            else => .ellipse,
        });
        if (self.opts.vector == .polygon) {
            vector.regular(&s, a, b, @intFromFloat(@round(self.opts.sides)));
        } else {
            s.add(a);
            s.add(b);
        }
        return s;
    }

    fn previewShape(self: *Editor, a: Point, b: Point) void {
        self.showPreview(self.dragShape(a, b));
    }

    fn previewCurve(self: *Editor) void {
        var s = self.newShape(if (self.opts.vector == .polyline) .polyline else .curve);
        for (self.points.items) |p| s.add(p);
        self.showPreview(s);
    }

    pub fn rasterize(self: *Editor) void {
        self.finish();
        if (self.layer().shapes.items.len == 0) return;
        self.history.push(self.a, .{ .shapes = .{ .layer = self.active, .saved = self.layer().shapes } }, false) catch return;
        self.layer().shapes = .empty;
        self.unsaved = true;
    }

    // ------------------------------------------------------------------- texto

    /// Troca a fonte do texto (e redesenha o que está sendo digitado).
    pub fn setFont(self: *Editor, path: []const u8) bool {
        const f = text.Font.loadFile(self.a, self.io, path) orelse return false;
        if (self.font) |*old| old.deinit(self.a);
        self.font = f;
        if (self.doc != null) self.previewText();
        return true;
    }

    pub fn typeText(self: *Editor, s: []const u8) void {
        if (self.text_at == null or self.text_buf.items.len + s.len > 500) return;
        self.text_buf.appendSlice(self.a, s) catch return;
        self.previewText();
    }

    pub fn backspace(self: *Editor) void {
        // apaga um caractere UTF-8 inteiro
        while (self.text_buf.pop()) |byte| {
            if (byte & 0xC0 != 0x80) break;
        }
        self.previewText();
    }

    pub fn previewText(self: *Editor) void {
        const at = self.text_at orelse return;
        const d = self.doc.?;
        const f = &(self.font orelse return self.say("Sem fonte TTF: ponha uma em assets/font.ttf", .{}));
        const mask = self.newMask() orelse return;
        defer self.a.free(mask);
        _ = f.draw(self.a, mask, d.canvas_width, d.canvas_height, at[0], at[1], self.opts.text_size, self.text_buf.items, self.opts.text_vertical) catch return;
        const around = self.newMask() orelse return;
        defer self.a.free(around);
        const outline = @round(self.opts.text_outline);
        if (outline > 0) select.dilate(mask, around, d.canvas_width, d.canvas_height, outline);
        for (mask, 0..) |m, i| {
            // contorno (2ª cor) por baixo, letra por cima
            var px: [4]u8 = .{ self.color2[0], self.color2[1], self.color2[2], around[i] };
            canvas.over(&px, .{ self.color[0], self.color[1], self.color[2], 255 }, m);
            self.preview[i * 4 ..][0..4].* = px;
        }
        self.has_preview = true;
        self.invalidate();
    }

    pub fn commitText(self: *Editor) void {
        if (self.text_at == null) return;
        const typed = self.text_buf.items.len > 0 and self.has_preview;
        self.text_at = null;
        self.has_preview = false;
        self.text_buf.clearRetainingCapacity();
        self.invalidate();
        if (typed and self.addLayer()) @memcpy(self.layer().pixels, self.preview);
    }

    pub fn cancelText(self: *Editor) void {
        self.text_at = null;
        self.has_preview = false;
        self.text_buf.clearRetainingCapacity();
        self.invalidate();
    }

    // ----------------------------------------------------------------- moldura

    /// Cria (ou refaz) a moldura com um quadro só, dentro da margem.
    pub fn newFrameLayout(self: *Editor) void {
        const d = self.doc orelse return;
        self.finish();
        const m = self.opts.frame_margin;
        const w: f32 = @floatFromInt(d.canvas_width);
        const h: f32 = @floatFromInt(d.canvas_height);
        var s = vector.Shape{ .kind = .panel, .width = self.opts.frame_border, .color = self.color };
        for ([_]Point{ .{ m, m }, .{ w - m, m }, .{ w - m, h - m }, .{ m, h - m } }) |p| s.add(p);
        self.addShape(s);
    }

    fn cutFrame(self: *Editor, a: Point, b: Point) void {
        var has = false;
        for (self.layer().shapes.items) |s| has = has or s.kind == .panel;
        if (!has) return self.say("Primeiro crie a moldura (botão Nova moldura)", .{});
        var saved = self.layer().shapes.clone(self.a) catch return;
        const changed = vector.cutPanels(self.a, &self.layer().shapes, a, b, self.opts.frame_gap) catch false;
        if (!changed) return saved.deinit(self.a);
        self.history.push(self.a, .{ .shapes = .{ .layer = self.active, .saved = saved } }, false) catch {};
        self.unsaved = true;
        self.redrawVector();
    }

    // ---------------------------------------------------------------- material

    pub fn addMaterial(self: *Editor, m: materials.Material) void {
        self.finish();
        if (self.doc == null or !self.addLayer()) return;
        const d = self.doc.?;
        const px = self.layer().pixels;
        const col = if (m == .paper) [4]u8{ 120, 100, 70, 255 } else self.color;
        for (0..d.canvas_height) |y| {
            for (0..d.canvas_width) |x| {
                const i = y * d.canvas_width + x;
                const s: u32 = if (self.selection.len == 0) 255 else self.selection[i];
                const v: u32 = materials.value(m, @intCast(x), @intCast(y), @intFromFloat(self.opts.material_scale), d.canvas_width, d.canvas_height);
                px[i * 4 ..][0..4].* = .{ col[0], col[1], col[2], @intCast(v * s / 255) };
            }
        }
        self.invalidate();
    }

    /// PNG/JPG de materials/ repetido em mosaico.
    pub fn addImage(self: *Editor, path: []const u8) void {
        self.finish();
        if (self.doc == null) return;
        const data = std.Io.Dir.cwd().readFileAlloc(self.io, path, self.a, .limited(64 * 1024 * 1024)) catch return self.say("Não consegui ler o arquivo", .{});
        defer self.a.free(data);
        var w: c_int = 0;
        var h: c_int = 0;
        var n: c_int = 0;
        const img = c.stbi_load_from_memory(data.ptr, @intCast(data.len), &w, &h, &n, 4) orelse return self.say("Imagem inválida", .{});
        defer c.stbi_image_free(img);
        if (!self.addLayer()) return;
        const d = self.doc.?;
        const iw: usize = @intCast(w);
        const ih: usize = @intCast(h);
        const px = self.layer().pixels;
        for (0..d.canvas_height) |y| {
            for (0..d.canvas_width) |x| {
                const i = y * d.canvas_width + x;
                const k = 16 / @max(1, self.opts.material_scale); // 16 = tamanho original
                const tx: usize = @intFromFloat(@as(f32, @floatFromInt(x)) * k);
                const ty: usize = @intFromFloat(@as(f32, @floatFromInt(y)) * k);
                const src = ((ty % ih) * iw + tx % iw) * 4;
                const s: u32 = if (self.selection.len == 0) 255 else self.selection[i];
                px[i * 4 ..][0..4].* = .{ img[src], img[src + 1], img[src + 2], @intCast(img[src + 3] * s / 255) };
            }
        }
        self.invalidate();
    }

    // ----------------------------------------------------------------- camadas

    pub const Range = struct { start: usize, end: usize };

    /// Camadas que o painel mostra: todas, ou só as do quadro atual.
    pub fn shownRange(self: *const Editor) Range {
        const d = self.doc.?;
        const layers = d.layers.items;
        if (!d.is_animation) return .{ .start = 0, .end = layers.len };
        const frame = layers[self.active].frame;
        var start = self.active;
        while (start > 0 and layers[start - 1].frame == frame) start -= 1;
        var end = self.active + 1;
        while (end < layers.len and layers[end].frame == frame) end += 1;
        return .{ .start = start, .end = end };
    }

    fn insert(self: *Editor, index: usize, l: Layer, new_frame: bool, chain: bool) bool {
        const at = self.history.run(self.a, &self.doc.?, .{ .presence = .{ .index = index, .held = l, .new_frame = new_frame } }, chain) catch {
            self.say("Sem memória pra camada", .{});
            return false;
        };
        self.active = at;
        self.unsaved = true;
        self.invalidate();
        return true;
    }

    /// Camada vazia acima da atual, que vira a ativa.
    pub fn addLayer(self: *Editor) bool {
        const d = self.doc.?;
        if (d.layers.items.len >= 512) return false;
        var l = self.blank(d.canvas_width, d.canvas_height) catch return false;
        l.frame = self.layer().frame;
        return self.insert(self.active + 1, l, false, false);
    }

    pub fn duplicateLayer(self: *Editor) void {
        self.finish();
        var l = self.layer().*;
        l.pixels = self.a.dupe(u8, l.pixels) catch return;
        l.shapes = self.layer().shapes.clone(self.a) catch return self.a.free(l.pixels);
        _ = self.insert(self.active + 1, l, false, false);
    }

    pub fn deleteLayer(self: *Editor) void {
        self.finish();
        const r = self.shownRange();
        const d = &self.doc.?;
        const last_of_frame = d.is_animation and r.end - r.start == 1;
        if (d.layers.items.len == 1) return self.say("É a única camada", .{});
        const at = self.history.run(self.a, d, .{ .presence = .{ .index = self.active, .held = null, .new_frame = last_of_frame } }, false) catch return;
        self.active = if (at > 0 and (!d.is_animation or d.layers.items[at - 1].frame == d.layers.items[at].frame)) at - 1 else at;
        self.unsaved = true;
        self.invalidate();
    }

    /// delta = +1 (pra cima) ou -1.
    pub fn moveLayer(self: *Editor, delta: i32) void {
        self.finish();
        const r = self.shownRange();
        const to = @as(i64, @intCast(self.active)) + delta;
        const inside = to >= r.start and to < r.end;
        const d = &self.doc.?;
        const mine = d.layers.items[self.active].folder;
        const other: u16 = if (inside) d.layers.items[@intCast(to)].folder else 0;
        if (!inside and mine == 0) return;
        if (!inside or other != mine) {
            // na beirada de uma pasta a seta entra ou sai dela, sem trocar de lugar
            var a_buf: [ipv.max_depth]u16 = undefined;
            var b_buf: [ipv.max_depth]u16 = undefined;
            const a = d.chain(mine, &a_buf);
            const b = d.chain(other, &b_buf);
            const deeper = b.len > a.len and std.mem.eql(u16, a, b[0..a.len]);
            return self.setFolder(if (deeper) b[a.len] else d.folders.items[mine - 1].parent);
        }
        _ = self.history.run(self.a, &self.doc.?, .{ .swap = .{ .a = self.active, .b = @intCast(to) } }, false) catch return;
        self.active = @intCast(to);
        self.unsaved = true;
        self.invalidate();
    }

    fn setFolder(self: *Editor, folder: u16) void {
        _ = self.history.run(self.a, &self.doc.?, .{ .folder = .{ .layer = self.active, .saved = folder } }, false) catch return;
        self.unsaved = true;
        self.invalidate();
    }

    /// Pasta nova em volta da camada ativa.
    pub fn newFolder(self: *Editor) void {
        if (self.doc == null) return;
        self.finish();
        const d = &self.doc.?;
        const parent = d.layers.items[self.active].folder;
        var buf: [ipv.max_depth]u16 = undefined;
        if (d.chain(parent, &buf).len >= ipv.max_depth - 1 or d.folders.items.len >= 4000) return self.say("Pastas demais", .{});
        d.folders.append(self.a, .{ .parent = parent }) catch return;
        self.setFolder(@intCast(d.folders.items.len));
        self.say("Pasta criada: use Subir/Descer pra pôr outras camadas nela", .{});
    }

    /// Junta a camada ativa na de baixo.
    pub fn mergeDown(self: *Editor) void {
        self.finish();
        const r = self.shownRange();
        if (self.active == r.start) return self.say("Não tem camada embaixo", .{});
        const d = &self.doc.?;
        const top = self.active;
        const low = d.layers.items[top - 1];
        if (low.folder != d.layers.items[top].folder) return self.say("Junte só camadas da mesma pasta", .{});
        if (low.adjust != null) return self.say("A camada de baixo é de ajuste: não dá pra juntar nela", .{});
        var chain = false;
        if (low.shapes.items.len > 0) {
            self.history.push(self.a, .{ .shapes = .{ .layer = top - 1, .saved = low.shapes } }, false) catch return;
            d.layers.items[top - 1].shapes = .empty;
            chain = true;
        }
        const before = self.a.dupe(u8, d.layers.items[top - 1].pixels) catch return;
        defer self.a.free(before);
        const src = d.layers.items[top];
        if (src.visible) {
            const dst = d.layers.items[top - 1].pixels;
            const source = canvas.Source{ .pixels = src.pixels, .opacity = src.opacity, .blend = src.blend, .clip = src.clip, .adjust = src.adjust };
            for (0..dst.len / 4) |i| {
                var base: u32 = before[i * 4 + 3];
                canvas.layerOn(dst[i * 4 ..][0..4], source, i * 4, &base);
            }
        }
        const count = self.history.undo_list.items.len;
        self.commit(top - 1, before, chain);
        chain = chain or self.history.undo_list.items.len != count or count == self.history.max_size;
        const at = self.history.run(self.a, d, .{ .presence = .{ .index = top, .held = null, .new_frame = false } }, chain) catch return;
        _ = at;
        self.active = top - 1;
        self.unsaved = true;
        self.invalidate();
    }

    pub fn selectLayer(self: *Editor, index: usize) void {
        if (index == self.active) return;
        const was = self.tool;
        self.finish();
        const d = self.doc.?;
        const changed = d.layers.items[index].frame != d.layers.items[self.active].frame;
        self.active = @min(index, d.layers.items.len - 1);
        if (was == .transform) self.beginTransform();
        if (was == .filter) self.previewFilter();
        if (d.is_animation and changed) self.invalidate();
    }

    pub fn stepLayer(self: *Editor, delta: i32) void {
        if (self.doc == null) return;
        const r = self.shownRange();
        const n: i64 = @intCast(r.end - r.start);
        const at: i64 = @intCast(self.active - r.start);
        self.selectLayer(r.start + @as(usize, @intCast(@mod(at + delta, n))));
    }

    // ---------------------------------------------------------------- animação

    pub fn stepFrame(self: *Editor, delta: i32) void {
        const d = self.doc orelse return;
        const n: i64 = @intCast(@max(1, d.frame_count));
        const frame: u32 = @intCast(@mod(@as(i64, d.layers.items[self.active].frame) + delta, n));
        var i = d.layers.items.len;
        while (i > 0) {
            i -= 1;
            if (d.layers.items[i].frame == frame) return self.selectLayer(i);
        }
    }

    /// Quadro novo logo depois do atual.
    pub fn addFrame(self: *Editor) void {
        self.finish();
        const d = self.doc orelse return;
        const r = self.shownRange();
        var l = self.blank(d.canvas_width, d.canvas_height) catch return;
        l.frame = self.layer().frame + 1;
        _ = self.insert(r.end, l, true, false);
    }

    fn copyFolder(self: *Editor, id: u16, copies: *std.AutoHashMapUnmanaged(u16, u16)) !u16 {
        if (id == 0) return 0;
        if (copies.get(id)) |new| return new;
        var folder = self.doc.?.folders.items[id - 1];
        folder.parent = try self.copyFolder(folder.parent, copies);
        try self.doc.?.folders.append(self.a, folder);
        const new: u16 = @intCast(self.doc.?.folders.items.len);
        try copies.put(self.a, id, new);
        return new;
    }

    /// Cópia do quadro atual, com todas as camadas, logo depois dele.
    pub fn duplicateFrame(self: *Editor) void {
        self.finish();
        const d = self.doc orelse return;
        if (!d.is_animation) return;
        const r = self.shownRange();
        const count = r.end - r.start;
        // o desfazer precisa caber o quadro inteiro de uma vez
        if (count >= self.history.max_size) return self.say("Quadro com camadas demais pra duplicar", .{});
        const chosen = self.active - r.start;
        const next = self.layer().frame + 1;
        var copies: std.AutoHashMapUnmanaged(u16, u16) = .empty;
        defer copies.deinit(self.a);
        for (0..count) |k| {
            var l = self.doc.?.layers.items[r.start + k];
            l.folder = self.copyFolder(l.folder, &copies) catch break;
            const shapes = l.shapes;
            l.pixels = self.a.dupe(u8, l.pixels) catch break;
            l.shapes = shapes.clone(self.a) catch {
                self.a.free(l.pixels);
                break;
            };
            l.frame = next;
            if (!self.insert(r.end + k, l, k == 0, k > 0)) break;
        }
        self.active = @min(r.end + chosen, self.doc.?.layers.items.len - 1);
        self.invalidate();
    }

    // ------------------------------------------------------------------- áudio

    pub fn importAudio(self: *Editor, path: []const u8) !void {
        if (self.doc == null) return error.NoDocument;
        const data = try std.Io.Dir.cwd().readFileAlloc(self.io, path, self.a, .limited(64 * 1024 * 1024));
        errdefer self.a.free(data);
        const samples = try media.decodeAudio(self.a, self.io, data);
        errdefer self.a.free(samples);
        const name = try self.a.dupe(u8, std.fs.path.basename(path));
        self.removeAudio();
        self.doc.?.audio = .{ .name = name, .data = data };
        self.pcm_cache = samples;
        if (!self.doc.?.is_animation) self.toggleAnimation();
        self.unsaved = true;
    }

    pub fn removeAudio(self: *Editor) void {
        const d = &(self.doc orelse return);
        if (d.audio) |x| {
            self.a.free(x.name);
            self.a.free(x.data);
            d.audio = null;
            self.unsaved = true;
        }
        self.a.free(self.pcm_cache);
        self.pcm_cache = &.{};
    }

    /// PCM da música, ou vazio se não tem (ou não deu pra converter).
    pub fn pcm(self: *Editor) []const u8 {
        const d = self.doc orelse return &.{};
        const sound = d.audio orelse return &.{};
        if (self.pcm_cache.len == 0) {
            self.pcm_cache = media.decodeAudio(self.a, self.io, sound.data) catch {
                self.say("Não consegui tocar o áudio (precisa do ffmpeg)", .{});
                return &.{};
            };
        }
        return self.pcm_cache;
    }

    pub fn toggleAnimation(self: *Editor) void {
        self.finish();
        const d = &(self.doc orelse return);
        _ = d;
        self.doc.?.is_animation = !self.doc.?.is_animation;
        self.playing = false;
        self.invalidate();
    }

    pub fn toggleVisible(self: *Editor, index: usize) void {
        self.finish();
        const l = &self.doc.?.layers.items[index];
        l.visible = !l.visible;
        self.unsaved = true;
        self.invalidate();
    }

    // ------------------------------------------------------- composição/saída

    /// Preenche `buf` (2x o número de camadas) com o que está visível.
    pub fn sources(self: *Editor, buf: []canvas.Source, extras: bool) []canvas.Source {
        const d = self.doc.?;
        const layers = d.layers.items;
        var n: usize = 0;
        const frame = layers[self.active].frame;
        if (extras and d.is_animation and self.onion and !self.playing and frame > 0) {
            for (layers) |l| {
                const shown = self.doc.?.shown(l);
                if (shown == 0 or l.adjust != null or l.frame != frame - 1 or n + 1 >= buf.len) continue;
                buf[n] = .{ .pixels = l.pixels, .opacity = @intCast(@as(u32, shown) * 70 / 255) };
                n += 1;
            }
        }
        for (layers, 0..) |l, i| {
            if (d.is_animation and l.frame != frame) continue;
            const shown = self.doc.?.shown(l);
            if (shown != 0) {
                buf[n] = .{ .pixels = l.pixels, .opacity = shown, .blend = l.blend, .clip = l.clip, .adjust = l.adjust };
                n += 1;
            }
            if (extras and i == self.active and self.has_preview and n < buf.len) {
                buf[n] = .{ .pixels = self.preview };
                n += 1;
            }
        }
        return buf[0..n];
    }

    fn flatten(self: *Editor) ![]u8 {
        const d = self.doc.?;
        const out = try self.a.alloc(u8, self.preview.len);
        errdefer self.a.free(out);
        const list = try self.a.alloc(canvas.Source, d.layers.items.len * 2);
        defer self.a.free(list);
        canvas.compose(out, d.canvas_width, .full(d.canvas_width, d.canvas_height), .{ .checker = false }, self.sources(list, false));
        return out;
    }

    fn stem(self: *const Editor) []const u8 {
        const p = self.path orelse return "desenho";
        return p[0 .. p.len - std.fs.path.extension(p).len];
    }

    /// Cria um arquivo novo sem sobrescrever nada.
    fn writeNew(self: *Editor, buf: []u8, suffix: []const u8, ext: []const u8, data: []const u8) ![]const u8 {
        var n: u32 = 1;
        while (n < 10000) : (n += 1) {
            const name = try std.fmt.bufPrint(buf, "{s}{s}_{d:0>3}.{s}", .{ self.stem(), suffix, n, ext });
            const file = std.Io.Dir.cwd().createFile(self.io, name, .{ .exclusive = true }) catch |err| switch (err) {
                error.PathAlreadyExists => continue,
                else => return err,
            };
            defer file.close(self.io);
            try file.writeStreamingAll(self.io, data);
            return name;
        }
        return error.PathAlreadyExists;
    }

    pub fn exportPng(self: *Editor, only_active: bool) void {
        if (self.doc == null) return;
        self.finish();
        const d = self.doc.?;
        const rgba = if (only_active) self.a.dupe(u8, self.layer().pixels) catch return else self.flatten() catch return;
        defer self.a.free(rgba);
        const data = png.encode(self.a, d.canvas_width, d.canvas_height, rgba) catch return;
        defer self.a.free(data);
        var buf: [1024]u8 = undefined;
        const kind: []const u8 = if (only_active) "_camada" else if (d.is_animation) "_quadro" else "_imagem";
        const name = self.writeNew(&buf, kind, "png", data) catch |err| return self.say("Falha ao exportar: {s}", .{@errorName(err)});
        self.say("Exportado: {s}", .{std.fs.path.basename(name)});
        std.debug.print("Exportado: {s}\n", .{name});
    }

    pub const Format = enum { png, jpg, bmp, webp, psd, gif, mp4, ipv };

    /// Exporta a imagem (ou o quadro atual). GIF e MP4 levam a animação toda.
    pub fn exportAs(self: *Editor, format: Format) void {
        if (self.doc == null) return;
        self.finish();
        self.exportInner(format) catch |err| switch (err) {
            error.NoFfmpeg => self.say("Precisa do ffmpeg instalado", .{}),
            else => self.say("Falha ao exportar: {s}", .{@errorName(err)}),
        };
    }

    fn exportInner(self: *Editor, format: Format) !void {
        const d = self.doc.?;
        var buf: [1024]u8 = undefined;
        const flat = try self.flatten();
        defer self.a.free(flat);
        const suffix: []const u8 = if (d.is_animation and format != .gif and format != .mp4 and format != .psd and format != .ipv) "_quadro" else "";
        const name = switch (format) {
            .png => blk: {
                const data = try png.encode(self.a, d.canvas_width, d.canvas_height, flat);
                defer self.a.free(data);
                break :blk try self.writeNew(&buf, suffix, "png", data);
            },
            .jpg, .bmp => blk: {
                // sem transparência nesses: o fundo vira branco
                onWhite(flat);
                var out: std.Io.Writer.Allocating = .init(self.a);
                defer out.deinit();
                const w: c_int = @intCast(d.canvas_width);
                const h: c_int = @intCast(d.canvas_height);
                const ok = if (format == .jpg)
                    c.stbi_write_jpg_to_func(writeChunk, &out.writer, w, h, 4, flat.ptr, 92)
                else
                    c.stbi_write_bmp_to_func(writeChunk, &out.writer, w, h, 4, flat.ptr);
                if (ok == 0) return error.EncodeFailed;
                break :blk try self.writeNew(&buf, suffix, @tagName(format), out.written());
            },
            .psd => blk: {
                const data = try self.encodePsd(flat);
                defer self.a.free(data);
                break :blk try self.writeNew(&buf, suffix, "psd", data);
            },
            .webp, .gif, .mp4 => try self.exportFfmpeg(&buf, format, suffix),
            .ipv => blk: {
                const data = try self.encodeIpv(flat);
                defer self.a.free(data);
                break :blk try self.writeNew(&buf, suffix, "ipv", data);
            },
        };
        self.say("Exportado: {s}", .{std.fs.path.basename(name)});
        std.debug.print("Exportado: {s}\n", .{name});
    }

    /// Cópia das camadas com os ajustes já aplicados nas de baixo, pros formatos
    /// que não têm camada de ajuste. Liberar com freeLayers.
    fn bakeLayers(self: *Editor) !std.ArrayList(Layer) {
        var list: std.ArrayList(Layer) = .empty;
        errdefer self.freeLayers(&list);
        for (self.doc.?.layers.items) |l| {
            if (l.adjust) |adj| {
                const strength = self.doc.?.shown(l);
                if (strength == 0) continue;
                for (list.items) |*low| {
                    if (low.frame != l.frame) continue;
                    for (0..low.pixels.len / 4) |i| {
                        const p = low.pixels[i * 4 ..][0..3];
                        const k: u32 = @as(u32, l.pixels[i * 4 + 3]) * strength / 255;
                        if (k == 0) continue;
                        const out = filters.pixel(adj.filter, adj.value, adj.params, p.*);
                        for (0..3) |c_| p[c_] = @intCast((@as(u32, out[c_]) * k + @as(u32, p[c_]) * (255 - k)) / 255);
                    }
                }
                continue;
            }
            var own = l;
            own.pixels = try self.a.dupe(u8, l.pixels);
            list.append(self.a, own) catch |err| {
                self.a.free(own.pixels);
                return err;
            };
        }
        return list;
    }

    fn freeLayers(self: *Editor, list: *std.ArrayList(Layer)) void {
        for (list.items) |l| self.a.free(l.pixels);
        list.deinit(self.a);
    }

    fn encodePsd(self: *Editor, flat: []const u8) ![]u8 {
        var list = try self.bakeLayers();
        defer self.freeLayers(&list);
        var copy = self.doc.?;
        const frame = copy.layers.items[self.active].frame;
        copy.layers = list;
        return psd.encode(self.a, copy, flat, frame);
    }

    /// .ipv experimental: sem áudio; camadas vetoriais e de texto viram pixels;
    /// os modos de mistura do editor vão com os códigos do ibisPaint.
    fn encodeIpv(self: *Editor, flat: []u8) ![]u8 {
        var list = try self.bakeLayers();
        defer self.freeLayers(&list);
        var copy = self.doc.?;
        const frame = copy.layers.items[self.active].frame;
        copy.layers = list;
        onWhite(flat);
        const now = std.Io.Timestamp.now(self.io, .real).nanoseconds;
        const traces = try self.history.traces(self.a);
        defer self.a.free(traces);
        return ipv_writer.encode(self.a, copy, flat, .{
            .traces = traces,
            .title = std.fs.path.basename(self.stem()),
            .time = @as(f64, @floatFromInt(now)) / 1e9,
            .seed = @truncate(@as(u96, @bitCast(now))),
            .frame = frame,
        });
    }

    fn onWhite(px: []u8) void {
        var i: usize = 0;
        while (i < px.len) : (i += 4) {
            const al: u32 = px[i + 3];
            for (0..3) |k| px[i + k] = @intCast((@as(u32, px[i + k]) * al + 255 * (255 - al)) / 255);
            px[i + 3] = 255;
        }
    }

    /// Grava PNG(s) temporários e deixa o ffmpeg converter.
    fn exportFfmpeg(self: *Editor, buf: []u8, format: Format, suffix: []const u8) ![]const u8 {
        const d = self.doc.?;
        const cwd = std.Io.Dir.cwd();
        var dir_buf: [128]u8 = undefined;
        var n: u32 = 0;
        const dir = while (n < 1000) : (n += 1) {
            const name = try std.fmt.bufPrint(&dir_buf, "/tmp/ipv_export_{d}", .{n});
            cwd.createDir(self.io, name, .default_dir) catch |err| switch (err) {
                error.PathAlreadyExists => continue,
                else => return err,
            };
            break name;
        } else return error.PathAlreadyExists;
        defer cwd.deleteTree(self.io, dir) catch {};

        const keep = self.active;
        defer self.active = keep;
        const animated = format != .webp and d.is_animation;
        const frames: u32 = if (animated) d.frame_count else 1;
        var f: u32 = 0;
        while (f < frames) : (f += 1) {
            if (animated) {
                for (d.layers.items, 0..) |l, i| {
                    if (l.frame == f) self.active = i;
                }
            }
            const flat = try self.flatten();
            defer self.a.free(flat);
            if (format == .mp4) onWhite(flat);
            const data = try png.encode(self.a, d.canvas_width, d.canvas_height, flat);
            defer self.a.free(data);
            var name_buf: [160]u8 = undefined;
            try cwd.writeFile(self.io, .{ .sub_path = try std.fmt.bufPrint(&name_buf, "{s}/{d:0>5}.png", .{ dir, f + 1 }), .data = data });
        }

        var in_buf: [160]u8 = undefined;
        const input = try std.fmt.bufPrint(&in_buf, "{s}/%05d.png", .{dir});
        var fps_buf: [16]u8 = undefined;
        const fps = try std.fmt.bufPrint(&fps_buf, "{d}", .{d.fps});
        const ext = @tagName(format);
        // reserva um nome que não exista
        const name = try self.writeNew(buf, suffix, ext, "");
        errdefer cwd.deleteFile(self.io, name) catch {};
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(self.a);
        try argv.appendSlice(self.a, &.{ "ffmpeg", "-v", "error", "-nostdin", "-y", "-framerate", fps, "-i", input });
        var sound_buf: [160]u8 = undefined;
        var long_buf: [32]u8 = undefined;
        if (format == .mp4 and animated) {
            if (d.audio) |x| {
                const sound = try std.fmt.bufPrint(&sound_buf, "{s}/som", .{dir});
                const source = self.pcm();
                if (source.len == 0) return error.FfmpegFailed;
                const track = try audio.mix(self.a, source, x, audio.byteAt(d.frame_count, d.fps));
                defer self.a.free(track);
                try cwd.writeFile(self.io, .{ .sub_path = sound, .data = track });
                // o vídeo tem o tamanho da animação; o que sobrar da música é cortado
                const long = try std.fmt.bufPrint(&long_buf, "{d:.3}", .{@as(f64, @floatFromInt(frames)) / @as(f64, @floatFromInt(d.fps))});
                try argv.appendSlice(self.a, &.{ "-f", "s16le", "-ar", "44100", "-ac", "2", "-i", sound, "-map", "0:v", "-map", "1:a:0", "-c:a", "aac", "-t", long });
            }
        }
        switch (format) {
            .mp4 => try argv.appendSlice(self.a, &.{ "-vf", "scale=trunc(iw/2)*2:trunc(ih/2)*2", "-pix_fmt", "yuv420p" }),
            .gif => try argv.appendSlice(self.a, &.{ "-vf", "split[a][b];[a]palettegen[p];[b][p]paletteuse", "-loop", "0" }),
            else => try argv.appendSlice(self.a, &.{ "-lossless", "1" }),
        }
        try argv.append(self.a, name);
        try media.ffmpeg(self.a, self.io, argv.items);
        return name;
    }

    pub fn exportTimelapse(self: *Editor) void {
        if (self.doc == null) return;
        self.finish();
        self.timelapseInner() catch |err| switch (err) {
            error.NoFfmpeg => self.say("Precisa do ffmpeg instalado", .{}),
            error.NoHistory => self.say("Sem histórico: abra um .ipv com timelapse ou desenhe algo", .{}),
            else => self.say("Falha no timelapse: {s}", .{@errorName(err)}),
        };
    }

    /// MP4 de 15 s (mais 2 s parado no fim), com o lado maior até 1080.
    fn timelapseInner(self: *Editor) !void {
        const d = self.doc.?;
        if (d.is_animation) return self.say("Timelapse só de desenho, não de animação", .{});
        var arena: std.heap.ArenaAllocator = .init(self.a);
        defer arena.deinit();
        const a = arena.allocator();
        const cwd = std.Io.Dir.cwd();

        const traces = try self.history.traces(a);
        const steps = try timelapse.fromTraces(a, self.past, traces);
        if (steps.len == 0) return error.NoHistory;

        const flat = try self.flatten();
        defer self.a.free(flat);
        onWhite(flat);
        const long: f32 = @floatFromInt(@max(d.canvas_width, d.canvas_height));
        const scale = @min(1, 1080 / long);
        const w: u32 = @max(1, @as(u32, @intFromFloat(@as(f32, @floatFromInt(d.canvas_width)) * scale)));
        const h: u32 = @max(1, @as(u32, @intFromFloat(@as(f32, @floatFromInt(d.canvas_height)) * scale)));
        const small = try a.alloc(u8, @as(usize, w) * h * 4);
        for (0..h) |y| {
            const y0 = y * d.canvas_height / h;
            const y1 = @max(y0 + 1, (y + 1) * d.canvas_height / h);
            for (0..w) |x| {
                const x0 = x * d.canvas_width / w;
                const x1 = @max(x0 + 1, (x + 1) * d.canvas_width / w);
                var sum: [4]u32 = @splat(0);
                for (y0..y1) |sy| {
                    for (x0..x1) |sx| {
                        for (&sum, flat[(sy * d.canvas_width + sx) * 4 ..][0..4]) |*s, v| s.* += v;
                    }
                }
                const count: u32 = @intCast((y1 - y0) * (x1 - x0));
                for (small[(y * w + x) * 4 ..][0..4], sum) |*out, s| out.* = @intCast(s / count);
            }
        }
        var player = try timelapse.Player.init(a, small, w, h, scale, steps);

        var dir_buf: [128]u8 = undefined;
        var n: u32 = 0;
        const dir = while (n < 1000) : (n += 1) {
            const name = try std.fmt.bufPrint(&dir_buf, "/tmp/ipv_timelapse_{d}", .{n});
            cwd.createDir(self.io, name, .default_dir) catch |err| switch (err) {
                error.PathAlreadyExists => continue,
                else => return err,
            };
            break name;
        } else return error.PathAlreadyExists;
        defer cwd.deleteTree(self.io, dir) catch {};

        const drawing = 450; // 15 s a 30 quadros
        const ending = 15;
        const hold = 45;
        var name_buf: [160]u8 = undefined;
        var last: []u8 = &.{};
        defer self.a.free(last);
        for (0..drawing + ending + hold) |f| {
            if (f < drawing) {
                try player.advance(a, @as(f64, @floatFromInt(f + 1)) / drawing);
            } else if (f < drawing + ending) {
                player.settle(@as(f32, @floatFromInt(f - drawing + 1)) / ending);
            }
            // nos quadros parados o PNG é o mesmo
            if (f < drawing + ending) {
                self.a.free(last);
                last = &.{};
                last = try png.encode(self.a, w, h, player.frame);
            }
            try cwd.writeFile(self.io, .{ .sub_path = try std.fmt.bufPrint(&name_buf, "{s}/{d:0>5}.png", .{ dir, f + 1 }), .data = last });
        }

        var in_buf: [160]u8 = undefined;
        const input = try std.fmt.bufPrint(&in_buf, "{s}/%05d.png", .{dir});
        var out_buf: [1024]u8 = undefined;
        const name = try self.writeNew(&out_buf, "_timelapse", "mp4", "");
        errdefer cwd.deleteFile(self.io, name) catch {};
        try media.ffmpeg(self.a, self.io, &.{ "ffmpeg", "-v", "error", "-nostdin", "-y", "-framerate", "30", "-i", input, "-vf", "scale=trunc(iw/2)*2:trunc(ih/2)*2", "-pix_fmt", "yuv420p", name });
        self.say("Exportado: {s}", .{std.fs.path.basename(name)});
        std.debug.print("Exportado: {s}\n", .{name});
    }

    /// Vídeo ou GIF vira uma animação nova.
    pub fn importVideo(self: *Editor, path: []const u8, fps: u32) !void {
        const doc = try media.importVideo(self.a, self.io, path, fps);
        const copy = self.a.dupe(u8, path) catch |err| {
            var d = doc;
            d.deinit();
            return err;
        };
        defer self.a.free(copy);
        try self.adopt(doc, copy);
        self.unsaved = true;
    }

    /// Foto como camada nova, centralizada e encaixada na tela. Sem nada
    /// aberto, a tela nasce do tamanho dela.
    pub fn importPhoto(self: *Editor, path: []const u8) !void {
        const data = try std.Io.Dir.cwd().readFileAlloc(self.io, path, self.a, .limited(64 * 1024 * 1024));
        defer self.a.free(data);
        var w: c_int = 0;
        var h: c_int = 0;
        var n: c_int = 0;
        const img = c.stbi_load_from_memory(data.ptr, @intCast(data.len), &w, &h, &n, 4) orelse return error.InvalidPng;
        defer c.stbi_image_free(img);
        const iw: u32 = @intCast(w);
        const ih: u32 = @intCast(h);
        if (self.doc == null) {
            if (iw > 8192 or ih > 8192) return error.FileTooLarge;
            try self.newCanvas(iw, ih, false);
        } else self.finish();
        if (!self.addLayer()) return;
        const d = self.doc.?;
        const scale = @min(1, @min(@as(f32, @floatFromInt(d.canvas_width)) / @as(f32, @floatFromInt(iw)), @as(f32, @floatFromInt(d.canvas_height)) / @as(f32, @floatFromInt(ih))));
        const ox = (@as(f32, @floatFromInt(d.canvas_width)) - @as(f32, @floatFromInt(iw)) * scale) / 2;
        const oy = (@as(f32, @floatFromInt(d.canvas_height)) - @as(f32, @floatFromInt(ih)) * scale) / 2;
        const px = self.layer().pixels;
        for (0..d.canvas_height) |y| {
            for (0..d.canvas_width) |x| {
                const sx = (@as(f32, @floatFromInt(x)) + 0.5 - ox) / scale;
                const sy = (@as(f32, @floatFromInt(y)) + 0.5 - oy) / scale;
                if (sx < 0 or sy < 0 or sx >= @as(f32, @floatFromInt(iw)) or sy >= @as(f32, @floatFromInt(ih))) continue;
                const at = (@as(usize, @intFromFloat(sy)) * iw + @as(usize, @intFromFloat(sx))) * 4;
                px[y * d.canvas_width * 4 + x * 4 ..][0..4].* = img[at..][0..4].*;
            }
        }
        self.invalidate();
    }

    /// O arquivo .ptv inteiro: o desenho e, no fim, o histórico do timelapse.
    pub fn projectData(self: *Editor) ![]u8 {
        const plain = try project.encode(self.a, self.doc.?);
        defer self.a.free(plain);
        const traces = try self.history.traces(self.a);
        defer self.a.free(traces);
        return history_file.append(self.a, plain, self.past, traces);
    }

    /// Salva o projeto com camadas (.ptv).
    pub fn saveProject(self: *Editor) void {
        if (self.doc == null) return;
        self.finish();
        const data = self.projectData() catch return self.say("Sem memória pra salvar", .{});
        defer self.a.free(data);
        var buf: [1024]u8 = undefined;
        if (self.project_path) |p| {
            // grava num temporário e troca, pra não perder o anterior se falhar
            const tmp = std.fmt.bufPrint(&buf, "{s}.tmp", .{p}) catch return;
            std.Io.Dir.cwd().writeFile(self.io, .{ .sub_path = tmp, .data = data }) catch return self.say("Falha ao salvar", .{});
            std.Io.Dir.cwd().rename(tmp, std.Io.Dir.cwd(), p, self.io) catch return self.say("Falha ao salvar", .{});
            self.say("Projeto salvo: {s}", .{std.fs.path.basename(p)});
        } else {
            const name = self.writeNew(&buf, "", "ptv", data) catch |err| return self.say("Falha ao salvar: {s}", .{@errorName(err)});
            self.project_path = self.a.dupe(u8, name) catch null;
            self.say("Projeto salvo: {s}", .{std.fs.path.basename(name)});
        }
        self.unsaved = false;
    }

    /// Recompõe o que mudou. Devolve a área, pra atualizar a textura.
    pub fn compose(self: *Editor, out: []u8) ?Rect {
        const r = self.dirty orelse return null;
        const d = self.doc orelse return null;
        const list = self.a.alloc(canvas.Source, d.layers.items.len * 2 + 1) catch return null;
        defer self.a.free(list);
        canvas.compose(out, d.canvas_width, r, .{ .selection = if (self.playing) &.{} else self.selection }, self.sources(list, true));
        self.dirty = null;
        return r;
    }
};
