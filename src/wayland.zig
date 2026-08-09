const std = @import("std");
const c = @import("c.zig").wl;

pub const Output = struct {
    phys_width: u32,
    phys_height: u32,
    mode_width: u32,
    mode_height: u32,
};

const State = struct {
    phys_width: u32 = 0,
    phys_height: u32 = 0,
    mode_width: u32 = 0,
    mode_height: u32 = 0,
};

const Context = struct {
    allocator: std.mem.Allocator,
    registry: ?*c.wl_registry,
    states: *std.ArrayList(*State),
};

fn geometry(data: ?*anyopaque, _: ?*c.wl_output, _: c_int, _: c_int, physical_width: c_int, physical_height: c_int, _: c_int, _: ?[*:0]const u8, _: ?[*:0]const u8, _: c_int) callconv(.c) void {
    // physical size in mm; zero for virtual outputs
    const st: *State = @ptrCast(@alignCast(data orelse return));
    st.phys_width = @intCast(physical_width);
    st.phys_height = @intCast(physical_height);
}

fn mode(data: ?*anyopaque, _: ?*c.wl_output, flags: u32, width: c_int, height: c_int, _: c_int) callconv(.c) void {
    // keep only the current mode; older compositors send non-current modes too
    if (flags & 1 == 0) return;
    const st: *State = @ptrCast(@alignCast(data orelse return));
    st.mode_width = @intCast(width);
    st.mode_height = @intCast(height);
}

fn done(_: ?*anyopaque, _: ?*c.wl_output) callconv(.c) void {}

fn scale(_: ?*anyopaque, _: ?*c.wl_output, _: c_int) callconv(.c) void {}

fn name(_: ?*anyopaque, _: ?*c.wl_output, _: ?[*:0]const u8) callconv(.c) void {}

fn description(_: ?*anyopaque, _: ?*c.wl_output, _: ?[*:0]const u8) callconv(.c) void {}

fn globalRemove(_: ?*anyopaque, _: ?*c.wl_registry, _: u32) callconv(.c) void {}

fn global(data: ?*anyopaque, _: ?*c.wl_registry, global_name: u32, interface: ?[*:0]const u8, version: u32) callconv(.c) void {
    const iface = interface orelse return;
    if (!std.mem.eql(u8, std.mem.span(iface), "wl_output")) return;
    const ctx: *Context = @ptrCast(@alignCast(data orelse return));
    const st = ctx.allocator.create(State) catch return;
    st.* = .{};
    ctx.states.append(ctx.allocator, st) catch {
        ctx.allocator.destroy(st);
        return;
    };
    const output = c.wl_registry_bind(ctx.registry, global_name, &c.wl_output_interface, @min(version, 4)) orelse return;
    const wl_output: *c.wl_output = @ptrCast(output);
    _ = c.wl_output_add_listener(wl_output, &output_listener, st);
}

const output_listener = c.wl_output_listener{
    .geometry = geometry,
    .mode = mode,
    .done = done,
    .scale = scale,
    .name = name,
    .description = description,
};

const registry_listener = c.wl_registry_listener{
    .global = global,
    .global_remove = globalRemove,
};

// Enumerates wl_output globals (name, integer scale, current mode). Returns
// an empty slice when no display is reachable, e.g. outside a Wayland session.
pub fn listOutputs(allocator: std.mem.Allocator) ![]Output {
    const display = c.wl_display_connect(null) orelse return error.ConnectFailed;
    defer c.wl_display_disconnect(display);
    const registry = c.wl_display_get_registry(display) orelse return error.ConnectFailed;

    var states: std.ArrayList(*State) = .empty;
    defer {
        for (states.items) |st| allocator.destroy(st);
        states.deinit(allocator);
    }
    var ctx = Context{ .allocator = allocator, .registry = registry, .states = &states };
    _ = c.wl_registry_add_listener(registry, &registry_listener, &ctx);
    _ = c.wl_display_roundtrip(display);
    _ = c.wl_display_roundtrip(display);
    c.wl_registry_destroy(registry);

    var out: std.ArrayList(Output) = .empty;
    defer out.deinit(allocator);
    for (states.items) |st| {
        try out.append(allocator, .{
            .phys_width = st.phys_width,
            .phys_height = st.phys_height,
            .mode_width = st.mode_width,
            .mode_height = st.mode_height,
        });
    }
    return try out.toOwnedSlice(allocator);
}

pub fn freeOutputs(allocator: std.mem.Allocator, outputs: []const Output) void {
    allocator.free(outputs);
}
