// SPDX-License-Identifier: AGPL-3.0-only
//! Vídeo, GIF e WebP passam pelo ffmpeg, se ele estiver instalado.
const std = @import("std");
const ipv = @import("ipv_reader.zig");
const c = @import("stb");

pub const max_frames = 240;
const max_bytes: u64 = 1024 * 1024 * 1024;
const video_ext = [_][]const u8{ ".mp4", ".webm", ".mkv", ".mov", ".avi", ".gif", ".m4v" };
const image_ext = [_][]const u8{ ".png", ".jpg", ".jpeg", ".bmp" };
const audio_ext = [_][]const u8{ ".mp3", ".ogg", ".wav", ".flac", ".m4a", ".opus", ".aac" };
pub const audio_rate = 44100;
pub const audio_frame = 4; // bytes por amostra estéreo de 16 bits

fn hasExt(path: []const u8, list: []const []const u8) bool {
    for (list) |e| if (std.ascii.endsWithIgnoreCase(path, e)) return true;
    return false;
}
pub fn isVideo(path: []const u8) bool {
    return hasExt(path, &video_ext);
}
pub fn isImage(path: []const u8) bool {
    return hasExt(path, &image_ext);
}

pub fn isAudio(path: []const u8) bool {
    return hasExt(path, &audio_ext);
}

/// Pasta temporária nova em /tmp, pra nunca apagar nada que já existia.
pub fn tempDir(io: std.Io, buf: []u8, prefix: []const u8) ![]u8 {
    var n: u32 = 0;
    while (n < 1000) : (n += 1) {
        const name = try std.fmt.bufPrint(buf, "/tmp/{s}_{d}", .{ prefix, n });
        std.Io.Dir.cwd().createDir(io, name, .default_dir) catch |err| switch (err) {
            error.PathAlreadyExists => continue,
            else => return err,
        };
        return name;
    }
    return error.PathAlreadyExists;
}

/// Qualquer formato de áudio vira PCM 16 bits estéreo (até ~19 minutos).
pub fn decodeAudio(a: std.mem.Allocator, io: std.Io, data: []const u8) ![]u8 {
    const cwd = std.Io.Dir.cwd();
    var dir_buf: [128]u8 = undefined;
    const dir = try tempDir(io, &dir_buf, "ipv_audio");
    defer cwd.deleteTree(io, dir) catch {};
    var in_buf: [160]u8 = undefined;
    const input = try std.fmt.bufPrint(&in_buf, "{s}/entrada", .{dir});
    var out_buf: [160]u8 = undefined;
    const output = try std.fmt.bufPrint(&out_buf, "{s}/saida.raw", .{dir});
    try cwd.writeFile(io, .{ .sub_path = input, .data = data });
    try ffmpeg(a, io, &.{ "ffmpeg", "-v", "error", "-nostdin", "-i", input, "-vn", "-f", "s16le", "-ac", "2", "-ar", "44100", "-t", "1140", output });
    const pcm = try cwd.readFileAlloc(io, output, a, .limited(220 * 1024 * 1024));
    if (pcm.len < audio_frame) {
        a.free(pcm);
        return error.NoAudio;
    }
    return pcm;
}

pub fn ffmpeg(a: std.mem.Allocator, io: std.Io, argv: []const []const u8) !void {
    const r = std.process.run(a, io, .{ .argv = argv, .stdout_limit = .limited(1 << 20), .stderr_limit = .limited(1 << 20) }) catch |err| switch (err) {
        error.FileNotFound => return error.NoFfmpeg,
        else => return err,
    };
    defer a.free(r.stdout);
    defer a.free(r.stderr);
    if (r.term != .exited or r.term.exited != 0) {
        std.debug.print("ffmpeg: {s}\n", .{r.stderr});
        return error.FfmpegFailed;
    }
}

/// Cada quadro do vídeo vira um quadro da animação. Lado maior até 1280.
pub fn importVideo(a: std.mem.Allocator, io: std.Io, path: []const u8, fps: u32) !ipv.Document {
    const cwd = std.Io.Dir.cwd();
    // pasta temporária nova, pra nunca apagar nada que já existia
    var dir_buf: [128]u8 = undefined;
    var n: u32 = 0;
    const dir = while (n < 1000) : (n += 1) {
        const name = try std.fmt.bufPrint(&dir_buf, "/tmp/ipv_video_{d}", .{n});
        cwd.createDir(io, name, .default_dir) catch |err| switch (err) {
            error.PathAlreadyExists => continue,
            else => return err,
        };
        break name;
    } else return error.PathAlreadyExists;
    defer cwd.deleteTree(io, dir) catch {};

    var pattern_buf: [160]u8 = undefined;
    const pattern = try std.fmt.bufPrint(&pattern_buf, "{s}/%05d.png", .{dir});
    var filter_buf: [160]u8 = undefined;
    const filter = try std.fmt.bufPrint(&filter_buf, "fps={d},scale=w='min(1280,iw)':h='min(1280,ih)':force_original_aspect_ratio=decrease", .{fps});
    var count_buf: [16]u8 = undefined;
    const count = try std.fmt.bufPrint(&count_buf, "{d}", .{max_frames});
    try ffmpeg(a, io, &.{ "ffmpeg", "-v", "error", "-nostdin", "-i", path, "-vf", filter, "-frames:v", count, pattern });

    var doc: ?ipv.Document = null;
    errdefer if (doc) |*d| d.deinit();
    var used: u64 = 0;
    var i: u32 = 1;
    while (i <= max_frames) : (i += 1) {
        var name_buf: [160]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buf, "{s}/{d:0>5}.png", .{ dir, i });
        const data = cwd.readFileAlloc(io, name, a, .limited(64 * 1024 * 1024)) catch break;
        defer a.free(data);
        var w: c_int = 0;
        var h: c_int = 0;
        var comp: c_int = 0;
        const img = c.stbi_load_from_memory(data.ptr, @intCast(data.len), &w, &h, &comp, 4) orelse return error.InvalidPng;
        defer c.stbi_image_free(img);
        if (doc == null) doc = .{ .canvas_width = @intCast(w), .canvas_height = @intCast(h), .allocator = a, .frame_count = 0, .is_animation = true, .fps = fps };
        const d = &doc.?;
        if (w != d.canvas_width or h != d.canvas_height) return error.InvalidPng;
        const size = @as(usize, d.canvas_width) * d.canvas_height * 4;
        used += size;
        if (used > max_bytes) break;
        const pixels = try a.dupe(u8, img[0..size]);
        errdefer a.free(pixels);
        try d.layers.append(a, .{ .pixels = pixels, .frame = i - 1 });
        d.frame_count = i;
    }
    return doc orelse error.NoLayers;
}
