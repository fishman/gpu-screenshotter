const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const c_mod = b.createModule(.{
        .root_source_file = b.path("src/c.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    // pipewire/spa headers live outside the default include path
    c_mod.addIncludePath(.{ .cwd_relative = "/usr/include/pipewire-0.3" });
    c_mod.addIncludePath(.{ .cwd_relative = "/usr/include/spa-0.2" });

    const exe_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    exe_mod.addImport("c", c_mod);
    // spa headers are needed for the inline functions in c.zig
    exe_mod.addIncludePath(.{ .cwd_relative = "/usr/include/pipewire-0.3" });
    exe_mod.addIncludePath(.{ .cwd_relative = "/usr/include/spa-0.2" });
    // libspa.so lives in the plugin dir, not the default lib path
    exe_mod.addLibraryPath(.{ .cwd_relative = "/usr/lib/spa-0.2" });
    exe_mod.linkSystemLibrary("dbus-1", .{});
    exe_mod.linkSystemLibrary("pipewire-0.3", .{});
    exe_mod.linkSystemLibrary("spa", .{});
    exe_mod.linkSystemLibrary("EGL", .{});
    exe_mod.linkSystemLibrary("GLESv2", .{});
    exe_mod.linkSystemLibrary("wayland-client", .{});

    const exe = b.addExecutable(.{
        .name = "gpu-screenshotter",
        .root_module = exe_mod,
    });
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    if (b.args) |args| run_cmd.addArgs(args);
    const run_step = b.step("run", "Run gpu-screenshotter");
    run_step.dependOn(&run_cmd.step);

    const test_mod = b.createModule(.{
        .root_source_file = b.path("src/png.zig"),
        .target = target,
        .optimize = optimize,
    });
    const tests = b.addTest(.{ .root_module = test_mod });

    // DMABuf smoke test: needs the C module for the EGL/GLES externs and the
    // gbm lib to allocate a real dmabuf from the render node
    const egltest_mod = b.createModule(.{
        .root_source_file = b.path("src/egltest.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    egltest_mod.addIncludePath(.{ .cwd_relative = "/usr/include/pipewire-0.3" });
    egltest_mod.addIncludePath(.{ .cwd_relative = "/usr/include/spa-0.2" });
    egltest_mod.addLibraryPath(.{ .cwd_relative = "/usr/lib/spa-0.2" });
    egltest_mod.linkSystemLibrary("EGL", .{});
    egltest_mod.linkSystemLibrary("GLESv2", .{});
    egltest_mod.linkSystemLibrary("gbm", .{});
    const egltests = b.addTest(.{ .root_module = egltest_mod });

    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&tests.step);
    test_step.dependOn(&egltests.step);
}
