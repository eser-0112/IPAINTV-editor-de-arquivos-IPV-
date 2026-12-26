const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.option(std.builtin.Optimize, "optimize", "debug, safe (padrão), fast ou small") orelse .safe;

    const sdl_translate = b.addTranslateC(.{
        .root_source_file = b.path("third_party/sdl_include.h"),
        .target = target,
        .optimize = optimize,
    });
    const sdl_mod = sdl_translate.createModule();
    sdl_mod.linkSystemLibrary("SDL2", .{});

    const stb_translate = b.addTranslateC(.{
        .root_source_file = b.path("third_party/stb_include.h"),
        .target = target,
        .optimize = optimize,
    });
    const stb_mod = stb_translate.createModule();

    const exe_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    exe_mod.addImport("c", sdl_mod);
    exe_mod.addImport("stb", stb_mod);
    exe_mod.addCSourceFile(.{
        .file = b.path("third_party/stb_image_impl.c"),
        .flags = &.{"-std=c99"},
    });
    exe_mod.addIncludePath(b.path("third_party"));
    exe_mod.addCSourceFiles(.{
        .root = b.path("third_party/quirc"),
        .files = &.{ "quirc.c", "decode.c", "identify.c", "version_db.c" },
        // o quirc estoura float->int em candidatos degenerados; sem isso o programa fecha
        .flags = &.{ "-std=c99", "-fno-sanitize=undefined" },
    });

    const exe = b.addExecutable(.{
        .name = "meu_ipv_editor",
        .root_module = exe_mod,
    });
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    const run_step = b.step("run", "Roda o editor");
    run_step.dependOn(&run_cmd.step);

    const test_mod = b.createModule(.{
        .root_source_file = b.path("src/test_errors.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    test_mod.addImport("stb", stb_mod);
    test_mod.addCSourceFile(.{
        .file = b.path("third_party/stb_image_impl.c"),
        .flags = &.{"-std=c99"},
    });
    test_mod.addIncludePath(b.path("third_party"));
    test_mod.addCSourceFiles(.{
        .root = b.path("third_party/quirc"),
        .files = &.{ "quirc.c", "decode.c", "identify.c", "version_db.c" },
        // o quirc estoura float->int em candidatos degenerados; sem isso o programa fecha
        .flags = &.{ "-std=c99", "-fno-sanitize=undefined" },
    });

    const tests = b.addTest(.{ .root_module = test_mod });
    const run_tests = b.addRunArtifact(tests);
    const test_step = b.step("test", "Roda os testes de erro");
    test_step.dependOn(&run_tests.step);
}