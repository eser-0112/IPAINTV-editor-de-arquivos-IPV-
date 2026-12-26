// SPDX-License-Identifier: AGPL-3.0-only
const std = @import("std");
const ipv = @import("ipv_reader.zig");
const c = @import("c");
const rm = @import("renderer.zig");
const ui_mod = @import("ui.zig");
const ed = @import("editor.zig");
const canvas = @import("canvas.zig");
const paint = @import("paint.zig");
const filters = @import("filters.zig");
const materials = @import("materials.zig");
const media = @import("media.zig");
const library = @import("library.zig");
const text = @import("text.zig");
const sound = @import("sound.zig");
const brush_import = @import("brush_import.zig");

const Box = ui_mod.Box;
const Color = ui_mod.Color;
const Ui = ui_mod.Ui;
const Editor = ed.Editor;

const top_h: f32 = 58;
const bottom_h: f32 = 66;
const strip_h: f32 = 64;
const track_h: f32 = 40;
const cell_w: f32 = 52;
const cells_x: f32 = 156;
const strip_right: f32 = 516;

const TrackDrag = struct { part: enum { move, head, tail }, x: f32, offset: i32, head: u32, tail: u32 };
const props_w: f32 = 210;
const layers_w: f32 = 270;

const Popup = enum { none, tools, color, view, select, stabilizer, ruler, material, files, create, exporting };

const palette = [_][3]u8{
    .{ 20, 20, 20 },    .{ 255, 255, 255 }, .{ 128, 128, 128 }, .{ 220, 50, 47 },   .{ 245, 140, 30 },  .{ 250, 215, 50 },
    .{ 60, 170, 80 },   .{ 40, 120, 220 },  .{ 140, 80, 200 },  .{ 235, 120, 170 }, .{ 130, 85, 50 },   .{ 245, 200, 165 },
    .{ 255, 224, 210 }, .{ 190, 40, 90 },   .{ 30, 160, 170 },  .{ 20, 40, 90 },    .{ 190, 220, 120 }, .{ 200, 200, 210 },
};

const Preset = struct { name: []const u8, w: u32, h: u32 };
const presets = [_]Preset{
    .{ .name = "Ilustração 1000 x 1400", .w = 1000, .h = 1400 },
    .{ .name = "Quadrado 1080 x 1080", .w = 1080, .h = 1080 },
    .{ .name = "Tela 1920 x 1080", .w = 1920, .h = 1080 },
    .{ .name = "Impressão A5 300 dpi", .w = 1748, .h = 2480 },
    .{ .name = "Impressão A4 300 dpi", .w = 2480, .h = 3508 },
    .{ .name = "Pequeno 640 x 640", .w = 640, .h = 640 },
};

const Naming = enum { none, folder, rename, layer, group };
/// Pra que o gerenciador de arquivos foi aberto.
const Pick = enum { open, texture, audio, brush, tip };

const Field = struct {
    buf: [8]u8 = undefined,
    len: usize = 0,
    fn of(comptime s: []const u8) Field {
        var f = Field{ .len = s.len };
        @memcpy(f.buf[0..s.len], s);
        return f;
    }
    fn str(self: *const Field) []const u8 {
        return self.buf[0..self.len];
    }
    fn value(self: *const Field) f32 {
        return std.fmt.parseFloat(f32, self.str()) catch 0;
    }
    fn type_(self: *Field, s: []const u8) void {
        for (s) |ch| {
            const d = if (ch == ',') '.' else ch;
            if ((d >= '0' and d <= '9' or d == '.') and self.len < self.buf.len) {
                self.buf[self.len] = d;
                self.len += 1;
            }
        }
    }
};

const Press = struct { p: [2]f32, right: bool, shift: bool, alt: bool };

const App = struct {
    a: std.mem.Allocator,
    io: std.Io,
    r: rm.Renderer,
    ui: Ui = undefined,
    ed: Editor,
    buf: []u8 = &.{},
    popup: Popup = .none,
    show_layers: bool = false,
    show_props: bool = true,
    fullscreen: bool = false,
    grid: bool = false,
    picking: ?usize = null, // 0 = centro da régua, 1..3 = pontos de fuga
    purpose: Pick = .open,
    player: sound.Player = .{},
    // tamanho personalizado: largura, altura, DPI
    fields: [3]Field = .{ .of("2000"), .of("2000"), .of("300") },
    focus: ?usize = null,
    fresh: bool = false, // o próximo dígito troca o que estava no campo
    cm: bool = false,
    home: ?[]const u8 = null,
    fonts: std.ArrayList([]u8) = .empty,
    font_at: ?usize = null,
    textures: std.ArrayList(library.Item) = .empty,
    curve_drag: ?usize = null,
    painting: bool = false,
    pending_press: ?Press = null,
    pen_active: bool = false, // o último sinal veio da caneta (e não do mouse)
    pen_eraser: bool = false, // a caneta encostou com a ponta de trás
    panning: bool = false,
    running: bool = true,
    hsv: [3]f32 = .{ 0, 0, 0.08 },
    brushes: std.ArrayList(brush_import.Brush) = .empty,
    brush_dir: []const u8 = "pinceis",
    active_brush: ?usize = null, // pincel importado em uso
    normal_brush: paint.Settings = .{}, // o pincel comum, pra voltar depois
    brush_page: usize = 0,
    picked_folder: u16 = 0,
    folder_of: usize = 0,
    shown_active: usize = std.math.maxInt(usize),
    track_drag: ?TrackDrag = null,
    scroll_layers: usize = 0,
    // arquivos
    dir: []u8,
    items: std.ArrayList(library.Item) = .empty,
    selected: ?usize = null,
    scroll: usize = 0,
    cut: ?[]u8 = null,
    naming: Naming = .none,
    naming_at: usize = 0, // camada ou pasta que está sendo renomeada
    name_buf: std.ArrayList(u8) = .empty,
    video_fps: f32 = 12,
    anim_new: bool = false,
    title_buf: [512]u8 = undefined,
    title_len: usize = 0,

    fn deinit(self: *App) void {
        self.player.deinit();
        for (self.fonts.items) |p| self.a.free(p);
        self.fonts.deinit(self.a);
        brush_import.deinit(self.a, &self.brushes);
        library.free(self.a, &self.textures);
        self.textures.deinit(self.a);
        self.ed.deinit();
        library.free(self.a, &self.items);
        self.items.deinit(self.a);
        self.name_buf.deinit(self.a);
        if (self.cut) |p| self.a.free(p);
        self.a.free(self.dir);
        self.a.free(self.buf);
        self.r.deinit();
    }

    // ------------------------------------------------------------- documento

    fn confirmDiscard(self: *App) bool {
        self.ed.finish();
        if (!self.ed.unsaved) return true;
        const buttons = [_]c.SDL_MessageBoxButtonData{
            .{ .flags = c.SDL_MESSAGEBOX_BUTTON_ESCAPEKEY_DEFAULT, .buttonID = 0, .text = "Cancelar" },
            .{ .flags = 0, .buttonID = 1, .text = "Descartar" },
        };
        var box = std.mem.zeroes(c.SDL_MessageBoxData);
        box.flags = c.SDL_MESSAGEBOX_WARNING;
        box.title = "IPAINTV";
        box.message = "Projeto nao salvo (Ctrl+P salva). Descartar?";
        box.numbuttons = buttons.len;
        box.buttons = &buttons;
        var choice: c_int = 0;
        if (!c.SDL_ShowMessageBox(&box, &choice)) return false;
        return choice == 1;
    }

    fn workArea(self: *App) Box {
        const ws = self.r.windowSize();
        if (self.fullscreen) return .{ .x = 0, .y = 0, .w = ws.w, .h = ws.h };
        const left: f32 = if (self.show_props) props_w else 0;
        const right: f32 = if (self.show_layers) layers_w else 0;
        const bottom = bottom_h + self.stripHeight();
        return .{ .x = left, .y = top_h, .w = ws.w - left - right, .h = ws.h - top_h - bottom };
    }

    fn fit(self: *App) void {
        self.r.fit(self.workArea());
    }

    /// Chamado depois que o documento muda de tamanho ou é trocado.
    fn newDocument(self: *App) !void {
        const d = self.ed.doc orelse return;
        try self.r.resizeCanvas(@intCast(d.canvas_width), @intCast(d.canvas_height));
        const size = @as(usize, d.canvas_width) * d.canvas_height * 4;
        const buf = try self.a.alloc(u8, size);
        self.a.free(self.buf);
        self.buf = buf;
        self.ed.invalidate();
        self.ed.setTool(.brush);
        self.scroll_layers = 0;
        self.popup = .none;
        self.fit();
    }

    fn fail(self: *App, err: anyerror) void {
        switch (err) {
            error.NoFfmpeg => self.ed.say("Precisa do ffmpeg instalado", .{}),
            else => self.ed.say("Erro: {s}", .{@errorName(err)}),
        }
    }

    fn openPath(self: *App, path: []const u8) void {
        if (media.isAudio(path)) {
            if (self.ed.doc == null) return self.ed.say("Abra ou crie uma animação antes do áudio", .{});
            self.ed.playing = false;
            self.player.stop();
            self.ed.importAudio(path) catch |err| return self.fail(err);
            self.popup = .none;
            self.fit();
            self.ed.say("Áudio adicionado: aperte Tocar", .{});
            return;
        }
        if (self.purpose == .texture and media.isImage(path) and self.ed.doc != null) {
            const to = library.importTexture(self.a, self.io, path) catch |err| return self.fail(err);
            defer self.a.free(to);
            self.ed.addImage(to);
            self.popup = .none;
            return;
        }
        if (media.isImage(path) and self.popup == .files and self.purpose == .tip) return self.importTip(path);
        if (media.isImage(path) and self.importBrush(path)) return;
        if (media.isImage(path)) {
            const had = self.ed.doc != null;
            self.ed.importPhoto(path) catch |err| return self.fail(err);
            if (!had) self.newDocument() catch |err| self.fail(err);
            self.popup = .none;
            return;
        }
        if (!self.confirmDiscard()) return;
        if (media.isVideo(path)) {
            self.ed.importVideo(path, @intFromFloat(@round(self.video_fps))) catch |err| return self.fail(err);
        } else self.ed.open(path) catch |err| return self.fail(err);
        self.newDocument() catch |err| return self.fail(err);
        const d = self.ed.doc.?;
        self.ed.say("{d}x{d}, {s}, {d} camada(s), {d} quadro(s)", .{ d.canvas_width, d.canvas_height, if (d.is_animation) "animação" else "desenho", d.layers.items.len, d.frame_count });
    }

    /// Se a imagem for um print de QR de pincel, guarda e já seleciona.
    fn importBrush(self: *App, path: []const u8) bool {
        const got = brush_import.importImage(self.a, self.io, self.brush_dir, path, &self.brushes) catch |err| {
            if (self.purpose != .brush or self.popup != .files) return false;
            self.fail(err);
            return true;
        };
        if (got.count == 0) {
            if (self.purpose != .brush or self.popup != .files) return false;
            self.ed.say("Nenhum QR de pincel nessa imagem", .{});
            return true;
        }
        self.useBrush(got.first);
        self.brush_page = got.first; // a lista abre onde ele está
        if (self.ed.doc != null) self.popup = .none;
        self.ed.say("{d} pincel(éis) importado(s)", .{got.count});
        return true;
    }

    fn importTip(self: *App, path: []const u8) void {
        const i = brush_import.setTip(self.a, self.io, self.brush_dir, path, &self.brushes, self.active_brush) catch |err| {
            if (err == error.EmptyTip) return self.ed.say("Essa imagem está em branco", .{});
            return self.fail(err);
        };
        if (self.active_brush == null) {
            self.useBrush(i);
            self.brush_page = i;
        } else {
            const set = self.brushes.items[i].set;
            self.ed.opts.brush.mask = set.mask;
            self.ed.opts.brush.mask_side = set.mask_side;
        }
        if (self.ed.doc != null) self.popup = .none;
        self.ed.say("Ponta trocada pela imagem", .{});
    }

    fn removeTip(self: *App) void {
        const i = self.active_brush orelse return;
        self.trashBrushFile(i, ".img");
        brush_import.dropTip(self.a, &self.brushes.items[i]);
        self.ed.opts.brush.mask = &.{};
        self.ed.opts.brush.mask_side = 0;
    }

    fn trashBrushFile(self: *App, i: usize, ext: []const u8) void {
        var buf: [48]u8 = undefined;
        const file = std.fmt.bufPrint(&buf, "{s}{s}", .{ self.brushes.items[i].id, ext }) catch return;
        library.remove(self.a, self.io, self.brush_dir, file) catch {}; // pode não existir
    }

    fn useBrush(self: *App, i: usize) void {
        if (self.active_brush == null) self.normal_brush = self.ed.opts.brush;
        self.active_brush = i;
        self.ed.opts.brush = self.brushes.items[i].set;
        if (self.ed.doc != null) self.ed.setTool(.brush) else self.ed.tool = .brush;
        self.show_props = true;
    }

    fn useNormalBrush(self: *App) void {
        if (self.active_brush == null) return;
        self.active_brush = null;
        self.ed.opts.brush = self.normal_brush;
    }

    fn removeBrush(self: *App) void {
        const i = self.active_brush orelse return;
        for ([_][]const u8{ ".ipbz", ".img", ".name", ".tip" }) |ext| self.trashBrushFile(i, ext);
        self.useNormalBrush(); // antes de soltar a memória da ponta
        var gone = self.brushes.orderedRemove(i);
        brush_import.dropTip(self.a, &gone);
        self.ed.say("Pincel movido pra {s} na pasta dos pincéis", .{library.trash});
    }

    fn stepTip(self: *App, delta: i32) void {
        const i = self.active_brush orelse return;
        const n: i32 = @intCast(std.enums.values(paint.Tip).len);
        const tip: paint.Tip = @enumFromInt(@mod(@as(i32, @intFromEnum(self.ed.opts.brush.tip)) + delta, n));
        self.ed.opts.brush.tip = tip;
        self.brushes.items[i].set.tip = tip;
        brush_import.saveTip(self.io, self.brush_dir, &self.brushes.items[i]) catch |err| self.fail(err);
    }

    /// O que a força da caneta muda neste pincel.
    fn pressureButtons(self: *App, set: *paint.Settings, y: f32) void {
        const u = &self.ui;
        u.label("Pressão muda:", 14, y + 2, ui_mod.muted);
        const half_w: f32 = (props_w - 28 - 4) / 2;
        if (u.button(.{ .x = 14, .y = y + 22, .w = half_w, .h = 26 }, "Tamanho", set.pressure_size)) set.pressure_size = !set.pressure_size;
        if (u.button(.{ .x = 18 + half_w, .y = y + 22, .w = half_w, .h = 26 }, "Opacidade", set.pressure_opacity)) set.pressure_opacity = !set.pressure_opacity;
    }

    /// Controles do pincel importado em uso: ponta e os números que vieram no QR.
    fn brushProps(self: *App, set: *paint.Settings, y0: f32) f32 {
        const u = &self.ui;
        const w: f32 = props_w - 28;
        var y = y0;
        if (set.mask.len > 0) {
            u.label("Ponta: imagem", 14, y + 6, ui_mod.ink);
            const own = self.active_brush != null and !self.brushes.items[self.active_brush.?].qr;
            if (!own and u.button(.{ .x = 14 + w - 62, .y = y, .w = 62, .h = 28 }, "Tirar", false)) self.removeTip();
        } else {
            if (u.button(.{ .x = 14, .y = y, .w = 30, .h = 28 }, "<", false)) self.stepTip(-1);
            u.label(paint.tipName(set.tip), 56, y + 6, ui_mod.ink);
            if (u.button(.{ .x = 14 + w - 30, .y = y, .w = 30, .h = 28 }, ">", false)) self.stepTip(1);
        }
        y += 36;
        _ = u.sliderBar(1, .{ .x = 14, .y = y, .w = w, .h = 36 }, "Tamanho", &set.size, 1, if (set.size > 200) 1000 else 200);
        y += 44;
        _ = u.sliderBar(2, .{ .x = 14, .y = y, .w = w, .h = 36 }, "Opacidade", &set.opacity, 0.02, 1);
        y += 44;
        _ = u.sliderBar(3, .{ .x = 14, .y = y, .w = w, .h = 36 }, "Dureza", &set.hardness, 0, 1);
        y += 44;
        _ = u.sliderBar(29, .{ .x = 14, .y = y, .w = w, .h = 36 }, "Fluxo", &set.flow, 0.01, 1);
        y += 44;
        _ = u.sliderBar(30, .{ .x = 14, .y = y, .w = w, .h = 36 }, "Espaçamento", &set.spacing, 0.01, 2);
        y += 44;
        if (u.button(.{ .x = 14, .y = y, .w = w, .h = 28 }, "Sem sobrepor", set.no_overlap)) set.no_overlap = !set.no_overlap;
        y += 32;
        self.pressureButtons(set, y);
        return y + 56;
    }

    /// "Meus pincéis": a lista dos importados, paginada pro espaço que sobrar.
    fn brushList(self: *App, y0: f32, bottom: f32) void {
        const u = &self.ui;
        const w: f32 = props_w - 28;
        var y = y0;
        u.label("Meus pincéis", 14, y, ui_mod.muted);
        y += 22;
        if (self.active_brush != null) {
            if (u.button(.{ .x = 14, .y = y, .w = 89, .h = 26 }, "Normal", false)) self.useNormalBrush();
            if (u.button(.{ .x = 107, .y = y, .w = 89, .h = 26 }, "Remover", false)) self.removeBrush();
            y += 30;
        }
        const total = self.brushes.items.len;
        const room = bottom - y - 94; // dois botões + setas
        const rows: usize = @max(1, @as(usize, @intFromFloat(@max(0, room) / 28)));
        const pages = @max(1, (total + rows - 1) / rows);
        var page = @min(self.brush_page / rows, pages - 1);
        const from = page * rows;
        for (from..@min(from + rows, total)) |i| {
            var cut = self.brushes.items[i].name();
            while (cut.len > 0 and self.r.textWidth(cut, false) > w - 12) cut = cut[0 .. cut.len - 1];
            if (u.button(.{ .x = 14, .y = y, .w = w, .h = 25 }, cut, self.active_brush == i)) self.useBrush(i);
            y += 28;
        }
        if (pages > 1) {
            if (u.button(.{ .x = 14, .y = y, .w = 30, .h = 25 }, "<", false)) page = (page + pages - 1) % pages;
            var buf: [32]u8 = undefined;
            u.label(std.fmt.bufPrint(&buf, "{d}/{d}", .{ page + 1, pages }) catch "", 86, y + 4, ui_mod.muted);
            if (u.button(.{ .x = 14 + w - 30, .y = y, .w = 30, .h = 25 }, ">", false)) page = (page + 1) % pages;
            y += 28;
            self.brush_page = page * rows;
        }
        if (u.button(.{ .x = 14, .y = y + 2, .w = w, .h = 28 }, "Importar QR de pincel...", false)) {
            self.openFiles();
            self.purpose = .brush;
        }
        const label = if (self.active_brush != null) "Ponta de imagem..." else "Pincel de imagem...";
        if (u.button(.{ .x = 14, .y = y + 34, .w = w, .h = 28 }, label, false)) {
            self.openFiles();
            self.purpose = .tip;
        }
    }

    fn create(self: *App, w: u32, h: u32) void {
        if (!self.confirmDiscard()) return;
        self.ed.newCanvas(w, h, self.anim_new) catch |err| return self.fail(err);
        self.newDocument() catch |err| self.fail(err);
    }

    fn customSize(self: *const App) ?[2]u32 {
        const dpi = self.fields[2].value();
        if (self.cm and !(dpi >= 1 and dpi <= 2400)) return null;
        const w = ed.sizeToPixels(self.fields[0].value(), self.cm, dpi) orelse return null;
        const h = ed.sizeToPixels(self.fields[1].value(), self.cm, dpi) orelse return null;
        return .{ w, h };
    }

    fn createCustom(self: *App) void {
        const s = self.customSize() orelse return self.ed.say("Tamanho inválido (máximo 8192 px por lado)", .{});
        self.focus = null;
        self.create(s[0], s[1]);
    }

    /// Trocar de unidade converte o que já estava digitado.
    fn setUnit(self: *App, cm: bool) void {
        if (cm == self.cm) return;
        const dpi = self.fields[2].value();
        if (dpi >= 1) for (self.fields[0..2]) |*f| {
            const v = f.value();
            const out = if (cm) v / dpi * 2.54 else @round(v / 2.54 * dpi);
            const s = (if (cm) std.fmt.bufPrint(&f.buf, "{d:.1}", .{out}) else std.fmt.bufPrint(&f.buf, "{d}", .{out})) catch "";
            f.len = s.len;
        };
        self.cm = cm;
    }

    /// Passa pra próxima fonte do sistema (ou anterior).
    fn stepFont(self: *App, delta: i32) void {
        if (self.fonts.items.len == 0) text.listFonts(self.a, self.io, self.home, &self.fonts);
        const n: i64 = @intCast(self.fonts.items.len);
        if (n == 0) return self.ed.say("Nenhuma fonte encontrada", .{});
        var at: i64 = if (self.font_at) |i| @intCast(i) else -delta;
        for (0..@min(self.fonts.items.len, 50)) |_| {
            at = @mod(at + delta, n);
            if (self.ed.setFont(self.fonts.items[@intCast(at)])) {
                self.font_at = @intCast(at);
                return;
            }
        }
    }

    fn rescan(self: *App) void {
        self.selected = null;
        self.scroll = 0;
        library.scan(self.a, self.io, self.dir, &self.items) catch |err| self.fail(err);
    }

    fn setDir(self: *App, path: []u8) void {
        self.a.free(self.dir);
        self.dir = path;
        self.rescan();
    }

    fn goUp(self: *App) void {
        const up = std.mem.eql(u8, self.dir, "..") or std.mem.endsWith(u8, self.dir, "/..");
        const p = if (std.mem.eql(u8, self.dir, "."))
            self.a.dupe(u8, "..")
        else if (up)
            std.fs.path.join(self.a, &.{ self.dir, ".." })
        else
            self.a.dupe(u8, std.fs.path.dirname(self.dir) orelse ".");
        self.setDir(p catch return);
    }

    fn openFiles(self: *App) void {
        self.ed.finish();
        self.ed.playing = false;
        self.popup = .files;
        self.purpose = .open;
        self.naming = .none;
        self.rescan();
    }

    fn selectedPath(self: *App) ?[]u8 {
        const i = self.selected orelse return null;
        return library.join(self.a, self.dir, self.items.items[i].name) catch null;
    }

    fn activate(self: *App) void {
        const i = self.selected orelse return;
        const path = self.selectedPath() orelse return;
        if (self.items.items[i].is_dir) return self.setDir(path);
        defer self.a.free(path);
        self.openPath(path);
    }

    /// Renomeia a camada atual, ou a pasta escolhida no painel.
    fn startRename(self: *App) void {
        const d = self.ed.doc orelse return;
        self.ed.finish();
        const folder = self.picked_folder;
        const old: []const u8 = if (folder > 0) d.folders.items[folder - 1].name[0..d.folders.items[folder - 1].name_len] else d.layers.items[self.ed.active].name[0..d.layers.items[self.ed.active].name_len];
        self.naming = if (folder > 0) .group else .layer;
        self.naming_at = if (folder > 0) folder else self.ed.active;
        self.name_buf.clearRetainingCapacity();
        self.name_buf.appendSlice(self.a, old) catch {};
    }

    /// Há um nome sendo digitado agora?
    fn typingName(self: *const App) bool {
        return switch (self.naming) {
            .none => false,
            .folder, .rename => self.popup == .files,
            .layer, .group => self.popup == .none and self.show_layers,
        };
    }

    fn confirmName(self: *App) void {
        const name = self.name_buf.items;
        switch (self.naming) {
            .none => return,
            .layer => {
                self.ed.renameLayer(self.naming_at, name);
                self.naming = .none;
                return;
            },
            .group => {
                self.ed.renameFolder(@intCast(self.naming_at), name);
                self.naming = .none;
                return;
            },
            .folder => library.newFolder(self.a, self.io, self.dir, name) catch |err| return self.fail(err),
            .rename => {
                const from = self.selectedPath() orelse return;
                defer self.a.free(from);
                library.moveTo(self.a, self.io, from, self.dir, name) catch |err| return self.fail(err);
            },
        }
        self.naming = .none;
        self.rescan();
    }

    // ------------------------------------------------------------- interface

    fn toggle(self: *App, p: Popup) void {
        self.popup = if (self.popup == p) .none else p;
    }

    fn pickTool(self: *App, t: ed.Tool) void {
        self.popup = .none;
        self.ed.setTool(t);
        self.show_props = true;
    }

    fn setColor(self: *App, rgb: [3]u8) void {
        self.ed.color = .{ rgb[0], rgb[1], rgb[2], 255 };
        const h = paint.toHsv(self.ed.color);
        self.hsv = .{ if (h[1] > 0) h[0] else self.hsv[0], h[1], h[2] };
    }

    const tool_list = [_]struct { t: ed.Tool, icon: ui_mod.Icon, name: []const u8 }{
        .{ .t = .brush, .icon = .brush, .name = "Pincel" },
        .{ .t = .eraser, .icon = .eraser, .name = "Borracha" },
        .{ .t = .special, .icon = .special, .name = "Especial" },
        .{ .t = .smudge, .icon = .smudge, .name = "Borrar" },
        .{ .t = .blur, .icon = .blur, .name = "Desfoque" },
        .{ .t = .bucket, .icon = .bucket, .name = "Balde" },
        .{ .t = .lasso, .icon = .lasso, .name = "Laço" },
        .{ .t = .wand, .icon = .wand, .name = "Varinha" },
        .{ .t = .transform, .icon = .transform, .name = "Transformar" },
        .{ .t = .filter, .icon = .filter, .name = "Filtro" },
        .{ .t = .vector, .icon = .vector, .name = "Vetor" },
        .{ .t = .text, .icon = .text, .name = "Texto" },
        .{ .t = .frame, .icon = .frame, .name = "Moldura" },
        .{ .t = .eyedropper, .icon = .eyedropper, .name = "Conta-gotas" },
        .{ .t = .canvas, .icon = .canvas, .name = "Tela" },
    };

    fn toolName(t: ed.Tool) []const u8 {
        for (tool_list) |x| if (x.t == t) return x.name;
        return "Selecionar área";
    }

    fn draw(self: *App) void {
        const u = &self.ui;
        const ws = self.r.windowSize();
        u.newFrame();
        if (self.fullscreen) {
            u.panel(.{ .x = ws.w - 58, .y = 8, .w = 50, .h = 50 });
            if (u.iconButton(.{ .x = ws.w - 56, .y = 10, .w = 46, .h = 46 }, .full, "", true)) self.fullscreen = false;
            return;
        }
        self.drawTop(ws.w);
        if (self.ed.doc != null) {
            if (self.ed.doc.?.is_animation) self.drawStrip(ws.w, ws.h);
            if (self.show_props) self.drawProps(ws.h);
            if (self.show_layers) self.drawLayers(ws.w, ws.h);
        }
        self.drawBottom(ws.w, ws.h);
        self.drawPopup(ws.w, ws.h);
        if (self.ed.msg_len > 0 and self.ed.msg_age < 240) {
            self.ed.msg_age += 1;
            const w = self.r.textWidth(self.ed.message(), false) + 24;
            const at: Box = .{ .x = (ws.w - w) / 2, .y = top_h + 10, .w = w, .h = 30 };
            self.r.fill(at, .{ 0, 0, 0, 200 });
            u.label(self.ed.message(), at.x + 12, at.y + 6, ui_mod.ink);
        }
    }

    fn drawTop(self: *App, w: f32) void {
        const u = &self.ui;
        u.panel(.{ .x = 0, .y = 0, .w = w, .h = top_h });
        const name = if (self.ed.project_path orelse self.ed.path) |p| std.fs.path.basename(p) else "sem título";
        var buf: [160]u8 = undefined;
        u.title("IPAINTV", 14, 8);
        var pen_buf: [32]u8 = undefined;
        const percent: u32 = @intFromFloat(@round(self.ed.pressure * 100));
        u.label(if (self.pen_active) std.fmt.bufPrint(&pen_buf, "Caneta {d}%", .{percent}) catch "" else "Mouse", 130, 12, ui_mod.muted);
        u.label(std.fmt.bufPrint(&buf, "{s}{s}", .{ name[0..@min(name.len, 60)], if (self.ed.unsaved) "  • não salvo" else "" }) catch "", 14, 34, ui_mod.muted);
        const items = [_]struct { p: Popup, icon: ui_mod.Icon, name: []const u8 }{
            .{ .p = .view, .icon = .eye, .name = "Exibir" },
            .{ .p = .select, .icon = .area, .name = "Seleção" },
            .{ .p = .stabilizer, .icon = .stabilizer, .name = "Estabilizar" },
            .{ .p = .ruler, .icon = .ruler, .name = "Régua" },
            .{ .p = .material, .icon = .material, .name = "Material" },
        };
        for (items, 0..) |it, i| {
            const x = w - 8 - @as(f32, @floatFromInt(items.len - i)) * 86;
            const active = self.popup == it.p or (it.p == .ruler and self.ed.opts.ruler.kind != .off);
            if (u.iconButton(.{ .x = x, .y = 3, .w = 82, .h = 52 }, it.icon, it.name, active)) {
                self.toggle(it.p);
                if (self.popup == .material) library.scan(self.a, self.io, "materials", &self.textures) catch {};
            }
        }
    }

    fn drawBottom(self: *App, w: f32, h: f32) void {
        const u = &self.ui;
        u.panel(.{ .x = 0, .y = h - bottom_h, .w = w, .h = bottom_h });
        const bw: f32 = 88;
        var x = (w - bw * 9) / 2;
        const y = h - bottom_h + 4;
        const erasing = self.ed.tool == .eraser;
        if (u.iconButton(.{ .x = x, .y = y, .w = bw - 4, .h = 58 }, if (erasing) .eraser else .brush, if (erasing) "Borracha" else "Pincel", self.ed.tool == .brush or erasing)) self.pickTool(if (self.ed.tool == .brush) .eraser else .brush);
        x += bw;
        var icon: ui_mod.Icon = .tools;
        for (tool_list) |t| if (t.t == self.ed.tool) {
            icon = t.icon;
        };
        if (u.iconButton(.{ .x = x, .y = y, .w = bw - 4, .h = 58 }, icon, "Ferramentas", self.popup == .tools)) self.toggle(.tools);
        x += bw;
        if (u.iconButton(.{ .x = x, .y = y, .w = bw - 4, .h = 58 }, .settings, "Ajustes", self.show_props)) self.show_props = !self.show_props;
        x += bw;
        const swatch: Box = .{ .x = x, .y = y, .w = bw - 4, .h = 58 };
        self.r.fill(.{ .x = x + 27, .y = y + 5, .w = 30, .h = 30 }, self.ed.color);
        self.r.frame(.{ .x = x + 27, .y = y + 5, .w = 30, .h = 30 }, ui_mod.ink);
        u.label("Cor", x + 30, y + 38, ui_mod.muted);
        if (u.clicked(swatch)) self.toggle(.color);
        x += bw;
        if (u.iconButton(.{ .x = x, .y = y, .w = bw - 4, .h = 58 }, .undo, "Desfazer", false)) self.ed.undo(false);
        x += bw;
        if (u.iconButton(.{ .x = x, .y = y, .w = bw - 4, .h = 58 }, .redo, "Refazer", false)) self.ed.undo(true);
        x += bw;
        if (u.iconButton(.{ .x = x, .y = y, .w = bw - 4, .h = 58 }, .full, "Tela cheia", false)) {
            self.popup = .none;
            self.fullscreen = true;
        }
        x += bw;
        if (u.iconButton(.{ .x = x, .y = y, .w = bw - 4, .h = 58 }, .layers, "Camadas", self.show_layers)) self.show_layers = !self.show_layers;
        x += bw;
        if (u.iconButton(.{ .x = x, .y = y, .w = bw - 4, .h = 58 }, .folder, "Arquivos", self.popup == .files)) {
            if (self.popup == .files) self.popup = .none else self.openFiles();
        }
    }

    fn stripHeight(self: *const App) f32 {
        const d = self.ed.doc orelse return 0;
        if (!d.is_animation) return 0;
        return strip_h + if (d.audio != null) track_h else 0;
    }

    /// A música em cima dos quadros, na mesma escala: arrastar o meio desloca,
    /// arrastar as pontas corta.
    fn drawTrack(self: *App, w: f32, y: f32, first: u32, cells: u32) void {
        const u = &self.ui;
        const d = self.ed.doc.?;
        const song = &self.ed.doc.?.audio.?;
        u.panel(.{ .x = 0, .y = y, .w = w, .h = track_h });
        if (u.button(.{ .x = 8, .y = y + 6, .w = 28, .h = 28 }, "-", false)) {
            song.volume -|= 10;
            self.ed.unsaved = true;
        }
        var buf: [32]u8 = undefined;
        u.label(std.fmt.bufPrint(&buf, "vol {d}%", .{song.volume}) catch "", 42, y + 11, ui_mod.ink);
        if (u.button(.{ .x = 116, .y = y + 6, .w = 28, .h = 28 }, "+", false)) {
            song.volume = @min(200, song.volume + 10);
            self.ed.unsaved = true;
        }
        const pcm = self.ed.pcm();
        if (pcm.len == 0) return;
        const total_ms: i64 = @intCast(pcm.len / media.audio_frame * 1000 / media.audio_rate);
        const fps: f32 = @floatFromInt(d.fps);
        const px_ms = cell_w * fps / 1000; // pixels por milissegundo
        const view_ms: f32 = @as(f32, @floatFromInt(first)) * 1000 / fps;
        const shown_w = cell_w * @as(f32, @floatFromInt(cells));
        const used: i64 = @max(0, total_ms - song.head_ms - song.tail_ms);
        const left = cells_x + (@as(f32, @floatFromInt(song.offset_ms)) - view_ms) * px_ms;
        const right = left + @as(f32, @floatFromInt(used)) * px_ms;
        const from = @max(cells_x, left);
        const to = @min(cells_x + shown_w, right);
        const end_x = cells_x + (@as(f32, @floatFromInt(d.frame_count)) * 1000 / fps - view_ms) * px_ms;
        // a onda é desenhada em relação ao ponto mais alto da música
        var top: u32 = 1;
        var j: usize = 0;
        while (j + 2 <= pcm.len) : (j += 256) top = @max(top, @abs(std.mem.readInt(i16, pcm[j..][0..2], .little)));
        var x = from;
        while (x < to) : (x += 2) {
            const ms = (x - left) / px_ms + @as(f32, @floatFromInt(song.head_ms));
            const at: usize = @intFromFloat(@max(0, ms) * media.audio_rate / 1000);
            const step: usize = @intFromFloat(@max(1, 2 / px_ms * media.audio_rate / 1000));
            var peak: u32 = 0;
            var i = at;
            while (i < at + step and i * media.audio_frame + 2 <= pcm.len) : (i += 16) {
                peak = @max(peak, @abs(std.mem.readInt(i16, pcm[i * media.audio_frame ..][0..2], .little)));
            }
            const tall = @max(1, @min(1, @as(f32, @floatFromInt(peak)) / @as(f32, @floatFromInt(top)) * @as(f32, @floatFromInt(song.volume)) / 100) * 30);
            // o que passa do último quadro não toca
            self.r.fill(.{ .x = x, .y = y + 20 - tall / 2, .w = 2, .h = tall }, if (x < end_x) ui_mod.accent else ui_mod.muted);
        }
        if (to > from) self.r.frame(.{ .x = from, .y = y + 3, .w = to - from, .h = track_h - 6 }, ui_mod.ink);
        var time: [48]u8 = undefined;
        u.label(std.fmt.bufPrint(&time, "começa em {d:.2}s", .{@as(f32, @floatFromInt(song.offset_ms)) / 1000}) catch "", w - strip_right + 8, y + 11, ui_mod.ink);
        if (u.button(.{ .x = w - 180, .y = y + 6, .w = 170, .h = 28 }, "Voltar ao início", false)) {
            song.offset_ms = 0;
            song.head_ms = 0;
            song.tail_ms = 0;
            self.ed.unsaved = true;
        }

        const lane: Box = .{ .x = cells_x, .y = y, .w = shown_w, .h = track_h };
        if (u.pressed and u.mx >= from - 6 and u.mx <= to + 6 and lane.has(u.mx, u.my) and u.clicked(lane)) {
            self.track_drag = .{
                .part = if (u.mx < from + 8 and left >= cells_x) .head else if (u.mx > to - 8 and right <= cells_x + shown_w) .tail else .move,
                .x = u.mx,
                .offset = song.offset_ms,
                .head = song.head_ms,
                .tail = song.tail_ms,
            };
        }
        const drag = self.track_drag orelse return;
        if (!u.down) {
            self.track_drag = null;
            return;
        }
        var moved: i64 = @intFromFloat((u.mx - drag.x) / px_ms);
        const room: i64 = @max(0, total_ms - drag.head - drag.tail - 100);
        switch (drag.part) {
            .move => song.offset_ms = @intCast(std.math.clamp(drag.offset + moved, -600_000, 600_000)),
            .head => {
                moved = std.math.clamp(moved, -@as(i64, drag.head), room);
                song.head_ms = @intCast(drag.head + moved);
                song.offset_ms = @intCast(drag.offset + moved);
            },
            .tail => song.tail_ms = @intCast(drag.tail - std.math.clamp(moved, -room, @as(i64, drag.tail))),
        }
        if (moved != 0) self.ed.unsaved = true;
    }

    fn drawStrip(self: *App, w: f32, h: f32) void {
        const u = &self.ui;
        const y = h - bottom_h - strip_h;
        const d = self.ed.doc.?;
        if (d.audio != null) {
            const n: u32 = @intFromFloat(@max(1, (w - cells_x - strip_right) / cell_w));
            const now = d.layers.items[self.ed.active].frame;
            self.drawTrack(w, y - track_h, if (now >= n) now + 1 - n else 0, n);
        }
        u.panel(.{ .x = 0, .y = y, .w = w, .h = strip_h });
        const current = d.layers.items[self.ed.active].frame;
        if (u.button(.{ .x = 8, .y = y + 8, .w = 34, .h = 32 }, "<", false)) self.ed.stepFrame(-1);
        if (u.button(.{ .x = 46, .y = y + 8, .w = 62, .h = 32 }, if (self.ed.playing) "Parar" else "Tocar", self.ed.playing)) {
            self.ed.finish();
            self.ed.playing = !self.ed.playing;
            self.ed.invalidate();
        }
        if (u.button(.{ .x = 112, .y = y + 8, .w = 34, .h = 32 }, ">", false)) self.ed.stepFrame(1);
        var count_buf: [40]u8 = undefined;
        u.label(std.fmt.bufPrint(&count_buf, "Quadro {d}/{d}", .{ current + 1, d.frame_count }) catch "", 12, y + 43, ui_mod.ink);
        const cells: u32 = @intFromFloat(@max(1, (w - cells_x - strip_right) / cell_w));
        const first = if (current >= cells) current + 1 - cells else 0;
        var f = first;
        while (f < d.frame_count and f < first + cells) : (f += 1) {
            const b: Box = .{ .x = 156 + @as(f32, @floatFromInt(f - first)) * 52, .y = y + 8, .w = 48, .h = 48 };
            var top: ?usize = null;
            var parts: [64][]const u8 = undefined;
            var n: usize = 0;
            for (d.layers.items, 0..) |l, i| {
                if (l.frame != f) continue;
                top = i;
                if (d.shown(l) != 0 and l.adjust == null and n < parts.len) {
                    parts[n] = l.pixels;
                    n += 1;
                }
            }
            const i = top orelse continue;
            self.r.thumbnail(parts[0..n], d.canvas_width, d.canvas_height, b);
            var buf: [16]u8 = undefined;
            u.label(std.fmt.bufPrint(&buf, "{d}", .{f + 1}) catch "", b.x + 3, b.y + 28, .{ 30, 30, 30, 255 });
            if (f == current) {
                self.r.frame(b, ui_mod.accent);
                self.r.frame(.{ .x = b.x - 1, .y = b.y - 1, .w = b.w + 2, .h = b.h + 2 }, ui_mod.accent);
            }
            if (u.clicked(b)) self.ed.selectLayer(i);
        }
        var x = w - strip_right + 4;
        if (u.button(.{ .x = x, .y = y + 16, .w = 84, .h = 32 }, "+ Quadro", false)) self.ed.addFrame();
        x += 88;
        if (u.button(.{ .x = x, .y = y + 16, .w = 84, .h = 32 }, "Duplicar", false)) self.ed.duplicateFrame();
        x += 88;
        const has_sound = self.ed.doc.?.audio != null;
        if (u.button(.{ .x = x, .y = y + 16, .w = 84, .h = 32 }, if (has_sound) "Tirar som" else "Som...", has_sound)) {
            if (has_sound) {
                self.player.stop();
                self.ed.removeAudio();
            } else {
                self.openFiles();
                self.purpose = .audio;
            }
        }
        x += 88;
        if (u.button(.{ .x = x, .y = y + 16, .w = 112, .h = 32 }, "Pele de cebola", self.ed.onion)) {
            self.ed.onion = !self.ed.onion;
            self.ed.invalidate();
        }
        x += 116;
        if (u.button(.{ .x = x, .y = y + 16, .w = 28, .h = 32 }, "-", false)) self.ed.doc.?.fps = @max(1, self.ed.doc.?.fps - 1);
        var buf: [16]u8 = undefined;
        u.label(std.fmt.bufPrint(&buf, "{d} fps", .{self.ed.doc.?.fps}) catch "", x + 34, y + 23, ui_mod.ink);
        if (u.button(.{ .x = x + 90, .y = y + 16, .w = 28, .h = 32 }, "+", false)) self.ed.doc.?.fps = @min(60, self.ed.doc.?.fps + 1);
    }

    /// Ajustes da ferramenta atual.
    fn drawProps(self: *App, h: f32) void {
        const u = &self.ui;
        const e = &self.ed;
        const height = h - top_h - bottom_h - self.stripHeight();
        u.panel(.{ .x = 0, .y = top_h, .w = props_w, .h = height });
        u.title(toolName(e.tool), 14, top_h + 8);
        var y: f32 = top_h + 42;
        const x: f32 = 14;
        const w: f32 = props_w - 28;
        const full = struct {
            fn b(yy: f32) Box {
                return .{ .x = 14, .y = yy, .w = props_w - 28, .h = 28 };
            }
        }.b;
        const half = struct {
            fn b(i: usize, yy: f32) Box {
                return .{ .x = 14 + @as(f32, @floatFromInt(i % 2)) * 93, .y = yy + @as(f32, @floatFromInt(i / 2)) * 32, .w = 89, .h = 28 };
            }
        }.b;

        if (e.brushSettings()) |set| {
            if (e.tool == .brush and self.active_brush != null) {
                y = self.brushProps(set, y);
                self.brushList(y, top_h + height - 6);
                return;
            }
            const tips: []const paint.Tip = switch (e.tool) {
                .brush => std.enums.values(paint.Tip), // todas, inclusive corações, estrelas etc.
                .special => &paint.special_tips,
                else => &.{},
            };
            // linhas mais juntas quando são muitas, pra sobrar espaço pros controles
            const row: f32 = if (tips.len > 8) 27 else 32;
            for (tips, 0..) |t, i| {
                var b = half(i, y);
                b.y = y + @as(f32, @floatFromInt(i / 2)) * row;
                b.h = row - 3;
                if (u.button(b, paint.tipName(t), set.tip == t)) set.tip = t;
            }
            y += @as(f32, @floatFromInt((tips.len + 1) / 2)) * row + 6;
            _ = u.sliderBar(1, .{ .x = x, .y = y, .w = w, .h = 36 }, "Tamanho", &set.size, 1, 200);
            y += 48;
            _ = u.sliderBar(2, .{ .x = x, .y = y, .w = w, .h = 36 }, "Opacidade", &set.opacity, 0.02, 1);
            y += 48;
            _ = u.sliderBar(3, .{ .x = x, .y = y, .w = w, .h = 36 }, "Dureza", &set.hardness, 0, 1);
            y += 48;
            if (e.tool == .brush or e.tool == .special) {
                if (u.button(full(y), "Sem sobrepor", set.no_overlap)) set.no_overlap = !set.no_overlap;
                y += 32;
                self.pressureButtons(set, y);
                y += 56;
            }
            if (e.tool == .brush) self.brushList(y, top_h + height - 6);
            return;
        }
        switch (e.tool) {
            .wand, .bucket => {
                if (e.tool == .bucket) {
                    const modes = [_][]const u8{ "Liso", "Degradê", "Radial" };
                    for (modes, 0..) |m, i| {
                        if (u.button(full(y), m, @intFromEnum(e.opts.bucket) == i)) e.opts.bucket = @enumFromInt(i);
                        y += 32;
                    }
                }
                y += 6;
                _ = u.sliderBar(4, .{ .x = x, .y = y, .w = w, .h = 36 }, "Tolerância", &e.opts.tolerance, 0, 255);
                y += 48;
                if (e.tool == .bucket) {
                    _ = u.sliderBar(5, .{ .x = x, .y = y, .w = w, .h = 36 }, "Expandir (px)", &e.opts.grow, 0, 10);
                    y += 48;
                }
                if (e.opts.contiguous) {
                    _ = u.sliderBar(28, .{ .x = x, .y = y, .w = w, .h = 36 }, "Fechar vãos (px)", &e.opts.gap, 0, 12);
                    y += 48;
                }
                if (u.button(full(y), "Só área ligada", e.opts.contiguous)) e.opts.contiguous = !e.opts.contiguous;
                y += 32;
                if (u.button(full(y), "Ver todas as camadas", e.opts.all_layers)) e.opts.all_layers = !e.opts.all_layers;
                y += 32;
                if (e.tool == .wand) self.combineButtons(y);
            },
            .lasso => {
                if (u.button(full(y), "À mão livre", !e.opts.lasso_polygon)) e.opts.lasso_polygon = false;
                y += 32;
                if (u.button(full(y), "Polígono", e.opts.lasso_polygon)) e.opts.lasso_polygon = true;
                y += 32;
                if (e.opts.lasso_polygon and u.button(full(y), "Fechar (Enter)", false)) e.finishPath();
                self.combineButtons(y + 40);
            },
            .area => {
                if (u.button(full(y), "Retângulo", e.opts.area == .rect)) e.opts.area = .rect;
                y += 32;
                if (u.button(full(y), "Elipse", e.opts.area == .ellipse)) e.opts.area = .ellipse;
                self.combineButtons(y + 40);
            },
            .transform => {
                u.label("Arraste para mover, os", x, y, ui_mod.muted);
                u.label("cantos para escalar e a", x, y + 18, ui_mod.muted);
                u.label("bolinha para girar.", x, y + 36, ui_mod.muted);
                y += 64;
                if (u.button(full(y), "Distorcer cantos", e.opts.distort)) e.opts.distort = !e.opts.distort;
                y += 32;
                if (u.button(full(y), "Malha", e.floating != null and e.floating.?.mesh != null)) e.toggleMesh();
                y += 32;
                for ([_]bool{ true, false }) |horizontal| {
                    if (u.button(full(y), if (horizontal) "Virar horizontal" else "Virar vertical", false)) {
                        if (e.floating == null) e.setTool(.transform);
                        if (e.floating) |*f| {
                            f.flip(horizontal);
                            e.renderFloating();
                        }
                    }
                    y += 32;
                }
                if (u.button(full(y + 8), "Aplicar (Enter)", false)) e.applyTransform();
                if (u.button(full(y + 40), "Cancelar (Esc)", false)) e.cancelTransform();
            },
            .filter => {
                for (std.enums.values(filters.Filter), 0..) |f, i| {
                    const b: Box = .{ .x = x + @as(f32, @floatFromInt(i % 2)) * 93, .y = y + @as(f32, @floatFromInt(i / 2)) * 28, .w = 89, .h = 25 };
                    if (u.button(b, filters.name(f), e.opts.filter == f)) {
                        e.opts.filter = f;
                        e.previewFilter();
                    }
                }
                y += 11 * 28 + 6;
                const params = &e.opts.filter_params;
                switch (e.opts.filter) {
                    .levels => {
                        var changed = u.sliderBar(22, .{ .x = x, .y = y, .w = w, .h = 36 }, "Preto", &params.levels[0], 0, 1);
                        y += 42;
                        changed = u.sliderBar(23, .{ .x = x, .y = y, .w = w, .h = 36 }, "Branco", &params.levels[1], 0, 1) or changed;
                        y += 42;
                        changed = u.sliderBar(24, .{ .x = x, .y = y, .w = w, .h = 36 }, "Gama", &params.levels[2], 0.2, 3) or changed;
                        y += 42;
                        if (changed) e.previewFilter();
                    },
                    .curves => {
                        self.drawCurve(.{ .x = x, .y = y, .w = w, .h = 120 });
                        y += 128;
                    },
                    .invert, .grayscale, .sepia => {},
                    else => {
                        if (u.sliderBar(6, .{ .x = x, .y = y, .w = w, .h = 36 }, "Força", &e.opts.filter_value, -1, 1)) e.previewFilter();
                        y += 42;
                    },
                }
                if (u.button(half(0, y), "Aplicar", false)) e.applyFilter();
                if (u.button(half(1, y), "Cancelar", false)) {
                    e.cancelFilter();
                    e.tool = .brush;
                }
                if (filters.perPixel(e.opts.filter) and u.button(full(y + 32), "Camada de ajuste", false)) e.addAdjustment();
            },
            .vector => {
                const modes = [_][]const u8{ "Linha", "Retângulo", "Elipse", "Curva", "Linha poligonal", "Polígono regular", "Editar pontos" };
                for (modes, 0..) |m, i| {
                    if (u.button(full(y), m, @intFromEnum(e.opts.vector) == i)) {
                        e.finishPath();
                        e.opts.vector = @enumFromInt(i);
                    }
                    y += 32;
                }
                y += 6;
                _ = u.sliderBar(7, .{ .x = x, .y = y, .w = w, .h = 36 }, "Espessura", &e.opts.vector_width, 1, 60);
                y += 48;
                if (e.opts.vector == .polygon) {
                    _ = u.sliderBar(25, .{ .x = x, .y = y, .w = w, .h = 36 }, "Lados", &e.opts.sides, 3, 16);
                    y += 48;
                }
                if (u.button(full(y), "Preenchido", e.opts.vector_fill)) e.opts.vector_fill = !e.opts.vector_fill;
                y += 32;
                if (u.button(full(y), "Grade magnética", e.opts.snap)) {
                    e.opts.snap = !e.opts.snap;
                    if (e.opts.snap) self.grid = true;
                }
                y += 32;
                if ((e.opts.vector == .curve or e.opts.vector == .polyline) and u.button(full(y), "Terminar (Enter)", false)) e.finishPath();
            },
            .text => {
                u.label("Clique na tela e digite.", x, y, ui_mod.muted);
                y += 26;
                if (u.sliderBar(8, .{ .x = x, .y = y, .w = w, .h = 36 }, "Tamanho", &e.opts.text_size, 10, 300)) e.previewText();
                y += 48;
                if (u.sliderBar(26, .{ .x = x, .y = y, .w = w, .h = 36 }, "Contorno (2ª cor)", &e.opts.text_outline, 0, 20)) e.previewText();
                y += 50;
                if (u.button(full(y), "Texto vertical", e.opts.text_vertical)) {
                    e.opts.text_vertical = !e.opts.text_vertical;
                    e.previewText();
                }
                y += 36;
                u.label("Fonte", x, y, ui_mod.ink);
                y += 22;
                if (u.button(half(0, y), "< anterior", false)) self.stepFont(-1);
                if (u.button(half(1, y), "próxima >", false)) self.stepFont(1);
                y += 34;
                const font_name = if (self.font_at) |i| std.fs.path.stem(self.fonts.items[i]) else "padrão do sistema";
                u.label(font_name[0..utf8Cut(font_name, 22)], x, y, ui_mod.muted);
                y += 30;
                if (u.button(full(y), "Confirmar (Esc cancela)", false)) e.commitText();
            },
            .frame => {
                _ = u.sliderBar(9, .{ .x = x, .y = y, .w = w, .h = 36 }, "Margem", &e.opts.frame_margin, 0, 120);
                y += 48;
                _ = u.sliderBar(10, .{ .x = x, .y = y, .w = w, .h = 36 }, "Borda", &e.opts.frame_border, 1, 30);
                y += 48;
                _ = u.sliderBar(11, .{ .x = x, .y = y, .w = w, .h = 36 }, "Calha", &e.opts.frame_gap, 4, 60);
                y += 52;
                if (u.button(full(y), "Nova moldura", false)) e.newFrameLayout();
                u.label("Depois arraste por cima", x, y + 40, ui_mod.muted);
                u.label("para cortar os quadros.", x, y + 58, ui_mod.muted);
            },
            .eyedropper => u.label("Clique pra pegar a cor.", x, y, ui_mod.muted),
            .canvas => {
                var deg = self.r.view.angle;
                var zoom = self.r.view.zoom * 100;
                if (u.sliderBar(12, .{ .x = x, .y = y, .w = w, .h = 36 }, "Zoom %", &zoom, 5, 800)) self.r.view.zoom = zoom / 100;
                y += 48;
                if (u.sliderBar(13, .{ .x = x, .y = y, .w = w, .h = 36 }, "Giro (graus)", &deg, -180, 180)) self.r.view.angle = deg;
                y += 52;
                if (u.button(full(y), "Virar a vista", self.r.view.flip)) self.r.view.flip = !self.r.view.flip;
                if (u.button(full(y + 32), "Ajustar à janela (0)", false)) self.fit();
                u.label("Arraste para mover.", x, y + 72, ui_mod.muted);
            },
            else => {},
        }
    }

    /// Gráfico de curvas: três pontos que sobem e descem.
    fn drawCurve(self: *App, b: Box) void {
        const u = &self.ui;
        const e = &self.ed;
        const curve = &e.opts.filter_params.curve;
        self.r.fill(b, ui_mod.raised);
        var last: [2]f32 = .{ b.x, b.y + b.h };
        for (1..41) |i| {
            const t = @as(f32, @floatFromInt(i)) / 40;
            const p: [2]f32 = .{ b.x + t * b.w, b.y + (1 - filters.curveAt(curve.*, t)) * b.h };
            self.r.line(last[0], last[1], p[0], p[1], ui_mod.ink);
            last = p;
        }
        if (u.clicked(b)) self.curve_drag = @intFromFloat(std.math.clamp(@round((u.mx - b.x) / b.w * 4) - 1, 0, 2));
        if (!u.down) self.curve_drag = null;
        if (self.curve_drag) |i| {
            const v = std.math.clamp(1 - (u.my - b.y) / b.h, 0, 1);
            if (v != curve[i]) {
                curve[i] = v;
                e.previewFilter();
            }
        }
        for (curve, 0..) |v, i| self.r.disc(b.x + b.w * @as(f32, @floatFromInt(i + 1)) / 4, b.y + (1 - v) * b.h, 5, ui_mod.accent);
    }

    fn combineButtons(self: *App, y: f32) void {
        const names = [_][]const u8{ "Nova", "Somar", "Tirar" };
        for (names, 0..) |n, i| {
            if (self.ui.button(.{ .x = 14 + @as(f32, @floatFromInt(i)) * 62, .y = y, .w = 58, .h = 28 }, n, @intFromEnum(self.ed.opts.combine) == i)) self.ed.opts.combine = @enumFromInt(i);
        }
    }

    fn drawLayers(self: *App, w: f32, h: f32) void {
        const u = &self.ui;
        const e = &self.ed;
        const height = h - top_h - bottom_h - self.stripHeight();
        const x = w - layers_w;
        u.panel(.{ .x = x, .y = top_h, .w = layers_w, .h = height });
        u.title("Camadas", x + 12, top_h + 8);
        const acts = [_][]const u8{ "+ Nova", "Duplicar", "Excluir", "Subir", "Descer", "Juntar" };
        for (acts, 0..) |name, i| {
            const b: Box = .{ .x = x + 10 + @as(f32, @floatFromInt(i % 3)) * 84, .y = top_h + 40 + @as(f32, @floatFromInt(i / 3)) * 30, .w = 80, .h = 26 };
            if (u.button(b, name, false)) switch (i) {
                0 => {
                    e.finish();
                    _ = e.addLayer();
                },
                1 => e.duplicateLayer(),
                2 => e.deleteLayer(),
                3 => e.moveLayer(1),
                4 => e.moveLayer(-1),
                else => e.mergeDown(),
            };
        }
        if (self.picked_folder > e.doc.?.folders.items.len) self.picked_folder = 0;
        if (self.naming == .layer and self.naming_at != e.active) self.naming = .none;
        if (self.naming == .group and self.naming_at != self.picked_folder) self.naming = .none;
        if (self.naming == .layer or self.naming == .group) {
            const field: Box = .{ .x = x + 10, .y = top_h + 100, .w = 248, .h = 26 };
            self.r.fill(field, ui_mod.raised);
            self.r.frame(field, ui_mod.accent);
            var shown: []const u8 = self.name_buf.items;
            while (shown.len > 0 and (shown[0] & 0xC0 == 0x80 or self.r.textWidth(shown, false) > 226)) shown = shown[1..];
            var text_buf: [256]u8 = undefined;
            u.label(std.fmt.bufPrint(&text_buf, "{s}_", .{shown}) catch "", field.x + 6, field.y + 4, ui_mod.ink);
        } else {
            if (u.button(.{ .x = x + 10, .y = top_h + 100, .w = 150, .h = 26 }, "+ Pasta", false)) e.newFolder();
            if (u.button(.{ .x = x + 164, .y = top_h + 100, .w = 94, .h = 26 }, "Renomear", false)) self.startRename();
        }
        var y = top_h + 136;
        // trocou de camada: o controle volta a ser dela
        if (self.folder_of != e.active) self.picked_folder = 0;
        self.folder_of = e.active;
        if (self.picked_folder > e.doc.?.folders.items.len) self.picked_folder = 0;
        const target: *u8 = if (self.picked_folder > 0) &e.doc.?.folders.items[self.picked_folder - 1].opacity else &e.layer().opacity;
        var op = @as(f32, @floatFromInt(target.*)) / 255;
        if (u.sliderBar(14, .{ .x = x + 14, .y = y, .w = layers_w - 28, .h = 36 }, if (self.picked_folder > 0) "Pasta" else "Opacidade", &op, 0, 1)) {
            target.* = @intFromFloat(@round(op * 255));
            e.unsaved = true;
            e.invalidate();
        }
        y += 42;
        var buf: [64]u8 = undefined;
        if (u.button(.{ .x = x + 10, .y = y, .w = 132, .h = 26 }, std.fmt.bufPrint(&buf, "Modo: {s}", .{blendName(e.layer().blend)}) catch "", false)) {
            e.finish();
            const n = std.enums.values(canvas.Blend).len;
            e.layer().blend = @enumFromInt((@intFromEnum(e.layer().blend) + 1) % n);
            e.unsaved = true;
            e.invalidate();
        }
        if (u.button(.{ .x = x + 146, .y = y, .w = 114, .h = 26 }, "Recorte", e.layer().clip)) {
            e.finish();
            e.layer().clip = !e.layer().clip;
            e.unsaved = true;
            e.invalidate();
        }
        y += 30;
        if (e.layer().adjust) |*adj| {
            u.label(std.fmt.bufPrint(&buf, "Ajuste: {s}", .{filters.name(adj.filter)}) catch "", x + 12, y + 4, ui_mod.ink);
            y += 26;
            switch (adj.filter) {
                .invert, .grayscale, .sepia, .levels, .curves => {},
                else => {
                    if (u.sliderBar(27, .{ .x = x + 14, .y = y, .w = layers_w - 28, .h = 36 }, "Força", &adj.value, -1, 1)) {
                        e.unsaved = true;
                        e.invalidate();
                    }
                    y += 42;
                },
            }
        }
        if (e.layer().shapes.items.len > 0) {
            if (u.button(.{ .x = x + 10, .y = y, .w = 250, .h = 26 }, "Rasterizar (vetor)", false)) e.rasterize();
            y += 30;
        }
        y += 6;
        const d = e.doc.?;
        const range = e.shownRange();
        // de cima pra baixo: cabeçalho da pasta antes do que ela tem
        const Row = struct { folder: u16 = 0, layer: usize = 0, depth: usize };
        var rows: [700]Row = undefined;
        var count: usize = 0;
        var previous: [ipv.max_depth]u16 = undefined;
        var previous_len: usize = 0;
        var active_row: usize = 0;
        var i = range.end;
        while (i > range.start and count + ipv.max_depth + 1 < rows.len) {
            i -= 1;
            var chain_buf: [ipv.max_depth]u16 = undefined;
            const chain = d.chain(d.layers.items[i].folder, &chain_buf);
            var same: usize = 0;
            while (same < chain.len and same < previous_len and chain[same] == previous[same]) same += 1;
            var open = true;
            for (chain, 0..) |id, depth| {
                if (depth >= same and open) {
                    rows[count] = .{ .folder = id, .depth = depth };
                    count += 1;
                }
                open = open and d.folders.items[id - 1].open;
            }
            @memcpy(previous[0..chain.len], chain);
            previous_len = chain.len;
            if (i == e.active) active_row = count -| @intFromBool(!open);
            if (open) {
                rows[count] = .{ .layer = i, .depth = chain.len };
                count += 1;
            }
        }
        const per_page: usize = @intFromFloat(@max(1, (top_h + height - y) / 46));
        if (self.scroll_layers + per_page > count) self.scroll_layers = count -| per_page;
        if (self.shown_active != e.active) {
            if (active_row < self.scroll_layers) self.scroll_layers = active_row;
            if (active_row >= self.scroll_layers + per_page) self.scroll_layers = active_row + 1 - per_page;
            self.shown_active = e.active;
        }
        var row: usize = 0;
        while (row < per_page and self.scroll_layers + row < count) : (row += 1) {
            const item = rows[self.scroll_layers + row];
            const indent = @as(f32, @floatFromInt(@min(item.depth, 5))) * 12;
            const b: Box = .{ .x = x + 8 + indent, .y = y + @as(f32, @floatFromInt(row)) * 46, .w = layers_w - 16 - indent, .h = 44 };
            var num: [24]u8 = undefined;
            if (item.folder > 0) {
                const f = &e.doc.?.folders.items[item.folder - 1];
                self.r.fill(b, if (self.picked_folder == item.folder) ui_mod.accent_dim else ui_mod.bg);
                self.r.frame(b, ui_mod.muted);
                if (u.iconButton(.{ .x = b.x + 2, .y = b.y + 7, .w = 30, .h = 30 }, if (f.visible) .eye else .eye_off, "", false)) {
                    e.finish();
                    f.visible = !f.visible;
                    e.unsaved = true;
                    e.invalidate();
                }
                if (u.button(.{ .x = b.x + 36, .y = b.y + 7, .w = 30, .h = 30 }, if (f.open) "v" else ">", false)) f.open = !f.open;
                const name = if (f.name_len > 0) f.name[0..utf8Cut(f.name[0..f.name_len], 14)] else std.fmt.bufPrint(&num, "Pasta {d}", .{item.folder}) catch "";
                u.label(name, b.x + 74, b.y + 12, ui_mod.ink);
                if (u.clicked(b)) self.picked_folder = item.folder;
                continue;
            }
            const l = d.layers.items[item.layer];
            self.r.fill(b, if (item.layer == e.active) ui_mod.accent_dim else ui_mod.raised);
            if (u.iconButton(.{ .x = b.x + 2, .y = b.y + 7, .w = 30, .h = 30 }, if (l.visible) .eye else .eye_off, "", false)) e.toggleVisible(item.layer);
            self.r.thumbnail(&.{l.pixels}, d.canvas_width, d.canvas_height, .{ .x = b.x + 36, .y = b.y + 2, .w = 40, .h = 40 });
            const title = if (l.name_len > 0) l.name[0..utf8Cut(l.name[0..l.name_len], 14)] else std.fmt.bufPrint(&num, "Camada {d}", .{item.layer - range.start + 1}) catch "";
            u.label(std.fmt.bufPrint(&buf, "{s}{s}{s}", .{ title, if (l.adjust != null) " (ajuste)" else if (l.shapes.items.len > 0) " (vetor)" else "", if (l.clip) " ↳" else "" }) catch "", b.x + 84, b.y + 12, ui_mod.ink);
            if (u.clicked(b)) {
                self.picked_folder = 0;
                e.selectLayer(item.layer);
            }
        }
    }

    fn utf8Cut(s: []const u8, max: usize) usize {
        var n = @min(s.len, max);
        while (n < s.len and n > 0 and s[n] & 0xC0 == 0x80) n -= 1;
        return n;
    }

    fn blendName(b: canvas.Blend) []const u8 {
        return switch (b) {
            .normal => "Normal",
            .multiply => "Multiplicar",
            .screen => "Tela",
            .overlay => "Sobrepor",
            .add => "Adicionar",
            .darken => "Escurecer",
            .lighten => "Clarear",
        };
    }

    fn drawPopup(self: *App, w: f32, h: f32) void {
        const u = &self.ui;
        const e = &self.ed;
        switch (self.popup) {
            .none => {},
            .tools => {
                const box: Box = .{ .x = (w - 500) / 2, .y = h - bottom_h - 330, .w = 500, .h = 324 };
                u.panel(box);
                u.title("Ferramentas", box.x + 16, box.y + 10);
                for (tool_list, 0..) |t, i| {
                    const b: Box = .{ .x = box.x + 10 + @as(f32, @floatFromInt(i % 5)) * 96, .y = box.y + 46 + @as(f32, @floatFromInt(i / 5)) * 90, .w = 92, .h = 82 };
                    if (u.iconButton(b, t.icon, t.name, e.tool == t.t)) {
                        if (e.doc != null) self.pickTool(t.t);
                    }
                }
            },
            .color => self.drawColor(h),
            .view => {
                const x = w - 240;
                u.panel(.{ .x = x, .y = top_h + 4, .w = 232, .h = 292 });
                if (u.button(.{ .x = x + 10, .y = top_h + 14, .w = 212, .h = 30 }, "Grade", self.grid)) self.grid = !self.grid;
                if (u.button(.{ .x = x + 10, .y = top_h + 48, .w = 212, .h = 30 }, "Grade magnética", e.opts.snap)) {
                    e.opts.snap = !e.opts.snap;
                    if (e.opts.snap) self.grid = true;
                }
                _ = u.sliderBar(20, .{ .x = x + 16, .y = top_h + 84, .w = 200, .h = 36 }, "Tamanho da grade", &e.opts.grid_size, 8, 256);
                if (u.button(.{ .x = x + 10, .y = top_h + 128, .w = 212, .h = 30 }, "Virar a vista", self.r.view.flip)) self.r.view.flip = !self.r.view.flip;
                if (u.button(.{ .x = x + 10, .y = top_h + 162, .w = 212, .h = 30 }, "Girar 15 graus", false)) self.r.view.angle = @mod(self.r.view.angle + 15 + 180, 360) - 180;
                if (u.button(.{ .x = x + 10, .y = top_h + 196, .w = 212, .h = 30 }, "Zerar giro e ajustar", false)) self.fit();
                if (u.button(.{ .x = x + 10, .y = top_h + 230, .w = 212, .h = 30 }, "Tamanho real (100%)", false)) self.r.view.zoom = 1;
            },
            .select => {
                const x = w - 326;
                u.panel(.{ .x = x, .y = top_h + 4, .w = 232, .h = 272 });
                const names = [_][]const u8{ "Área (retângulo/elipse)", "Laço à mão livre", "Laço polígono", "Selecionar tudo", "Inverter seleção", "Tirar seleção", "Apagar o que está dentro" };
                for (names, 0..) |n, i| {
                    if (!u.button(.{ .x = x + 10, .y = top_h + 14 + @as(f32, @floatFromInt(i)) * 36, .w = 212, .h = 30 }, n, false) or e.doc == null) continue;
                    self.popup = .none;
                    switch (i) {
                        0 => self.pickTool(.area),
                        1, 2 => {
                            e.points.clearRetainingCapacity();
                            e.opts.lasso_polygon = i == 2;
                            self.pickTool(.lasso);
                        },
                        3 => e.selectAll(),
                        4 => e.invertSelection(),
                        5 => e.deselect(),
                        else => e.deletePixels(),
                    }
                }
            },
            .stabilizer => {
                const x = w - 320;
                u.panel(.{ .x = x, .y = top_h + 4, .w = 250, .h = 76 });
                _ = u.sliderBar(15, .{ .x = x + 16, .y = top_h + 18, .w = 218, .h = 36 }, "Estabilizador", &e.opts.stabilizer, 0, 0.95);
            },
            .ruler => {
                const x = w - 340;
                const rs = &e.opts.ruler;
                u.panel(.{ .x = x, .y = top_h + 4, .w = 332, .h = 376 });
                const names = [_][]const u8{ "Sem régua", "Reta", "Radial", "1 ponto de fuga", "Espelho vertical", "Espelho horizontal", "Caleidoscópio", "Círculo", "Elipse", "Matriz (grade)", "2 pontos de fuga", "3 pontos de fuga" };
                for (names, 0..) |n, i| {
                    const b: Box = .{ .x = x + 10 + @as(f32, @floatFromInt(i % 2)) * 158, .y = top_h + 14 + @as(f32, @floatFromInt(i / 2)) * 32, .w = 154, .h = 28 };
                    if (u.button(b, n, @intFromEnum(rs.kind) == i)) {
                        rs.kind = @enumFromInt(i);
                        if (e.doc) |d| {
                            const dw: f32 = @floatFromInt(d.canvas_width);
                            const dh: f32 = @floatFromInt(d.canvas_height);
                            if (rs.center[0] == 0 and rs.center[1] == 0) rs.center = .{ dw / 2, dh / 2 };
                            if (rs.vp[0][0] == rs.vp[1][0]) rs.vp = .{ .{ -dw * 0.25, dh / 2 }, .{ dw * 1.25, dh / 2 }, .{ dw / 2, dh * 1.8 } };
                        }
                    }
                }
                var y = top_h + 210;
                const points: usize = switch (rs.kind) {
                    .persp2 => 2,
                    .persp3 => 3,
                    else => 0,
                };
                if (points == 0) {
                    if (u.button(.{ .x = x + 10, .y = y, .w = 312, .h = 28 }, "Marcar centro na tela", self.picking == 0)) self.picking = 0;
                } else for (0..points) |i| {
                    var buf: [24]u8 = undefined;
                    const bw = 312 / @as(f32, @floatFromInt(points));
                    const b: Box = .{ .x = x + 10 + @as(f32, @floatFromInt(i)) * bw, .y = y, .w = bw - 4, .h = 28 };
                    if (u.button(b, std.fmt.bufPrint(&buf, "Marcar fuga {d}", .{i + 1}) catch "", self.picking == i + 1)) self.picking = @intCast(i + 1);
                }
                y += 40;
                if (rs.kind == .line or rs.kind == .ellipse or rs.kind == .grid) {
                    _ = u.sliderBar(16, .{ .x = x + 16, .y = y, .w = 300, .h = 36 }, "Ângulo", &rs.angle, -90, 90);
                    y += 48;
                }
                if (rs.kind == .ellipse) _ = u.sliderBar(21, .{ .x = x + 16, .y = y, .w = 300, .h = 36 }, "Altura / largura", &rs.ratio, 0.1, 1);
                if (rs.kind == .kaleido) {
                    var n: f32 = @floatFromInt(rs.copies);
                    if (u.sliderBar(17, .{ .x = x + 16, .y = y, .w = 300, .h = 36 }, "Fatias", &n, 2, 24)) rs.copies = @intFromFloat(@round(n));
                }
            },
            .material => {
                const x = w - 290;
                const count = @min(self.textures.items.len, 6);
                u.panel(.{ .x = x, .y = top_h + 4, .w = 282, .h = 324 + @as(f32, @floatFromInt((count + 1) / 2)) * 32 });
                u.label("Cria uma camada com a cor atual", x + 12, top_h + 12, ui_mod.muted);
                for (std.enums.values(materials.Material), 0..) |m, i| {
                    const b: Box = .{ .x = x + 10 + @as(f32, @floatFromInt(i % 2)) * 133, .y = top_h + 40 + @as(f32, @floatFromInt(i / 2)) * 32, .w = 129, .h = 28 };
                    if (u.button(b, materials.name(m), false)) e.addMaterial(m);
                }
                _ = u.sliderBar(18, .{ .x = x + 16, .y = top_h + 236, .w = 250, .h = 36 }, "Tamanho do padrão", &e.opts.material_scale, 4, 64);
                if (u.button(.{ .x = x + 10, .y = top_h + 286, .w = 262, .h = 28 }, "Importar textura...", false) and e.doc != null) {
                    self.openFiles();
                    self.purpose = .texture;
                }
                for (self.textures.items[0..count], 0..) |t, i| {
                    const b: Box = .{ .x = x + 10 + @as(f32, @floatFromInt(i % 2)) * 133, .y = top_h + 320 + @as(f32, @floatFromInt(i / 2)) * 32, .w = 129, .h = 28 };
                    if (u.button(b, t.name[0..utf8Cut(t.name, 14)], false)) {
                        const path = library.join(self.a, "materials", t.name) catch continue;
                        defer self.a.free(path);
                        e.addImage(path);
                    }
                }
            },
            .files => self.drawFiles(w, h),
            .create => {
                const box: Box = .{ .x = (w - 320) / 2, .y = top_h + 20, .w = 320, .h = 456 };
                u.panel(box);
                u.title("Novo", box.x + 16, box.y + 10);
                if (u.button(.{ .x = box.x + 16, .y = box.y + 44, .w = 140, .h = 30 }, "Ilustração", !self.anim_new)) self.anim_new = false;
                if (u.button(.{ .x = box.x + 164, .y = box.y + 44, .w = 140, .h = 30 }, "Animação", self.anim_new)) self.anim_new = true;
                for (presets, 0..) |p, i| {
                    if (u.button(.{ .x = box.x + 16, .y = box.y + 82 + @as(f32, @floatFromInt(i)) * 34, .w = 288, .h = 30 }, p.name, false)) self.create(p.w, p.h);
                }
                var y = box.y + 292;
                u.label("Personalizado", box.x + 16, y, ui_mod.ink);
                if (u.button(.{ .x = box.x + 164, .y = y - 4, .w = 68, .h = 26 }, "px", !self.cm)) self.setUnit(false);
                if (u.button(.{ .x = box.x + 236, .y = y - 4, .w = 68, .h = 26 }, "cm", self.cm)) self.setUnit(true);
                y += 28;
                for ([_][]const u8{ "Largura", "Altura", "DPI" }, 0..) |name, i| {
                    const fx = box.x + 16 + @as(f32, @floatFromInt(i)) * 98;
                    u.label(name, fx, y, ui_mod.muted);
                    const b: Box = .{ .x = fx, .y = y + 20, .w = 92, .h = 30 };
                    self.r.fill(b, ui_mod.raised);
                    if (self.focus == i) self.r.frame(b, ui_mod.accent);
                    var buf: [16]u8 = undefined;
                    u.label(std.fmt.bufPrint(&buf, "{s}{s}", .{ self.fields[i].str(), if (self.focus == i) "_" else "" }) catch "", b.x + 8, b.y + 6, ui_mod.ink);
                    if (u.clicked(b)) {
                        self.focus = i;
                        self.fresh = true;
                    }
                }
                y += 58;
                var buf: [64]u8 = undefined;
                const size = self.customSize();
                u.label(if (size) |s| std.fmt.bufPrint(&buf, "Vai criar {d} x {d} px", .{ s[0], s[1] }) catch "" else "Cada lado: de 1 a 8192 px", box.x + 16, y, ui_mod.muted);
                if (u.button(.{ .x = box.x + 16, .y = y + 26, .w = 288, .h = 32 }, "Criar (Enter)", false)) self.createCustom();
            },
            .exporting => {
                const box: Box = .{ .x = (w - 360) / 2, .y = top_h + 60, .w = 360, .h = 432 };
                u.panel(box);
                u.title("Exportar", box.x + 16, box.y + 10);
                const names = [_][]const u8{ "PNG (com transparência)", "JPG", "BMP", "WebP (usa ffmpeg)", "PSD com camadas", "GIF da animação (ffmpeg)", "Vídeo MP4 (ffmpeg)", "IPV do ibisPaint (experimental)" };
                for (names, 0..) |n, i| {
                    if (u.button(.{ .x = box.x + 16, .y = box.y + 46 + @as(f32, @floatFromInt(i)) * 36, .w = 328, .h = 30 }, n, false)) {
                        self.popup = .none;
                        e.exportAs(@enumFromInt(i));
                    }
                }
                if (u.button(.{ .x = box.x + 16, .y = box.y + 346, .w = 328, .h = 30 }, "Só a camada atual (PNG)", false)) {
                    self.popup = .none;
                    e.exportPng(true);
                }
                if (u.button(.{ .x = box.x + 16, .y = box.y + 382, .w = 328, .h = 30 }, "Vídeo do timelapse (ffmpeg)", false)) {
                    self.popup = .none;
                    e.exportTimelapse();
                }
            },
        }
    }

    fn drawColor(self: *App, h: f32) void {
        const u = &self.ui;
        const e = &self.ed;
        const ws = self.r.windowSize();
        const box: Box = .{ .x = (ws.w - 420) / 2, .y = h - bottom_h - 320, .w = 420, .h = 314 };
        u.panel(box);
        const sq: Box = .{ .x = box.x + 16, .y = box.y + 16, .w = 204, .h = 200 };
        const hue: Box = .{ .x = box.x + 16, .y = box.y + 228, .w = 200, .h = 20 };
        const white: [2]f32 = .{ sq.x + 4, sq.y };
        const black: [2]f32 = .{ sq.x + 4, sq.y + sq.h };
        const pure: [2]f32 = .{ sq.x + sq.w, sq.y + sq.h / 2 };
        for (0..50) |i| {
            self.r.fill(.{ .x = hue.x + @as(f32, @floatFromInt(i)) * 4, .y = hue.y, .w = 4, .h = hue.h }, paint.hsv(@as(f32, @floatFromInt(i)) / 50 * 360, 1, 1));
        }
        if (u.clicked(sq)) u.slider = 100;
        if (u.clicked(hue)) u.slider = 101;
        if (u.down and (u.slider == 100 or u.slider == 101)) {
            if (u.slider == 100) {
                const sv = paint.triangleAt(white, black, pure, .{ u.mx, u.my }, self.hsv[1]);
                self.hsv[1] = sv[0];
                self.hsv[2] = sv[1];
            } else self.hsv[0] = std.math.clamp((u.mx - hue.x) / hue.w, 0, 0.999) * 360;
            e.color = paint.hsv(self.hsv[0], self.hsv[1], self.hsv[2]);
        }
        self.r.triangle(.{ white, black, pure }, .{ .{ 255, 255, 255, 255 }, .{ 0, 0, 0, 255 }, paint.hsv(self.hsv[0], 1, 1) });
        const k = paint.triangleWeights(self.hsv[1], self.hsv[2]);
        const mx = white[0] * k[0] + black[0] * k[1] + pure[0] * k[2];
        const my = white[1] * k[0] + black[1] * k[1] + pure[1] * k[2];
        self.r.circle(mx, my, 6, .{ 255, 255, 255, 255 });
        self.r.circle(mx, my, 7, .{ 0, 0, 0, 255 });
        self.r.frame(.{ .x = hue.x + self.hsv[0] / 360 * hue.w - 3, .y = hue.y - 3, .w = 6, .h = hue.h + 6 }, ui_mod.ink);

        for (palette, 0..) |col, i| {
            const b: Box = .{ .x = box.x + 232 + @as(f32, @floatFromInt(i % 5)) * 35, .y = box.y + 16 + @as(f32, @floatFromInt(i / 5)) * 35, .w = 31, .h = 31 };
            self.r.fill(b, .{ col[0], col[1], col[2], 255 });
            self.r.frame(b, .{ 90, 94, 110, 255 });
            if (u.clicked(b)) self.setColor(col);
        }
        self.r.fill(.{ .x = box.x + 16, .y = box.y + 262, .w = 40, .h = 40 }, e.color);
        self.r.fill(.{ .x = box.x + 60, .y = box.y + 262, .w = 40, .h = 40 }, e.color2);
        self.r.frame(.{ .x = box.x + 16, .y = box.y + 262, .w = 40, .h = 40 }, ui_mod.ink);
        if (u.button(.{ .x = box.x + 112, .y = box.y + 266, .w = 130, .h = 32 }, "Trocar (X)", false)) self.swapColors();
        u.label("2ª cor: degradê", box.x + 254, box.y + 274, ui_mod.muted);
    }

    fn swapColors(self: *App) void {
        const t = self.ed.color;
        self.ed.color = self.ed.color2;
        self.ed.color2 = t;
        self.setColor(.{ self.ed.color[0], self.ed.color[1], self.ed.color[2] });
    }

    fn drawFiles(self: *App, w: f32, h: f32) void {
        const u = &self.ui;
        const box: Box = .{ .x = (w - 760) / 2, .y = top_h + 12, .w = 760, .h = h - top_h - bottom_h - 24 };
        u.panel(box);
        u.title(switch (self.purpose) {
            .open => "Arquivos",
            .texture => "Textura",
            .audio => "Áudio",
            .brush => "Print do QR do pincel",
            .tip => "Imagem da ponta (PNG)",
        }, box.x + 16, box.y + 10);
        const shown = self.dir[self.dir.len -| 50..];
        u.label(shown, box.x + 120, box.y + 16, ui_mod.muted);

        const side = box.x + box.w - 196;
        var y = box.y + 44;
        const Act = enum { new, save, exporting, up, folder, open, rename, copy, cut, paste, trash };
        const acts = [_]struct { a: Act, name: []const u8, needs: bool }{
            .{ .a = .new, .name = "Novo...", .needs = false },
            .{ .a = .save, .name = "Salvar projeto", .needs = false },
            .{ .a = .exporting, .name = "Exportar...", .needs = false },
            .{ .a = .up, .name = "Pasta acima", .needs = false },
            .{ .a = .folder, .name = "Nova pasta", .needs = false },
            .{ .a = .open, .name = "Abrir / importar", .needs = true },
            .{ .a = .rename, .name = "Renomear", .needs = true },
            .{ .a = .copy, .name = "Duplicar", .needs = true },
            .{ .a = .cut, .name = "Recortar", .needs = true },
            .{ .a = .paste, .name = "Colar aqui", .needs = false },
            .{ .a = .trash, .name = "Mandar pra lixeira", .needs = true },
        };
        for (acts) |act| {
            const enabled = (!act.needs or self.selected != null) and (act.a != .paste or self.cut != null);
            const b: Box = .{ .x = side, .y = y, .w = 180, .h = 28 };
            y += if (act.a == .exporting) @as(f32, 42) else 32;
            if (!enabled) {
                u.label(act.name, b.x + 12, b.y + 5, .{ 90, 94, 108, 255 });
                continue;
            }
            if (!u.button(b, act.name, false)) continue;
            switch (act.a) {
                .new => self.popup = .create,
                .save => {
                    self.ed.saveProject();
                    self.rescan();
                },
                .exporting => self.popup = .exporting,
                .up => self.goUp(),
                .folder => {
                    self.naming = .folder;
                    self.name_buf.clearRetainingCapacity();
                },
                .open => self.activate(),
                .rename => {
                    self.naming = .rename;
                    self.name_buf.clearRetainingCapacity();
                    self.name_buf.appendSlice(self.a, self.items.items[self.selected.?].name) catch {};
                },
                .copy => {
                    const i = self.selected.?;
                    if (!self.items.items[i].is_dir) library.duplicate(self.a, self.io, self.dir, self.items.items[i].name) catch |err| self.fail(err);
                    self.rescan();
                },
                .cut => {
                    if (self.cut) |p| self.a.free(p);
                    self.cut = self.selectedPath();
                },
                .paste => {
                    const from = self.cut.?;
                    library.moveTo(self.a, self.io, from, self.dir, std.fs.path.basename(from)) catch |err| self.fail(err);
                    self.a.free(from);
                    self.cut = null;
                    self.rescan();
                },
                .trash => {
                    library.remove(self.a, self.io, self.dir, self.items.items[self.selected.?].name) catch |err| self.fail(err);
                    self.rescan();
                },
            }
            if (self.popup != .files) return;
        }
        if (self.selected) |i| {
            if (media.isVideo(self.items.items[i].name)) _ = u.sliderBar(19, .{ .x = side + 6, .y = y + 8, .w = 168, .h = 36 }, "Quadros por segundo", &self.video_fps, 1, 30);
        }

        var list_y = box.y + 44;
        const list_w = box.w - 228;
        if (self.naming == .folder or self.naming == .rename) {
            var buf: [256]u8 = undefined;
            const prompt: []const u8 = if (self.naming == .folder) "Nome da pasta" else "Novo nome";
            const field: Box = .{ .x = box.x + 16, .y = list_y, .w = list_w, .h = 32 };
            self.r.fill(field, ui_mod.raised);
            self.r.frame(field, ui_mod.accent);
            u.label(std.fmt.bufPrint(&buf, "{s}: {s}_   (Enter)", .{ prompt, self.name_buf.items }) catch "", field.x + 8, field.y + 7, ui_mod.ink);
            list_y += 40;
        }
        if (self.items.items.len == 0) u.label("Pasta sem desenhos, imagens, vídeos ou áudios.", box.x + 16, list_y + 8, ui_mod.muted);
        const rows: usize = @intFromFloat(@max(1, (box.y + box.h - list_y - 8) / 30));
        if (self.scroll + rows > self.items.items.len) self.scroll = self.items.items.len -| rows;
        var row: usize = 0;
        while (row < rows and self.scroll + row < self.items.items.len) : (row += 1) {
            const i = self.scroll + row;
            const it = self.items.items[i];
            const b: Box = .{ .x = box.x + 16, .y = list_y + @as(f32, @floatFromInt(row)) * 30, .w = list_w, .h = 28 };
            self.r.fill(b, if (self.selected == i) ui_mod.accent_dim else if (u.over(b)) ui_mod.hover else ui_mod.raised);
            if (it.is_dir) _ = u.iconButton(.{ .x = b.x + 4, .y = b.y + 2, .w = 24, .h = 24 }, .folder, "", false);
            u.label(it.name[0..utf8Cut(it.name, 60)], b.x + 36, b.y + 5, ui_mod.ink);
            const double = u.double;
            if (u.clicked(b)) {
                self.selected = i;
                if (double) return self.activate();
            }
        }
    }

    // ---------------------------------------------------------- sobre a tela

    fn drawOverlays(self: *App) void {
        const e = &self.ed;
        const d = e.doc orelse return;
        const r = &self.r;
        const white: Color = .{ 255, 255, 255, 255 };
        const black: Color = .{ 0, 0, 0, 255 };
        const guide: Color = .{ 80, 170, 255, 180 };
        const wf: f32 = @floatFromInt(d.canvas_width);
        const hf: f32 = @floatFromInt(d.canvas_height);
        const seg = struct {
            fn f(rr: *rm.Renderer, a: [2]f32, b: [2]f32, col: Color) void {
                const p = rr.toScreen(a[0], a[1]);
                const q = rr.toScreen(b[0], b[1]);
                rr.line(p[0], p[1], q[0], q[1], col);
            }
        }.f;
        if (self.grid) {
            const step = @max(8, @round(e.opts.grid_size));
            var x: f32 = 0;
            while (x <= wf) : (x += step) seg(r, .{ x, 0 }, .{ x, hf }, .{ 120, 120, 140, 110 });
            var y: f32 = 0;
            while (y <= hf) : (y += step) seg(r, .{ 0, y }, .{ wf, y }, .{ 120, 120, 140, 110 });
        }
        const rs = e.opts.ruler;
        const reach = (wf + hf) * 2;
        switch (rs.kind) {
            .off => {},
            .line => {
                const a = rs.angle * std.math.rad_per_deg;
                seg(r, .{ rs.center[0] - @cos(a) * reach, rs.center[1] - @sin(a) * reach }, .{ rs.center[0] + @cos(a) * reach, rs.center[1] + @sin(a) * reach }, guide);
            },
            .mirror_x => seg(r, .{ rs.center[0], 0 }, .{ rs.center[0], hf }, guide),
            .mirror_y => seg(r, .{ 0, rs.center[1] }, .{ wf, rs.center[1] }, guide),
            .radial, .perspective, .kaleido => {
                const n: u32 = if (rs.kind == .kaleido) rs.copies else 16;
                for (0..n) |i| {
                    const a = std.math.tau * @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(n));
                    seg(r, rs.center, .{ rs.center[0] + @cos(a) * reach, rs.center[1] + @sin(a) * reach }, .{ 80, 170, 255, 90 });
                }
            },
            .circle, .ellipse => {
                const tilt = if (rs.kind == .ellipse) rs.angle * std.math.rad_per_deg else 0;
                const q = if (rs.kind == .ellipse) rs.ratio else 1;
                for (1..6) |ring| {
                    const radius = @min(wf, hf) / 10 * @as(f32, @floatFromInt(ring));
                    var last: [2]f32 = undefined;
                    for (0..65) |i| {
                        const t = @as(f32, @floatFromInt(i)) / 64 * std.math.tau;
                        const dx = radius * @cos(t);
                        const dy = radius * @sin(t) * q;
                        const p: [2]f32 = .{ rs.center[0] + dx * @cos(tilt) - dy * @sin(tilt), rs.center[1] + dx * @sin(tilt) + dy * @cos(tilt) };
                        if (i > 0) seg(r, last, p, .{ 80, 170, 255, 110 });
                        last = p;
                    }
                }
            },
            .grid => {
                const a = rs.angle * std.math.rad_per_deg;
                const step = @max(wf, hf) / 12;
                var i: f32 = -12;
                while (i <= 12) : (i += 1) {
                    for ([_][2]f32{ .{ @cos(a), @sin(a) }, .{ -@sin(a), @cos(a) } }) |dir| {
                        const o: [2]f32 = .{ rs.center[0] - dir[1] * step * i, rs.center[1] + dir[0] * step * i };
                        seg(r, .{ o[0] - dir[0] * reach, o[1] - dir[1] * reach }, .{ o[0] + dir[0] * reach, o[1] + dir[1] * reach }, .{ 80, 170, 255, 80 });
                    }
                }
            },
            .persp2, .persp3 => {
                const count: usize = if (rs.kind == .persp3) 3 else 2;
                for (rs.vp[0..count]) |v| {
                    for (0..24) |i| {
                        const a = std.math.tau * @as(f32, @floatFromInt(i)) / 24;
                        seg(r, v, .{ v[0] + @cos(a) * reach * 2, v[1] + @sin(a) * reach * 2 }, .{ 80, 170, 255, 70 });
                    }
                    const q = r.toScreen(v[0], v[1]);
                    r.disc(q[0], q[1], 6, guide);
                }
                seg(r, rs.vp[0], rs.vp[1], guide);
            },
        }
        switch (e.drag) {
            .shape => |s| if (e.tool == .area or e.tool == .frame or e.tool == .bucket) {
                if (e.tool == .area and e.opts.area == .rect) {
                    seg(r, s.a, .{ s.b[0], s.a[1] }, white);
                    seg(r, .{ s.b[0], s.a[1] }, s.b, white);
                    seg(r, s.b, .{ s.a[0], s.b[1] }, white);
                    seg(r, .{ s.a[0], s.b[1] }, s.a, white);
                } else if (e.tool == .area) {
                    const cx = (s.a[0] + s.b[0]) / 2;
                    const cy = (s.a[1] + s.b[1]) / 2;
                    var last: [2]f32 = .{ s.b[0], cy };
                    for (1..49) |i| {
                        const t = @as(f32, @floatFromInt(i)) / 48 * std.math.tau;
                        const p: [2]f32 = .{ cx + (s.b[0] - cx) * @cos(t), cy + (s.b[1] - cy) * @sin(t) };
                        seg(r, last, p, white);
                        last = p;
                    }
                } else seg(r, s.a, s.b, ui_mod.accent);
            },
            else => {},
        }
        for (e.points.items, 0..) |p, i| {
            if (i > 0) seg(r, e.points.items[i - 1], p, ui_mod.accent);
            if (e.tool == .vector or e.opts.lasso_polygon) {
                const q = r.toScreen(p[0], p[1]);
                r.disc(q[0], q[1], 4, ui_mod.accent);
            }
        }
        if (e.tool == .vector and e.opts.vector == .edit) {
            for (e.layer().shapes.items) |s| {
                for (s.pts[0..s.n]) |p| {
                    const q = r.toScreen(p[0], p[1]);
                    r.disc(q[0], q[1], 6, white);
                    r.disc(q[0], q[1], 4, ui_mod.accent);
                }
            }
        }
        if (e.floating) |f| {
            if (f.mesh) |m| {
                for (0..4) |line| {
                    var k: f32 = 0;
                    while (k < 2.99) : (k += 0.25) {
                        const at: f32 = @floatFromInt(line);
                        seg(r, @TypeOf(f).surface(m, k, at), @TypeOf(f).surface(m, k + 0.25, at), ui_mod.accent);
                        seg(r, @TypeOf(f).surface(m, at, k), @TypeOf(f).surface(m, at, k + 0.25), ui_mod.accent);
                    }
                }
                for (m) |p| {
                    const q = r.toScreen(p[0], p[1]);
                    r.disc(q[0], q[1], 6, white);
                }
            } else for (0..4) |i| {
                seg(r, f.corners[i], f.corners[(i + 1) % 4], ui_mod.accent);
                const q = r.toScreen(f.corners[i][0], f.corners[i][1]);
                r.disc(q[0], q[1], 7, white);
            }
            if (e.rotateHandle(10 / r.view.zoom)) |hp| {
                const q = r.toScreen(hp[0], hp[1]);
                r.disc(q[0], q[1], 7, ui_mod.accent);
            }
        }
        if (e.text_at) |p| {
            const s = e.opts.text_size;
            if (e.opts.text_vertical) seg(r, .{ p[0] - s / 2, p[1] }, .{ p[0] + s / 2, p[1] }, ui_mod.accent) else seg(r, p, .{ p[0], p[1] + s }, ui_mod.accent);
        }
        if (e.brushSettings()) |set| {
            if (!self.ui.covers(self.ui.mx, self.ui.my)) {
                const rad = @max(2, set.size / 2 * r.view.zoom);
                r.circle(self.ui.mx, self.ui.my, rad, black);
                r.circle(self.ui.mx, self.ui.my, rad + 1, white);
            }
        }
    }

    // --------------------------------------------------------------- eventos

    fn mouseDown(self: *App, ev: c.SDL_MouseButtonEvent) void {
        const x = ev.x;
        const y = ev.y;
        self.ui.mx = x;
        self.ui.my = y;
        if (ev.button == c.SDL_BUTTON_MIDDLE) {
            self.panning = true;
            return;
        }
        if (self.ui.covers(x, y)) {
            if (ev.button == c.SDL_BUTTON_LEFT) {
                self.ui.pressed = true;
                self.ui.down = true;
                self.ui.double = ev.clicks >= 2;
            }
            return;
        }
        // clicar na tela fecha a janela aberta (a não ser a de materiais/régua)
        if (self.popup != .none) {
            const keep = self.picking != null;
            self.popup = .none;
            if (!keep) return;
        }
        if (self.ed.doc == null or (ev.button != c.SDL_BUTTON_LEFT and ev.button != c.SDL_BUTTON_RIGHT)) return;
        const p = self.r.toCanvas(x, y);
        if (self.picking) |which| {
            if (which == 0) self.ed.opts.ruler.center = p else self.ed.opts.ruler.vp[which - 1] = p;
            self.picking = null;
            return;
        }
        if (self.ed.tool == .canvas) {
            self.panning = true;
            return;
        }
        const mods = c.SDL_GetModState();
        self.painting = true;
        const press: Press = .{ .p = p, .right = ev.button == c.SDL_BUTTON_RIGHT or (ev.which == c.SDL_PEN_MOUSEID and self.pen_eraser), .shift = mods & c.SDL_KMOD_SHIFT != 0, .alt = mods & c.SDL_KMOD_ALT != 0 };
        if (ev.which == c.SDL_PEN_MOUSEID) {
            // a força da caneta chega logo depois do toque: espera ela pra começar o traço
            self.pending_press = press;
        } else {
            self.ed.pressure = 1;
            self.startPress(press);
        }
    }

    fn startPress(self: *App, p: Press) void {
        self.ed.press(p.p, p.right, p.shift, p.alt, 10 / self.r.view.zoom);
    }

    fn flushPress(self: *App) void {
        const p = self.pending_press orelse return;
        self.pending_press = null;
        self.startPress(p);
    }

    fn key(self: *App, ev: c.SDL_KeyboardEvent) void {
        const e = &self.ed;
        const anim = if (e.doc) |d| d.is_animation else false;
        const sym = ev.key;
        const ctrl = ev.mod & c.SDL_KMOD_CTRL != 0;
        const shift = ev.mod & c.SDL_KMOD_SHIFT != 0;
        if (self.typingName()) {
            switch (sym) {
                c.SDLK_RETURN => self.confirmName(),
                c.SDLK_ESCAPE => self.naming = .none,
                c.SDLK_BACKSPACE => while (self.name_buf.pop()) |b| {
                    if (b & 0xC0 != 0x80) break;
                },
                else => {},
            }
            return;
        }
        if (self.popup == .create and self.focus != null and !ctrl) {
            const i = self.focus.?;
            switch (sym) {
                c.SDLK_BACKSPACE => {
                    self.fields[i].len -|= 1;
                    self.fresh = false;
                },
                c.SDLK_TAB => {
                    self.focus = (i + 1) % 3;
                    self.fresh = true;
                },
                c.SDLK_RETURN => self.createCustom(),
                c.SDLK_ESCAPE => self.focus = null,
                else => {},
            }
            return;
        }
        if (e.text_at != null and !ctrl) {
            switch (sym) {
                c.SDLK_BACKSPACE => e.backspace(),
                c.SDLK_RETURN => e.typeText("\n"),
                c.SDLK_ESCAPE => e.cancelText(),
                else => {},
            }
            return;
        }
        if (ctrl) {
            switch (sym) {
                c.SDLK_Z => e.undo(shift),
                c.SDLK_Y => e.undo(true),
                c.SDLK_O => self.openFiles(),
                c.SDLK_N => self.popup = .create,
                c.SDLK_P => e.saveProject(),
                c.SDLK_S => e.exportAs(.png),
                c.SDLK_E => e.exportPng(true),
                c.SDLK_A => if (e.doc != null) e.selectAll(),
                c.SDLK_D => if (e.doc != null) e.deselect(),
                c.SDLK_R, c.SDLK_F5 => self.reload(),
                else => {},
            }
            return;
        }
        if (sym == c.SDLK_ESCAPE) {
            if (self.popup != .none) self.popup = .none else if (self.fullscreen) self.fullscreen = false else if (e.floating != null) {
                e.cancelTransform();
                e.tool = .brush;
            } else if (e.points.items.len > 0) {
                e.points.clearRetainingCapacity();
                e.has_preview = false;
                e.invalidate();
            } else if (e.doc != null) e.deselect();
            return;
        }
        if (e.doc == null) {
            if (sym == c.SDLK_O) self.openFiles();
            return;
        }
        switch (sym) {
            c.SDLK_RETURN => if (e.floating != null) e.applyTransform() else e.finishPath(),
            c.SDLK_DELETE => e.deletePixels(),
            c.SDLK_B => self.pickTool(.brush),
            c.SDLK_E => self.pickTool(.eraser),
            c.SDLK_I => self.pickTool(.eyedropper),
            c.SDLK_G => self.pickTool(.bucket),
            c.SDLK_T => self.pickTool(.transform),
            c.SDLK_L => self.pickTool(.lasso),
            c.SDLK_W => self.pickTool(.wand),
            c.SDLK_X => self.swapColors(),
            c.SDLK_O => self.openFiles(),
            c.SDLK_F5 => self.reload(),
            c.SDLK_F11 => self.fullscreen = !self.fullscreen,
            c.SDLK_R, c.SDLK_0 => self.fit(),
            c.SDLK_LEFTBRACKET => if (e.brushSettings()) |s| {
                s.size = @max(1, @round(s.size / 1.2));
            },
            c.SDLK_RIGHTBRACKET => if (e.brushSettings()) |s| {
                s.size = @min(@as(f32, if (s.size > 200) 1000 else 200), @max(s.size + 1, @round(s.size * 1.2)));
            },
            c.SDLK_PAGEUP => e.stepLayer(1),
            c.SDLK_PAGEDOWN => e.stepLayer(-1),
            c.SDLK_H => e.toggleVisible(e.active),
            c.SDLK_LEFT => if (anim) e.stepFrame(-1),
            c.SDLK_RIGHT => if (anim) e.stepFrame(1),
            c.SDLK_M => e.toggleAnimation(),
            c.SDLK_SPACE => if (anim) {
                e.finish();
                e.playing = !e.playing;
                e.invalidate();
            },
            c.SDLK_N => if (anim) {
                e.onion = !e.onion;
                e.invalidate();
            },
            else => {},
        }
    }

    fn reload(self: *App) void {
        const p = self.ed.project_path orelse self.ed.path orelse return;
        const copy = self.a.dupe(u8, p) catch return;
        defer self.a.free(copy);
        self.openPath(copy);
    }

    fn event(self: *App, ev: *const c.SDL_Event) void {
        switch (ev.type) {
            c.SDL_EVENT_QUIT => if (self.confirmDiscard()) {
                self.running = false;
            },
            c.SDL_EVENT_DROP_FILE => if (ev.drop.data) |file| self.openPath(std.mem.span(file)),
            c.SDL_EVENT_MOUSE_BUTTON_DOWN => self.mouseDown(ev.button),
            c.SDL_EVENT_PEN_PROXIMITY_IN, c.SDL_EVENT_PEN_MOTION => self.pen_active = true,
            // vem antes do clique que o SDL cria pra caneta
            c.SDL_EVENT_PEN_DOWN => {
                self.pen_active = true;
                self.pen_eraser = ev.ptouch.eraser;
            },
            c.SDL_EVENT_PEN_AXIS => {
                self.pen_active = true;
                if (ev.paxis.axis == c.SDL_PEN_AXIS_PRESSURE) self.ed.pressure = std.math.clamp(ev.paxis.value, 0, 1);
            },
            c.SDL_EVENT_MOUSE_BUTTON_UP => {
                self.flushPress();
                if (ev.button.button == c.SDL_BUTTON_MIDDLE) self.panning = false;
                if (ev.button.button == c.SDL_BUTTON_LEFT) {
                    self.ui.down = false;
                    self.ui.slider = null;
                    if (self.ed.tool == .canvas) self.panning = false;
                }
                if (self.painting) {
                    self.painting = false;
                    self.ed.release();
                }
            },
            c.SDL_EVENT_MOUSE_MOTION => {
                self.flushPress();
                if (ev.motion.which != c.SDL_PEN_MOUSEID) self.pen_active = false;
                self.ui.mx = ev.motion.x;
                self.ui.my = ev.motion.y;
                if (self.panning) {
                    self.r.view.cx += ev.motion.xrel;
                    self.r.view.cy += ev.motion.yrel;
                } else if (self.painting) self.ed.move(self.r.toCanvas(self.ui.mx, self.ui.my));
            },
            c.SDL_EVENT_MOUSE_WHEEL => {
                // integer_y junta os passinhos de touchpad em "cliques" de rodinha
                const up = ev.wheel.integer_y > 0;
                if (ev.wheel.integer_y == 0) return;
                if (self.popup == .files) {
                    if (up) self.scroll -|= 3 else self.scroll += 3;
                } else if (self.show_layers and self.ui.mx > self.r.windowSize().w - layers_w) {
                    self.ed.stepLayer(if (up) 1 else -1);
                } else if (!self.ui.covers(self.ui.mx, self.ui.my)) self.r.zoomAt(self.ui.mx, self.ui.my, if (up) 1.15 else 1.0 / 1.15);
            },
            c.SDL_EVENT_TEXT_INPUT => {
                const s = std.mem.span(ev.text.text orelse return);
                if (self.typingName()) {
                    if (self.name_buf.items.len + s.len < 200) self.name_buf.appendSlice(self.a, s) catch {};
                } else if (self.popup == .create and self.focus != null) {
                    if (self.fresh) self.fields[self.focus.?].len = 0;
                    self.fresh = false;
                    self.fields[self.focus.?].type_(s);
                } else if (self.ed.text_at != null) self.ed.typeText(s);
            },
            c.SDL_EVENT_KEY_DOWN => self.key(ev.key),
            else => {},
        }
    }

    fn frame(self: *App) void {
        const e = &self.ed;
        self.player.update(e, c.SDL_GetTicks());
        if (e.compose(self.buf)) |rect| self.r.updateRect(self.buf, rect.x0, rect.y0, rect.x1, rect.y1);
        self.r.beginFrame();
        self.drawOverlays();
        self.draw();
        self.ui.pressed = false;
        self.r.endFrame();
    }
};

pub fn main(init: std.process.Init) !void {
    var safe_allocator = std.heap.SafeAllocator.init(std.heap.page_allocator, .{});
    defer _ = safe_allocator.deinit();
    const a = safe_allocator.allocator();
    const io = init.io;

    var args = try std.process.Args.Iterator.initAllocator(init.minimal.args, a);
    defer args.deinit();
    _ = args.next();

    var r = try rm.Renderer.init();
    var font = text.Font.load(a, io);
    if (font) |*f| r.loadFont(a, f);

    var app: App = .{ .a = a, .io = io, .r = r, .ed = .{ .a = a, .io = io, .font = font }, .dir = try a.dupe(u8, "."), .home = init.environ_map.get("HOME") };
    defer app.deinit();
    app.ui = .{ .r = &app.r };
    const brush_dir: ?[]u8 = if (app.home) |h| try std.fs.path.join(a, &.{ h, ".local/share/meu_ipv_editor/pinceis" }) else null;
    defer if (brush_dir) |d| a.free(d);
    if (brush_dir) |d| app.brush_dir = d;
    brush_import.load(a, io, app.brush_dir, &app.brushes) catch |err| app.fail(err);
    _ = c.SDL_StartTextInput(app.r.window);

    if (args.next()) |p| app.openPath(p) else app.openFiles();

    while (app.running) {
        var ev: c.SDL_Event = undefined;
        // um clique de interface por quadro: senão o segundo atropela o primeiro
        while (c.SDL_PollEvent(&ev)) {
            app.event(&ev);
            if (app.ui.pressed) break;
        }
        app.flushPress();
        app.frame();
        c.SDL_Delay(5);
    }
}
