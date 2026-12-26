// SPDX-License-Identifier: AGPL-3.0-only
const std = @import("std");
const ipv = @import("ipv_reader.zig");
const select = @import("select.zig");
const transform = @import("transform.zig");

fn makeTempFile(allocator: std.mem.Allocator, io: std.Io, name: []const u8, content: []const u8) ![]u8 {
    const path = try std.fmt.allocPrint(allocator, "/tmp/{s}", .{name});
    const file = try std.Io.Dir.cwd().createFile(io, path, .{ .truncate = true });
    try file.writeStreamingAll(io, content);
    file.close(io);
    return path;
}

fn cleanupFile(io: std.Io, path: []const u8) void {
    std.Io.Dir.cwd().deleteFile(io, path) catch {};
}

test "arquivo inexistente -> FileNotFound" {
    const io = std.testing.io;
    try std.testing.expectError(
        ipv.IpvError.FileNotFound,
        ipv.load(std.testing.allocator, io, "/caminho/que/nao/existe.ipv"),
    );
}

test "arquivo curto demais -> FileTooSmall" {
    const io = std.testing.io;
    const path = try makeTempFile(std.testing.allocator, io, "test_too_small.ipv", "0123456789");
    defer std.testing.allocator.free(path);
    defer cleanupFile(io, path);

    try std.testing.expectError(
        ipv.IpvError.FileTooSmall,
        ipv.load(std.testing.allocator, io, path),
    );
}

test "cabecalho com dims zero -> InvalidHeader" {
    const io = std.testing.io;
    var content: [0x20]u8 = @splat(0);
    const path = try makeTempFile(std.testing.allocator, io, "test_zero_dims.ipv", &content);
    defer std.testing.allocator.free(path);
    defer cleanupFile(io, path);

    try std.testing.expectError(
        ipv.IpvError.InvalidHeader,
        ipv.load(std.testing.allocator, io, path),
    );
}

test "cabecalho com dims gigantes -> InvalidHeader" {
    const io = std.testing.io;
    var content: [0x20]u8 = @splat(0);
    content[0x10] = 0x00;
    content[0x11] = 0x01;
    content[0x12] = 0x86;
    content[0x13] = 0x9F;
    content[0x14] = 0x00;
    content[0x15] = 0x00;
    content[0x16] = 0x00;
    content[0x17] = 0x64;

    const path = try makeTempFile(std.testing.allocator, io, "test_huge_dims.ipv", &content);
    defer std.testing.allocator.free(path);
    defer cleanupFile(io, path);

    try std.testing.expectError(
        ipv.IpvError.InvalidHeader,
        ipv.load(std.testing.allocator, io, path),
    );
}

test "sem blocos RPNG -> NoRpngBlocks" {
    const io = std.testing.io;
    var content: [0x20]u8 = @splat(0);
    content[0x13] = 0x64;
    content[0x17] = 0x64;

    const path = try makeTempFile(std.testing.allocator, io, "test_no_rpng.ipv", &content);
    defer std.testing.allocator.free(path);
    defer cleanupFile(io, path);

    try std.testing.expectError(
        ipv.IpvError.NoRpngBlocks,
        ipv.load(std.testing.allocator, io, path),
    );
}

test "bloco RPNG truncado -> CorruptedBlock" {
    const io = std.testing.io;
    var content: [0x40]u8 = @splat(0);
    content[0x13] = 0x64;
    content[0x17] = 0x64;
    content[0x18] = 'R';
    content[0x19] = 'P';
    content[0x1A] = 'N';
    content[0x1B] = 'G';

    const path = try makeTempFile(std.testing.allocator, io, "test_truncated_rpng.ipv", &content);
    defer std.testing.allocator.free(path);
    defer cleanupFile(io, path);

    try std.testing.expectError(
        ipv.IpvError.CorruptedBlock,
        ipv.load(std.testing.allocator, io, path),
    );
}
const png_writer = @import("png_writer.zig");

fn appendBlock(a: std.mem.Allocator, list: *std.ArrayList(u8), area: i32, box_w: i32, box_h: i32, x: i32, y: i32, runs: []const u16, png: []const u8) !void {
    try list.appendSlice(a, "RPNG");
    try list.appendNTimes(a, 0, 9);
    for ([_]i32{ area, area, box_w, box_h, x, y, 0, 0, 0, 0 }) |v| try appendInt(a, list, u32, @bitCast(v));
    try appendInt(a, list, u32, @intCast(runs.len * 2));
    for (runs) |r| try appendInt(a, list, u16, r);
    try appendInt(a, list, u32, @intCast(png.len));
    try list.appendSlice(a, png);
}

fn appendInt(a: std.mem.Allocator, list: *std.ArrayList(u8), comptime T: type, v: T) !void {
    var b: [@divExact(@bitSizeOf(T), 8)]u8 = undefined;
    std.mem.writeInt(T, &b, v, .big);
    try list.appendSlice(a, &b);
}

test "monta a camada: trechos, PNG invertido e y de baixo pra cima; ignora historico" {
    const a = std.testing.allocator;
    const red = [4]u8{ 255, 0, 0, 255 };
    const green = [4]u8{ 0, 255, 0, 255 };
    // fila = R G (uma linha só)
    const png = try png_writer.encode(a, 2, 1, &(red ++ green));
    defer a.free(png);

    var file: std.ArrayList(u8) = .empty;
    defer file.deinit(a);
    try file.appendNTimes(a, 0, 0x18);
    file.items[0x13] = 2;
    file.items[0x17] = 2;
    // recorte antigo (área 1x1) que não pode aparecer
    try appendBlock(a, &file, 1, 1, 1, 0, 0, &.{ 0, 1 }, png);
    // caixa 2x2: vazio 1, pintado 2, vazio 1
    try appendBlock(a, &file, 2, 2, 2, 0, 0, &.{ 1, 2, 1 }, png);

    var doc = try ipv.parse(a, file.items);
    defer doc.deinit();
    try std.testing.expectEqual(@as(usize, 1), doc.layers.items.len);
    const clear = [4]u8{ 0, 0, 0, 0 };
    // de cima pra baixo: (G, .) / (., R)
    try std.testing.expectEqualSlices(u8, &(green ++ clear ++ clear ++ red), doc.layers.items[0].pixels);
}

fn appendRecord(a: std.mem.Allocator, list: *std.ArrayList(u8), kind: u32, body: []const u8) !void {
    try appendInt(a, list, u32, kind);
    try appendInt(a, list, u32, @intCast(body.len));
    try list.appendSlice(a, body);
    try appendInt(a, list, i32, -@as(i32, @intCast(body.len + 8)));
}

fn appendEntry(a: std.mem.Allocator, list: *std.ArrayList(u8), id: i32, parent: i32, folder: bool) !void {
    var body: [47]u8 = @splat(0);
    std.mem.writeInt(i32, body[0..4], id, .big);
    body[4] = 1;
    std.mem.writeInt(u32, body[5..9], @bitCast(@as(f32, 1.0)), .big);
    std.mem.writeInt(i32, body[31..35], parent, .big);
    try appendRecord(a, list, if (folder) 0x03000403 else 0x03000402, &body);
}

test "tabela de camadas: pasta vira quadro e os ajustes marcam animacao" {
    const a = std.testing.allocator;
    const png = try png_writer.encode(a, 1, 1, &.{ 255, 0, 0, 255 });
    defer a.free(png);

    var file: std.ArrayList(u8) = .empty;
    defer file.deinit(a);
    var head: [29]u8 = @splat(0);
    head[11] = 2; // largura
    head[15] = 2; // altura
    try appendRecord(a, &file, 0x01000100, &head);
    for ([_]i32{ 2, 8, 0 }) |id| {
        var body: std.ArrayList(u8) = .empty;
        defer body.deinit(a);
        try body.appendNTimes(a, 0, 8);
        try appendInt(a, &body, i32, id);
        try body.appendNTimes(a, 0, 9);
        try appendBlock(a, &body, 2, 1, 1, 0, 0, &.{ 0, 1 }, png);
        try appendRecord(a, &file, 0x01000500, body.items);
    }
    var final: std.ArrayList(u8) = .empty;
    defer final.deinit(a);
    try appendEntry(a, &final, 2, 1, false);
    try appendEntry(a, &final, 0, 1, false);
    try appendEntry(a, &final, 1, -5, true);
    try appendEntry(a, &final, 8, 9, false);
    try appendEntry(a, &final, 9, -5, true);
    try appendRecord(a, &final, 0x01000604, &.{ 0, 0, 0, 1, 0, 0, 0, 12 });
    try appendRecord(a, &file, 0x01000600, final.items);

    var doc = try ipv.parse(a, file.items);
    defer doc.deinit();
    try std.testing.expect(doc.is_animation);
    try std.testing.expectEqual(@as(u32, 2), doc.frame_count);
    try std.testing.expectEqual(@as(u32, 12), doc.fps);
    try std.testing.expectEqual(@as(usize, 3), doc.layers.items.len);
    for (doc.layers.items, [_]u32{ 0, 0, 1 }) |l, frame| try std.testing.expectEqual(frame, l.frame);
}

const Editor = @import("editor.zig").Editor;
const project = @import("project.zig");
const psd = @import("psd.zig");
const library = @import("library.zig");

fn testEditor() !Editor {
    var e: Editor = .{ .a = std.testing.allocator, .io = std.testing.io };
    errdefer e.deinit();
    try e.newCanvas(64, 64, false);
    return e;
}

fn alphaAt(e: *Editor, x: usize, y: usize) u8 {
    return e.layer().pixels[(y * 64 + x) * 4 + 3];
}

fn stroke(e: *Editor, from: [2]f32, to: [2]f32) void {
    e.press(from, false, false, false, 4);
    e.move(to);
    e.release();
}

test "pincel, borracha, desfazer e refazer" {
    var e = try testEditor();
    defer e.deinit();
    e.opts.stabilizer = 0;
    stroke(&e, .{ 10, 32 }, .{ 50, 32 });
    try std.testing.expect(alphaAt(&e, 30, 32) > 200);
    e.setTool(.eraser);
    stroke(&e, .{ 30, 10 }, .{ 30, 50 });
    try std.testing.expectEqual(0, alphaAt(&e, 30, 32));
    e.undo(false);
    try std.testing.expect(alphaAt(&e, 30, 32) > 200);
    e.undo(false);
    try std.testing.expectEqual(0, alphaAt(&e, 30, 32));
    e.undo(true);
    try std.testing.expect(alphaAt(&e, 30, 32) > 200);
}

test "balde respeita a selecao" {
    var e = try testEditor();
    defer e.deinit();
    e.setTool(.area);
    stroke(&e, .{ 0, 0 }, .{ 32, 64 });
    e.setTool(.bucket);
    e.opts.all_layers = false;
    e.press(.{ 10, 10 }, false, false, false, 4);
    try std.testing.expectEqual(255, alphaAt(&e, 10, 10));
    try std.testing.expectEqual(0, alphaAt(&e, 50, 10));
}

test "juntar camadas e desfazer" {
    var e = try testEditor();
    defer e.deinit();
    stroke(&e, .{ 10, 10 }, .{ 40, 10 });
    try std.testing.expect(e.addLayer());
    stroke(&e, .{ 10, 40 }, .{ 40, 40 });
    e.mergeDown();
    try std.testing.expectEqual(2, e.doc.?.layers.items.len);
    try std.testing.expect(alphaAt(&e, 20, 10) > 200 and alphaAt(&e, 20, 40) > 200);
    e.undo(false);
    try std.testing.expectEqual(3, e.doc.?.layers.items.len);
}

test "projeto .ptv ida e volta, e PSD" {
    const a = std.testing.allocator;
    var e = try testEditor();
    defer e.deinit();
    stroke(&e, .{ 10, 10 }, .{ 40, 40 });
    e.layer().blend = .multiply;
    const data = try project.encode(a, e.doc.?);
    defer a.free(data);
    var back = try project.decode(a, data);
    defer back.deinit();
    try std.testing.expectEqualSlices(u8, e.layer().pixels, back.layers.items[1].pixels);
    try std.testing.expectEqual(.multiply, back.layers.items[1].blend);

    const file = try psd.encode(a, back, back.layers.items[0].pixels, 0);
    defer a.free(file);
    try std.testing.expectEqualSlices(u8, "8BPS", file[0..4]);
}

test "arquivos: nao sobrescreve e a lixeira guarda" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var buf: [128]u8 = undefined;
    const dir = try std.fmt.bufPrint(&buf, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    try tmp.dir.writeFile(io, .{ .sub_path = "a.ipv", .data = "um" });
    try library.duplicate(a, io, dir, "a.ipv");
    try library.remove(a, io, dir, "a.ipv");
    var read: [8]u8 = undefined;
    try std.testing.expectEqualStrings("um", try tmp.dir.readFile(io, "a 2.ipv", &read));
    try std.testing.expectEqualStrings("um", try tmp.dir.readFile(io, "_lixeira/a.ipv", &read));
    try std.testing.expect(!library.validName("../fora"));
}

const paint = @import("paint.zig");
const filters = @import("filters.zig");
const sizeToPixels = @import("editor.zig").sizeToPixels;

test "camada com o bit de texto e sem o de visivel fica escondida" {
    const a = std.testing.allocator;
    const png = try png_writer.encode(a, 1, 1, &.{ 255, 0, 0, 255 });
    defer a.free(png);
    var file: std.ArrayList(u8) = .empty;
    defer file.deinit(a);
    var head: [29]u8 = @splat(0);
    head[11] = 2;
    head[15] = 2;
    try appendRecord(a, &file, 0x01000100, &head);
    var table: std.ArrayList(u8) = .empty;
    defer table.deinit(a);
    for ([_]u8{ 1, 32, 33 }, 0..) |flags, id| {
        var body: std.ArrayList(u8) = .empty;
        defer body.deinit(a);
        try body.appendNTimes(a, 0, 8);
        try appendInt(a, &body, i32, @intCast(id));
        try body.appendNTimes(a, 0, 9);
        try appendBlock(a, &body, 2, 1, 1, 0, 0, &.{ 0, 1 }, png);
        try appendRecord(a, &file, 0x01000500, body.items);
        var entry: [47]u8 = @splat(0);
        std.mem.writeInt(i32, entry[0..4], @intCast(id), .big);
        entry[4] = flags;
        std.mem.writeInt(u32, entry[5..9], @bitCast(@as(f32, 1.0)), .big);
        std.mem.writeInt(i32, entry[31..35], -5, .big);
        try appendRecord(a, &table, 0x03000402, &entry);
    }
    try appendRecord(a, &file, 0x01000600, table.items);
    var doc = try ipv.parse(a, file.items);
    defer doc.deinit();
    for (doc.layers.items, [_]bool{ true, false, true }) |l, shown| try std.testing.expectEqual(shown, l.visible);
}

test "tamanho em px e cm" {
    try std.testing.expectEqual(@as(?u32, 2000), sizeToPixels(2000, false, 0));
    try std.testing.expectEqual(@as(?u32, 2480), sizeToPixels(21, true, 300));
    try std.testing.expectEqual(@as(?u32, null), sizeToPixels(8193, false, 0));
    try std.testing.expectEqual(@as(?u32, null), sizeToPixels(0, false, 0));
    try std.testing.expectEqual(@as(?u32, null), sizeToPixels(100, true, 300));
}

test "triangulo de cores: ida e volta, cantos e fora" {
    const white = [2]f32{ 0, 0 };
    const black = [2]f32{ 0, 200 };
    const pure = [2]f32{ 200, 100 };
    for ([_][2]f32{ .{ 0, 1 }, .{ 1, 1 }, .{ 0.5, 0.5 }, .{ 0.2, 0.9 } }) |sv| {
        const k = paint.triangleWeights(sv[0], sv[1]);
        const p = [2]f32{ white[0] * k[0] + black[0] * k[1] + pure[0] * k[2], white[1] * k[0] + black[1] * k[1] + pure[1] * k[2] };
        const back = paint.triangleAt(white, black, pure, p, 0);
        try std.testing.expectApproxEqAbs(sv[0], back[0], 0.001);
        try std.testing.expectApproxEqAbs(sv[1], back[1], 0.001);
    }
    // muito pra baixo = preto; muito pra direita = cor pura
    try std.testing.expectApproxEqAbs(@as(f32, 0), paint.triangleAt(white, black, pure, .{ 0, 900 }, 0.5)[1], 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 1), paint.triangleAt(white, black, pure, .{ 900, 100 }, 0)[0], 0.001);
}

test "reguas: circulo mantem o raio, fuga escolhe a direcao" {
    var r = paint.RulerState{ .kind = .circle, .center = .{ 32, 32 } };
    const q = r.snap(.{ 52, 32 }, .{ 32, 40 });
    try std.testing.expectApproxEqAbs(@as(f32, 20), std.math.hypot(q[0] - 32, q[1] - 32), 0.001);
    r = .{ .kind = .persp2, .vp = .{ .{ -100, 0 }, .{ 100, 0 }, .{ 0, 0 } } };
    const vertical = r.pickAxis(.{ 0, 50 }, .{ 1, 80 });
    try std.testing.expectApproxEqAbs(@as(f32, 1), @abs(vertical[1]), 0.001);
}

test "duplicar quadro leva as camadas e desfaz de uma vez" {
    var e: Editor = .{ .a = std.testing.allocator, .io = std.testing.io };
    defer e.deinit();
    try e.newCanvas(64, 64, true);
    stroke(&e, .{ 10, 10 }, .{ 40, 10 });
    try std.testing.expect(e.addLayer());
    stroke(&e, .{ 10, 40 }, .{ 40, 40 });
    e.addFrame();
    e.stepFrame(-1);
    e.duplicateFrame();
    const d = &e.doc.?;
    try std.testing.expectEqual(3, d.frame_count);
    try std.testing.expectEqual(5, d.layers.items.len);
    for (d.layers.items, [_]u32{ 0, 0, 1, 1, 2 }) |l, f| try std.testing.expectEqual(f, l.frame);
    try std.testing.expectEqualSlices(u8, d.layers.items[0].pixels, d.layers.items[2].pixels);
    try std.testing.expectEqualSlices(u8, d.layers.items[1].pixels, d.layers.items[3].pixels);
    e.undo(false);
    try std.testing.expectEqual(2, e.doc.?.frame_count);
    try std.testing.expectEqual(3, e.doc.?.layers.items.len);
    e.undo(true);
    try std.testing.expectEqual(5, e.doc.?.layers.items.len);
}

test "camada de ajuste inverte so o que esta embaixo, e vai pro projeto" {
    const a = std.testing.allocator;
    var e = try testEditor();
    defer e.deinit();
    e.opts.filter = .invert;
    e.addAdjustment();
    e.pick(.{ 5, 5 });
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 255 }, &e.color);
    e.doc.?.audio = .{ .name = try a.dupe(u8, "a.ogg"), .data = try a.dupe(u8, "xyz") };
    const data = try project.encode(a, e.doc.?);
    defer a.free(data);
    var back = try project.decode(a, data);
    defer back.deinit();
    try std.testing.expectEqual(.invert, back.layers.items[2].adjust.?.filter);
    try std.testing.expectEqualStrings("xyz", back.audio.?.data);
}

test "niveis e curvas neutros nao mudam a cor" {
    for ([_]filters.Filter{ .levels, .curves }) |f| {
        for ([_]u8{ 0, 37, 128, 201, 255 }) |v| {
            const out = filters.pixel(f, 0, .{}, .{ v, v, v });
            try std.testing.expect(@abs(@as(i32, out[0]) - v) <= 1);
        }
    }
}

test "poligono regular, polilinha e grade magnetica" {
    var e = try testEditor();
    defer e.deinit();
    e.setTool(.vector);
    e.opts.vector = .polygon;
    e.opts.sides = 5;
    e.opts.snap = true;
    e.opts.grid_size = 16;
    stroke(&e, .{ 31, 33 }, .{ 47, 34 });
    const s = e.layer().shapes.items[0];
    try std.testing.expectEqual(5, s.n);
    try std.testing.expectApproxEqAbs(@as(f32, 48), s.pts[0][0], 0.01);
    e.opts.vector = .polyline;
    e.opts.snap = false;
    for ([_][2]f32{ .{ 5, 5 }, .{ 30, 5 }, .{ 30, 30 } }) |p| {
        e.press(p, false, false, false, 2);
        e.release();
    }
    e.finishPath();
    try std.testing.expectEqual(.polyline, e.layer().shapes.items[1].kind);
}

test "filtros que entortam e texto vertical com contorno nao quebram" {
    var e = try testEditor();
    defer e.deinit();
    stroke(&e, .{ 10, 10 }, .{ 50, 50 });
    e.setTool(.filter);
    for ([_]filters.Filter{ .fisheye, .polar }) |f| {
        for ([_]f32{ -1, 0.7 }) |v| {
            e.opts.filter = f;
            e.opts.filter_value = v;
            e.previewFilter();
        }
    }
    e.cancelFilter();
    e.font = @import("text.zig").Font.load(e.a, e.io);
    e.setTool(.text);
    e.opts.text_vertical = true;
    e.opts.text_outline = 3;
    e.opts.text_size = 20;
    e.press(.{ 30, 4 }, false, false, false, 4);
    e.typeText("Oi\nAí");
    e.commitText();
}

const ipv_writer = @import("ipv_writer.zig");

test "exportar .ipv e ler de volta" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const w = 400;
    const h = 300;
    for ([_]bool{ false, true }) |animated| {
        var doc = ipv.Document{ .canvas_width = w, .canvas_height = h, .allocator = a, .is_animation = animated, .frame_count = if (animated) 2 else 1, .fps = 24 };
        defer doc.deinit();
        for (0..4) |n| {
            const px = try a.alloc(u8, w * h * 4);
            @memset(px, 0);
            var layer = ipv.Layer{ .pixels = px, .frame = if (animated) @intCast(n / 2) else 0 };
            switch (n) {
                0 => @memset(px, 255), // tudo pintado: trechos maiores que 65535
                1 => {
                    for (50..80) |y| {
                        for (30 + y % 7..200) |x| px[(y * w + x) * 4 ..][0..4].* = .{ @intCast(x), @intCast(y), 9, 200 };
                    }
                    layer.setName("vermelho ç");
                    layer.opacity = 102;
                    layer.blend = .multiply;
                },
                2 => {
                    px[(h * w - 1) * 4 ..][0..4].* = .{ 1, 2, 3, 255 };
                    layer.clip = true;
                },
                else => layer.visible = false, // vazia e escondida
            }
            try doc.layers.append(a, layer);
        }
        const composite = doc.layers.items[0].pixels;
        const data = try ipv_writer.encode(a, doc, composite, .{ .title = "teste ç", .time = 1.8e9, .seed = 7, .frame = doc.frame_count - 1 });
        defer a.free(data);
        // o que o ibisPaint exige: tamanho na posição 18 e nada sobrando
        var p: usize = 0;
        while (p < data.len) {
            const n = std.mem.readInt(u32, data[p + 4 ..][0..4], .big);
            const body = data[p + 8 ..][0..n];
            if (std.mem.readInt(u32, data[p..][0..4], .big) == 0x01000500 and std.mem.readInt(i32, body[8..12], .big) >= 0) {
                try std.testing.expectEqual(n - 22, std.mem.readInt(u32, body[18..22], .big));
                if (n > 22) try std.testing.expectEqualStrings("RPNG", body[22..26]);
            }
            p += n + 12;
        }
        const path = try makeTempFile(a, io, if (animated) "rt_anim.ipv" else "rt_still.ipv", data);
        defer a.free(path);

        var back = try ipv.load(a, io, path);
        defer back.deinit();
        try std.testing.expectEqual(animated, back.is_animation);
        if (animated) try std.testing.expectEqual(doc.frame_count, back.frame_count);
        if (animated) try std.testing.expectEqual(24, back.fps);
        try std.testing.expectEqual(0, back.skipped);
        try std.testing.expectEqual(4, back.layers.items.len);
        for (doc.layers.items, back.layers.items) |x, y| {
            try std.testing.expectEqualSlices(u8, x.pixels, y.pixels);
            if (animated) try std.testing.expectEqual(x.frame, y.frame);
            try std.testing.expectEqual(x.opacity, y.opacity);
            try std.testing.expectEqual(x.visible, y.visible);
            try std.testing.expectEqual(x.clip, y.clip);
            try std.testing.expectEqual(x.blend, y.blend);
            try std.testing.expectEqualStrings(x.name[0..x.name_len], y.name[0..y.name_len]);
        }
    }
}

const sound_mod = @import("sound.zig");
const project_mod = @import("project.zig");

test "pastas: .ipv e projeto ida e volta" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    for ([_]bool{ false, true }) |animated| {
        var doc = ipv.Document{ .canvas_width = 16, .canvas_height = 16, .allocator = a, .is_animation = animated, .frame_count = if (animated) 2 else 1 };
        defer doc.deinit();
        var outer = ipv.Folder{ .opacity = 102 };
        outer.setName("fora");
        var inner = ipv.Folder{ .parent = 1, .visible = false };
        inner.setName("dentro");
        try doc.folders.appendSlice(a, &.{ outer, inner, .{} });
        const places = [_]struct { folder: u16, frame: u32 }{ .{ .folder = 0, .frame = 0 }, .{ .folder = 1, .frame = 0 }, .{ .folder = 2, .frame = 0 }, .{ .folder = 3, .frame = 1 } };
        for (places, 0..) |p, n| {
            const px = try a.alloc(u8, 16 * 16 * 4);
            @memset(px, @intCast(40 * (n + 1)));
            try doc.layers.append(a, .{ .pixels = px, .folder = p.folder, .frame = if (animated) p.frame else 0 });
        }
        try std.testing.expectEqual(102, doc.shown(doc.layers.items[1]));
        try std.testing.expectEqual(0, doc.shown(doc.layers.items[2]));

        const as_ipv = try ipv_writer.encode(a, doc, doc.layers.items[0].pixels, .{ .title = "p", .time = 1.8e9, .seed = 3 });
        defer a.free(as_ipv);
        const path = try makeTempFile(a, io, if (animated) "pastas_anim.ipv" else "pastas.ipv", as_ipv);
        defer a.free(path);
        var one = try ipv.load(a, io, path);
        defer one.deinit();
        const as_project = try project_mod.encode(a, doc);
        defer a.free(as_project);
        var two = try project_mod.decode(a, as_project);
        defer two.deinit();

        for ([_]ipv.Document{ one, two }) |back| {
            try std.testing.expectEqual(animated, back.is_animation);
            try std.testing.expectEqual(4, back.layers.items.len);
            try std.testing.expectEqual(3, back.folders.items.len);
            for (doc.layers.items, back.layers.items) |x, y| {
                try std.testing.expectEqual(doc.shown(x), back.shown(y));
                var b1: [ipv.max_depth]u16 = undefined;
                var b2: [ipv.max_depth]u16 = undefined;
                const left = doc.chain(x.folder, &b1);
                const right = back.chain(y.folder, &b2);
                try std.testing.expectEqual(left.len, right.len);
                for (left, right) |i, j| {
                    const f = doc.folders.items[i - 1];
                    const g = back.folders.items[j - 1];
                    try std.testing.expectEqualStrings(f.name[0..f.name_len], g.name[0..g.name_len]);
                    try std.testing.expectEqual(f.opacity, g.opacity);
                    try std.testing.expectEqual(f.visible, g.visible);
                }
                if (animated) try std.testing.expectEqual(x.frame, y.frame);
            }
        }
    }
}

test "trilha de áudio: deslocar, cortar e volume" {
    const a = std.testing.allocator;
    // 1 amostra = 4 bytes; a música vale 1000 nos dois canais por 100 ms
    const pcm = try a.alloc(u8, 4410 * 4);
    defer a.free(pcm);
    for (0..pcm.len / 2) |i| std.mem.writeInt(i16, pcm[i * 2 ..][0..2], 1000, .little);
    var audio = ipv.Audio{ .name = &.{}, .data = &.{}, .offset_ms = 100, .head_ms = 20, .tail_ms = 30, .volume = 200 };
    const out = try sound_mod.mix(a, pcm, audio, 13230 * 4);
    defer a.free(out);
    const at = struct {
        fn ms(data: []const u8, t: usize) i16 {
            return std.mem.readInt(i16, data[t * 441 / 10 * 4 ..][0..2], .little);
        }
    }.ms;
    try std.testing.expectEqual(0, at(out, 90));
    try std.testing.expectEqual(2000, at(out, 110));
    try std.testing.expectEqual(2000, at(out, 140));
    try std.testing.expectEqual(0, at(out, 160)); // sobraram 50 ms depois dos cortes
    audio.offset_ms = -10;
    audio.head_ms = 0;
    audio.tail_ms = 0;
    const early = try sound_mod.mix(a, pcm, audio, 13230 * 4);
    defer a.free(early);
    try std.testing.expectEqual(2000, at(early, 80));
    try std.testing.expectEqual(0, at(early, 95));
}

const brush_import = @import("brush_import.zig");

test "pincel IPBZ: QR inválido não passa, fluxo acumula e espaçamento separa carimbos" {
    try std.testing.expectError(error.NotABrush, brush_import.parse("nada"));
    try std.testing.expectError(error.BadBrush, brush_import.parse("IPBZ\x00\x01\x00\x00lixo"));

    const a = std.testing.allocator;
    var layer: [100 * 20 * 4]u8 = @splat(0);
    var s = try paint.Stroke.begin(a, &layer, 100, 20, .{ .size = 6, .spacing = 3, .hardness = 1 }, .{ 0, 0, 0, 255 }, .paint, .{}, &.{}, .{ 5, 10 });
    defer s.deinit(a);
    _ = s.to(a, &layer, .{ 5, 10 });
    var x: f32 = 7;
    while (x < 60) : (x += 2) _ = s.to(a, &layer, .{ x, 10 });
    try std.testing.expectEqual(255, layer[(10 * 100 + 5) * 4 + 3]);
    try std.testing.expectEqual(0, layer[(10 * 100 + 14) * 4 + 3]); // vão entre carimbos

    var soft: [100 * 20 * 4]u8 = @splat(0);
    var f = try paint.Stroke.begin(a, &soft, 100, 20, .{ .size = 10, .spacing = 0.1, .flow = 0.1, .opacity = 0.5 }, .{ 0, 0, 0, 255 }, .paint, .{}, &.{}, .{ 5, 10 });
    defer f.deinit(a);
    _ = f.to(a, &soft, .{ 5, 10 });
    const once = soft[(10 * 100 + 5) * 4 + 3];
    _ = f.to(a, &soft, .{ 60, 10 });
    const built = soft[(10 * 100 + 30) * 4 + 3];
    try std.testing.expect(once > 0 and once < 40);
    try std.testing.expect(built > once and built <= 128);
}

test "balde fechando vãos não vaza por uma abertura no contorno" {
    const a = std.testing.allocator;
    var px: [40 * 40 * 4]u8 = @splat(0);
    for (10..31) |i| {
        for ([_]usize{ 10 * 40 + i, 30 * 40 + i, i * 40 + 10, i * 40 + 30 }) |p| px[p * 4 + 3] = 255;
    }
    for (19..22) |x| px[(10 * 40 + x) * 4 + 3] = 0; // vão de 3 px
    var mask: [40 * 40]u8 = @splat(0);
    try select.flood(a, &mask, &px, 40, 40, 20, 20, 10, true);
    try std.testing.expectEqual(255, mask[0]);
    @memset(&mask, 0);
    try select.floodGap(a, &mask, &px, 40, 40, 20, 20, 10, 2);
    try std.testing.expectEqual(0, mask[0]);
    try std.testing.expectEqual(255, mask[11 * 40 + 11]); // encosta no traço
    try std.testing.expectEqual(255, mask[29 * 40 + 29]);
}

test "malha sem mexer em nada não muda a imagem, e mexendo muda" {
    const a = std.testing.allocator;
    var layer: [32 * 32 * 4]u8 = @splat(0);
    for (8..24) |y| {
        for (8..24) |x| layer[(y * 32 + x) * 4 ..][0..4].* = .{ @intCast(x * 8), @intCast(y * 8), 40, 255 };
    }
    var f = try transform.Floating.begin(a, &layer, 32, .{ .x0 = 8, .y0 = 8, .x1 = 24, .y1 = 24 }, &.{});
    defer f.deinit(a);
    try f.meshOn(a, 32 * 32);
    var out: [32 * 32 * 4]u8 = undefined;
    f.render(&out, 32, 32);
    for (layer, out) |x, y| try std.testing.expect(@abs(@as(i32, x) - y) <= 1);
    f.mesh.?[5][0] += 4;
    f.render(&out, 32, 32);
    try std.testing.expect(!std.mem.eql(u8, &layer, &out));
}

test "filtros novos rodam em imagem pequena" {
    const a = std.testing.allocator;
    var src: [5 * 3 * 4]u8 = @splat(200);
    var dst: [5 * 3 * 4]u8 = undefined;
    for ([_]filters.Filter{ .emboss, .chrome, .ripple, .channels }) |f| {
        for ([_]f32{ -1, 0, 1 }) |v| try filters.apply(a, f, v, .{}, &src, &dst, 5, 3, &.{});
    }
}

test "ponta de imagem: PNG preto no branco vira máscara cortada" {
    const a = std.testing.allocator;
    var rgba: [20 * 20 * 4]u8 = @splat(255);
    for (5..9) |y| {
        for (4..12) |x| rgba[(y * 20 + x) * 4 ..][0..3].* = .{ 0, 0, 0 };
    }
    const file = try png_writer.encode(a, 20, 20, &rgba);
    defer a.free(file);
    const m = try brush_import.makeMask(a, file);
    defer a.free(m.px);
    try std.testing.expectEqual(8, m.side);
    try std.testing.expectEqual(255, m.px[4 * 8 + 4]);
    try std.testing.expectEqual(0, m.px[0]);

    // maior que o limite de 256: reduz
    const big = try a.alloc(u8, 400 * 400 * 4);
    defer a.free(big);
    @memset(big, 255);
    for (0..400 * 400) |i| big[i * 4 ..][0..3].* = .{ 0, 0, 0 };
    const large = try png_writer.encode(a, 400, 400, big);
    defer a.free(large);
    const n = try brush_import.makeMask(a, large);
    defer a.free(n.px);
    try std.testing.expectEqual(256, n.side);
    try std.testing.expectEqual(255, n.px[256 * 128 + 128]);
}

test "modos de mistura do ipv: ida e volta" {
    const reader = @import("ipv_reader.zig");
    const canvas = @import("canvas.zig");
    for (std.enums.values(canvas.Blend)) |m| try std.testing.expectEqual(m, reader.blendFromCode(reader.blendCode(m)));
    try std.testing.expectEqual(canvas.Blend.screen, reader.blendFromCode(9));
}

test "timelapse: só os traços que valem, sem borracha" {
    const a = std.testing.allocator;
    var e = try testEditor();
    defer e.deinit();
    stroke(&e, .{ 2, 2 }, .{ 20, 20 });
    stroke(&e, .{ 2, 20 }, .{ 20, 2 });
    e.undo(false);
    var list = try e.history.traces(a);
    try std.testing.expectEqual(@as(usize, 1), list.len);
    a.free(list);
    e.undo(true);
    e.history.max_size = 1; // o traço antigo sai do desfazer, mas fica no timelapse
    stroke(&e, .{ 5, 5 }, .{ 6, 9 });
    list = try e.history.traces(a);
    defer a.free(list);
    try std.testing.expectEqual(@as(usize, 3), list.len);

    const writer = @import("ipv_writer.zig");
    const doc = e.doc.?;
    const data = try writer.encode(a, doc, doc.layers.items[0].pixels, .{ .title = "t", .time = 1.8e9, .seed = 1, .frame = 0, .traces = list });
    defer a.free(data);
    var p: usize = 0;
    var strokes: usize = 0;
    var snapshots: usize = 0;
    while (p < data.len) {
        const kind = std.mem.readInt(u32, data[p..][0..4], .big);
        const n = std.mem.readInt(u32, data[p + 4 ..][0..4], .big);
        try std.testing.expectEqual(-@as(i32, @intCast(n + 8)), std.mem.readInt(i32, data[p + 8 + n ..][0..4], .big));
        if (kind == 0x02000300) {
            const points = std.mem.readInt(u32, data[p + 8 + 36 ..][0..4], .big);
            try std.testing.expectEqual(40 + points * 28 + 526, n);
            strokes += 1;
        }
        if (kind == 0x03000600) snapshots += 1;
        p += 12 + n;
    }
    try std.testing.expectEqual(@as(usize, 3), strokes);
    try std.testing.expectEqual(@as(usize, 2), snapshots);
}

test "força da caneta muda a espessura do traço" {
    var e = try testEditor();
    defer e.deinit();
    e.opts.stabilizer = 0;
    e.opts.brush.size = 20;
    e.pressure = 0.2;
    stroke(&e, .{ 10, 32 }, .{ 50, 32 });
    try std.testing.expect(alphaAt(&e, 30, 32) > 200);
    try std.testing.expectEqual(0, alphaAt(&e, 30, 39)); // fino
    e.pressure = 1;
    stroke(&e, .{ 10, 32 }, .{ 50, 32 });
    try std.testing.expect(alphaAt(&e, 30, 39) > 200); // tamanho cheio
    try std.testing.expectEqual(20, e.opts.brush.size); // a configuração não muda
}

test "sem sobrepor: passar de novo em baixa opacidade não escurece" {
    var e = try testEditor();
    defer e.deinit();
    e.opts.stabilizer = 0;
    e.opts.brush.opacity = 0.3;
    e.opts.brush.no_overlap = true;
    stroke(&e, .{ 10, 32 }, .{ 50, 32 });
    const once = alphaAt(&e, 30, 32);
    stroke(&e, .{ 10, 32 }, .{ 50, 32 });
    stroke(&e, .{ 30, 10 }, .{ 30, 50 });
    try std.testing.expectEqual(once, alphaAt(&e, 30, 32));
    e.opts.brush.no_overlap = false;
    stroke(&e, .{ 10, 32 }, .{ 50, 32 });
    try std.testing.expect(alphaAt(&e, 30, 32) > once); // normal soma
}

test "projeto .ipvp antigo abre e não é sobrescrito" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [128]u8 = undefined;
    const path = try std.fmt.bufPrint(&buf, ".zig-cache/tmp/{s}/velho.ipvp", .{tmp.sub_path});
    var e = try testEditor();
    defer e.deinit();
    const data = try project.encode(a, e.doc.?);
    defer a.free(data);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "velho.ipvp", .data = data });
    try e.open(path);
    try std.testing.expect(e.project_path == null);
}

test "o .ptv guarda o histórico do timelapse" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [128]u8 = undefined;
    const path = try std.fmt.bufPrint(&buf, ".zig-cache/tmp/{s}/h.ptv", .{tmp.sub_path});
    var e = try testEditor();
    defer e.deinit();
    stroke(&e, .{ 10, 10 }, .{ 40, 40 });
    stroke(&e, .{ 40, 10 }, .{ 10, 40 });
    const data = try e.projectData();
    defer a.free(data);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "h.ptv", .data = data });

    var back: Editor = .{ .a = a, .io = std.testing.io };
    defer back.deinit();
    try back.open(path);
    try std.testing.expectEqual(2, back.history.old_traces.items.len);
    // salvar de novo não duplica nem perde nada
    const again = try back.projectData();
    defer a.free(again);
    try std.testing.expectEqualSlices(u8, data, again);
    // seção estragada não impede de abrir
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "h.ptv", .data = data[0 .. data.len - 3] });
    try back.open(path);
    try std.testing.expectEqual(0, back.history.old_traces.items.len);
}

test "pressão pode controlar a opacidade em vez do tamanho" {
    var e = try testEditor();
    defer e.deinit();
    e.opts.stabilizer = 0;
    e.opts.brush.size = 20;
    e.opts.brush.pressure_size = false;
    e.opts.brush.pressure_opacity = true;
    e.pressure = 0.4;
    stroke(&e, .{ 10, 32 }, .{ 50, 32 });
    try std.testing.expect(alphaAt(&e, 30, 39) > 0); // largura cheia
    try std.testing.expect(alphaAt(&e, 30, 32) > 90 and alphaAt(&e, 30, 32) < 140); // 46%
}
