pub const dbus = @cImport({
    @cInclude("dbus/dbus.h");
});

// pipewire.h pulls conf.h -> spa/json-core.h, whose static inline uses a
// statement-expression assert clang's translator cannot fold. Include the
// individual headers we need instead; pw_init is declared manually in
// pipewire.zig.
pub const pw = @cImport({
    @cDefine("_GNU_SOURCE", "1");
    @cInclude("pipewire/context.h");
    @cInclude("pipewire/core.h");
    @cInclude("pipewire/stream.h");
    @cInclude("pipewire/main-loop.h");
    @cInclude("pipewire/loop.h");
    @cInclude("pipewire/properties.h");
    @cInclude("pipewire/keys.h");
    @cInclude("pipewire/log.h");
    @cInclude("pipewire/type.h");
    @cInclude("spa/param/video/format-utils.h");
    @cInclude("spa/pod/builder.h");
    @cInclude("spa/pod/iter.h");
});

pub const egl = @cImport({
    @cDefine("EGL_EGLEXT_PROTOTYPES", "1");
    @cInclude("EGL/egl.h");
    @cInclude("EGL/eglext.h");
});

pub const gl = @cImport({
    @cDefine("GL_GLEXT_PROTOTYPES", "1");
    @cInclude("GLES2/gl2.h");
    @cInclude("GLES2/gl2ext.h");
});

pub const wl = @cImport({
    @cInclude("wayland-client-core.h");
    @cInclude("wayland-client-protocol.h");
});
