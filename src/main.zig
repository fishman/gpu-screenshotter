const std = @import("std");
const c = @import("c.zig");
const dbus = @import("dbus.zig");
const pw = @import("pipewire.zig");
const egl = @import("egl.zig");
const png = @import("png.zig");
const wayland = @import("wayland.zig");

pub fn main(init: std.process.Init.Minimal) void {
    var gpa = std.heap.DebugAllocator(.{}){};
    defer _ = gpa.deinit();
    run(gpa.allocator(), init.args) catch |err| {
        std.log.err("failed: {s}", .{@errorName(err)});
        std.process.exit(1);
    };
}

fn run(allocator: std.mem.Allocator, args: std.process.Args) !void {
    var output: ?[:0]const u8 = null;
    var cursor = false;
    var window = false;

    var it = std.process.Args.Iterator.init(args);
    defer it.deinit();
    _ = it.next();
    while (it.next()) |arg| {
        if (std.mem.eql(u8, arg, "-o") or std.mem.eql(u8, arg, "--output")) {
            output = it.next() orelse return error.MissingArg;
        } else if (std.mem.eql(u8, arg, "--cursor")) {
            cursor = true;
        } else if (std.mem.eql(u8, arg, "--window")) {
            window = true;
        } else if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            printUsage();
            return;
        } else {
            std.debug.print("unknown argument: {s}\n", .{arg});
            printUsage();
            return error.UnknownArg;
        }
    }

    var output_owned: ?[]const u8 = null;
    defer if (output_owned) |p| allocator.free(p);
    const output_path: []const u8 = if (output) |o| o else blk: {
        output_owned = try defaultOutputPath(allocator);
        break :blk output_owned.?;
    };

    // output scale comes from the wayland output whose mode matches the
    // captured size; unmatched sizes (windows, headless) keep scale 1
    const outputs: []const wayland.Output = wayland.listOutputs(allocator) catch &.{};
    defer wayland.freeOutputs(allocator, outputs);

    var portal = try dbus.Portal.init(allocator);
    defer portal.deinit();
    const session = try portal.createSession();
    defer allocator.free(session);
    defer portal.closeSession(session);

    // the portal advertises which cursor modes it can do; hidden (the default)
    // is not supported on wlroots, so fall back instead of failing the call
    const cursor_mode = try portal.pickCursorMode(cursor);

    // no source id is passed: the portal implementation picks the monitor
    // (first one) or shows its chooser (rofi) for window selection
    try portal.selectSources(session, null, cursor_mode, window);
    const node = try portal.start(session);
    const fd = try portal.openPipeWireRemote(session);

    var capture = try pw.Capture.init(allocator, fd, node);
        _ = std.os.linux.close(fd);
    defer capture.deinit();
    var frame = try capture.run();
    defer frame.deinit();

    std.log.info("captured {d}x{d} format {d} ({s} path)", .{
        frame.width,
        frame.height,
        frame.format,
        if (frame.dma_buf) "gpu" else "cpu",
    });

    // window captures are not tied to an output, so no density is known
    const density = if (window) null else outputDensity(outputs, frame.width, frame.height);
    if (frame.dma_buf)
        try captureGpu(allocator, &frame, output_path, density)
    else
        try captureCpu(allocator, &frame, output_path, density);

    std.log.info("wrote {s}", .{output_path});
}

fn printUsage() void {
    std.debug.print(
        \\usage: gpu-screenshotter [options]
        \\  -o, --output <file>   output PNG file (default: screenshot-<timestamp>.png in $XDG_SCREENSHOT_DIR or the current directory)
        \\      --cursor          embed the cursor in the capture
        \\      --window          capture a window (the portal shows a picker)
        \\  -h, --help            show this help
        \\
    , .{});
}

// screenshot folder pattern: $XDG_SCREENSHOT_DIR when set, else the current
// directory; the folder is created if missing
fn defaultOutputPath(allocator: std.mem.Allocator) ![]const u8 {
    var ts: std.os.linux.timespec = undefined;
    _ = std.os.linux.clock_gettime(std.os.linux.CLOCK.REALTIME, &ts);
    const name = try std.fmt.allocPrint(allocator, "screenshot-{d}.png", .{ts.sec});

    const dir = getEnv("XDG_SCREENSHOT_DIR") orelse return name;
    if (dir.len == 0) return name;
    const trimmed = std.mem.trimEnd(u8, dir, "/");
    if (trimmed.len == 0) return name;

    var threaded = std.Io.Threaded.init(allocator, .{});
    const io = threaded.io();
    std.Io.Dir.createDirPath(std.Io.Dir.cwd(), io, trimmed) catch {
        std.log.warn("cannot create {s}, writing to the current directory", .{trimmed});
        return name;
    };
    defer allocator.free(name);
    return std.fmt.allocPrint(allocator, "{s}/{s}", .{ trimmed, name });
}

// borrowed lookup into the libc process environ
fn getEnv(key: []const u8) ?[]const u8 {
    var i: usize = 0;
    while (environ[i]) |entry| : (i += 1) {
        const e = std.mem.span(entry);
        if (e.len > key.len and std.mem.eql(u8, e[0..key.len], key) and e[key.len] == '=') {
            return e[key.len + 1 ..];
        }
    }
    return null;
}

extern var environ: [*:null]?[*:0]u8;

fn fourccForFormat(format: u32) ?u32 {
    return switch (format) {
        c.pw.SPA_VIDEO_FORMAT_BGRx, c.pw.SPA_VIDEO_FORMAT_BGR => egl.fourcc_xrgb8888,
        c.pw.SPA_VIDEO_FORMAT_RGBx, c.pw.SPA_VIDEO_FORMAT_RGB => egl.fourcc_xbgr8888,
        c.pw.SPA_VIDEO_FORMAT_RGBA => egl.fourcc_abgr8888,
        c.pw.SPA_VIDEO_FORMAT_BGRA => egl.fourcc_argb8888,
        else => null,
    };
}

fn bytesPerPixel(format: u32) usize {
    return switch (format) {
        c.pw.SPA_VIDEO_FORMAT_RGB, c.pw.SPA_VIDEO_FORMAT_BGR => 3,
        else => 4,
    };
}

// pixels per meter of the captured output, from its mode and physical size;
// matches the screen's own density, so the image displays 1:1 there
fn captureSize(frame: *const pw.Frame) struct { w: u32, h: u32 } {
    return .{ .w = if (frame.crop) |cr| cr.width else frame.width, .h = if (frame.crop) |cr| cr.height else frame.height };
}

fn outputDensity(outputs: []const wayland.Output, w: u32, h: u32) ?png.Density {
    var match: ?wayland.Output = null;
    for (outputs) |o| {
        if (o.mode_width == w and o.mode_height == h) {
            if (match != null) return null;
            match = o;
        }
    }
    const o = match orelse return null;
    if (o.phys_width == 0 or o.phys_height == 0) return null;
    return .{
        .x = @intCast(@divTrunc(@as(u64, w) * 1000, o.phys_width)),
        .y = @intCast(@divTrunc(@as(u64, h) * 1000, o.phys_height)),
    };
}

fn writePng(allocator: std.mem.Allocator, path: []const u8, width: u32, height: u32, rgba: []const u8, density: ?png.Density) !void {
    var png_buf: std.ArrayList(u8) = .empty;
    defer png_buf.deinit(allocator);
    var png_writer = std.Io.Writer.Allocating.fromArrayList(allocator, &png_buf);
    try png.write(allocator, &png_writer.writer, width, height, rgba, density);
    png_buf = png_writer.toArrayList();

    // the Threaded io file writer wedges before issuing a syscall; create the
    // file via the io vtable (works) and push the finished bytes with raw
    // syscalls instead
    var threaded = std.Io.Threaded.init(allocator, .{});
    const io = threaded.io();
    const file = try std.Io.Dir.createFileAbsolute(io, path, .{});
    defer file.close(io);
    var off: usize = 0;
    while (off < png_buf.items.len) {
        const n = std.os.linux.write(file.handle, png_buf.items.ptr + off, png_buf.items.len - off);
        if (n == std.math.maxInt(usize)) return error.WriteFailed;
        off += n;
    }
}


fn captureGpu(allocator: std.mem.Allocator, frame: *pw.Frame, output_path: []const u8, density: ?png.Density) !void {
    // ponytail: multi-plane (YUV etc) skipped; all our formats are single-plane
    if (frame.num_planes != 1) return error.UnsupportedPlanes;
    const fourcc_value = fourccForFormat(frame.format) orelse return error.UnsupportedFormat;
    const swap = fourcc_value == egl.fourcc_xrgb8888 or fourcc_value == egl.fourcc_argb8888;
    const x_alpha = fourcc_value == egl.fourcc_xrgb8888 or fourcc_value == egl.fourcc_xbgr8888;

    var egl_ctx = try egl.Context.init();
    defer egl_ctx.deinit();

    const full = try allocator.alloc(u8, @as(usize, frame.width) * @as(usize, frame.height) * 4);
    defer allocator.free(full);
    try egl_ctx.capture(frame.planes[0], fourcc_value, frame.modifier, frame.has_modifier, frame.width, frame.height, frame.y_flip, swap, x_alpha, full);

    const size = captureSize(frame);
    const rgba = try allocator.alloc(u8, @as(usize, size.w) * @as(usize, size.h) * 4);
    defer allocator.free(rgba);
    if (frame.crop) |cr| {
        var r: u32 = 0;
        while (r < size.h) : (r += 1) {
            // readback is flipped if the buffer was; the crop region is in
            // buffer coordinates, so mirror it when flipped
            const src_row: usize = if (frame.y_flip)
                @as(usize, frame.height) - cr.y - cr.height + r
            else
                @as(usize, cr.y) + r;
            const src = full[src_row * frame.width * 4 + cr.x * 4 ..][0 .. size.w * 4];
            @memcpy(rgba[r * size.w * 4 ..][0..size.w * 4], src);
        }
    } else {
        @memcpy(rgba, full);
    }
    try writePng(allocator, output_path, size.w, size.h, rgba, density);
}

fn captureCpu(allocator: std.mem.Allocator, frame: *pw.Frame, output_path: []const u8, density: ?png.Density) !void {
    const data = frame.data orelse return error.NoFrame;
    const format = frame.format;
    const bpp = bytesPerPixel(format);
    const swap = format == c.pw.SPA_VIDEO_FORMAT_BGRx or format == c.pw.SPA_VIDEO_FORMAT_BGR or format == c.pw.SPA_VIDEO_FORMAT_BGRA;
    const x_alpha = swap or format == c.pw.SPA_VIDEO_FORMAT_RGBx or format == c.pw.SPA_VIDEO_FORMAT_RGB;
    const stride: usize = if (frame.stride > 0) @intCast(frame.stride) else @as(usize, frame.width) * bpp;

    const size = captureSize(frame);
    const rgba = try allocator.alloc(u8, @as(usize, size.w) * @as(usize, size.h) * 4);
    defer allocator.free(rgba);

    var r: u32 = 0;
    while (r < size.h) : (r += 1) {
        const base: usize = if (frame.crop) |cr| cr.y else 0;
        const x0: usize = if (frame.crop) |cr| cr.x else 0;
        const src_row: usize = if (frame.y_flip) base + size.h - 1 - r else base + r;
        const src = data[src_row * stride ..];
        const dst = rgba[r * size.w * 4 ..][0 .. size.w * 4];
        var x: usize = 0;
        while (x < size.w) : (x += 1) {
            const p = src[(x0 + x) * bpp ..];
            const a = if (bpp == 4) p[3] else 255;
            if (swap) {
                dst[x * 4 + 0] = p[2];
                dst[x * 4 + 1] = p[1];
                dst[x * 4 + 2] = p[0];
            } else {
                dst[x * 4 + 0] = p[0];
                dst[x * 4 + 1] = p[1];
                dst[x * 4 + 2] = p[2];
            }
            dst[x * 4 + 3] = if (x_alpha) 255 else a;
        }
    }
    try writePng(allocator, output_path, size.w, size.h, rgba, density);
}
