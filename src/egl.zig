const std = @import("std");
const c = @import("c.zig").egl;
const gl = @import("c.zig").gl;

pub const Error = error{ EglFailed, ShaderFailed, ImportFailed };

fn fourcc(comptime chars: *const [4:0]u8) u32 {
    return @as(u32, chars[0]) | @as(u32, chars[1]) << 8 | @as(u32, chars[2]) << 16 | @as(u32, chars[3]) << 24;
}

// DRM format codes (drm_fourcc.h names), not the byte-order names
pub const fourcc_xrgb8888 = fourcc("XR24");
pub const fourcc_argb8888 = fourcc("AR24");
pub const fourcc_xbgr8888 = fourcc("XB24");
pub const fourcc_abgr8888 = fourcc("AB24");

const vertex_shader =
    \\attribute vec2 a_pos;
    \\attribute vec2 a_uv;
    \\varying vec2 v_uv;
    \\void main() {
    \\    v_uv = a_uv;
    \\    gl_Position = vec4(a_pos, 0.0, 1.0);
    \\}
;

const fragment_shader =
    \\#extension GL_OES_EGL_image_external : require
    \\precision mediump float;
    \\uniform samplerExternalOES u_tex;
    \\uniform float u_flip;
    \\uniform int u_swap;
    \\uniform int u_x_alpha;
    \\varying vec2 v_uv;
    \\void main() {
    \\    vec4 col = texture2D(u_tex, vec2(v_uv.x, 0.5 + u_flip * (v_uv.y - 0.5)));
    \\    if (u_swap != 0) col = vec4(col.b, col.g, col.r, col.a);
    \\    if (u_x_alpha != 0) col.a = 1.0;
    \\    gl_FragColor = col;
    \\}
;

pub const Plane = @import("pipewire.zig").Plane;

const egl_platform_surfaceless_mesa: c.EGLenum = 0x31DD;
const egl_platform_device_ext: c.EGLenum = 0x313F;

pub const Context = struct {
    display: c.EGLDisplay,
    context: c.EGLContext,
    has_modifiers_ext: bool,
    program: gl.GLuint,
    vbo: gl.GLuint,
    fbo: gl.GLuint,
    out_tex: gl.GLuint,
    ext_tex: gl.GLuint,
    u_flip: gl.GLint,
    u_swap: gl.GLint,
    u_x_alpha: gl.GLint,
    a_pos: gl.GLint,
    a_uv: gl.GLint,
    // glvnd dispatch libs do not export glEGLImageTargetTexture2DOES; the
    // driver provides it via eglGetProcAddress
    egl_image_target: *const fn (gl.GLenum, ?*anyopaque) callconv(.c) void,

    // surfaceless with no device picks mesa's swrast, which cannot import
    // dmabufs; prefer the device platform (hardware EGL) like gsr's GLX path
    pub fn init() !Context {
    const display = devicePlatformDisplay() orelse
        c.eglGetPlatformDisplay(egl_platform_surfaceless_mesa, null, null);
    if (display == c.EGL_NO_DISPLAY) return error.EglFailed;
        if (c.eglInitialize(display, null, null) == 0) return error.EglFailed;
        if (c.eglBindAPI(c.EGL_OPENGL_ES_API) == 0) return error.EglFailed;

        var config: c.EGLConfig = null;
        var num_configs: c.EGLint = 0;
        const config_attrs = [_]c.EGLint{
            c.EGL_SURFACE_TYPE, c.EGL_PBUFFER_BIT,
            c.EGL_RENDERABLE_TYPE, c.EGL_OPENGL_ES2_BIT,
            c.EGL_NONE,
        };
        if (c.eglChooseConfig(display, &config_attrs, &config, 1, &num_configs) == 0 or num_configs == 0) return error.EglFailed;

        const context_attrs = [_]c.EGLint{ c.EGL_CONTEXT_CLIENT_VERSION, 2, c.EGL_NONE };
        const context = c.eglCreateContext(display, config, null, &context_attrs);
        if (context == c.EGL_NO_CONTEXT) return error.EglFailed;
        errdefer _ = c.eglDestroyContext(display, context);
        // Surfaceless: no EGL surface, render to FBOs only
        if (c.eglMakeCurrent(display, null, null, context) == 0) return error.EglFailed;

        var self = Context{
            .display = display,
            .context = context,
            .has_modifiers_ext = false,
            .program = 0,
            .vbo = 0,
            .fbo = 0,
            .out_tex = 0,
            .ext_tex = 0,
            .u_flip = -1,
            .u_swap = -1,
            .u_x_alpha = -1,
            .a_pos = -1,
            .a_uv = -1,
            .egl_image_target = undefined,
        };
        errdefer self.deinit();
        const fn_ptr = c.eglGetProcAddress("glEGLImageTargetTexture2DOES") orelse return error.EglFailed;
        self.egl_image_target = @ptrCast(fn_ptr);

        const extensions = std.mem.span(c.eglQueryString(display, c.EGL_EXTENSIONS) orelse @as([*c]const u8, @ptrCast("")));
        self.has_modifiers_ext = std.mem.indexOf(u8, extensions, "EGL_EXT_image_dma_buf_import_modifiers") != null;
        if (std.mem.indexOf(u8, extensions, "EGL_EXT_image_dma_buf_import") == null) return error.EglFailed;

        self.program = try compileProgram(vertex_shader, fragment_shader);
        self.u_flip = gl.glGetUniformLocation(self.program, "u_flip");
        self.u_swap = gl.glGetUniformLocation(self.program, "u_swap");
        self.u_x_alpha = gl.glGetUniformLocation(self.program, "u_x_alpha");
        self.a_pos = gl.glGetAttribLocation(self.program, "a_pos");
        self.a_uv = gl.glGetAttribLocation(self.program, "a_uv");

        // Full-screen quad; v=0 at the bottom so glReadPixels (bottom-up)
        // returns the buffer in row 0 = top-of-screen order when no flip
        const quad = [_]f32{
            -1, -1, 0, 0,
             1, -1, 1, 0,
            -1,  1, 0, 1,
             1,  1, 1, 1,
        };
        gl.glGenBuffers(1, &self.vbo);
        gl.glBindBuffer(gl.GL_ARRAY_BUFFER, self.vbo);
        gl.glBufferData(gl.GL_ARRAY_BUFFER, quad.len * @sizeOf(f32), &quad, gl.GL_STATIC_DRAW);

        gl.glGenTextures(1, &self.out_tex);
        gl.glBindTexture(gl.GL_TEXTURE_2D, self.out_tex);
        gl.glTexParameteri(gl.GL_TEXTURE_2D, gl.GL_TEXTURE_MIN_FILTER, gl.GL_NEAREST);
        gl.glTexParameteri(gl.GL_TEXTURE_2D, gl.GL_TEXTURE_MAG_FILTER, gl.GL_NEAREST);
        // 1x1 placeholder so the FBO completeness check below has storage;
        // capture() re-allocates at the real size each frame
        gl.glTexImage2D(gl.GL_TEXTURE_2D, 0, gl.GL_RGBA, 1, 1, 0, gl.GL_RGBA, gl.GL_UNSIGNED_BYTE, null);

        gl.glGenTextures(1, &self.ext_tex);
        gl.glBindTexture(gl.GL_TEXTURE_EXTERNAL_OES, self.ext_tex);
        gl.glTexParameteri(gl.GL_TEXTURE_EXTERNAL_OES, gl.GL_TEXTURE_MIN_FILTER, gl.GL_NEAREST);
        gl.glTexParameteri(gl.GL_TEXTURE_EXTERNAL_OES, gl.GL_TEXTURE_MAG_FILTER, gl.GL_NEAREST);

        gl.glGenFramebuffers(1, &self.fbo);
        gl.glBindFramebuffer(gl.GL_FRAMEBUFFER, self.fbo);
        gl.glFramebufferTexture2D(gl.GL_FRAMEBUFFER, gl.GL_COLOR_ATTACHMENT0, gl.GL_TEXTURE_2D, self.out_tex, 0);
        if (gl.glCheckFramebufferStatus(gl.GL_FRAMEBUFFER) != gl.GL_FRAMEBUFFER_COMPLETE) return error.EglFailed;
        gl.glBindFramebuffer(gl.GL_FRAMEBUFFER, 0);

        return self;
    }

    // Imports a DMA-BUF plane as an external texture, color-converts on the
    // GPU and reads back RGBA into out (out.len must be width*height*4)
    pub fn capture(self: *const Context, plane: Plane, fourcc_value: u32, modifier: u64, has_modifier: bool, width: u32, height: u32, y_flip: bool, swap: bool, x_alpha: bool, out: []u8) !void {
        if (out.len != @as(usize, width) * @as(usize, height) * 4) return error.ImportFailed;

        // EGL 1.5 core eglCreateImage takes EGLAttrib (intptr_t), not EGLint
        var attrs: [17]c.EGLAttrib = undefined;
        var n: usize = 0;
        attrs[n] = c.EGL_WIDTH;
        n += 1;
        attrs[n] = @intCast(width);
        n += 1;
        attrs[n] = c.EGL_HEIGHT;
        n += 1;
        attrs[n] = @intCast(height);
        n += 1;
        attrs[n] = c.EGL_LINUX_DRM_FOURCC_EXT;
        n += 1;
        attrs[n] = @intCast(fourcc_value);
        n += 1;
        attrs[n] = c.EGL_DMA_BUF_PLANE0_FD_EXT;
        n += 1;
        attrs[n] = @intCast(plane.fd);
        n += 1;
        attrs[n] = c.EGL_DMA_BUF_PLANE0_OFFSET_EXT;
        n += 1;
        attrs[n] = @intCast(plane.offset);
        n += 1;
        attrs[n] = c.EGL_DMA_BUF_PLANE0_PITCH_EXT;
        n += 1;
        attrs[n] = @intCast(plane.stride);
        n += 1;
        if (has_modifier and self.has_modifiers_ext) {
            attrs[n] = c.EGL_DMA_BUF_PLANE0_MODIFIER_LO_EXT;
            n += 1;
            attrs[n] = @intCast(@as(u64, modifier) & 0xffffffff);
            n += 1;
            attrs[n] = c.EGL_DMA_BUF_PLANE0_MODIFIER_HI_EXT;
            n += 1;
            attrs[n] = @intCast(@as(u64, modifier) >> 32);
            n += 1;
        }
        attrs[n] = c.EGL_NONE;

        const image = c.eglCreateImage(self.display, null, c.EGL_LINUX_DMA_BUF_EXT, null, &attrs);
        if (image == c.EGL_NO_IMAGE) {
            std.log.err("eglCreateImage failed: 0x{x}", .{c.eglGetError()});
            return error.ImportFailed;
        }
        defer _ = c.eglDestroyImage(self.display, image);

        gl.glBindTexture(gl.GL_TEXTURE_EXTERNAL_OES, self.ext_tex);
        self.egl_image_target(gl.GL_TEXTURE_EXTERNAL_OES, image);

        gl.glUseProgram(self.program);
        gl.glUniform1f(self.u_flip, if (y_flip) -1.0 else 1.0);
        gl.glUniform1i(self.u_swap, @intFromBool(swap));
        gl.glUniform1i(self.u_x_alpha, @intFromBool(x_alpha));

        gl.glBindFramebuffer(gl.GL_FRAMEBUFFER, self.fbo);
        gl.glViewport(0, 0, @intCast(width), @intCast(height));
        gl.glBindTexture(gl.GL_TEXTURE_2D, self.out_tex);
        gl.glTexImage2D(gl.GL_TEXTURE_2D, 0, gl.GL_RGBA, @intCast(width), @intCast(height), 0, gl.GL_RGBA, gl.GL_UNSIGNED_BYTE, null);

        gl.glActiveTexture(gl.GL_TEXTURE0);
        gl.glBindTexture(gl.GL_TEXTURE_EXTERNAL_OES, self.ext_tex);
        gl.glBindBuffer(gl.GL_ARRAY_BUFFER, self.vbo);
        gl.glEnableVertexAttribArray(@intCast(self.a_pos));
        gl.glVertexAttribPointer(@intCast(self.a_pos), 2, gl.GL_FLOAT, gl.GL_FALSE, 4 * @sizeOf(f32), null);
        gl.glEnableVertexAttribArray(@intCast(self.a_uv));
        gl.glVertexAttribPointer(@intCast(self.a_uv), 2, gl.GL_FLOAT, gl.GL_FALSE, 4 * @sizeOf(f32), @ptrFromInt(2 * @sizeOf(f32)));
        gl.glDrawArrays(gl.GL_TRIANGLE_STRIP, 0, 4);

        gl.glPixelStorei(gl.GL_PACK_ALIGNMENT, 1);
        gl.glReadPixels(0, 0, @intCast(width), @intCast(height), gl.GL_RGBA, gl.GL_UNSIGNED_BYTE, out.ptr);
    }

    pub fn deinit(self: *const Context) void {
        gl.glDeleteProgram(self.program);
        gl.glDeleteBuffers(1, &self.vbo);
        gl.glDeleteFramebuffers(1, &self.fbo);
        gl.glDeleteTextures(1, &self.out_tex);
        gl.glDeleteTextures(1, &self.ext_tex);
        _ = c.eglDestroyContext(self.display, self.context);
        _ = c.eglTerminate(self.display);
    }
};

fn devicePlatformDisplay() ?c.EGLDisplay {
    // Entry points via eglGetProcAddress: EGL_EGLEXT_PROTOTYPES covers the
    // headers, but some drivers still only dispatch through the client lib
    const query_devices: *const fn (c.EGLint, [*c]c.EGLDeviceEXT, [*c]c.EGLint) callconv(.c) c.EGLBoolean = @ptrCast(c.eglGetProcAddress("eglQueryDevicesEXT") orelse return null);
    const get_platform_display: *const fn (c.EGLenum, ?*anyopaque, ?[*]const c.EGLint) callconv(.c) c.EGLDisplay = @ptrCast(c.eglGetProcAddress("eglGetPlatformDisplayEXT") orelse return null);
    const device_string: *const fn (c.EGLDeviceEXT, c.EGLint) callconv(.c) [*c]const u8 = @ptrCast(c.eglGetProcAddress("eglQueryDeviceStringEXT") orelse return null);

    var devices: [8]c.EGLDeviceEXT = undefined;
    var num: c.EGLint = 0;
    if (query_devices(@intCast(devices.len), &devices, &num) == 0 or num <= 0) return null;
    for (devices[0..@intCast(num)]) |dev| {
        if (dev == null) continue;
        const exts = device_string(dev, c.EGL_EXTENSIONS) orelse @as([*c]const u8, @ptrCast(""));
        // ponytail: first hardware device wins; multi-GPU setups should match
        // the device that owns the imported fd
        if (std.mem.indexOf(u8, std.mem.span(exts), "EGL_MESA_device_software") != null) continue;
        const d = get_platform_display(egl_platform_device_ext, @ptrCast(dev), null);
        if (d != c.EGL_NO_DISPLAY) return d;
    }
    return null;
}

fn compileShader(shader_type: gl.GLenum, source: []const u8) !gl.GLuint {
    const shader = gl.glCreateShader(shader_type);
    if (shader == 0) return error.ShaderFailed;
    // caller deletes after linking (compileProgram has the defers)
    const src_ptr: [*c]const u8 = source.ptr;
    var src: [*c]const u8 = @ptrCast(src_ptr);
    gl.glShaderSource(shader, 1, &src, null);
    gl.glCompileShader(shader);
    var ok: gl.GLint = 0;
    gl.glGetShaderiv(shader, gl.GL_COMPILE_STATUS, &ok);
    if (ok == 0) {
        var log_buf: [1024]u8 = undefined;
        var log_len: gl.GLsizei = 0;
        gl.glGetShaderInfoLog(shader, @intCast(log_buf.len), &log_len, &log_buf);
        std.log.err("shader compile failed: {s}", .{log_buf[0..@intCast(@max(log_len, 0))]});
        return error.ShaderFailed;
    }
    return shader;
}

fn compileProgram(vertex_source: []const u8, fragment_source: []const u8) !gl.GLuint {
    const vs = try compileShader(gl.GL_VERTEX_SHADER, vertex_source);
    defer gl.glDeleteShader(vs);
    const fs = try compileShader(gl.GL_FRAGMENT_SHADER, fragment_source);
    defer gl.glDeleteShader(fs);

    const program = gl.glCreateProgram();
    if (program == 0) return error.ShaderFailed;
    gl.glAttachShader(program, vs);
    gl.glAttachShader(program, fs);
    gl.glLinkProgram(program);
    var ok: gl.GLint = 0;
    gl.glGetProgramiv(program, gl.GL_LINK_STATUS, &ok);
    if (ok == 0) {
        var log_buf: [1024]u8 = undefined;
        var log_len: gl.GLsizei = 0;
        gl.glGetProgramInfoLog(program, @intCast(log_buf.len), &log_len, &log_buf);
        std.log.err("program link failed: {s}", .{log_buf[0..@intCast(@max(log_len, 0))]});
        gl.glDeleteProgram(program);
        return error.ShaderFailed;
    }
    return program;
}
