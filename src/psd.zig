// SPDX-License-Identifier: AGPL-3.0-only
//! Escreve PSD com camadas (8 bits, RGBA, sem compressão), que o ibisPaint,
//! o Krita, o GIMP e o Photoshop abrem.
const std = @import("std");
const ipv = @import("ipv_reader.zig");
const canvas = @import("canvas.zig");
const W = std.Io.Writer;

fn blendKey(b: canvas.Blend) *const [4]u8 {
    return switch (b) {
        .normal => "norm",
        .multiply => "mul ",
        .screen => "scrn",
        .overlay => "over",
        .add => "lddg",
        .darken => "dark",
        .lighten => "lite",
    };
}

fn int(w: *W, comptime T: type, v: T) !void {
    try w.writeInt(T, v, .big);
}

/// `flat` é a imagem composta (w*h*4). Em animação, só o quadro `frame`
/// vem visível.
pub fn encode(a: std.mem.Allocator, doc: ipv.Document, flat: []const u8, frame: u32) ![]u8 {
    const w = doc.canvas_width;
    const h = doc.canvas_height;
    const pixels = @as(usize, w) * h;
    const layers = doc.layers.items;

    var info: W.Allocating = .init(a);
    defer info.deinit();
    const li = &info.writer;
    // contagem negativa: o 4º canal da imagem composta é a transparência
    try int(li, i16, -@as(i16, @intCast(layers.len)));
    var number: u32 = 0;
    var last_frame: u32 = 0;
    for (layers) |l| {
        number = if (l.frame == last_frame) number + 1 else 1;
        last_frame = l.frame;
        for ([_]u32{ 0, 0, h, w }) |v| try int(li, u32, v);
        try int(li, u16, 4);
        for ([_]i16{ -1, 0, 1, 2 }) |id| {
            try int(li, i16, id);
            try int(li, u32, @intCast(pixels + 2));
        }
        try li.writeAll("8BIM");
        try li.writeAll(blendKey(l.blend));
        const strength = doc.shown(l);
        const shown = strength != 0 and (!doc.is_animation or l.frame == frame);
        try li.writeAll(&.{ if (strength != 0) strength else l.opacity, @intFromBool(l.clip), if (shown) 0 else 2, 0 });

        var name_buf: [64]u8 = undefined;
        const name = if (doc.is_animation)
            try std.fmt.bufPrint(&name_buf, "Quadro {d} camada {d}", .{ l.frame + 1, number })
        else
            try std.fmt.bufPrint(&name_buf, "Camada {d}", .{number});
        const padded = (name.len + 1 + 3) / 4 * 4;
        try int(li, u32, @intCast(8 + padded));
        try int(li, u32, 0); // sem máscara
        try int(li, u32, 0); // sem faixas de mesclagem
        try li.writeByte(@intCast(name.len));
        try li.writeAll(name);
        for (name.len + 1..padded) |_| try li.writeByte(0);
    }
    for (layers) |l| {
        for ([_]usize{ 3, 0, 1, 2 }) |ch| {
            try int(li, u16, 0); // cru
            for (0..pixels) |i| try li.writeByte(l.pixels[i * 4 + ch]);
        }
    }
    if (info.written().len % 2 != 0) try li.writeByte(0);

    var out: W.Allocating = .init(a);
    errdefer out.deinit();
    const o = &out.writer;
    try o.writeAll("8BPS");
    try int(o, u16, 1);
    try o.writeAll(&@as([6]u8, @splat(0)));
    try int(o, u16, 4);
    try int(o, u32, h);
    try int(o, u32, w);
    try int(o, u16, 8);
    try int(o, u16, 3); // RGB
    try int(o, u32, 0); // tabela de cores
    try int(o, u32, 0); // recursos
    try int(o, u32, @intCast(info.written().len + 8));
    try int(o, u32, @intCast(info.written().len));
    try o.writeAll(info.written());
    try int(o, u32, 0); // máscara global
    try int(o, u16, 0);
    // na imagem composta o formato espera as cores já misturadas com branco
    for (0..3) |ch| {
        for (0..pixels) |i| {
            const al: u32 = flat[i * 4 + 3];
            try o.writeByte(@intCast((@as(u32, flat[i * 4 + ch]) * al + 255 * (255 - al)) / 255));
        }
    }
    for (0..pixels) |i| try o.writeByte(flat[i * 4 + 3]);
    return out.toOwnedSlice();
}
