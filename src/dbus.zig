const std = @import("std");
const c = @import("c.zig").dbus;

pub const Error = error{
    OutOfMemory,
    DbusFailed,
    ResponseNotOk,
    UnexpectedReply,
    UnsupportedReply,
    Timeout,
};

// portal spec values: 1=Embedded, 2=Metadata, 4=Hidden
pub const CursorMode = enum(u32) { embedded = 1, metadata = 2, hidden = 4 };

// DBusError contains bitfields, so cImport leaves it opaque; mirror the
// public layout (dbus-errors.h) and cast at the call boundary
const DBusErrorBuf = extern struct {
    name: ?[*:0]const u8,
    message: ?[*:0]const u8,
    dummies: c_uint,
    padding1: ?*anyopaque,
};

const DictValue = union(enum) {
    string: [:0]const u8,
    string_array: []const [:0]const u8,
    uint32: u32,
    boolean: bool,
};

const DictEntry = struct {
    key: [:0]const u8,
    value: DictValue,
};

const response_timeout_ms: i32 = 15000;

fn monoMs() i64 {
    var ts: std.os.linux.timespec = undefined;
    _ = std.os.linux.clock_gettime(std.os.linux.CLOCK.MONOTONIC, &ts);
    return @as(i64, ts.sec) * 1000 + @divFloor(ts.nsec, std.time.ns_per_ms);
}

pub const Portal = struct {
    allocator: std.mem.Allocator,
    conn: *c.DBusConnection,
    err: DBusErrorBuf,
    random_str: [16]u8,
    handle_counter: u32 = 0,
    rule_added: bool = false,

    pub fn init(allocator: std.mem.Allocator) !Portal {
        var self: Portal = undefined;
        self.allocator = allocator;
        const alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789";
        var rnd: [16]u8 = undefined;
        _ = std.os.linux.getrandom(&rnd, rnd.len, 0);
        for (rnd, 0..) |byte, i| self.random_str[i] = alphabet[byte % 62];
        c.dbus_error_init(@ptrCast(&self.err));
        self.conn = c.dbus_bus_get(c.DBUS_BUS_SESSION, @ptrCast(&self.err)) orelse {
            if (c.dbus_error_is_set(@ptrCast(&self.err)) != 0)
                std.log.err("dbus_bus_get failed: {s}", .{std.mem.span(self.err.message orelse "unknown")});
            return error.DbusFailed;
        };
        return self;
    }

    pub fn deinit(self: *Portal) void {
        c.dbus_connection_unref(self.conn);
        c.dbus_error_free(@ptrCast(&self.err));
    }

    fn handleToken(self: *Portal, buf: *[64]u8) [:0]const u8 {
        const s = std.fmt.bufPrintZ(buf, "gpu_screenshotter_handle_{s}_{d}", .{ self.random_str[0..], self.handle_counter }) catch unreachable;
        self.handle_counter += 1;
        return s;
    }

    fn sessionToken(self: *Portal, buf: *[64]u8) [:0]const u8 {
        return std.fmt.bufPrintZ(buf, "gpu_screenshotter_session_{s}", .{self.random_str[0..]}) catch unreachable;
    }

    fn newCall(self: *Portal, interface: [:0]const u8, method: [:0]const u8) !*c.DBusMessage {
        _ = self;
        return c.dbus_message_new_method_call(
            "org.freedesktop.portal.Desktop",
            "/org/freedesktop/portal/desktop",
            interface,
            method,
        ) orelse error.OutOfMemory;
    }

fn appendDict(it: *c.DBusMessageIter, entries: []const DictEntry) !void {
        var array_it: c.DBusMessageIter = undefined;
        if (c.dbus_message_iter_open_container(it, c.DBUS_TYPE_ARRAY, "{sv}", &array_it) == 0) return error.DbusFailed;
        for (entries) |entry| {
            var entry_it: c.DBusMessageIter = undefined;
            if (c.dbus_message_iter_open_container(&array_it, c.DBUS_TYPE_DICT_ENTRY, null, &entry_it) == 0) return error.DbusFailed;
            const key_ptr: [*:0]const u8 = entry.key.ptr;
            if (c.dbus_message_iter_append_basic(&entry_it, c.DBUS_TYPE_STRING, @ptrCast(&key_ptr)) == 0) return error.DbusFailed;
            var variant_it: c.DBusMessageIter = undefined;
            switch (entry.value) {
                .string => |s| {
                    if (c.dbus_message_iter_open_container(&entry_it, c.DBUS_TYPE_VARIANT, c.DBUS_TYPE_STRING_AS_STRING, &variant_it) == 0) return error.DbusFailed;
                    const str_ptr: [*:0]const u8 = s.ptr;
                    if (c.dbus_message_iter_append_basic(&variant_it, c.DBUS_TYPE_STRING, @ptrCast(&str_ptr)) == 0) return error.DbusFailed;
                },
                .string_array => |arr| {
                    if (c.dbus_message_iter_open_container(&entry_it, c.DBUS_TYPE_VARIANT, "as", &variant_it) == 0) return error.DbusFailed;
                    var str_arr_it: c.DBusMessageIter = undefined;
                    if (c.dbus_message_iter_open_container(&variant_it, c.DBUS_TYPE_ARRAY, "s", &str_arr_it) == 0) return error.DbusFailed;
                    for (arr) |s| {
                        const str_ptr: [*:0]const u8 = s.ptr;
                        if (c.dbus_message_iter_append_basic(&str_arr_it, c.DBUS_TYPE_STRING, @ptrCast(&str_ptr)) == 0) return error.DbusFailed;
                    }
                    _ = c.dbus_message_iter_close_container(&variant_it, &str_arr_it);
                },
                .uint32 => |u| {
                    if (c.dbus_message_iter_open_container(&entry_it, c.DBUS_TYPE_VARIANT, c.DBUS_TYPE_UINT32_AS_STRING, &variant_it) == 0) return error.DbusFailed;
                    const u32v: c_uint = u;
                    if (c.dbus_message_iter_append_basic(&variant_it, c.DBUS_TYPE_UINT32, &u32v) == 0) return error.DbusFailed;
                },
                .boolean => |b| {
                    if (c.dbus_message_iter_open_container(&entry_it, c.DBUS_TYPE_VARIANT, c.DBUS_TYPE_BOOLEAN_AS_STRING, &variant_it) == 0) return error.DbusFailed;
                    const bv: c_int = @intFromBool(b);
                    if (c.dbus_message_iter_append_basic(&variant_it, c.DBUS_TYPE_BOOLEAN, &bv) == 0) return error.DbusFailed;
                },
            }
            _ = c.dbus_message_iter_close_container(&entry_it, &variant_it);
            _ = c.dbus_message_iter_close_container(&array_it, &entry_it);
        }
        _ = c.dbus_message_iter_close_container(it, &array_it);
    }

    fn sendAndWaitReply(self: *Portal, msg: *c.DBusMessage) !*c.DBusMessage {
        var pending: ?*c.DBusPendingCall = null;
        if (c.dbus_connection_send_with_reply(self.conn, msg, &pending, -1) == 0 or pending == null) return error.DbusFailed;
        _ = c.dbus_connection_flush(self.conn);
        c.dbus_pending_call_block(pending);
        const reply = c.dbus_pending_call_steal_reply(pending) orelse {
            c.dbus_pending_call_unref(pending);
            return error.DbusFailed;
        };
        c.dbus_pending_call_unref(pending);
        if (c.dbus_message_get_type(reply) == c.DBUS_MESSAGE_TYPE_ERROR) {
            const name = c.dbus_message_get_error_name(reply) orelse @as([*c]const u8, @ptrCast("unknown"));
            std.log.err("dbus method error: {s}", .{std.mem.span(name)});
            c.dbus_message_unref(reply);
            return error.DbusFailed;
        }
        return reply;
    }

    // Picks the cursor mode from the implementation's advertised bitmask:
    // hidden for plain shots, embedded when the cursor is wanted, falling
    // back to metadata (cursor delivered as a separate plane we ignore)
    pub fn pickCursorMode(self: *Portal, want_cursor: bool) !CursorMode {
        const available = try self.getUint32Property("org.freedesktop.portal.ScreenCast", "AvailableCursorModes");
        if (want_cursor) {
            if (available & @intFromEnum(CursorMode.embedded) != 0) return .embedded;
            if (available & @intFromEnum(CursorMode.metadata) != 0) return .metadata;
        } else {
            if (available & @intFromEnum(CursorMode.hidden) != 0) return .hidden;
            if (available & @intFromEnum(CursorMode.metadata) != 0) return .metadata;
        }
        return error.UnsupportedReply;
    }

    fn ensureMatchRule(self: *Portal) !void {
        if (self.rule_added) return;
        _ = c.dbus_bus_add_match(self.conn, "type='signal',interface='org.freedesktop.portal.Request'", @ptrCast(&self.err));
        _ = c.dbus_connection_flush(self.conn);
        if (c.dbus_error_is_set(@ptrCast(&self.err)) != 0) return error.DbusFailed;
        self.rule_added = true;
    }

    // Blocks until the org.freedesktop.portal.Request Response signal arrives
    // (portal methods deliver status + results there, not in the method reply).
    fn waitForResponseSignal(self: *Portal) !*c.DBusMessage {
        try self.ensureMatchRule();
        const deadline = monoMs() + response_timeout_ms;
        while (monoMs() < deadline) {
            _ = c.dbus_connection_read_write(self.conn, 10);
            const msg = c.dbus_connection_pop_message(self.conn) orelse continue;
            if (c.dbus_message_is_signal(msg, "org.freedesktop.portal.Request", "Response") != 0) return msg;
            c.dbus_message_unref(msg);
        }
        return error.Timeout;
    }

    // Sends a ScreenCast method call and returns the Response signal message.
    fn callScreencastMethod(self: *Portal, method: [:0]const u8, session: ?[:0]const u8, parent_window: ?[:0]const u8, entries: []const DictEntry) !*c.DBusMessage {
        const msg = try self.newCall("org.freedesktop.portal.ScreenCast", method);
        defer c.dbus_message_unref(msg);
        var it: c.DBusMessageIter = undefined;
        c.dbus_message_iter_init_append(msg, &it);
        if (session) |s| {
            const path_ptr: [*:0]const u8 = s.ptr;
            if (c.dbus_message_iter_append_basic(&it, c.DBUS_TYPE_OBJECT_PATH, @ptrCast(&path_ptr)) == 0) return error.DbusFailed;
        }
        if (parent_window) |w| {
            const w_ptr: [*:0]const u8 = w.ptr;
            if (c.dbus_message_iter_append_basic(&it, c.DBUS_TYPE_STRING, @ptrCast(&w_ptr)) == 0) return error.DbusFailed;
        }
        try appendDict(&it, entries);
        const reply = try self.sendAndWaitReply(msg);
        c.dbus_message_unref(reply);
        return try self.waitForResponseSignal();
    }

    fn getResponseStatus(msg: *c.DBusMessage) !u32 {
        var it: c.DBusMessageIter = undefined;
        if (c.dbus_message_iter_init(msg, &it) == 0) return error.UnexpectedReply;
        if (c.dbus_message_iter_get_arg_type(&it) != c.DBUS_TYPE_UINT32) return error.UnexpectedReply;
        var status: c_uint = 0;
        c.dbus_message_iter_get_basic(&it, @ptrCast(&status));
        return status;
    }

    // Finds |key| in the response results a{sv} and returns a dup'd string value.
    fn getResultsString(self: *Portal, msg: *c.DBusMessage, key: [:0]const u8) !?[:0]const u8 {
        var it: c.DBusMessageIter = undefined;
        if (c.dbus_message_iter_init(msg, &it) == 0) return error.UnexpectedReply;
        if (c.dbus_message_iter_next(&it) == 0) return error.UnexpectedReply;
        if (c.dbus_message_iter_get_arg_type(&it) != c.DBUS_TYPE_ARRAY) return error.UnexpectedReply;
        var sub: c.DBusMessageIter = undefined;
        c.dbus_message_iter_recurse(&it, &sub);
        while (c.dbus_message_iter_get_arg_type(&sub) != c.DBUS_TYPE_INVALID) {
            if (c.dbus_message_iter_get_arg_type(&sub) != c.DBUS_TYPE_DICT_ENTRY) return error.UnexpectedReply;
            var entry_it: c.DBusMessageIter = undefined;
            c.dbus_message_iter_recurse(&sub, &entry_it);
            if (c.dbus_message_iter_get_arg_type(&entry_it) != c.DBUS_TYPE_STRING) return error.UnexpectedReply;
            var k: [*c]const u8 = null;
            c.dbus_message_iter_get_basic(&entry_it, @ptrCast(&k));
            if (std.mem.eql(u8, std.mem.span(k), key)) {
                if (c.dbus_message_iter_next(&entry_it) == 0) return error.UnexpectedReply;
                if (c.dbus_message_iter_get_arg_type(&entry_it) != c.DBUS_TYPE_VARIANT) return error.UnexpectedReply;
                var var_it: c.DBusMessageIter = undefined;
                c.dbus_message_iter_recurse(&entry_it, &var_it);
                if (c.dbus_message_iter_get_arg_type(&var_it) != c.DBUS_TYPE_STRING) return error.UnexpectedReply;
                var val: [*c]const u8 = null;
                c.dbus_message_iter_get_basic(&var_it, @ptrCast(&val));
                return try self.allocator.dupeZ(u8, std.mem.span(val));
            }
            _ = c.dbus_message_iter_next(&sub);
        }
        return null;
    }

    // Extracts the pipewire node id from the "streams" entry of Start's response
    // (array of (u node_id, a{sv} props); the last stream wins, like gsr).
    fn getResultsStreamNode(msg: *c.DBusMessage) !u32 {
        var it: c.DBusMessageIter = undefined;
        if (c.dbus_message_iter_init(msg, &it) == 0) return error.UnexpectedReply;
        if (c.dbus_message_iter_next(&it) == 0) return error.UnexpectedReply;
        if (c.dbus_message_iter_get_arg_type(&it) != c.DBUS_TYPE_ARRAY) return error.UnexpectedReply;
        var sub: c.DBusMessageIter = undefined;
        c.dbus_message_iter_recurse(&it, &sub);
        while (c.dbus_message_iter_get_arg_type(&sub) != c.DBUS_TYPE_INVALID) {
            if (c.dbus_message_iter_get_arg_type(&sub) != c.DBUS_TYPE_DICT_ENTRY) return error.UnexpectedReply;
            var entry_it: c.DBusMessageIter = undefined;
            c.dbus_message_iter_recurse(&sub, &entry_it);
            if (c.dbus_message_iter_get_arg_type(&entry_it) != c.DBUS_TYPE_STRING) return error.UnexpectedReply;
            var k: [*c]const u8 = null;
            c.dbus_message_iter_get_basic(&entry_it, @ptrCast(&k));
            if (std.mem.eql(u8, std.mem.span(k), "streams")) {
                if (c.dbus_message_iter_next(&entry_it) == 0) return error.UnexpectedReply;
                var var_it: c.DBusMessageIter = undefined;
                c.dbus_message_iter_recurse(&entry_it, &var_it);
                if (c.dbus_message_iter_get_arg_type(&var_it) != c.DBUS_TYPE_ARRAY) return error.UnexpectedReply;
                var arr_it: c.DBusMessageIter = undefined;
                c.dbus_message_iter_recurse(&var_it, &arr_it);
                var node: u32 = 0;
                while (c.dbus_message_iter_get_arg_type(&arr_it) != c.DBUS_TYPE_INVALID) {
                    if (c.dbus_message_iter_get_arg_type(&arr_it) != c.DBUS_TYPE_STRUCT) return error.UnexpectedReply;
                    var s_it: c.DBusMessageIter = undefined;
                    c.dbus_message_iter_recurse(&arr_it, &s_it);
                    // last stream wins, like gsr (kde can return several)
                    if (c.dbus_message_iter_get_arg_type(&s_it) == c.DBUS_TYPE_UINT32) {
                        var n: c_uint = 0;
                        c.dbus_message_iter_get_basic(&s_it, @ptrCast(&n));
                        node = n;
                    }
                    _ = c.dbus_message_iter_next(&arr_it);
                }
                if (node == 0) return error.UnexpectedReply;
                return node;
            }
            _ = c.dbus_message_iter_next(&sub);
        }
        return error.UnexpectedReply;
    }

    pub fn getUint32Property(self: *Portal, interface: [:0]const u8, property: [:0]const u8) !u32 {
        const msg = self.newCall("org.freedesktop.DBus.Properties", "Get") catch return error.DbusFailed;
        defer c.dbus_message_unref(msg);
        var it: c.DBusMessageIter = undefined;
        c.dbus_message_iter_init_append(msg, &it);
        const iface_ptr: [*:0]const u8 = interface;
        if (c.dbus_message_iter_append_basic(&it, c.DBUS_TYPE_STRING, @ptrCast(&iface_ptr)) == 0) return error.DbusFailed;
        const prop_ptr: [*:0]const u8 = property;
        if (c.dbus_message_iter_append_basic(&it, c.DBUS_TYPE_STRING, @ptrCast(&prop_ptr)) == 0) return error.DbusFailed;
        const reply = try self.sendAndWaitReply(msg);
        defer c.dbus_message_unref(reply);
        var r_it: c.DBusMessageIter = undefined;
        if (c.dbus_message_iter_init(reply, &r_it) == 0) return error.UnexpectedReply;
        if (c.dbus_message_iter_get_arg_type(&r_it) != c.DBUS_TYPE_VARIANT) return error.UnexpectedReply;
        var var_it: c.DBusMessageIter = undefined;
        c.dbus_message_iter_recurse(&r_it, &var_it);
        if (c.dbus_message_iter_get_arg_type(&var_it) != c.DBUS_TYPE_UINT32) return error.UnexpectedReply;
        var v: c_uint = 0;
        c.dbus_message_iter_get_basic(&var_it, @ptrCast(&v));
        return v;
    }

    pub fn createSession(self: *Portal) ![:0]const u8 {
        var handle_buf: [64]u8 = undefined;
        var session_buf: [64]u8 = undefined;
        const entries = [_]DictEntry{
            .{ .key = "handle_token", .value = .{ .string = self.handleToken(&handle_buf) } },
            .{ .key = "session_handle_token", .value = .{ .string = self.sessionToken(&session_buf) } },
        };
        const resp = try self.callScreencastMethod("CreateSession", null, null, &entries);
        defer c.dbus_message_unref(resp);
        if (try getResponseStatus(resp) != 0) return error.ResponseNotOk;
        return (try self.getResultsString(resp, "session_handle")) orelse error.UnexpectedReply;
    }

    pub fn selectSources(self: *Portal, session: [:0]const u8, monitor: ?[:0]const u8, cursor_mode: CursorMode, is_window: bool) !void {
        var handle_buf: [64]u8 = undefined;
        var entries: [5]DictEntry = undefined;
        var n: usize = 0;
        // portal stream types: 1=monitor, 2=window; no source id is passed,
        // so the portal implementation shows its picker (rofi) when asked
        entries[n] = .{ .key = "types", .value = .{ .uint32 = if (is_window) 2 else 1 } };
        n += 1;
        entries[n] = .{ .key = "multiple", .value = .{ .boolean = false } };
        n += 1;
        entries[n] = .{ .key = "handle_token", .value = .{ .string = self.handleToken(&handle_buf) } };
        n += 1;
        entries[n] = .{ .key = "cursor_mode", .value = .{ .uint32 = @intFromEnum(cursor_mode) } };
        n += 1;
        if (monitor) |m| {
            entries[n] = .{ .key = "monitors", .value = .{ .string_array = &.{m} } };
            n += 1;
        }
        const resp = try self.callScreencastMethod("SelectSources", session, null, entries[0..n]);
        defer c.dbus_message_unref(resp);
        if (try getResponseStatus(resp) != 0) return error.ResponseNotOk;
    }

    pub fn start(self: *Portal, session: [:0]const u8) !u32 {
        var handle_buf: [64]u8 = undefined;
        const entries = [_]DictEntry{.{ .key = "handle_token", .value = .{ .string = self.handleToken(&handle_buf) } }};
        const resp = try self.callScreencastMethod("Start", session, "", &entries);
        defer c.dbus_message_unref(resp);
        if (try getResponseStatus(resp) != 0) return error.ResponseNotOk;
        return try getResultsStreamNode(resp);
    }

    // Returns the pipewire remote fd, or a handle object path that we cannot
    // resolve (mirrors gsr: modern portals deliver the fd directly).
    pub fn openPipeWireRemote(self: *Portal, session: [:0]const u8) !std.posix.fd_t {
        const msg = try self.newCall("org.freedesktop.portal.ScreenCast", "OpenPipeWireRemote");
        defer c.dbus_message_unref(msg);
        var it: c.DBusMessageIter = undefined;
        c.dbus_message_iter_init_append(msg, &it);
        const path_ptr: [*:0]const u8 = session.ptr;
        if (c.dbus_message_iter_append_basic(&it, c.DBUS_TYPE_OBJECT_PATH, @ptrCast(&path_ptr)) == 0) return error.DbusFailed;
        try appendDict(&it, &[_]DictEntry{});
        const reply = try self.sendAndWaitReply(msg);
        defer c.dbus_message_unref(reply);
        var r_it: c.DBusMessageIter = undefined;
        if (c.dbus_message_iter_init(reply, &r_it) == 0) return error.UnexpectedReply;
        if (c.dbus_message_iter_get_arg_type(&r_it) != c.DBUS_TYPE_UNIX_FD) return error.UnsupportedReply;
        var fd: c_int = -1;
        c.dbus_message_iter_get_basic(&r_it, @ptrCast(&fd));
        if (fd < 0) return error.DbusFailed;
        return @intCast(fd);
    }

    pub fn closeSession(self: *Portal, session: [:0]const u8) void {
        const msg = c.dbus_message_new_method_call("org.freedesktop.portal.Desktop", session.ptr, "org.freedesktop.portal.Session", "Close") orelse return;
        _ = c.dbus_connection_send(self.conn, msg, null);
        _ = c.dbus_connection_flush(self.conn);
        c.dbus_message_unref(msg);
    }
};
