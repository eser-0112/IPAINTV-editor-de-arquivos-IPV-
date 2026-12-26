// SPDX-License-Identifier: AGPL-3.0-only
//! Leitor de .ipv do ibisPaint X. Mesma lógica do IpvViewer (ipv.py / docs/FORMATO.md).
const std = @import("std");
const c = @import("stb");
const canvas = @import("canvas.zig");
const vector = @import("vector.zig");
const filters = @import("filters.zig");

pub const IpvError = error{
    FileNotFound,
    FileTooSmall,
    FileTooLarge,
    InvalidHeader,
    NoRpngBlocks,
    CorruptedBlock,
    InvalidPng,
    NoLayers,
    TooManyPixels,
};

const png_sig = "\x89PNG\r\n\x1a\n";
/// Teto de memória somando todas as camadas/quadros decodificados.
const max_total_bytes: u64 = 1536 * 1024 * 1024;

/// Camada (ou quadro) do tamanho do canvas, RGBA, linhas de cima pra baixo.
pub const Layer = struct {
    pixels: []u8,
    visible: bool = true,
    opacity: u8 = 255,
    /// Quadro a que pertence (só importa em animação). Camadas do mesmo
    /// quadro ficam juntas na lista.
    frame: u32 = 0,
    blend: canvas.Blend = .normal,
    /// Recorte: só aparece onde a camada de baixo tem tinta.
    clip: bool = false,
    /// Não vazio = camada vetorial (os pixels são redesenhados daqui).
    shapes: std.ArrayList(vector.Shape) = .empty,
    /// Camada de ajuste: muda as cores do que está embaixo; o alfa é a máscara.
    adjust: ?filters.Adjust = null,
    /// Nome dado pelo usuário (vazio = "Camada N").
    name: [63]u8 = @splat(0),
    name_len: u8 = 0,
    /// Pasta onde está (índice + 1 em Document.folders; 0 = nenhuma). As
    /// camadas de uma pasta ficam juntas na lista.
    folder: u16 = 0,

    pub fn setName(self: *Layer, s: []const u8) void {
        var n = @min(s.len, self.name.len);
        // não corta um caractere no meio
        while (n > 0 and n < s.len and s[n] & 0xc0 == 0x80) n -= 1;
        @memcpy(self.name[0..n], s[0..n]);
        self.name_len = @intCast(n);
    }

    pub fn deinit(self: *Layer, a: std.mem.Allocator) void {
        a.free(self.pixels);
        self.shapes.deinit(a);
    }
};

pub const Folder = struct {
    name: [63]u8 = @splat(0),
    name_len: u8 = 0,
    parent: u16 = 0,
    visible: bool = true,
    opacity: u8 = 255,
    open: bool = true,

    pub fn setName(self: *Folder, s: []const u8) void {
        var n = @min(s.len, self.name.len);
        while (n > 0 and n < s.len and s[n] & 0xc0 == 0x80) n -= 1;
        @memcpy(self.name[0..n], s[0..n]);
        self.name_len = @intCast(n);
    }
};

pub const max_depth = 16;

pub const Audio = struct {
    name: []u8,
    data: []u8,
    /// Onde o trecho usado começa na animação (negativo = antes do quadro 1).
    offset_ms: i32 = 0,
    /// Quanto cortar do começo e do fim da música.
    head_ms: u32 = 0,
    tail_ms: u32 = 0,
    /// Em %, de 0 a 200.
    volume: u32 = 100,
};

pub const Document = struct {
    canvas_width: u32,
    canvas_height: u32,
    layers: std.ArrayList(Layer) = .empty,
    allocator: std.mem.Allocator,
    is_animation: bool = false,
    frame_count: u32 = 0,
    fps: u32 = 12,
    /// Blocos "atuais" que estavam quebrados e foram pulados.
    skipped: usize = 0,
    /// Música da animação (o arquivo original, como veio).
    audio: ?Audio = null,
    /// Nunca se remove daqui (o desfazer aponta pra elas); pasta sem camada some.
    folders: std.ArrayList(Folder) = .empty,

    /// Pastas em volta de `folder`, da de fora pra de dentro.
    pub fn chain(self: *const Document, folder: u16, buf: *[max_depth]u16) []u16 {
        var n: usize = 0;
        var id = folder;
        while (id != 0 and id <= self.folders.items.len and n < max_depth) : (n += 1) {
            buf[n] = id;
            id = self.folders.items[id - 1].parent;
        }
        std.mem.reverse(u16, buf[0..n]);
        return buf[0..n];
    }

    /// Opacidade que aparece de fato: a da camada vezes a das pastas (0 = escondida).
    pub fn shown(self: *const Document, l: Layer) u8 {
        if (!l.visible) return 0;
        var total: u32 = l.opacity;
        var buf: [max_depth]u16 = undefined;
        for (self.chain(l.folder, &buf)) |id| {
            const f = self.folders.items[id - 1];
            if (!f.visible) return 0;
            total = (total * f.opacity + 127) / 255;
        }
        return @intCast(total);
    }

    pub fn deinit(self: *Document) void {
        self.folders.deinit(self.allocator);
        if (self.audio) |x| {
            self.allocator.free(x.name);
            self.allocator.free(x.data);
        }
        for (self.layers.items) |*l| l.deinit(self.allocator);
        self.layers.deinit(self.allocator);
    }
};

/// Um bloco RPNG ainda não decodificado (fatias apontam pro arquivo).
const Block = struct {
    area_w: i32,
    area_h: i32,
    box_w: u32,
    box_h: u32,
    x: i32,
    y: i32, // conta de BAIXO pra cima
    runs: []const u8, // u16 big-endian: vazio, pintado, vazio, pintado...
    png: []const u8,
};

pub fn load(allocator: std.mem.Allocator, io: std.Io, path: []const u8) !Document {
    const data = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(256 * 1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => return IpvError.FileNotFound,
        error.StreamTooLong => return IpvError.FileTooLarge,
        else => return err,
    };
    defer allocator.free(data);
    return parse(allocator, data);
}

pub fn parse(allocator: std.mem.Allocator, data: []const u8) !Document {
    if (data.len < 0x18) return IpvError.FileTooSmall;
    const cw = readU32(data, 0x10);
    const ch = readU32(data, 0x14);
    if (cw == 0 or ch == 0 or cw > 16384 or ch > 16384) return IpvError.InvalidHeader;

    var blocks: std.ArrayList(Block) = .empty;
    defer blocks.deinit(allocator);

    var found_rpng = false;
    var pos: usize = 0;
    while (std.mem.findPos(u8, data, pos, "RPNG")) |start| {
        found_rpng = true;
        pos = start + 1;
        if (parseBlock(data, start)) |b| try blocks.append(allocator, b);
    }
    if (!found_rpng) return IpvError.NoRpngBlocks;
    if (blocks.items.len == 0) return IpvError.CorruptedBlock;

    var records = try readRecords(allocator, data);
    defer records.deinit(allocator);

    // O que entra no documento, de baixo pra cima.
    var picks: std.ArrayList(Pick) = .empty;
    defer picks.deinit(allocator);
    var frame_count: u32 = 0;
    var folders: std.ArrayList(Folder) = .empty;
    errdefer folders.deinit(allocator);
    // o byte do cabeçalho sozinho erra: há animação marcada com 0, mas que
    // tem o registro de ajustes de animação no fim do arquivo
    const animated = records.fps != null or readAnimationFlag(data);
    try pickFromTable(allocator, &records, blocks.items, data, cw, ch, animated, &picks, &frame_count, &folders);

    if (picks.items.len == 0) {
        // Sem tabela: "camadas atuais" = último grupo seguido de blocos do tamanho
        // da tela. O que vem antes é histórico de desfazer e NÃO pode entrar.
        var first = blocks.items.len;
        while (first > 0) : (first -= 1) {
            const b = blocks.items[first - 1];
            if (b.area_w != cw or b.area_h != ch) break;
        }
        for (blocks.items[first..], 0..) |b, i| try picks.append(allocator, .{ .block = b, .frame = @intCast(i) });
        frame_count = @intCast(picks.items.len);
    }
    if (picks.items.len == 0) return IpvError.NoLayers;

    const layer_bytes = @as(u64, cw) * ch * 4;
    if (layer_bytes * picks.items.len > max_total_bytes) return IpvError.TooManyPixels;

    var doc = Document{
        .canvas_width = cw,
        .canvas_height = ch,
        .allocator = allocator,
        .is_animation = animated and frame_count > 1,
        .frame_count = frame_count,
        .fps = records.fps orelse 12,
        .folders = folders,
    };
    folders = .empty;
    errdefer doc.deinit();

    var decoded: usize = 0;
    for (picks.items) |pick| {
        const pixels = if (pick.block) |b| decodeBlock(allocator, b, cw, ch) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => blk: {
                doc.skipped += 1;
                break :blk try blank(allocator, cw, ch);
            },
        } else try blank(allocator, cw, ch);
        if (pick.block != null) decoded += 1;
        errdefer allocator.free(pixels);
        var layer = Layer{ .pixels = pixels, .frame = pick.frame, .visible = pick.visible, .opacity = pick.opacity, .clip = pick.clip, .blend = pick.blend };
        layer.setName(pick.name);
        layer.folder = pick.folder;
        try doc.layers.append(allocator, layer);
    }
    if (decoded > 0 and doc.skipped == decoded) return IpvError.InvalidPng;
    return doc;
}

fn blank(allocator: std.mem.Allocator, cw: u32, ch: u32) ![]u8 {
    const out = try allocator.alloc(u8, @as(usize, cw) * ch * 4);
    @memset(out, 0);
    return out;
}

const Pick = struct {
    block: ?Block, // null = camada vazia
    frame: u32 = 0,
    visible: bool = true,
    opacity: u8 = 255,
    clip: bool = false,
    blend: canvas.Blend = .normal,
    name: []const u8 = "",
    folder: u16 = 0,
};

/// O arquivo é uma fila de registros: tipo (4), tamanho (4), conteúdo e
/// -(tamanho + 8), que serve de conferência.
const Record = struct {
    kind: u32,
    body: []const u8,
    next: usize,

    fn at(d: []const u8, p: usize) ?Record {
        if (d.len < 12 or p > d.len - 12) return null;
        const n: usize = readU32(d, p + 4);
        if (n > d.len - p - 12) return null;
        const back: i32 = @bitCast(readU32(d, p + 8 + n));
        if (back != -(@as(i64, @intCast(n)) + 8)) return null;
        return .{ .kind = readU32(d, p), .body = d[p + 8 ..][0..n], .next = p + 12 + n };
    }
};

/// Uma linha da tabela de camadas.
/// Códigos de modo de mistura na tabela de camadas, confirmados com um arquivo do
/// ibisPaint em que cada camada tinha o nome do modo. Os outros viram Normal.
pub fn blendFromCode(code: u32) canvas.Blend {
    return switch (code) {
        1 => .add,
        2 => .multiply,
        5 => .overlay,
        9 => .screen,
        13 => .darken,
        17 => .lighten,
        else => .normal,
    };
}

pub fn blendCode(mode: canvas.Blend) u32 {
    return switch (mode) {
        .normal => 0,
        .add => 1,
        .multiply => 2,
        .overlay => 5,
        .screen => 9,
        .darken => 13,
        .lighten => 17,
    };
}

const Entry = struct { id: i32, parent: i32, visible: bool, opacity: f32, folder: bool, clip: bool, blend: canvas.Blend, name: []const u8 };
const Span = struct { start: usize, end: usize };

const Records = struct {
    table: std.ArrayList(Entry) = .empty,
    /// id da camada -> onde está a última imagem salva dela
    images: std.AutoHashMapUnmanaged(i32, Span) = .empty,
    fps: ?u32 = null,

    fn deinit(self: *Records, a: std.mem.Allocator) void {
        self.table.deinit(a);
        self.images.deinit(a);
    }
};

fn readRecords(allocator: std.mem.Allocator, data: []const u8) !Records {
    var r: Records = .{};
    errdefer r.deinit(allocator);

    var final: []const u8 = &.{};
    var p: usize = 0;
    while (Record.at(data, p)) |rec| {
        if (rec.kind == 0x01000500 and rec.body.len >= 12) {
            const id: i32 = @bitCast(readU32(rec.body, 8));
            const start = p + 8;
            try r.images.put(allocator, id, .{ .start = start, .end = start + rec.body.len });
        } else if (rec.kind == 0x01000600) {
            final = rec.body;
        }
        p = rec.next;
    }

    var a: usize = 0;
    while (std.mem.findPos(u8, final, a, "\x03\x00\x04")) |at| {
        a = at + 1;
        const rec = Record.at(final, at) orelse continue;
        const kind = final[at + 3];
        if (rec.body.len < 47 or (kind != 2 and kind != 3)) continue;
        const name_len: usize = std.mem.readInt(u16, rec.body[21..23], .big);
        if (rec.body.len < 47 + name_len) continue;
        try r.table.append(allocator, .{
            .id = @bitCast(readU32(rec.body, 0)),
            .visible = rec.body[4] & 1 != 0, // bit 0 = visível, bit 1 = recorte, bit 5 = vetor
            .opacity = @bitCast(readU32(rec.body, 5)),
            .parent = @bitCast(readU32(rec.body, 31 + name_len)),
            .clip = rec.body[4] & 2 != 0,
            .blend = blendFromCode(readU32(rec.body, 9)),
            .name = rec.body[23..][0..name_len],
            .folder = kind == 3,
        });
        a = rec.next;
    }

    // ajustes de animação (quadros por segundo, pele de cebola...)
    if (std.mem.find(u8, final, "\x01\x00\x06\x04")) |at| {
        if (Record.at(final, at)) |rec| {
            if (rec.body.len >= 8) {
                const fps = readU32(rec.body, 4);
                r.fps = if (fps >= 1 and fps <= 60) fps else 12;
            }
        }
    }
    return r;
}

/// Cada pasta (ou camada solta) do nível de cima é um quadro. A tabela vai de
/// baixo pra cima, então o primeiro quadro vem primeiro.
fn pickFromTable(
    allocator: std.mem.Allocator,
    records: *const Records,
    blocks: []const Block,
    data: []const u8,
    cw: u32,
    ch: u32,
    animated: bool,
    picks: *std.ArrayList(Pick),
    frame_count: *u32,
    folders: *std.ArrayList(Folder),
) !void {
    const table = records.table.items;
    var by_id: std.AutoHashMapUnmanaged(i32, Entry) = .empty;
    defer by_id.deinit(allocator);
    for (table) |e| try by_id.put(allocator, e.id, e);

    var frames: std.AutoArrayHashMapUnmanaged(i32, u32) = .empty;
    defer frames.deinit(allocator);
    var folder_ids: std.AutoHashMapUnmanaged(i32, u16) = .empty;
    defer folder_ids.deinit(allocator);
    var found: usize = 0;

    for (table) |e| {
        if (e.id < 0) continue;
        // e, depois as pastas em volta dela (de dentro pra fora)
        var path: [max_depth + 2]Entry = undefined;
        path[0] = e;
        var n: usize = 1;
        while (n < path.len) : (n += 1) path[n] = by_id.get(path[n - 1].parent) orelse break;
        const top = path[n - 1];
        var visible = e.visible;
        var opacity = std.math.clamp(e.opacity, 0.0, 1.0);
        // na animação a pasta de fora é o quadro, e o que ela tem vai na camada
        var kept = n;
        if (animated and n > 1) {
            kept = n - 1;
            visible = visible and top.visible;
            opacity *= std.math.clamp(top.opacity, 0.0, 1.0);
        }
        var folder: u16 = 0;
        var k = kept;
        while (k > 1) {
            k -= 1;
            const slot = try folder_ids.getOrPut(allocator, path[k].id);
            if (!slot.found_existing) {
                var new = Folder{
                    .parent = folder,
                    .visible = path[k].visible,
                    .opacity = if (std.math.isNan(path[k].opacity)) 255 else @intFromFloat(@round(std.math.clamp(path[k].opacity, 0.0, 1.0) * 255)),
                };
                new.setName(path[k].name);
                try folders.append(allocator, new);
                slot.value_ptr.* = @intCast(folders.items.len);
            }
            folder = slot.value_ptr.*;
        }
        const frame_key = if (animated) top.id else 0;
        const slot = try frames.getOrPut(allocator, frame_key);
        if (!slot.found_existing) slot.value_ptr.* = @intCast(frames.count() - 1);
        if (e.folder) continue;

        var block: ?Block = null;
        if (records.images.get(e.id)) |span| {
            for (blocks) |b| {
                const at = @intFromPtr(b.png.ptr) - @intFromPtr(data.ptr);
                if (at >= span.start and at < span.end and b.area_w == cw and b.area_h == ch) block = b;
            }
        }
        if (block != null) found += 1;
        try picks.append(allocator, .{
            .block = block,
            .frame = slot.value_ptr.*,
            .visible = visible,
            .clip = e.clip,
            .blend = e.blend,
            .name = e.name,
            .folder = folder,
            .opacity = if (std.math.isNan(opacity)) 255 else @intFromFloat(@round(opacity * 255)),
        });
    }

    if (found == 0) {
        picks.clearRetainingCapacity(); // tabela não bate com os blocos
        folders.clearRetainingCapacity();
        return;
    }
    // pastas vazias deixam buracos na numeração: renumera
    var next: u32 = 0;
    var last: ?u32 = null;
    for (picks.items) |*pick| {
        if (last != pick.frame) {
            if (last != null) next += 1;
            last = pick.frame;
        }
        pick.frame = next;
    }
    frame_count.* = next + 1;
}

fn readU32(data: []const u8, at: usize) u32 {
    return std.mem.readInt(u32, data[at..][0..4], .big);
}

/// Depois de "ibisPaint X", versão e aparelho: 11 bytes, um 0x01 e o byte de modo.
fn readAnimationFlag(data: []const u8) bool {
    const k = std.mem.find(u8, data[0..@min(data.len, 400)], "ibisPaint") orelse return false;
    if (k < 2) return false;
    var p = k - 2;
    for (0..3) |_| {
        if (p + 2 > data.len) return false;
        p += 2 + @as(usize, std.mem.readInt(u16, data[p..][0..2], .big));
    }
    if (p + 13 > data.len) return false;
    return data[p + 11] == 1 and data[p + 12] == 1;
}

/// null = não é um bloco válido ("RPNG" pode aparecer por acaso no meio dos bytes).
fn parseBlock(data: []const u8, start: usize) ?Block {
    // RPNG(4) + 9 bytes desconhecidos + 9 números(36) + marcador(4) + tamanho da lista(4)
    const head = 4 + 9 + 36 + 4 + 4;
    if (data.len - start < head) return null;

    var f: [6]i32 = undefined;
    for (&f, 0..) |*v, i| v.* = @bitCast(readU32(data, start + 13 + i * 4));
    const area_w, const area_h, const bw, const bh, const x, const y = f;
    if (bw <= 0 or bh <= 0) return null;
    const box = @as(u64, @intCast(bw)) * @as(u64, @intCast(bh));
    if (box > 100_000_000) return null;

    const runs_start = start + head;
    const runs_len: usize = readU32(data, runs_start - 4);
    if (runs_len % 2 != 0 or runs_len > data.len - runs_start) return null;
    const runs = data[runs_start..][0..runs_len];

    // conferência: a lista tem que fechar exatamente com o tamanho da caixa
    var sum: u64 = 0;
    var i: usize = 0;
    while (i < runs.len) : (i += 2) sum += std.mem.readInt(u16, runs[i..][0..2], .big);
    if (sum != box) return null;

    const size_at = runs_start + runs_len;
    if (data.len - size_at < 4) return null;
    const png_len: usize = readU32(data, size_at);
    if (png_len > data.len - size_at - 4) return null;
    const png = data[size_at + 4 ..][0..png_len];
    if (!std.mem.startsWith(u8, png, png_sig)) return null;

    return .{
        .area_w = area_w,
        .area_h = area_h,
        .box_w = @intCast(bw),
        .box_h = @intCast(bh),
        .x = x,
        .y = y,
        .runs = runs,
        .png = png,
    };
}

/// O PNG é só uma "caixa": os pixels pintados em fila, com as linhas de cabeça
/// pra baixo. A lista de trechos diz onde cada um vai, andando de baixo pra cima.
fn decodeBlock(allocator: std.mem.Allocator, b: Block, cw: u32, ch: u32) ![]u8 {
    var w: c_int = 0;
    var h: c_int = 0;
    var n: c_int = 0;
    const png = c.stbi_load_from_memory(b.png.ptr, @intCast(b.png.len), &w, &h, &n, 4) orelse
        return IpvError.InvalidPng;
    defer c.stbi_image_free(png);
    const pw: usize = @intCast(w);
    const ph: usize = @intCast(h);

    const out = try allocator.alloc(u8, @as(usize, cw) * ch * 4);
    errdefer allocator.free(out);
    @memset(out, 0);

    var box_pos: usize = 0; // posição na caixa (0 = canto de baixo à esquerda)
    var read: usize = 0; // próximo pixel da fila
    var i: usize = 0;
    var painted = false;
    while (i < b.runs.len) : (i += 2) {
        const count: usize = std.mem.readInt(u16, b.runs[i..][0..2], .big);
        if (painted) {
            if (count > pw * ph - read) return IpvError.InvalidPng;
            for (0..count) |k| {
                const q = read + k;
                const src = ((ph - 1 - q / pw) * pw + q % pw) * 4;
                const p = box_pos + k;
                const dx = @as(i64, b.x) + @as(i64, @intCast(p % b.box_w));
                const dy = @as(i64, ch) - 1 - b.y - @as(i64, @intCast(p / b.box_w));
                if (dx < 0 or dy < 0 or dx >= cw or dy >= ch) continue;
                const dst = (@as(usize, @intCast(dy)) * cw + @as(usize, @intCast(dx))) * 4;
                @memcpy(out[dst..][0..4], png[src..][0..4]);
            }
            read += count;
        }
        box_pos += count;
        painted = !painted;
    }
    return out;
}
