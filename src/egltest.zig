const std = @import("std");
const egl = @import("egl.zig");

// The portal on this nvidia/wlroots setup delivers shm buffers only, so the
// GPU path never engages in production runs. This smoke test exercises it
// with a real driver-allocated dmabuf from the GBM render node instead.
// The bo cannot be CPU-mapped (nvidia prime), so pixel content is undefined;
// what is verified: EGL import, external-texture bind, shader, readback, and
// the forced-alpha path.

const GbmDevice = opaque {};
const GbmBo = opaque {};
extern "c" fn gbm_create_device(fd: c_int) ?*GbmDevice;
extern "c" fn gbm_device_destroy(dev: *GbmDevice) void;
extern "c" fn gbm_bo_create(dev: *GbmDevice, width: c_uint, height: c_uint, format: c_uint, flags: c_uint) ?*GbmBo;
extern "c" fn gbm_bo_get_fd(bo: *GbmBo) c_int;
extern "c" fn gbm_bo_get_stride(bo: *GbmBo) c_uint;
extern "c" fn gbm_bo_destroy(bo: *GbmBo) void;

const GBM_FORMAT_XRGB8888: c_uint = 0x34325258;
const GBM_BO_USE_LINEAR: c_uint = 1 << 4;

test "dmabuf import + GPU readback" {
    const allocator = std.testing.allocator;
    const render_node = "/dev/dri/renderD128";
    const fd_raw = std.os.linux.open(render_node, .{ .ACCMODE = .RDWR, .CLOEXEC = true }, 0);
    if (fd_raw == std.math.maxInt(usize)) {
        std.debug.print("skip: no render node\n", .{});
        return;
    }
    const fd: c_int = @intCast(fd_raw);
    defer _ = std.os.linux.close(fd);
    const dev = gbm_create_device(fd) orelse {
        std.debug.print("skip: gbm_create_device failed\n", .{});
        return;
    };
    defer gbm_device_destroy(dev);
    const bo = gbm_bo_create(dev, 256, 256, GBM_FORMAT_XRGB8888, GBM_BO_USE_LINEAR) orelse {
        std.debug.print("skip: gbm_bo_create failed\n", .{});
        return;
    };
    defer gbm_bo_destroy(bo);
    const bo_fd = gbm_bo_get_fd(bo);
    if (bo_fd < 0) return error.GbmFailed;
    defer _ = std.os.linux.close(bo_fd);

    const ctx = try egl.Context.init();
    defer ctx.deinit();

    const out = try allocator.alloc(u8, 256 * 256 * 4);
    defer allocator.free(out);
    try ctx.capture(.{ .fd = bo_fd, .offset = 0, .stride = @intCast(gbm_bo_get_stride(bo)) }, egl.fourcc_xrgb8888, 0, false, 256, 256, false, false, true, out);
    var i: usize = 0;
    while (i < out.len) : (i += 4)
        try std.testing.expectEqual(@as(u8, 255), out[i + 3]);

    // swizzled variant must also run clean (content is undefined here)
    try ctx.capture(.{ .fd = bo_fd, .offset = 0, .stride = @intCast(gbm_bo_get_stride(bo)) }, egl.fourcc_xbgr8888, 0, false, 256, 256, false, true, false, out);
}
