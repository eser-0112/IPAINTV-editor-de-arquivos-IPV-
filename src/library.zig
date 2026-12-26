// SPDX-License-Identifier: AGPL-3.0-only
//! Arquivos do disco: listar pastas, criar, renomear, duplicar, mover e
//! mandar pra lixeira. Nada é apagado de verdade.
const std = @import("std");
const media = @import("media.zig");

pub const trash = "_lixeira";

pub const Item = struct {
    name: []u8,
    is_dir: bool,
};

pub fn isArt(name: []const u8) bool {
    return std.ascii.endsWithIgnoreCase(name, ".ipv") or std.ascii.endsWithIgnoreCase(name, ".ptv") or std.ascii.endsWithIgnoreCase(name, ".ipvp");
}

fn less(_: void, x: Item, y: Item) bool {
    if (x.is_dir != y.is_dir) return x.is_dir;
    return std.ascii.lessThanIgnoreCase(x.name, y.name);
}

pub fn free(a: std.mem.Allocator, list: *std.ArrayList(Item)) void {
    for (list.items) |i| a.free(i.name);
    list.clearRetainingCapacity();
}

pub fn scan(a: std.mem.Allocator, io: std.Io, path: []const u8, list: *std.ArrayList(Item)) !void {
    free(a, list);
    var dir = try std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |e| {
        if (e.name.len == 0 or e.name[0] == '.') continue;
        const is_dir = e.kind == .directory;
        if (!is_dir and !(e.kind == .file and (isArt(e.name) or media.isImage(e.name) or media.isVideo(e.name) or media.isAudio(e.name)))) continue;
        const name = try a.dupe(u8, e.name);
        list.append(a, .{ .name = name, .is_dir = is_dir }) catch |err| {
            a.free(name);
            return err;
        };
    }
    std.mem.sort(Item, list.items, {}, less);
}

pub fn join(a: std.mem.Allocator, dir: []const u8, name: []const u8) ![]u8 {
    if (std.mem.eql(u8, dir, ".")) return a.dupe(u8, name);
    return std.fs.path.join(a, &.{ dir, name });
}

fn exists(io: std.Io, path: []const u8) bool {
    _ = std.Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return true;
}

/// `dir/name`, ou `dir/name 2`, `dir/name 3`... se já existir.
pub fn freeName(a: std.mem.Allocator, io: std.Io, dir: []const u8, name: []const u8) ![]u8 {
    const ext = std.fs.path.extension(name);
    const stem = name[0 .. name.len - ext.len];
    var n: u32 = 1;
    while (n < 10000) : (n += 1) {
        const candidate = if (n == 1) try a.dupe(u8, name) else try std.fmt.allocPrint(a, "{s} {d}{s}", .{ stem, n, ext });
        defer a.free(candidate);
        const full = try join(a, dir, candidate);
        if (!exists(io, full)) return full;
        a.free(full);
    }
    return error.PathAlreadyExists;
}

pub fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > 200 or name[0] == '.') return false;
    return std.mem.findScalar(u8, name, '/') == null and std.mem.findScalar(u8, name, '\\') == null;
}

pub fn newFolder(a: std.mem.Allocator, io: std.Io, dir: []const u8, name: []const u8) !void {
    if (!validName(name)) return error.BadName;
    const full = try freeName(a, io, dir, name);
    defer a.free(full);
    try std.Io.Dir.cwd().createDir(io, full, .default_dir);
}

/// Move `from` para dentro de `to_dir` com o nome `name`, sem sobrescrever.
pub fn moveTo(a: std.mem.Allocator, io: std.Io, from: []const u8, to_dir: []const u8, name: []const u8) !void {
    if (!validName(name)) return error.BadName;
    const full = try freeName(a, io, to_dir, name);
    defer a.free(full);
    const cwd = std.Io.Dir.cwd();
    try cwd.rename(from, cwd, full, io);
}

pub fn duplicate(a: std.mem.Allocator, io: std.Io, dir: []const u8, name: []const u8) !void {
    const from = try join(a, dir, name);
    defer a.free(from);
    const to = try freeName(a, io, dir, name);
    defer a.free(to);
    const cwd = std.Io.Dir.cwd();
    const data = try cwd.readFileAlloc(io, from, a, .limited(512 * 1024 * 1024));
    defer a.free(data);
    try cwd.writeFile(io, .{ .sub_path = to, .data = data });
}

pub fn remove(a: std.mem.Allocator, io: std.Io, dir: []const u8, name: []const u8) !void {
    const from = try join(a, dir, name);
    defer a.free(from);
    const bin = try join(a, dir, trash);
    defer a.free(bin);
    try std.Io.Dir.cwd().createDirPath(io, bin);
    try moveTo(a, io, from, bin, name);
}

/// Copia uma imagem pra pasta materials/ (sem sobrescrever). Devolve o caminho.
pub fn importTexture(a: std.mem.Allocator, io: std.Io, from: []const u8) ![]u8 {
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, "materials");
    const data = try cwd.readFileAlloc(io, from, a, .limited(64 * 1024 * 1024));
    defer a.free(data);
    const to = try freeName(a, io, "materials", std.fs.path.basename(from));
    errdefer a.free(to);
    try cwd.writeFile(io, .{ .sub_path = to, .data = data });
    return to;
}
