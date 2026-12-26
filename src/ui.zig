// SPDX-License-Identifier: AGPL-3.0-only
//! Interface de modo imediato: cada botão é desenhado e testado no mesmo lugar.
const std = @import("std");
const rm = @import("renderer.zig");
pub const Box = rm.Box;
pub const Color = rm.Color;

pub const bg: Color = .{ 28, 30, 37, 250 };
pub const raised: Color = .{ 46, 49, 60, 255 };
pub const hover: Color = .{ 62, 66, 80, 255 };
pub const accent: Color = .{ 255, 122, 89, 255 }; // coral
pub const accent_dim: Color = .{ 120, 66, 58, 255 };
pub const ink: Color = .{ 236, 236, 242, 255 };
pub const muted: Color = .{ 150, 154, 170, 255 };

pub const Icon = enum {
    none, transform, wand, lasso, filter, brush, eraser, smudge, blur, special, bucket, vector, text, frame, eyedropper, canvas,
    tools, settings, undo, redo, full, layers, folder, eye, eye_off, area, stabilizer, ruler, material,
};

pub const Ui = struct {
    r: *rm.Renderer,
    mx: f32 = 0,
    my: f32 = 0,
    down: bool = false,
    pressed: bool = false,
    double: bool = false,
    /// Áreas desenhadas no quadro anterior: decidem quem recebe o clique.
    rects: [64]Box = undefined,
    n: usize = 0,
    old: [64]Box = undefined,
    old_n: usize = 0,
    current: usize = 0,
    slider: ?usize = null,

    pub fn newFrame(self: *Ui) void {
        @memcpy(self.old[0..self.n], self.rects[0..self.n]);
        self.old_n = self.n;
        self.n = 0;
    }

    fn topAt(list: []const Box, x: f32, y: f32) ?usize {
        var i = list.len;
        while (i > 0) {
            i -= 1;
            if (list[i].has(x, y)) return i;
        }
        return null;
    }

    /// O ponto está em cima de alguma janela?
    pub fn covers(self: *const Ui, x: f32, y: f32) bool {
        return topAt(self.rects[0..self.n], x, y) != null;
    }

    pub fn panel(self: *Ui, b: Box) void {
        if (self.n < self.rects.len) {
            self.current = self.n;
            self.rects[self.n] = b;
            self.n += 1;
        }
        self.r.fill(b, bg);
        self.r.frame(b, .{ 70, 74, 90, 255 });
    }

    pub fn over(self: *const Ui, b: Box) bool {
        if (!b.has(self.mx, self.my)) return false;
        const top = topAt(self.old[0..self.old_n], self.mx, self.my) orelse return true;
        return top == self.current;
    }

    pub fn clicked(self: *Ui, b: Box) bool {
        if (!self.pressed or !self.over(b)) return false;
        self.pressed = false;
        return true;
    }

    pub fn label(self: *Ui, str: []const u8, x: f32, y: f32, color: Color) void {
        self.r.label(str, x, y, false, color);
    }

    pub fn title(self: *Ui, str: []const u8, x: f32, y: f32) void {
        self.r.label(str, x, y, true, ink);
    }

    pub fn button(self: *Ui, b: Box, str: []const u8, active: bool) bool {
        self.r.fill(b, if (active) accent_dim else if (self.over(b)) hover else raised);
        if (active) self.r.frame(b, accent);
        const w = self.r.textWidth(str, false);
        self.label(str, b.x + @max(4, (b.w - w) / 2), b.y + (b.h - 18) / 2, ink);
        return self.clicked(b);
    }

    /// Botão com ícone em cima e nome embaixo.
    pub fn iconButton(self: *Ui, b: Box, icon: Icon, str: []const u8, active: bool) bool {
        if (active) self.r.fill(b, accent_dim) else if (self.over(b)) self.r.fill(b, hover);
        const size: f32 = if (str.len == 0) @min(b.w, b.h) - 6 else @min(30, b.h - 22);
        const top = if (str.len == 0) b.y + (b.h - size) / 2 else b.y + 4;
        self.drawIcon(icon, .{ .x = b.x + (b.w - size) / 2, .y = top, .w = size, .h = size }, if (active) accent else ink);
        if (str.len > 0) {
            const w = self.r.textWidth(str, false);
            self.label(str, b.x + (b.w - w) / 2, b.y + b.h - 20, if (active) ink else muted);
        }
        return self.clicked(b);
    }

    /// Devolve true quando o valor muda.
    pub fn sliderBar(self: *Ui, id: usize, b: Box, str: []const u8, value: *f32, lo: f32, hi: f32) bool {
        var buf: [96]u8 = undefined;
        const shown = if (hi <= 2)
            std.fmt.bufPrint(&buf, "{s}  {d:.0}%", .{ str, value.* * 100 }) catch str
        else
            std.fmt.bufPrint(&buf, "{s}  {d:.0}", .{ str, value.* }) catch str;
        self.label(shown, b.x, b.y, muted);
        const track: Box = .{ .x = b.x, .y = b.y + 22, .w = b.w, .h = 8 };
        const hit: Box = .{ .x = b.x - 6, .y = b.y + 14, .w = b.w + 12, .h = 24 };
        if (self.clicked(hit)) self.slider = id;
        var changed = false;
        if (self.slider == id and self.down) {
            const t = std.math.clamp((self.mx - b.x) / b.w, 0, 1);
            const v = lo + t * (hi - lo);
            changed = v != value.*;
            value.* = v;
        }
        const t = std.math.clamp((value.* - lo) / (hi - lo), 0, 1);
        self.r.fill(track, raised);
        self.r.fill(.{ .x = track.x, .y = track.y, .w = track.w * t, .h = track.h }, accent);
        self.r.disc(track.x + track.w * t, track.y + 4, 8, ink);
        return changed;
    }

    fn drawIcon(self: *Ui, icon: Icon, b: Box, col: Color) void {
        const r = self.r;
        const P = struct {
            r: *rm.Renderer,
            b: Box,
            c: Color,
            fn l(p: @This(), x0: f32, y0: f32, x1: f32, y1: f32) void {
                const ax = p.b.x + x0 * p.b.w;
                const ay = p.b.y + y0 * p.b.h;
                const bx = p.b.x + x1 * p.b.w;
                const by = p.b.y + y1 * p.b.h;
                p.r.line(ax, ay, bx, by, p.c);
                p.r.line(ax + 1, ay, bx + 1, by, p.c);
                p.r.line(ax, ay + 1, bx, by + 1, p.c);
            }
            fn box(p: @This(), x0: f32, y0: f32, x1: f32, y1: f32) void {
                p.l(x0, y0, x1, y0);
                p.l(x1, y0, x1, y1);
                p.l(x1, y1, x0, y1);
                p.l(x0, y1, x0, y0);
            }
            fn o(p: @This(), x: f32, y: f32, rad: f32) void {
                p.r.circle(p.b.x + x * p.b.w, p.b.y + y * p.b.h, rad * p.b.w, p.c);
                p.r.circle(p.b.x + x * p.b.w, p.b.y + y * p.b.h, rad * p.b.w - 1, p.c);
            }
            fn d(p: @This(), x: f32, y: f32, rad: f32) void {
                p.r.disc(p.b.x + x * p.b.w, p.b.y + y * p.b.h, rad * p.b.w, p.c);
            }
        };
        const p: P = .{ .r = r, .b = b, .c = col };
        switch (icon) {
            .none => {},
            .transform => {
                p.box(0.2, 0.2, 0.8, 0.8);
                for ([_][2]f32{ .{ 0.2, 0.2 }, .{ 0.8, 0.2 }, .{ 0.8, 0.8 }, .{ 0.2, 0.8 } }) |q| p.d(q[0], q[1], 0.11);
            },
            .wand => {
                p.l(0.15, 0.85, 0.6, 0.4);
                p.l(0.72, 0.08, 0.72, 0.44);
                p.l(0.54, 0.26, 0.9, 0.26);
            },
            .lasso => {
                p.o(0.55, 0.4, 0.32);
                p.l(0.35, 0.65, 0.15, 0.92);
            },
            .filter => {
                p.o(0.38, 0.4, 0.25);
                p.o(0.62, 0.4, 0.25);
                p.o(0.5, 0.64, 0.25);
            },
            .brush => {
                p.l(0.88, 0.1, 0.45, 0.55);
                p.d(0.3, 0.72, 0.17);
                p.l(0.3, 0.72, 0.08, 0.92);
            },
            .eraser => {
                p.l(0.1, 0.62, 0.55, 0.15);
                p.l(0.55, 0.15, 0.9, 0.45);
                p.l(0.9, 0.45, 0.45, 0.9);
                p.l(0.45, 0.9, 0.1, 0.62);
                p.l(0.3, 0.42, 0.66, 0.7);
            },
            .smudge => {
                p.d(0.3, 0.68, 0.2);
                p.l(0.35, 0.5, 0.85, 0.15);
                p.l(0.5, 0.65, 0.9, 0.45);
            },
            .blur => {
                p.l(0.5, 0.08, 0.2, 0.6);
                p.l(0.5, 0.08, 0.8, 0.6);
                p.o(0.5, 0.63, 0.3);
            },
            .special => {
                p.l(0.5, 0.05, 0.5, 0.95);
                p.l(0.05, 0.5, 0.95, 0.5);
                p.l(0.22, 0.22, 0.78, 0.78);
                p.l(0.78, 0.22, 0.22, 0.78);
            },
            .bucket => {
                p.l(0.15, 0.45, 0.5, 0.1);
                p.l(0.5, 0.1, 0.82, 0.45);
                p.l(0.82, 0.45, 0.48, 0.85);
                p.l(0.48, 0.85, 0.15, 0.45);
                p.l(0.15, 0.45, 0.82, 0.45);
                p.d(0.88, 0.75, 0.1);
            },
            .vector => {
                p.l(0.15, 0.8, 0.4, 0.2);
                p.l(0.4, 0.2, 0.85, 0.3);
                p.box(0.08, 0.73, 0.22, 0.87);
                p.box(0.33, 0.13, 0.47, 0.27);
                p.box(0.78, 0.23, 0.92, 0.37);
            },
            .text => {
                p.l(0.15, 0.15, 0.85, 0.15);
                p.l(0.5, 0.15, 0.5, 0.88);
                p.l(0.35, 0.88, 0.65, 0.88);
            },
            .frame => {
                p.box(0.1, 0.1, 0.9, 0.9);
                p.l(0.1, 0.45, 0.9, 0.45);
                p.l(0.55, 0.45, 0.55, 0.9);
            },
            .eyedropper => {
                p.l(0.12, 0.88, 0.6, 0.4);
                p.d(0.72, 0.28, 0.17);
            },
            .canvas => {
                p.box(0.1, 0.18, 0.9, 0.72);
                p.l(0.5, 0.72, 0.5, 0.92);
                p.l(0.3, 0.92, 0.7, 0.92);
            },
            .tools => for ([_][2]f32{ .{ 0.25, 0.25 }, .{ 0.75, 0.25 }, .{ 0.25, 0.75 }, .{ 0.75, 0.75 } }) |q| p.box(q[0] - 0.17, q[1] - 0.17, q[0] + 0.17, q[1] + 0.17),
            .settings => for ([_][2]f32{ .{ 0.2, 0.7 }, .{ 0.5, 0.3 }, .{ 0.8, 0.55 } }) |q| {
                p.l(0.08, q[0], 0.92, q[0]);
                p.d(q[1], q[0], 0.11);
            },
            .undo => {
                p.l(0.15, 0.4, 0.4, 0.15);
                p.l(0.15, 0.4, 0.4, 0.62);
                p.l(0.15, 0.4, 0.75, 0.4);
                p.l(0.75, 0.4, 0.82, 0.85);
            },
            .redo => {
                p.l(0.85, 0.4, 0.6, 0.15);
                p.l(0.85, 0.4, 0.6, 0.62);
                p.l(0.85, 0.4, 0.25, 0.4);
                p.l(0.25, 0.4, 0.18, 0.85);
            },
            .full => {
                p.l(0.1, 0.1, 0.38, 0.1);
                p.l(0.1, 0.1, 0.1, 0.38);
                p.l(0.9, 0.1, 0.62, 0.1);
                p.l(0.9, 0.1, 0.9, 0.38);
                p.l(0.1, 0.9, 0.38, 0.9);
                p.l(0.1, 0.9, 0.1, 0.62);
                p.l(0.9, 0.9, 0.62, 0.9);
                p.l(0.9, 0.9, 0.9, 0.62);
            },
            .layers => {
                p.box(0.1, 0.1, 0.65, 0.65);
                p.box(0.35, 0.35, 0.9, 0.9);
            },
            .folder => {
                p.box(0.08, 0.3, 0.92, 0.85);
                p.l(0.08, 0.3, 0.12, 0.15);
                p.l(0.12, 0.15, 0.42, 0.15);
                p.l(0.42, 0.15, 0.5, 0.3);
            },
            .eye => {
                p.l(0.05, 0.5, 0.5, 0.22);
                p.l(0.5, 0.22, 0.95, 0.5);
                p.l(0.95, 0.5, 0.5, 0.78);
                p.l(0.5, 0.78, 0.05, 0.5);
                p.d(0.5, 0.5, 0.14);
            },
            .eye_off => p.l(0.1, 0.5, 0.9, 0.5),
            .area => {
                var t: f32 = 0.1;
                while (t < 0.85) : (t += 0.3) {
                    p.l(t, 0.15, t + 0.15, 0.15);
                    p.l(t, 0.85, t + 0.15, 0.85);
                    p.l(0.1, t, 0.1, t + 0.15);
                    p.l(0.9, t, 0.9, t + 0.15);
                }
            },
            .stabilizer => {
                p.l(0.05, 0.7, 0.3, 0.45);
                p.l(0.3, 0.45, 0.55, 0.55);
                p.l(0.55, 0.55, 0.95, 0.25);
                p.d(0.95, 0.25, 0.1);
            },
            .ruler => {
                p.l(0.1, 0.72, 0.72, 0.1);
                p.l(0.28, 0.9, 0.9, 0.28);
                p.l(0.1, 0.72, 0.28, 0.9);
                p.l(0.72, 0.1, 0.9, 0.28);
                p.l(0.35, 0.47, 0.45, 0.57);
                p.l(0.52, 0.3, 0.62, 0.4);
            },
            .material => for (0..3) |i| {
                for (0..3) |j| p.d(0.2 + 0.3 * @as(f32, @floatFromInt(i)), 0.2 + 0.3 * @as(f32, @floatFromInt(j)), 0.09);
            },
        }
    }
};
