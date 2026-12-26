// SPDX-License-Identifier: AGPL-3.0-only
const std = @import("std");
const sdl = @import("c");
const font = @import("font.zig");
const text = @import("text.zig");

pub const Color = [4]u8;
pub const Box = struct {
    x: f32,
    y: f32,
    w: f32,
    h: f32,
    pub fn has(self: Box, px: f32, py: f32) bool {
        return px >= self.x and py >= self.y and px < self.x + self.w and py < self.y + self.h;
    }
};

fn fcolor(k: Color) sdl.SDL_FColor {
    var v: [4]f32 = undefined;
    for (&v, k) |*x, b| x.* = @as(f32, @floatFromInt(b)) / 255;
    return .{ .r = v[0], .g = v[1], .b = v[2], .a = v[3] };
}

/// Onde e como a tela aparece na janela.
pub const View = struct {
    zoom: f32 = 1,
    angle: f32 = 0, // graus
    flip: bool = false,
    cx: f32 = 0, // posição na janela do centro da tela
    cy: f32 = 0,
};

const UiFont = struct { atlas: text.Atlas, tex: *sdl.SDL_Texture };

pub const Renderer = struct {
    window: *sdl.SDL_Window,
    renderer: *sdl.SDL_Renderer,
    texture: ?*sdl.SDL_Texture = null,
    thumb: ?*sdl.SDL_Texture = null,
    fonts: [2]?UiFont = .{ null, null },
    width: i32 = 0,
    height: i32 = 0,
    view: View = .{},

    pub const thumb_side = 40;

    pub fn init() !Renderer {
        if (!sdl.SDL_Init(sdl.SDL_INIT_VIDEO)) {
            std.debug.print("SDL_Init falhou: {s}\n", .{sdl.SDL_GetError()});
            return error.SdlInitFailed;
        }
        const win = sdl.SDL_CreateWindow("IPaintV", 1280, 800, sdl.SDL_WINDOW_RESIZABLE) orelse return error.WindowFailed;
        _ = sdl.SDL_SetWindowMinimumSize(win, 900, 720);
        const ren = sdl.SDL_CreateRenderer(win, null) orelse return error.RendererFailed;
        _ = sdl.SDL_SetRenderVSync(ren, 1);
        _ = sdl.SDL_SetRenderDrawBlendMode(ren, sdl.SDL_BLENDMODE_BLEND);
        const thumb = sdl.SDL_CreateTexture(ren, sdl.SDL_PIXELFORMAT_RGBA32, sdl.SDL_TEXTUREACCESS_STREAMING, thumb_side, thumb_side);
        if (thumb) |t| _ = sdl.SDL_SetTextureScaleMode(t, sdl.SDL_SCALEMODE_NEAREST);
        return .{ .window = win, .renderer = ren, .thumb = thumb };
    }

    pub fn loadFont(self: *Renderer, a: std.mem.Allocator, f: *const text.Font) void {
        for ([_]f32{ 16, 22 }, 0..) |size, i| {
            const baked = text.Atlas.bake(a, f, size) catch continue;
            defer a.free(baked.rgba);
            const tex = sdl.SDL_CreateTexture(self.renderer, sdl.SDL_PIXELFORMAT_RGBA32, sdl.SDL_TEXTUREACCESS_STATIC, text.Atlas.side, text.Atlas.side) orelse continue;
            _ = sdl.SDL_UpdateTexture(tex, null, baked.rgba.ptr, text.Atlas.side * 4);
            _ = sdl.SDL_SetTextureBlendMode(tex, sdl.SDL_BLENDMODE_BLEND);
            _ = sdl.SDL_SetTextureScaleMode(tex, sdl.SDL_SCALEMODE_LINEAR);
            self.fonts[i] = .{ .atlas = baked.atlas, .tex = tex };
        }
    }

    pub fn resizeCanvas(self: *Renderer, w: i32, h: i32) !void {
        if (self.texture) |t| {
            if (self.width == w and self.height == h) return;
            sdl.SDL_DestroyTexture(t);
            self.texture = null;
        }
        const tex = sdl.SDL_CreateTexture(self.renderer, sdl.SDL_PIXELFORMAT_RGBA32, sdl.SDL_TEXTUREACCESS_STREAMING, w, h) orelse return error.TextureFailed;
        // pixels nítidos no zoom (no SDL3 o padrão é suavizar)
        _ = sdl.SDL_SetTextureScaleMode(tex, sdl.SDL_SCALEMODE_NEAREST);
        self.texture = tex;
        self.width = w;
        self.height = h;
    }

    fn halfW(self: *const Renderer) f32 {
        return @as(f32, @floatFromInt(self.width)) / 2;
    }
    fn halfH(self: *const Renderer) f32 {
        return @as(f32, @floatFromInt(self.height)) / 2;
    }

    pub fn fit(self: *Renderer, area: Box) void {
        const w: f32 = @floatFromInt(@max(self.width, 1));
        const h: f32 = @floatFromInt(@max(self.height, 1));
        self.view = .{ .zoom = std.math.clamp(@min(area.w / w, area.h / h) * 0.94, 0.02, 20), .cx = area.x + area.w / 2, .cy = area.y + area.h / 2 };
    }

    pub fn toScreen(self: *const Renderer, x: f32, y: f32) [2]f32 {
        const v = self.view;
        var dx = (x - self.halfW()) * v.zoom;
        const dy = (y - self.halfH()) * v.zoom;
        if (v.flip) dx = -dx;
        const a = v.angle * std.math.rad_per_deg;
        return .{ v.cx + dx * @cos(a) - dy * @sin(a), v.cy + dx * @sin(a) + dy * @cos(a) };
    }

    pub fn toCanvas(self: *const Renderer, sx: f32, sy: f32) [2]f32 {
        const v = self.view;
        const a = -v.angle * std.math.rad_per_deg;
        const px = sx - v.cx;
        const py = sy - v.cy;
        var dx = px * @cos(a) - py * @sin(a);
        const dy = px * @sin(a) + py * @cos(a);
        if (v.flip) dx = -dx;
        return .{ dx / v.zoom + self.halfW(), dy / v.zoom + self.halfH() };
    }

    /// Zoom mantendo parado o ponto que está em (sx, sy).
    pub fn zoomAt(self: *Renderer, sx: f32, sy: f32, factor: f32) void {
        const before = self.toCanvas(sx, sy);
        self.view.zoom = std.math.clamp(self.view.zoom * factor, 0.02, 40);
        const after = self.toScreen(before[0], before[1]);
        self.view.cx += sx - after[0];
        self.view.cy += sy - after[1];
    }

    pub fn updateRect(self: *Renderer, pixels: []const u8, x0: u32, y0: u32, x1: u32, y1: u32) void {
        const tex = self.texture orelse return;
        const rect = sdl.SDL_Rect{ .x = @intCast(x0), .y = @intCast(y0), .w = @intCast(x1 - x0), .h = @intCast(y1 - y0) };
        const at = (@as(usize, y0) * @as(usize, @intCast(self.width)) + x0) * 4;
        _ = sdl.SDL_UpdateTexture(tex, &rect, pixels[at..].ptr, self.width * 4);
    }

    pub fn windowSize(self: *const Renderer) struct { w: f32, h: f32 } {
        var ww: c_int = 0;
        var wh: c_int = 0;
        _ = sdl.SDL_GetWindowSize(self.window, &ww, &wh);
        return .{ .w = @floatFromInt(ww), .h = @floatFromInt(wh) };
    }

    pub fn setTitle(self: *Renderer, title: [:0]const u8) void {
        _ = sdl.SDL_SetWindowTitle(self.window, title.ptr);
    }

    pub fn beginFrame(self: *Renderer) void {
        _ = sdl.SDL_SetRenderDrawColor(self.renderer, 46, 48, 56, 255);
        _ = sdl.SDL_RenderClear(self.renderer);
        const tex = self.texture orelse return;
        const w = @as(f32, @floatFromInt(self.width)) * self.view.zoom;
        const h = @as(f32, @floatFromInt(self.height)) * self.view.zoom;
        const dest = sdl.SDL_FRect{ .x = self.view.cx - w / 2, .y = self.view.cy - h / 2, .w = w, .h = h };
        _ = sdl.SDL_RenderTextureRotated(self.renderer, tex, null, &dest, self.view.angle, null, if (self.view.flip) sdl.SDL_FLIP_HORIZONTAL else sdl.SDL_FLIP_NONE);
    }

    pub fn endFrame(self: *Renderer) void {
        _ = sdl.SDL_RenderPresent(self.renderer);
    }

    fn setColor(self: *Renderer, color: Color) void {
        _ = sdl.SDL_SetRenderDrawColor(self.renderer, color[0], color[1], color[2], color[3]);
    }

    pub fn fill(self: *Renderer, b: Box, color: Color) void {
        self.setColor(color);
        const rect = sdl.SDL_FRect{ .x = b.x, .y = b.y, .w = b.w, .h = b.h };
        _ = sdl.SDL_RenderFillRect(self.renderer, &rect);
    }

    pub fn frame(self: *Renderer, b: Box, color: Color) void {
        self.setColor(color);
        const rect = sdl.SDL_FRect{ .x = b.x, .y = b.y, .w = b.w, .h = b.h };
        _ = sdl.SDL_RenderRect(self.renderer, &rect);
    }

    pub fn line(self: *Renderer, x0: f32, y0: f32, x1: f32, y1: f32, color: Color) void {
        self.setColor(color);
        _ = sdl.SDL_RenderLine(self.renderer, x0, y0, x1, y1);
    }

    /// Triângulo com uma cor em cada canto (as cores se misturam).
    pub fn triangle(self: *Renderer, pts: [3][2]f32, cols: [3]Color) void {
        var v: [3]sdl.SDL_Vertex = undefined;
        for (&v, pts, cols) |*x, p, k| x.* = .{ .position = .{ .x = p[0], .y = p[1] }, .color = fcolor(k), .tex_coord = .{ .x = 0, .y = 0 } };
        _ = sdl.SDL_RenderGeometry(self.renderer, null, &v, 3, null, 0);
    }

    pub fn circle(self: *Renderer, x: f32, y: f32, r: f32, color: Color) void {
        var last: [2]f32 = .{ x + r, y };
        for (1..33) |i| {
            const a = @as(f32, @floatFromInt(i)) / 32 * std.math.tau;
            const p: [2]f32 = .{ x + r * @cos(a), y + r * @sin(a) };
            self.line(last[0], last[1], p[0], p[1], color);
            last = p;
        }
    }

    pub fn disc(self: *Renderer, x: f32, y: f32, r: f32, color: Color) void {
        var dy = -r;
        while (dy <= r) : (dy += 1) {
            const half = @sqrt(@max(0, r * r - dy * dy));
            self.fill(.{ .x = x - half, .y = y + dy, .w = half * 2, .h = 1 }, color);
        }
    }

    /// Miniatura de uma camada (ou quadro) dentro de `b`.
    pub fn thumbnail(self: *Renderer, layers: []const []const u8, w: u32, h: u32, b: Box) void {
        const tex = self.thumb orelse return;
        var buf: [thumb_side * thumb_side * 4]u8 = undefined;
        const longest = @max(w, h);
        for (0..thumb_side) |y| {
            for (0..thumb_side) |x| {
                const sx = @as(i64, @intCast(x * longest / thumb_side)) - @as(i64, (longest - w) / 2);
                const sy = @as(i64, @intCast(y * longest / thumb_side)) - @as(i64, (longest - h) / 2);
                const out = buf[(y * thumb_side + x) * 4 ..][0..4];
                if (sx < 0 or sy < 0 or sx >= w or sy >= h) {
                    out.* = .{ 60, 62, 70, 255 };
                    continue;
                }
                const at = @as(usize, @intCast(sy * w + sx)) * 4;
                var px: [3]u32 = .{ 235, 235, 235 };
                for (layers) |pixels| {
                    const p = pixels[at..][0..4];
                    const al: u32 = p[3];
                    for (0..3) |i| px[i] = (@as(u32, p[i]) * al + px[i] * (255 - al)) / 255;
                }
                for (0..3) |i| out[i] = @intCast(px[i]);
                out[3] = 255;
            }
        }
        _ = sdl.SDL_UpdateTexture(tex, null, &buf, thumb_side * 4);
        const dest = sdl.SDL_FRect{ .x = b.x, .y = b.y, .w = b.w, .h = b.h };
        _ = sdl.SDL_RenderTexture(self.renderer, tex, null, &dest);
    }

    fn uiFont(self: *Renderer, big: bool) ?*UiFont {
        if (self.fonts[@intFromBool(big)]) |*f| return f;
        return null;
    }

    pub fn textWidth(self: *Renderer, str: []const u8, big: bool) f32 {
        const f = self.uiFont(big) orelse return @as(f32, @floatFromInt(str.len)) * (if (big) @as(f32, 12) else 9);
        var w: f32 = 0;
        var it = (std.unicode.Utf8View.init(str) catch return 0).iterator();
        while (it.nextCodepoint()) |cp| {
            if (cp < 32 or cp > 255) continue;
            w += f.atlas.glyphs[cp - 32].xadvance;
        }
        return w;
    }

    pub fn label(self: *Renderer, str: []const u8, x: f32, y: f32, big: bool, color: Color) void {
        const f = self.uiFont(big) orelse return self.bitmapText(str, x, y + 1, if (big) 2 else 1.5, color);
        _ = sdl.SDL_SetTextureColorMod(f.tex, color[0], color[1], color[2]);
        var pen = x;
        const base = y + f.atlas.size * 0.78;
        var it = (std.unicode.Utf8View.init(str) catch return).iterator();
        while (it.nextCodepoint()) |cp| {
            if (cp < 32 or cp > 255) continue;
            const g = f.atlas.glyphs[cp - 32];
            const src = sdl.SDL_FRect{ .x = @floatFromInt(g.x0), .y = @floatFromInt(g.y0), .w = @floatFromInt(g.x1 - g.x0), .h = @floatFromInt(g.y1 - g.y0) };
            const dst = sdl.SDL_FRect{ .x = @round(pen + g.xoff), .y = @round(base + g.yoff), .w = src.w, .h = src.h };
            _ = sdl.SDL_RenderTexture(self.renderer, f.tex, &src, &dst);
            pen += g.xadvance;
        }
    }

    fn bitmapText(self: *Renderer, str: []const u8, x0: f32, y0: f32, scale: f32, color: Color) void {
        var cx = x0;
        var i: usize = 0;
        while (i < str.len) : (i += 1) {
            var ch: u8 = str[i];
            if (ch >= 0x80) {
                ch = '?';
                if (i + 1 < str.len and str[i] == 0xC3) {
                    ch = switch (str[i + 1] | 0x20) {
                        0xA0...0xA5 => 'A',
                        0xA7 => 'C',
                        0xA8...0xAB => 'E',
                        0xAC...0xAF => 'I',
                        0xB2...0xB6 => 'O',
                        0xB9...0xBC => 'U',
                        else => '?',
                    };
                    i += 1;
                }
            }
            const g = font.glyph(ch);
            for (0..7) |row| {
                for (0..5) |col| {
                    if ((g[row] & (@as(u8, 1) << @as(u3, @intCast(4 - col)))) != 0) {
                        self.fill(.{ .x = cx + @as(f32, @floatFromInt(col)) * scale, .y = y0 + @as(f32, @floatFromInt(row)) * scale, .w = scale, .h = scale }, color);
                    }
                }
            }
            cx += scale * 6.0;
        }
    }

    pub fn deinit(self: *Renderer) void {
        for (self.fonts) |f| if (f) |x| sdl.SDL_DestroyTexture(x.tex);
        if (self.thumb) |t| sdl.SDL_DestroyTexture(t);
        if (self.texture) |t| sdl.SDL_DestroyTexture(t);
        sdl.SDL_DestroyRenderer(self.renderer);
        sdl.SDL_DestroyWindow(self.window);
        sdl.SDL_Quit();
    }
};
