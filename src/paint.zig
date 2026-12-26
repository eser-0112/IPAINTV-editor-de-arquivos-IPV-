// SPDX-License-Identifier: AGPL-3.0-only
//! Pincéis, borracha, borrar, desfoque, caneta especial, estabilizador e réguas.
const std = @import("std");
const canvas = @import("canvas.zig");
const Rect = canvas.Rect;

pub const Point = [2]f32;

pub const Tip = enum { pen, pencil, marker, airbrush, calligraphy, chalk, stars, sparkle, hearts, bubbles, neon, rainbow, dashed };
pub const basic_tips = [_]Tip{ .pen, .pencil, .marker, .airbrush, .calligraphy, .chalk };
pub const special_tips = [_]Tip{ .stars, .sparkle, .hearts, .bubbles, .neon, .rainbow, .dashed };

pub fn tipName(t: Tip) []const u8 {
    return switch (t) {
        .pen => "Caneta",
        .pencil => "Lápis",
        .marker => "Marcador",
        .airbrush => "Aerógrafo",
        .calligraphy => "Caligrafia",
        .chalk => "Giz",
        .stars => "Estrelas",
        .sparkle => "Brilhos",
        .hearts => "Corações",
        .bubbles => "Bolhas",
        .neon => "Neon",
        .rainbow => "Arco-íris",
        .dashed => "Tracejado",
    };
}

pub const Mode = enum { paint, erase, smudge, blur };

pub const Ruler = enum { off, line, radial, perspective, mirror_x, mirror_y, kaleido, circle, ellipse, grid, persp2, persp3 };

pub const RulerState = struct {
    kind: Ruler = .off,
    center: Point = .{ 0, 0 }, // centro / ponto de fuga / eixo
    angle: f32 = 0, // graus (régua reta)
    copies: u32 = 6,
    ratio: f32 = 0.5, // elipse: altura / largura
    vp: [3]Point = @splat(.{ 0, 0 }), // pontos de fuga (2 e 3 pontos)

    /// Réguas de várias direções: o começo do traço escolhe qual vale.
    pub fn locks(self: RulerState) bool {
        return switch (self.kind) {
            .grid, .persp2, .persp3 => true,
            else => false,
        };
    }

    fn curved(self: RulerState) bool {
        return self.kind == .circle or self.kind == .ellipse;
    }

    /// A direção (unitária) da régua que mais combina com o movimento.
    pub fn pickAxis(self: RulerState, start: Point, p: Point) Point {
        var dirs: [3]Point = undefined;
        var n: usize = 2;
        if (self.kind == .grid) {
            const a = self.angle * std.math.rad_per_deg;
            dirs[0] = .{ @cos(a), @sin(a) };
            dirs[1] = .{ -@sin(a), @cos(a) };
        } else {
            dirs[0] = .{ self.vp[0][0] - start[0], self.vp[0][1] - start[1] };
            dirs[1] = .{ self.vp[1][0] - start[0], self.vp[1][1] - start[1] };
            dirs[2] = if (self.kind == .persp3) .{ self.vp[2][0] - start[0], self.vp[2][1] - start[1] } else .{ 0, 1 };
            n = 3;
        }
        const mx = p[0] - start[0];
        const my = p[1] - start[1];
        var best: Point = .{ 1, 0 };
        var score: f32 = -1;
        for (dirs[0..n]) |d| {
            const len = std.math.hypot(d[0], d[1]);
            if (len < 0.001) continue;
            const s = @abs(d[0] * mx + d[1] * my) / len;
            if (s > score) {
                score = s;
                best = .{ d[0] / len, d[1] / len };
            }
        }
        return best;
    }

    /// Prende o ponto na régua, partindo de onde o traço começou.
    pub fn snap(self: RulerState, start: Point, p: Point) Point {
        if (self.curved()) {
            // círculo ou elipse em volta do centro, passando por onde o traço começou
            const a = if (self.kind == .ellipse) self.angle * std.math.rad_per_deg else 0;
            const q = if (self.kind == .ellipse) std.math.clamp(self.ratio, 0.05, 1) else 1;
            const local = struct {
                fn f(c: Point, o: Point, ang: f32, k: f32) Point {
                    const dx = o[0] - c[0];
                    const dy = o[1] - c[1];
                    return .{ dx * @cos(ang) + dy * @sin(ang), (dy * @cos(ang) - dx * @sin(ang)) / k };
                }
            }.f;
            const s = local(self.center, start, a, q);
            const t = local(self.center, p, a, q);
            const len = std.math.hypot(t[0], t[1]);
            if (len < 0.001) return start;
            const k = std.math.hypot(s[0], s[1]) / len;
            const x = t[0] * k;
            const y = t[1] * k * q;
            return .{ self.center[0] + x * @cos(a) - y * @sin(a), self.center[1] + x * @sin(a) + y * @cos(a) };
        }
        const dir: Point = switch (self.kind) {
            .line => .{ @cos(self.angle * std.math.rad_per_deg), @sin(self.angle * std.math.rad_per_deg) },
            .radial, .perspective => .{ start[0] - self.center[0], start[1] - self.center[1] },
            else => return p,
        };
        const len2 = dir[0] * dir[0] + dir[1] * dir[1];
        if (len2 < 0.001) return p;
        const t = ((p[0] - start[0]) * dir[0] + (p[1] - start[1]) * dir[1]) / len2;
        return .{ start[0] + dir[0] * t, start[1] + dir[1] * t };
    }

    /// Cópias de um carimbo (simetria).
    fn images(self: RulerState, p: Point, out: *[24]Point) []Point {
        const c = self.center;
        out[0] = p;
        var n: usize = 1;
        switch (self.kind) {
            .mirror_x => {
                out[1] = .{ 2 * c[0] - p[0], p[1] };
                n = 2;
            },
            .mirror_y => {
                out[1] = .{ p[0], 2 * c[1] - p[1] };
                n = 2;
            },
            .kaleido => {
                const k = std.math.clamp(self.copies, 2, 24);
                for (1..k) |i| {
                    const a = std.math.tau * @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(k));
                    const dx = p[0] - c[0];
                    const dy = p[1] - c[1];
                    out[i] = .{ c[0] + dx * @cos(a) - dy * @sin(a), c[1] + dx * @sin(a) + dy * @cos(a) };
                }
                n = k;
            },
            else => {},
        }
        return out[0..n];
    }
};

pub const Settings = struct {
    tip: Tip = .pen,
    size: f32 = 10,
    opacity: f32 = 1,
    hardness: f32 = 0.9,
    // só os pincéis importados mexem nestes três
    spacing: f32 = 0, // fração do tamanho; 0 = o padrão da ponta
    flow: f32 = 1, // abaixo de 1 a tinta vai acumulando
    angle: f32 = 0, // giro da ponta, em graus
    no_overlap: bool = false, // passar de novo por cima não escurece
    // o que a força da caneta controla
    pressure_size: bool = true,
    pressure_opacity: bool = false,
    mask: []const u8 = &.{}, // ponta desenhada (mask_side x mask_side), vinda de imagem
    mask_side: u32 = 0,
};

/// Pinta sem somar: o pixel fica com a maior das duas opacidades, então passar
/// várias vezes em baixa opacidade dá sempre o mesmo tom.
fn keepOver(dst: *[4]u8, src: [4]u8, coverage: u32) void {
    const sa: u32 = (@as(u32, src[3]) * coverage + 127) / 255;
    if (sa == 0) return;
    const da: u32 = dst[3];
    if (sa >= da) {
        dst.* = .{ src[0], src[1], src[2], @intCast(sa) };
        return;
    }
    // já tem tinta mais forte: só puxa a cor, na proporção (bordas suaves)
    for (0..3) |i| dst[i] = @intCast((@as(u32, src[i]) * sa + @as(u32, dst[i]) * (da - sa) + da / 2) / da);
}

/// Fração do tamanho (ou da opacidade) escolhido que vale com essa força.
pub fn widthFor(pressure: f32) f32 {
    return 0.1 + 0.9 * std.math.clamp(pressure, 0, 1);
}

pub const Stroke = struct {
    mode: Mode,
    set: Settings,
    color: [4]u8,
    ruler: RulerState,
    width: u32,
    height: u32,
    before: []u8,
    coverage: []u8,
    carry: []f32 = &.{}, // tinta carregada pelo "borrar"
    selection: []const u8,
    bounds: ?Rect = null,
    start: Point,
    last: Point,
    pending: ?Point = null, // último ponto do mouse ainda não alcançado pela curva
    travelled: f32 = 0,
    pressure: f32 = 1, // força da caneta no próximo ponto (0..1)
    pressed: f32 = 1, // força no último ponto desenhado
    ink: f32 = 1, // fração da opacidade no carimbo atual
    axis: ?Point = null, // direção escolhida nas réguas de várias direções
    raw: ?Point = null, // último ponto do mouse (réguas curvas)
    since_scatter: f32 = 1e9,
    rng: std.Random.DefaultPrng,

    pub fn begin(a: std.mem.Allocator, layer: []const u8, width: u32, height: u32, set: Settings, color: [4]u8, mode: Mode, ruler: RulerState, selection: []const u8, p: Point) !Stroke {
        const before = try a.dupe(u8, layer);
        errdefer a.free(before);
        const coverage = try a.alloc(u8, @as(usize, width) * height);
        @memset(coverage, 0);
        return .{ .mode = mode, .set = set, .color = color, .ruler = ruler, .width = width, .height = height, .before = before, .coverage = coverage, .selection = selection, .start = p, .last = p, .rng = .init(@bitCast(@as(i64, @intFromFloat(p[0] * 977 + p[1])))) };
    }

    pub fn deinit(self: *Stroke, a: std.mem.Allocator) void {
        a.free(self.before);
        a.free(self.coverage);
        if (self.carry.len > 0) a.free(self.carry);
    }

    pub fn sizeFor(self: *const Stroke, pressure: f32) f32 {
        return if (self.set.pressure_size) widthFor(pressure) else 1;
    }

    fn spacing(self: *const Stroke) f32 {
        const k: f32 = switch (self.set.tip) {
            .stars, .hearts, .bubbles => 1.1,
            .sparkle => 0.6,
            .airbrush, .neon, .calligraphy => 0.04,
            else => if (self.mode == .blur) 0.3 else 0.08,
        };
        const own = @max(self.set.size * k, 0.5);
        if (!self.custom()) return own;
        const wanted = @max(self.set.size * self.set.spacing, 0.5);
        return switch (self.set.tip) {
            .stars, .hearts, .bubbles, .sparkle => @max(wanted, own),
            else => wanted,
        };
    }

    fn stamped(self: *const Stroke) bool {
        return self.set.mask.len > 0 and self.mode == .paint;
    }

    /// Força da ponta-imagem no ponto (dx, dy) de um carimbo de raio r. Faz a
    /// média de algumas amostras pra não serrilhar quando o carimbo é pequeno.
    fn fromMask(self: *const Stroke, dx: f32, dy: f32, r: f32) f32 {
        const side: f32 = @floatFromInt(self.set.mask_side);
        const per = side / (2 * @max(r, 0.5)); // pixels da imagem por pixel da tela
        const n: usize = @intFromFloat(std.math.clamp(@ceil(per), 1, 4));
        var sum: f32 = 0;
        for (0..n) |j| {
            for (0..n) |i| {
                const ox = (@as(f32, @floatFromInt(i)) + 0.5) / @as(f32, @floatFromInt(n)) - 0.5;
                const oy = (@as(f32, @floatFromInt(j)) + 0.5) / @as(f32, @floatFromInt(n)) - 0.5;
                const u = ((dx + ox) / r + 1) * side / 2;
                const v = ((dy + oy) / r + 1) * side / 2;
                if (u < 0 or v < 0 or u >= side or v >= side) continue;
                const at = @as(usize, @intFromFloat(v)) * self.set.mask_side + @as(usize, @intFromFloat(u));
                sum += @floatFromInt(self.set.mask[at]);
            }
        }
        return sum / @as(f32, @floatFromInt(n * n)) / 255;
    }

    fn custom(self: *const Stroke) bool {
        return self.set.spacing > 0 and self.mode == .paint;
    }

    /// Como o `to`, mas pra mão livre: liga os pontos do mouse por curvas em vez
    /// de retas. A linha fica meio passo atrás; o `finish` completa.
    pub fn follow(self: *Stroke, a: std.mem.Allocator, layer: []u8, p: Point) ?Rect {
        switch (self.ruler.kind) {
            .off, .mirror_x, .mirror_y, .kaleido => {},
            else => return self.to(a, layer, p),
        }
        const ctrl = self.pending orelse self.last;
        if (ctrl[0] == p[0] and ctrl[1] == p[1]) return null;
        const from = self.last;
        const force = .{ self.pressed, self.pressure };
        const mid: Point = .{ (ctrl[0] + p[0]) / 2, (ctrl[1] + p[1]) / 2 };
        const len = std.math.hypot(ctrl[0] - from[0], ctrl[1] - from[1]) + std.math.hypot(mid[0] - ctrl[0], mid[1] - ctrl[1]);
        const n: u32 = @intFromFloat(std.math.clamp(@ceil(len / 3), 1, 4000));
        var dirty: ?Rect = null;
        for (1..n + 1) |i| {
            const t = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(n));
            const u = 1 - t;
            const q: Point = .{ u * u * from[0] + 2 * u * t * ctrl[0] + t * t * mid[0], u * u * from[1] + 2 * u * t * ctrl[1] + t * t * mid[1] };
            self.pressure = force[0] + (force[1] - force[0]) * t;
            if (self.segment(a, layer, q)) |r| dirty = Rect.join(dirty, r);
        }
        self.pressure = force[1];
        self.pending = p;
        return dirty;
    }

    /// Fecha o traço, indo até o último ponto do mouse.
    pub fn finish(self: *Stroke, a: std.mem.Allocator, layer: []u8) ?Rect {
        const p = self.pending orelse return null;
        self.pending = null;
        return self.segment(a, layer, p);
    }

    /// Risca do último ponto até `p`. Devolve a área alterada.
    pub fn to(self: *Stroke, a: std.mem.Allocator, layer: []u8, p_in: Point) ?Rect {
        if (self.ruler.curved()) {
            // passos curtos, pra um movimento rápido não cortar a curva em reta
            const from = self.raw orelse p_in;
            self.raw = p_in;
            const n: u32 = @intFromFloat(std.math.clamp(@ceil(std.math.hypot(p_in[0] - from[0], p_in[1] - from[1]) / 4), 1, 4000));
            var dirty: ?Rect = null;
            for (1..n + 1) |i| {
                const t = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(n));
                const q: Point = .{ from[0] + (p_in[0] - from[0]) * t, from[1] + (p_in[1] - from[1]) * t };
                if (self.segment(a, layer, self.ruler.snap(self.start, q))) |r| dirty = Rect.join(dirty, r);
            }
            return dirty;
        }
        if (self.ruler.locks()) {
            if (self.axis == null) {
                if (std.math.hypot(p_in[0] - self.start[0], p_in[1] - self.start[1]) < 6) return self.segment(a, layer, self.start);
                self.axis = self.ruler.pickAxis(self.start, p_in);
            }
            const d = self.axis.?;
            const t = (p_in[0] - self.start[0]) * d[0] + (p_in[1] - self.start[1]) * d[1];
            return self.segment(a, layer, .{ self.start[0] + d[0] * t, self.start[1] + d[1] * t });
        }
        return self.segment(a, layer, self.ruler.snap(self.start, p_in));
    }

    fn segment(self: *Stroke, a: std.mem.Allocator, layer: []u8, p: Point) ?Rect {
        const dx = p[0] - self.last[0];
        const dy = p[1] - self.last[1];
        const dist = @sqrt(dx * dx + dy * dy);
        // a força muda a espessura, indo aos poucos de um ponto ao outro
        const base = self.set.size;
        defer self.set.size = base;
        const from_force = self.pressed;
        self.pressed = self.pressure;
        self.set.size = base * self.sizeFor(self.pressure);
        const step = self.spacing();
        const first = self.travelled == 0 and self.since_scatter == 1e9;
        const scatter = switch (self.set.tip) {
            .stars, .hearts, .bubbles, .sparkle => self.mode == .paint,
            else => false,
        };
        // com espaçamento próprio anda em passos curtos e só carimba quando vence a distância
        const gated = scatter or self.custom();
        const walk = if (self.custom()) @min(step, self.set.size * 0.05) else step;
        const n: u32 = @intFromFloat(@min(@ceil(dist / @max(walk, 1)), 20000.0));
        var dirty: ?Rect = null;
        var i: u32 = if (first) 0 else 1;
        while (i <= n) : (i += 1) {
            const t: f32 = if (n == 0) 1.0 else @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(n));
            const q: Point = .{ self.last[0] + dx * t, self.last[1] + dy * t };
            const force = from_force + (self.pressure - from_force) * t;
            self.set.size = base * self.sizeFor(force);
            self.ink = if (self.set.pressure_opacity) widthFor(force) else 1;
            const inc = if (n == 0) 0 else dist / @as(f32, @floatFromInt(n));
            self.travelled += inc;
            self.since_scatter += inc;
            if (gated) {
                if (self.since_scatter < step) continue;
                self.since_scatter = 0;
            } else self.since_scatter = 0;
            if (self.set.tip == .dashed and @mod(self.travelled, self.set.size * 4) > self.set.size * 2.2) continue;

            var buf: [24]Point = undefined;
            var centers = self.ruler.images(q, &buf);
            if (self.mode == .smudge or self.mode == .blur) centers = centers[0..1];
            var r = self.set.size * 0.5;
            var jx: f32 = 0;
            var jy: f32 = 0;
            var rot: f32 = 0;
            if (scatter) {
                const rand = self.rng.random();
                jx = (rand.float(f32) - 0.5) * self.set.size * 1.2;
                jy = (rand.float(f32) - 0.5) * self.set.size * 1.2;
                rot = rand.float(f32) * std.math.tau;
                r *= 0.4 + rand.float(f32) * 0.6;
            }
            for (centers) |c| {
                const at: Point = .{ c[0] + jx, c[1] + jy };
                const touched = switch (self.mode) {
                    .paint, .erase => self.stamp(layer, at, r, rot),
                    .smudge => self.smudge(a, layer, at, r),
                    .blur => self.blurAt(a, layer, at, r),
                };
                if (touched) |x| dirty = Rect.join(dirty, x);
            }
        }
        self.last = p;
        if (dirty) |r| self.bounds = Rect.join(self.bounds, r);
        return dirty;
    }

    fn area(self: *const Stroke, c: Point, r: f32) ?Rect {
        return Rect.clamp(c[0] - r - 2, c[1] - r - 2, c[0] + r + 2, c[1] + r + 2, self.width, self.height);
    }

    fn selected(self: *const Stroke, p: usize) u32 {
        return if (self.selection.len == 0) 255 else self.selection[p];
    }

    fn noise(x: u32, y: u32) f32 {
        var h = x *% 374761393 +% y *% 668265263;
        h = (h ^ (h >> 13)) *% 1274126177;
        return @as(f32, @floatFromInt((h ^ (h >> 16)) & 1023)) / 1023.0;
    }

    /// Cobertura (0..1) do carimbo no deslocamento (dx, dy) do centro.
    fn shape(self: *const Stroke, dx: f32, dy: f32, r: f32, rot: f32) f32 {
        const d = @sqrt(dx * dx + dy * dy);
        const soft = @max(r * (1.0 - self.set.hardness), 1.0);
        const round = std.math.clamp((r + 0.5 - d) / soft, 0, 1);
        if (self.mode == .erase) return round;
        switch (self.set.tip) {
            .airbrush => {
                const t = std.math.clamp(1 - d / @max(r, 1), 0, 1);
                return t * t * (3 - 2 * t) * 0.75;
            },
            .calligraphy => {
                const u = (dx + dy) * 0.7071;
                const v = (dx - dy) * 0.7071;
                return std.math.clamp(r * 0.22 + 0.7 - @abs(u), 0, 1) * std.math.clamp(r + 0.5 - @abs(v), 0, 1);
            },
            .stars => {
                const ang = std.math.atan2(dy, dx) + rot;
                const m = @abs(@mod(ang, std.math.tau / 5.0) / (std.math.tau / 5.0) - 0.5) * 2;
                return std.math.clamp(r * (0.42 + 0.58 * m * m) + 0.5 - d, 0, 1);
            },
            .sparkle => {
                const x = @abs(dx) / @max(r, 1);
                const y = @abs(dy) / @max(r, 1);
                return std.math.clamp((1 - (@sqrt(x) + @sqrt(y))) * r * 0.5 + 0.3, 0, 1);
            },
            .hearts => {
                // fração do pixel dentro da curva (amostras 4x4): sem mancha em volta
                var inside: u32 = 0;
                for (0..16) |i| {
                    const ox = (@as(f32, @floatFromInt(i % 4)) + 0.5) / 4 - 0.5;
                    const oy = (@as(f32, @floatFromInt(i / 4)) + 0.5) / 4 - 0.5;
                    const x = (dx + ox) / @max(r, 1) * 1.25;
                    const y = -(dy + oy) / @max(r, 1) * 1.25 + 0.15;
                    const k = x * x + y * y - 1;
                    if (k * k * k - x * x * y * y * y <= 0) inside += 1;
                }
                return @as(f32, @floatFromInt(inside)) / 16;
            },
            .bubbles => return std.math.clamp(1.2 - @abs(d - r + 1.5), 0, 1),
            .neon => {
                const t = std.math.clamp(1 - d / @max(r, 1), 0, 1);
                return @min(1, t * t * 2.2);
            },
            else => return round,
        }
    }

    fn stamp(self: *Stroke, layer: []u8, c: Point, r: f32, rot: f32) ?Rect {
        const box = self.area(c, if (self.stamped()) r * 1.42 else r) orelse return null;
        var y = box.y0;
        while (y < box.y1) : (y += 1) {
            var x = box.x0;
            while (x < box.x1) : (x += 1) {
                const dx = @as(f32, @floatFromInt(x)) + 0.5 - c[0];
                const dy = @as(f32, @floatFromInt(y)) + 0.5 - c[1];
                const turn = self.set.angle * std.math.rad_per_deg;
                var k = if (self.stamped()) self.fromMask(dx * @cos(turn) + dy * @sin(turn), dy * @cos(turn) - dx * @sin(turn), r) else if (turn == 0) self.shape(dx, dy, r, rot) else self.shape(dx * @cos(turn) + dy * @sin(turn), dy * @cos(turn) - dx * @sin(turn), r, rot);
                if (k <= 0) continue;
                if (self.set.tip == .pencil and self.mode == .paint) k *= 0.45 + 0.55 * noise(x, y);
                if (self.set.tip == .chalk and self.mode == .paint) { // grão em dois tamanhos, com meios-tons
                    const grain = noise(x, y) * 0.55 + noise(x / 3, y / 3) * 0.45;
                    k *= std.math.clamp((grain - 0.3) * 2.4, 0, 1);
                }
                const p = @as(usize, y) * self.width + x;
                const limit = self.set.opacity * self.ink * (if (self.set.tip == .marker) @as(f32, 0.55) else 1.0);
                const full = @as(f32, @floatFromInt(self.selected(p)));
                var cov: u8 = @intFromFloat(k * limit * full);
                if (self.set.flow < 1 and self.mode == .paint) { // acumula até a opacidade
                    const old: f32 = @floatFromInt(self.coverage[p]);
                    const next = old + k * self.set.flow * full * (1 - old / 255.0);
                    cov = @intFromFloat(@round(@min(next, limit * full)));
                }
                if (cov <= self.coverage[p]) continue;
                self.coverage[p] = cov;
                var px: [4]u8 = self.before[p * 4 ..][0..4].*;
                if (self.mode == .erase) {
                    px[3] = @intCast((@as(u32, px[3]) * (255 - @as(u32, cov)) + 127) / 255);
                } else {
                    var color = self.color;
                    if (self.set.tip == .rainbow) color = hsv(@mod(self.travelled * 1.5, 360), 0.85, 1);
                    if (self.set.tip == .neon) { // miolo claro, borda colorida
                        // sai da cobertura, que só cresce: o miolo não some quando os carimbos se sobrepõem
                        const full_cov = @max(limit * full, 1);
                        const core = std.math.clamp((@as(f32, @floatFromInt(cov)) / full_cov - 0.8) / 0.2, 0, 1) * 0.9;
                        for (0..3) |i| color[i] += @intFromFloat(@as(f32, @floatFromInt(255 - color[i])) * core);
                    }
                    if (self.set.no_overlap) keepOver(&px, color, cov) else canvas.over(&px, color, cov);
                }
                layer[p * 4 ..][0..4].* = px;
            }
        }
        return box;
    }

    /// Arrasta a tinta que já está na tela.
    fn smudge(self: *Stroke, a: std.mem.Allocator, layer: []u8, c: Point, r: f32) ?Rect {
        const side: usize = @as(usize, @intFromFloat(@ceil(r * 2))) + 3;
        const first = self.carry.len == 0;
        if (first) {
            self.carry = a.alloc(f32, side * side * 4) catch return null;
            @memset(self.carry, -1);
        }
        const box = self.area(c, r) orelse return null;
        const ox: i64 = @intFromFloat(@floor(c[0] - r - 1));
        const oy: i64 = @intFromFloat(@floor(c[1] - r - 1));
        var y = box.y0;
        while (y < box.y1) : (y += 1) {
            var x = box.x0;
            while (x < box.x1) : (x += 1) {
                const u = @as(i64, x) - ox;
                const v = @as(i64, y) - oy;
                if (u < 0 or v < 0 or u >= side or v >= side) continue;
                const dx = @as(f32, @floatFromInt(x)) + 0.5 - c[0];
                const dy = @as(f32, @floatFromInt(y)) + 0.5 - c[1];
                const fall = std.math.clamp((r - @sqrt(dx * dx + dy * dy)) / @max(r * 0.5, 1), 0, 1);
                const p = @as(usize, y) * self.width + x;
                const slot = self.carry[(@as(usize, @intCast(v)) * side + @as(usize, @intCast(u))) * 4 ..][0..4];
                var cur = premul(layer[p * 4 ..][0..4].*);
                if (slot[3] >= 0) {
                    const k = fall * self.set.opacity * 0.92 * @as(f32, @floatFromInt(self.selected(p))) / 255.0;
                    for (0..4) |i| cur[i] += (slot[i] - cur[i]) * k;
                    layer[p * 4 ..][0..4].* = unpremul(cur);
                }
                slot.* = cur;
            }
        }
        return box;
    }

    fn blurAt(self: *Stroke, a: std.mem.Allocator, layer: []u8, c: Point, r: f32) ?Rect {
        const box = self.area(c, r) orelse return null;
        const k: i64 = @intFromFloat(std.math.clamp(r / 6, 1, 6));
        const bw = box.x1 - box.x0;
        const tmp = a.alloc([4]u8, @as(usize, bw) * (box.y1 - box.y0)) catch return null;
        defer a.free(tmp);
        var y = box.y0;
        while (y < box.y1) : (y += 1) {
            var x = box.x0;
            while (x < box.x1) : (x += 1) {
                var sum: [4]f32 = @splat(0);
                var count: f32 = 0;
                var j: i64 = -k;
                while (j <= k) : (j += 1) {
                    var i: i64 = -k;
                    while (i <= k) : (i += 1) {
                        const sx = std.math.clamp(@as(i64, x) + i, 0, @as(i64, self.width) - 1);
                        const sy = std.math.clamp(@as(i64, y) + j, 0, @as(i64, self.height) - 1);
                        const s = premul(layer[@as(usize, @intCast(sy * self.width + sx)) * 4 ..][0..4].*);
                        for (0..4) |d| sum[d] += s[d];
                        count += 1;
                    }
                }
                for (0..4) |d| sum[d] /= count;
                tmp[(y - box.y0) * bw + (x - box.x0)] = unpremul(sum);
            }
        }
        y = box.y0;
        while (y < box.y1) : (y += 1) {
            var x = box.x0;
            while (x < box.x1) : (x += 1) {
                const dx = @as(f32, @floatFromInt(x)) + 0.5 - c[0];
                const dy = @as(f32, @floatFromInt(y)) + 0.5 - c[1];
                const p = @as(usize, y) * self.width + x;
                const fall = std.math.clamp((r - @sqrt(dx * dx + dy * dy)) / @max(r * 0.4, 1), 0, 1) * self.set.opacity * @as(f32, @floatFromInt(self.selected(p))) / 255.0;
                if (fall <= 0) continue;
                var cur = premul(layer[p * 4 ..][0..4].*);
                const t = premul(tmp[(y - box.y0) * bw + (x - box.x0)]);
                for (0..4) |d| cur[d] += (t[d] - cur[d]) * fall;
                layer[p * 4 ..][0..4].* = unpremul(cur);
            }
        }
        return box;
    }
};

pub fn premul(p: [4]u8) [4]f32 {
    const a = @as(f32, @floatFromInt(p[3])) / 255.0;
    return .{ @as(f32, @floatFromInt(p[0])) * a, @as(f32, @floatFromInt(p[1])) * a, @as(f32, @floatFromInt(p[2])) * a, @floatFromInt(p[3]) };
}

pub fn unpremul(p: [4]f32) [4]u8 {
    if (p[3] < 0.5) return .{ 0, 0, 0, 0 };
    const k = 255.0 / p[3];
    return .{ byte(p[0] * k), byte(p[1] * k), byte(p[2] * k), byte(p[3]) };
}

pub fn byte(v: f32) u8 {
    return @intFromFloat(std.math.clamp(v + 0.5, 0, 255));
}

/// h em graus, s e v de 0 a 1.
pub fn hsv(h: f32, s: f32, v: f32) [4]u8 {
    var out: [4]u8 = .{ 0, 0, 0, 255 };
    for ([_]f32{ 5, 3, 1 }, 0..) |n, i| {
        const k = @mod(n + h / 60.0, 6.0);
        out[i] = byte((v - v * s * std.math.clamp(@min(k, 4 - k), 0, 1)) * 255);
    }
    return out;
}

pub fn toHsv(c: [4]u8) [3]f32 {
    const r: f32 = @as(f32, @floatFromInt(c[0])) / 255;
    const g: f32 = @as(f32, @floatFromInt(c[1])) / 255;
    const b: f32 = @as(f32, @floatFromInt(c[2])) / 255;
    const hi = @max(r, g, b);
    const d = hi - @min(r, g, b);
    var h: f32 = 0;
    if (d > 0) h = 60 * (if (hi == r) @mod((g - b) / d, 6) else if (hi == g) (b - r) / d + 2 else (r - g) / d + 4);
    return .{ h, if (hi > 0) d / hi else 0, hi };
}

/// Triângulo de cores: canto de cima branco, de baixo preto, ponta = cor pura.
/// Pesos (branco, preto, cor) de uma saturação e um brilho.
pub fn triangleWeights(s: f32, v: f32) [3]f32 {
    return .{ v * (1 - s), 1 - v, s * v };
}

/// Saturação e brilho do ponto (presos dentro do triângulo).
pub fn triangleAt(white: Point, black: Point, pure: Point, p: Point, old_s: f32) [2]f32 {
    const det = (black[1] - pure[1]) * (white[0] - pure[0]) + (pure[0] - black[0]) * (white[1] - pure[1]);
    var ww = ((black[1] - pure[1]) * (p[0] - pure[0]) + (pure[0] - black[0]) * (p[1] - pure[1])) / det;
    var wk = ((pure[1] - white[1]) * (p[0] - pure[0]) + (white[0] - pure[0]) * (p[1] - pure[1])) / det;
    var wh = 1 - ww - wk;
    if (ww < 0 or wk < 0 or wh < 0) { // fora: ponto mais próximo da borda
        const ends = [3][2]Point{ .{ white, black }, .{ black, pure }, .{ pure, white } };
        var best: f32 = std.math.floatMax(f32);
        for (ends, 0..) |e, i| {
            const dx = e[1][0] - e[0][0];
            const dy = e[1][1] - e[0][1];
            const t = std.math.clamp(((p[0] - e[0][0]) * dx + (p[1] - e[0][1]) * dy) / (dx * dx + dy * dy), 0, 1);
            const d = std.math.hypot(p[0] - e[0][0] - dx * t, p[1] - e[0][1] - dy * t);
            if (d >= best) continue;
            best = d;
            var w = [3]f32{ 0, 0, 0 }; // branco, preto, cor
            w[i] = 1 - t;
            w[(i + 1) % 3] = t;
            ww = w[0];
            wk = w[1];
            wh = w[2];
        }
    }
    const v = std.math.clamp(1 - wk, 0, 1);
    return .{ if (v > 0.001) std.math.clamp(wh / v, 0, 1) else old_s, v };
}
