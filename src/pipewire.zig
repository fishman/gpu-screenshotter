const std = @import("std");
const c = @import("c.zig").pw;

pub const Error = error{ PipewireFailed, Timeout, OutOfMemory };

// declared in pipewire/pipewire.h only, which we skip (see c.zig)
extern "c" fn pw_init(argc: ?*c_int, argv: [*c][*c]u8) c_int;

pub const drm_format_mod_invalid: u64 = 0x00ffffffffffffff;

// wl_output_transform numbering, as written into the VideoTransform meta
// (4-7 are the flipped variants)
const transform_flipped: u32 = 4;
const transform_flipped_270: u32 = 7;

pub const Plane = struct { fd: std.posix.fd_t, offset: u32, stride: i32 };

pub const Crop = struct { x: u32, y: u32, width: u32, height: u32 };

pub const Frame = struct {
    dma_buf: bool,
    format: u32,
    has_modifier: bool,
    modifier: u64,
    width: u32,
    height: u32,
    y_flip: bool,
    crop: ?Crop,
    num_planes: usize,
    planes: [4]Plane,
    data: ?[*]const u8,
    stride: i32,

    pub fn deinit(self: *Frame) void {
        if (!self.dma_buf) return;
        for (self.planes[0..self.num_planes]) |p| _ = std.os.linux.close(p.fd);
    }
};

const video_formats = [_]u32{
    c.SPA_VIDEO_FORMAT_BGRx,
    c.SPA_VIDEO_FORMAT_BGR,
    c.SPA_VIDEO_FORMAT_RGBx,
    c.SPA_VIDEO_FORMAT_RGB,
    c.SPA_VIDEO_FORMAT_RGBA,
    c.SPA_VIDEO_FORMAT_BGRA,
};

const Timespec = extern struct { tv_sec: isize, tv_nsec: isize };

fn monoMs() i64 {
    var ts: std.os.linux.timespec = undefined;
    _ = std.os.linux.clock_gettime(std.os.linux.CLOCK.MONOTONIC, &ts);
    return @as(i64, ts.sec) * 1000 + @divFloor(ts.nsec, std.time.ns_per_ms);
}

pub const Capture = struct {
    allocator: std.mem.Allocator,
    main_loop: *c.pw_main_loop,
    loop: *c.pw_loop,
    context: *c.pw_context,
    core: *c.pw_core,
    stream: *c.pw_stream,
    stream_listener: c.spa_hook,
    timer: *c.spa_source,
    node: u32,

    frame_ready: bool = false,
    failed: bool = false,
    negotiated: bool = false,

    frame: Frame = undefined,
    raw: c.struct_spa_video_info_raw = undefined,

    pub fn init(allocator: std.mem.Allocator, fd: std.posix.fd_t, node: u32) !*Capture {
        if (pw_init(null, null) < 0) return error.PipewireFailed;
        // The pipewire listener holds a raw pointer to this struct for the
        // lifetime of the stream, so it must live on the heap, not the stack
        const self = try allocator.create(Capture);
        errdefer allocator.destroy(self);
        const main_loop = c.pw_main_loop_new(null) orelse return error.PipewireFailed;
        errdefer c.pw_main_loop_destroy(main_loop);
        const loop = c.pw_main_loop_get_loop(main_loop);
        const context = c.pw_context_new(loop, null, 0) orelse return error.PipewireFailed;
        errdefer c.pw_context_destroy(context);
        // pw_context_connect_fd takes ownership of the fd; keep a private dup
        // fcntl was removed from std.posix in 0.16; go through the syscall
        const dup_result = std.os.linux.fcntl(fd, @intCast(std.posix.F.DUPFD_CLOEXEC), 0);
        if (dup_result == std.math.maxInt(usize)) return error.PipewireFailed;
        const dup_fd: std.posix.fd_t = @intCast(dup_result);
        const core = c.pw_context_connect_fd(context, dup_fd, null, 0) orelse {
        _ = std.os.linux.close(dup_fd);
            return error.PipewireFailed;
        };
        errdefer _ = c.pw_core_disconnect(core);

        var props_items = [4]c.struct_spa_dict_item{
            .{ .key = "media.type", .value = "Video" },
            .{ .key = "media.category", .value = "Capture" },
            .{ .key = "media.role", .value = "Screen" },
            .{ .key = "stream.capture.sync", .value = "false" },
        };
        const dict = c.struct_spa_dict{ .n_items = props_items.len, .items = @ptrCast(&props_items) };
        const props = c.pw_properties_new_dict(&dict) orelse return error.OutOfMemory;
        const stream = c.pw_stream_new(core, "gpu-screenshotter", props) orelse return error.OutOfMemory;

        self.* = Capture{
            .allocator = allocator,
            .main_loop = main_loop,
            .loop = loop,
            .context = context,
            .core = core,
            .stream = stream,
            .stream_listener = std.mem.zeroes(c.spa_hook),
            .timer = undefined,
            .node = node,
        };
        c.pw_stream_add_listener(stream, &self.stream_listener, &stream_events, @ptrCast(self));

        self.timer = c.pw_loop_add_timer(loop, onTimer, @ptrCast(self)) orelse return error.PipewireFailed;
        var ts: Timespec = .{ .tv_sec = 15, .tv_nsec = 0 };
        _ = c.pw_loop_update_timer(loop, self.timer, @ptrCast(&ts), null, false);

        // Offer every format twice: with a modifier choice (DMA-BUF) and
        // without (plain shared memory fallback)
        var buf: [8192]u8 align(8) = undefined;
        var b = podBuilder(&buf);
        var params: [2 * video_formats.len]?*const c.struct_spa_pod = undefined;
        var n: usize = 0;
        for (video_formats) |f| {
            params[n] = buildFormat(&b, f, &[_]u64{drm_format_mod_invalid});
            n += 1;
            params[n] = buildFormat(&b, f, null);
            n += 1;
        }
        if (c.pw_stream_connect(stream, c.SPA_DIRECTION_INPUT, node, c.PW_STREAM_FLAG_AUTOCONNECT | c.PW_STREAM_FLAG_MAP_BUFFERS, @ptrCast(&params), @intCast(n)) < 0)
            return error.PipewireFailed;
        return self;
    }

    pub fn run(self: *Capture) !Frame {
        _ = c.pw_main_loop_run(self.main_loop);
        if (self.failed) return error.PipewireFailed;
        if (!self.frame_ready) return error.Timeout;
        return self.frame;
    }

    pub fn deinit(self: *Capture) void {
        c.pw_stream_destroy(self.stream);
        _ = c.pw_core_disconnect(self.core);
        c.pw_context_destroy(self.context);
        c.pw_main_loop_destroy(self.main_loop);
        self.allocator.destroy(self);
    }
};

fn podBuilder(buf: []u8) c.struct_spa_pod_builder {
    var b: c.struct_spa_pod_builder = std.mem.zeroes(c.struct_spa_pod_builder);
    b.data = @ptrCast(buf.ptr);
    b.size = @intCast(buf.len);
    return b;
}

// spa_pod_builder_add_object is a variadic macro; the extern primitives
// below replicate its expansion (push_object + props + pop)
fn buildFormat(b: *c.struct_spa_pod_builder, format: u32, modifiers: ?[]const u64) ?*c.struct_spa_pod {
    var frame: c.struct_spa_pod_frame = undefined;
    _ = c.spa_pod_builder_push_object(b, &frame, c.SPA_TYPE_OBJECT_Format, c.SPA_PARAM_EnumFormat);
    _ = c.spa_pod_builder_prop(b, c.SPA_FORMAT_mediaType, 0);
    _ = c.spa_pod_builder_id(b, c.SPA_MEDIA_TYPE_video);
    _ = c.spa_pod_builder_prop(b, c.SPA_FORMAT_mediaSubtype, 0);
    _ = c.spa_pod_builder_id(b, c.SPA_MEDIA_SUBTYPE_raw);
    _ = c.spa_pod_builder_prop(b, c.SPA_FORMAT_VIDEO_format, 0);
    _ = c.spa_pod_builder_id(b, format);
    if (modifiers) |mods| {
        _ = c.spa_pod_builder_prop(b, c.SPA_FORMAT_VIDEO_modifier, c.SPA_POD_PROP_FLAG_MANDATORY | c.SPA_POD_PROP_FLAG_DONT_FIXATE);
        var mf: c.struct_spa_pod_frame = undefined;
        _ = c.spa_pod_builder_push_choice(b, &mf, c.SPA_CHOICE_Enum, 0);
        _ = c.spa_pod_builder_long(b, @intCast(mods[0]));
        for (mods) |m| _ = c.spa_pod_builder_long(b, @intCast(m));
        _ = c.spa_pod_builder_pop(b, &mf);
    }
    _ = c.spa_pod_builder_prop(b, c.SPA_FORMAT_VIDEO_size, 0);
    {
        var sf: c.struct_spa_pod_frame = undefined;
        _ = c.spa_pod_builder_push_choice(b, &sf, c.SPA_CHOICE_Range, 0);
        _ = c.spa_pod_builder_rectangle(b, 32, 32);
        _ = c.spa_pod_builder_rectangle(b, 1, 1);
        _ = c.spa_pod_builder_rectangle(b, 16384, 16384);
        _ = c.spa_pod_builder_pop(b, &sf);
    }
    _ = c.spa_pod_builder_prop(b, c.SPA_FORMAT_VIDEO_framerate, 0);
    {
        var ff: c.struct_spa_pod_frame = undefined;
        _ = c.spa_pod_builder_push_choice(b, &ff, c.SPA_CHOICE_Range, 0);
        _ = c.spa_pod_builder_fraction(b, 0, 1);
        _ = c.spa_pod_builder_fraction(b, 0, 1);
        _ = c.spa_pod_builder_fraction(b, 500, 1);
        _ = c.spa_pod_builder_pop(b, &ff);
    }
    return @ptrCast(@alignCast(c.spa_pod_builder_pop(b, &frame)));
}

fn buildParamMeta(b: *c.struct_spa_pod_builder, meta_type: u32, size: usize) ?*c.struct_spa_pod {
    var frame: c.struct_spa_pod_frame = undefined;
    _ = c.spa_pod_builder_push_object(b, &frame, c.SPA_TYPE_OBJECT_ParamMeta, c.SPA_PARAM_Meta);
    _ = c.spa_pod_builder_prop(b, c.SPA_PARAM_META_type, 0);
    _ = c.spa_pod_builder_id(b, meta_type);
    _ = c.spa_pod_builder_prop(b, c.SPA_PARAM_META_size, 0);
    _ = c.spa_pod_builder_int(b, @intCast(size));
    return @ptrCast(@alignCast(c.spa_pod_builder_pop(b, &frame)));
}

fn buildParamBuffers(b: *c.struct_spa_pod_builder, buffer_types: u32) ?*c.struct_spa_pod {
    var frame: c.struct_spa_pod_frame = undefined;
    _ = c.spa_pod_builder_push_object(b, &frame, c.SPA_TYPE_OBJECT_ParamBuffers, c.SPA_PARAM_Buffers);
    _ = c.spa_pod_builder_prop(b, c.SPA_PARAM_BUFFERS_dataType, 0);
    _ = c.spa_pod_builder_int(b, @intCast(buffer_types));
    return @ptrCast(@alignCast(c.spa_pod_builder_pop(b, &frame)));
}

fn onStateChanged(user_data: ?*anyopaque, prev_state: c.enum_pw_stream_state, new_state: c.enum_pw_stream_state, error_msg: [*c]const u8) callconv(.c) void {
    _ = prev_state;
    const self: *Capture = @ptrCast(@alignCast(user_data));
    if (new_state == c.PW_STREAM_STATE_ERROR) {
        if (error_msg) |e| std.log.err("pipewire stream error: {s}", .{std.mem.span(e)});
        self.failed = true;
        _ = c.pw_main_loop_quit(self.main_loop);
    }
}

fn onParamChanged(user_data: ?*anyopaque, id: u32, param: ?*const c.struct_spa_pod) callconv(.c) void {
    const self: *Capture = @ptrCast(@alignCast(user_data));
    if (id != c.SPA_PARAM_Format) return;
    const p = param orelse return;
    var media_type: u32 = 0;
    var media_subtype: u32 = 0;
    if (c.spa_format_parse(p, &media_type, &media_subtype) < 0) return;
    if (media_type != c.SPA_MEDIA_TYPE_video or media_subtype != c.SPA_MEDIA_SUBTYPE_raw) return;
    if (c.spa_format_video_raw_parse(p, &self.raw) < 0) return;
    self.negotiated = true;

    const has_modifier = c.spa_pod_find_prop(p, null, c.SPA_FORMAT_VIDEO_modifier) != null;
    var buffer_types: u32 = 0;
    if (has_modifier) buffer_types |= @as(u32, 1) << @intCast(c.SPA_DATA_DmaBuf);
    buffer_types |= @as(u32, 1) << @intCast(c.SPA_DATA_MemPtr);

    var buf: [2048]u8 align(8) = undefined;
    var b = podBuilder(&buf);
    var params: [3]?*const c.struct_spa_pod = undefined;
    var n: usize = 0;
    params[n] = buildParamMeta(&b, c.SPA_META_VideoCrop, @sizeOf(c.struct_spa_meta_region));
    n += 1;
    params[n] = buildParamMeta(&b, c.SPA_META_VideoTransform, @sizeOf(c.struct_spa_meta_videotransform));
    n += 1;
    params[n] = buildParamBuffers(&b, buffer_types);
    n += 1;
    _ = c.pw_stream_update_params(self.stream, @ptrCast(&params), @intCast(n));
}

fn onProcess(user_data: ?*anyopaque) callconv(.c) void {
    const self: *Capture = @ptrCast(@alignCast(user_data));

    // Keep the most recent buffer with video content, return the rest
    var kept: ?*c.struct_pw_buffer = null;
    while (c.pw_stream_dequeue_buffer(self.stream)) |buf| {
        const b = buf.*.buffer orelse {
            _ = c.pw_stream_queue_buffer(self.stream, buf);
            continue;
        };
        const has_content = blk: {
            if (b.*.n_datas == 0) break :blk false;
            const chunk = b.*.datas[0].chunk orelse break :blk false;
            break :blk chunk.*.size != 0 and (chunk.*.flags & c.SPA_CHUNK_FLAG_CORRUPTED) == 0;
        };
        if (has_content) {
            if (kept) |old| _ = c.pw_stream_queue_buffer(self.stream, old);
            kept = buf;
        } else {
            _ = c.pw_stream_queue_buffer(self.stream, buf);
        }
    }
    const pw_buf = kept orelse return;
    defer _ = c.pw_stream_queue_buffer(self.stream, pw_buf);
    const b = pw_buf.buffer orelse return;

    var frame = Frame{
        .dma_buf = b.*.datas[0].type == c.SPA_DATA_DmaBuf,
        .format = self.raw.format,
        .has_modifier = self.raw.modifier != drm_format_mod_invalid,
        .modifier = self.raw.modifier,
        .width = self.raw.size.width,
        .height = self.raw.size.height,
        .y_flip = false,
        .crop = null,
        .num_planes = 0,
        .planes = undefined,
        .data = null,
        .stride = 0,
    };

    if (frame.dma_buf) {
        frame.num_planes = @min(b.*.n_datas, 4);
        for (frame.planes[0..frame.num_planes], 0..) |*plane, i| {
            const d = b.*.datas[i];
            const chunk = d.chunk orelse {
                self.failed = true;
                _ = c.pw_main_loop_quit(self.main_loop);
                return;
            };
            const dup_result = std.os.linux.fcntl(@intCast(d.fd), @intCast(std.posix.F.DUPFD_CLOEXEC), 0);
            if (dup_result == std.math.maxInt(usize)) {
                self.failed = true;
                _ = c.pw_main_loop_quit(self.main_loop);
                return;
            }
            const fd: std.posix.fd_t = @intCast(dup_result);
            plane.* = .{ .fd = fd, .offset = chunk.*.offset, .stride = chunk.*.stride };
        }
    } else {
        frame.data = @ptrCast(b.*.datas[0].data);
        frame.stride = b.*.datas[0].chunk.*.stride;
        frame.num_planes = 1;
    }

    if (c.spa_buffer_find_meta_data(&b.*, c.SPA_META_VideoCrop, @sizeOf(c.struct_spa_meta_region))) |m| {
        const region: *c.struct_spa_meta_region = @ptrCast(@alignCast(m));
        if (region.region.size.width != 0 and region.region.size.height != 0) {
            frame.crop = .{
                .x = @intCast(region.region.position.x),
                .y = @intCast(region.region.position.y),
                .width = @intCast(region.region.size.width),
                .height = @intCast(region.region.size.height),
            };
        }
    }
    if (c.spa_buffer_find_meta_data(&b.*, c.SPA_META_VideoTransform, @sizeOf(c.struct_spa_meta_videotransform))) |m| {
        const t: *c.struct_spa_meta_videotransform = @ptrCast(@alignCast(m));
        frame.y_flip = t.transform >= transform_flipped and t.transform <= transform_flipped_270;
    }

    self.frame = frame;
    self.frame_ready = true;
    _ = c.pw_main_loop_quit(self.main_loop);
}

fn onTimer(user_data: ?*anyopaque, expirations: u64) callconv(.c) void {
    _ = expirations;
    const self: *Capture = @ptrCast(@alignCast(user_data));
    self.failed = true;
    _ = c.pw_main_loop_quit(self.main_loop);
}

const stream_events = c.struct_pw_stream_events{
    .version = 2,
    .state_changed = onStateChanged,
    .param_changed = onParamChanged,
    .process = onProcess,
};
