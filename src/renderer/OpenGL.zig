//! Graphics API wrapper for OpenGL.
pub const OpenGL = @This();

const builtin = @import("builtin");
const std = @import("std");
const Allocator = std.mem.Allocator;
const gl = @import("opengl");
const egl = gl.egl;
const shadertoy = @import("shadertoy.zig");
const apprt = @import("../apprt.zig");
const global = @import("../global.zig");
const font = @import("../font/main.zig");
const configpkg = @import("../config.zig");
const rendererpkg = @import("../renderer.zig");
const Renderer = rendererpkg.GenericRenderer(OpenGL);
const Dmabuf = @import("Dmabuf.zig");
pub const Device = @import("opengl/Device.zig");

pub const GraphicsAPI = OpenGL;
pub const Target = @import("opengl/Target.zig");
pub const Frame = @import("opengl/Frame.zig");
pub const RenderPass = @import("opengl/RenderPass.zig");
pub const Pipeline = @import("opengl/Pipeline.zig");
const bufferpkg = @import("opengl/buffer.zig");
pub const Buffer = bufferpkg.Buffer;
pub const Sampler = @import("opengl/Sampler.zig");
pub const Texture = @import("opengl/Texture.zig");
pub const shaders = @import("opengl/shaders.zig");

pub const custom_shader_target: shadertoy.Target = .glsl;
// The fragCoord for OpenGL shaders is +Y = up.
pub const custom_shader_y_is_down = false;

/// Triple-buffering gives the GPU room to pipeline renders without
/// having to wait on the apprt consuming previous frames.
pub const swap_chain_count = 3;

const log = std.log.scoped(.opengl);

/// Use OpenGL ES 3.1+ on Android targets while keeping desktop OpenGL 4.3 elsewhere.
pub const is_gles = builtin.target.abi.isAndroid();

/// We require at least OpenGL ES 3.1 on Android, or OpenGL 4.3 on desktop.
pub const MIN_VERSION_MAJOR = if (is_gles) 3 else 4;
pub const MIN_VERSION_MINOR = if (is_gles) 1 else 3;

alloc: std.mem.Allocator,

/// Alpha blending mode
blending: configpkg.Config.AlphaBlending,

/// The shared render device.
device: *const Device,

egl_context: *gl.egl.Context,

/// Recycle pool of shared `GL_RGBA8` textures exported to GTK via
/// `GdkGLTexture` on Android/GLES. Null when context sharing is disabled.
gl_pool: ?*GlTexturePool = null,

/// One-shot log flag for confirming zero-copy GPU presentation in logcat.
gl_texture_logged: bool = false,

const PooledGlTexture = struct {
    id: gl.c.GLuint,
    width: u32,
    height: u32,
    sync: ?*anyopaque = null,
};

/// Heap-allocated, ref-counted pool so `GdkGLTexture` destroy callbacks on
/// the GTK thread can return texture IDs without touching GL or holding a
/// pointer to a movable `OpenGL` struct.
pub const GlTexturePool = struct {
    alloc: Allocator,
    mutex: std.Io.Mutex = .init,
    ref_count: std.atomic.Value(usize) = .init(1),
    free_list: std.ArrayList(PooledGlTexture) = .empty,
    blit_fbo: gl.c.GLuint = 0,

    fn ref(self: *GlTexturePool) void {
        _ = self.ref_count.fetchAdd(1, .monotonic);
    }

    fn unref(self: *GlTexturePool) void {
        if (self.ref_count.fetchSub(1, .acq_rel) == 1) {
            self.free_list.deinit(self.alloc);
            self.alloc.destroy(self);
        }
    }

    fn recycle(self: *GlTexturePool, entry: PooledGlTexture) void {
        self.mutex.lockUncancelable(global.io());
        defer self.mutex.unlock(global.io());
        self.free_list.append(self.alloc, entry) catch |err| {
            log.warn("failed to recycle GL texture id={} err={}", .{ entry.id, err });
        };
    }

    /// Must be called on the render thread while the EGL context is current.
    fn acquireOrCreate(self: *GlTexturePool, width: u32, height: u32) !PooledGlTexture {
        var found: ?PooledGlTexture = null;
        var stale: [16]PooledGlTexture = undefined;
        var stale_len: usize = 0;

        {
            self.mutex.lockUncancelable(global.io());
            defer self.mutex.unlock(global.io());

            var i: usize = self.free_list.items.len;
            while (i > 0) {
                i -= 1;
                const item = self.free_list.items[i];
                if (found == null and item.width == width and item.height == height) {
                    found = self.free_list.swapRemove(i);
                } else if (item.width != width or item.height != height) {
                    if (stale_len < stale.len) {
                        stale[stale_len] = self.free_list.swapRemove(i);
                        stale_len += 1;
                    }
                }
            }
        }

        // Delete mismatched textures and previous sync objects on the render thread.
        for (stale[0..stale_len]) |item| {
            deleteSyncIfAny(item.sync);
            var id = item.id;
            gl.glad.context.DeleteTextures.?(1, &id);
        }

        if (found) |item| {
            deleteSyncIfAny(item.sync);
            return .{
                .id = item.id,
                .width = item.width,
                .height = item.height,
                .sync = null,
            };
        }

        const tex = try gl.Texture.create();
        errdefer tex.destroy();
        const bound = try tex.bind(.@"2d");
        defer bound.unbind();
        try bound.parameter(.min_filter, .nearest);
        try bound.parameter(.mag_filter, .nearest);
        try bound.parameter(.wrap_s, .clamp_to_edge);
        try bound.parameter(.wrap_t, .clamp_to_edge);
        try bound.image2D(
            0,
            .rgba,
            @intCast(width),
            @intCast(height),
            .rgba,
            .unsigned_byte,
            null,
        );
        try bound.parameter(.base_level, 0);
        try bound.parameter(.max_level, 0);

        return .{
            .id = tex.id,
            .width = width,
            .height = height,
            .sync = null,
        };
    }

    /// Must be called on the render thread while the EGL context is current.
    fn destroyGlResources(self: *GlTexturePool) void {
        var to_free: std.ArrayList(PooledGlTexture) = .empty;
        {
            self.mutex.lockUncancelable(global.io());
            defer self.mutex.unlock(global.io());
            to_free = self.free_list;
            self.free_list = .empty;
        }
        defer to_free.deinit(self.alloc);

        for (to_free.items) |item| {
            deleteSyncIfAny(item.sync);
            var id = item.id;
            if (id != 0) gl.glad.context.DeleteTextures.?(1, &id);
        }

        if (self.blit_fbo != 0) {
            var fbo = self.blit_fbo;
            gl.glad.context.DeleteFramebuffers.?(1, &fbo);
            self.blit_fbo = 0;
        }
    }
};

fn deleteSyncIfAny(sync: ?*anyopaque) void {
    const s = sync orelse return;
    if (gl.glad.context.DeleteSync) |del| {
        del(@ptrCast(s));
    }
}

pub fn init(
    alloc: Allocator,
    device: *const Device,
    opts: rendererpkg.Options,
) !OpenGL {
    const display = device.display;

    // Bind to the appropriate EGL API before creating the context.
    try egl.bindApi(if (is_gles) egl.c.EGL_OPENGL_ES_API else egl.c.EGL_OPENGL_API);

    // Create our context. Contexts are surface-scoped because a
    // context can only be current on one thread at a time.
    const context_attribs: [:egl.c.EGL_NONE]const egl.c.EGLint = if (is_gles) &.{
        egl.c.EGL_CONTEXT_MAJOR_VERSION, MIN_VERSION_MAJOR,
        egl.c.EGL_CONTEXT_MINOR_VERSION, MIN_VERSION_MINOR,
    } else &.{
        egl.c.EGL_CONTEXT_MAJOR_VERSION,       MIN_VERSION_MAJOR,
        egl.c.EGL_CONTEXT_MINOR_VERSION,       MIN_VERSION_MINOR,
        egl.c.EGL_CONTEXT_OPENGL_PROFILE_MASK, egl.c.EGL_CONTEXT_OPENGL_CORE_PROFILE_BIT,
    };
    var shared = false;
    const context = blk: {
        if (is_gles) {
            if (device.share_context) |share_ctx| {
                if (egl.Context.create(display, device.config, @ptrCast(share_ctx), context_attribs)) |ctx| {
                    shared = true;
                    break :blk ctx;
                } else |err| {
                    log.warn("failed to create shared EGL context err={}, falling back to unshared", .{err});
                }
            }
        }
        break :blk egl.Context.create(display, device.config, null, context_attribs) catch |err| {
            log.warn("failed to create EGL context err={}", .{err});
            return err;
        };
    };
    errdefer context.destroy(display) catch {};

    const gl_pool: ?*GlTexturePool = if (shared) pool: {
        const p = try alloc.create(GlTexturePool);
        p.* = .{ .alloc = alloc };
        break :pool p;
    } else null;
    errdefer if (gl_pool) |p| p.unref();

    display.makeCurrent(null, null, context) catch |err| {
        log.warn("failed to make EGL context current err={}", .{err});
        return err;
    };

    // Release current so that the main thread
    // doesn't hold onto the GL context forever.
    defer display.releaseCurrent();

    return .{
        .alloc = alloc,
        .blending = opts.config.blending,
        .device = device,
        .egl_context = context,
        .gl_pool = gl_pool,
    };
}

pub fn deinit(self: *OpenGL) void {
    if (self.gl_pool) |pool| {
        pool.unref();
        self.gl_pool = null;
    }
    self.device.display.releaseCurrent();
    self.egl_context.destroy(self.device.display) catch {};
    self.* = undefined;
}

/// 32-bit windows cross-compilation breaks with `.c` for some reason, so...
const gl_debug_proc_callconv =
    @typeInfo(
        @typeInfo(
            @typeInfo(
                gl.c.GLDEBUGPROC,
            ).optional.child,
        ).pointer.child,
    ).@"fn".attrs.@"callconv";

fn glDebugMessageCallback(
    src: gl.c.GLenum,
    typ: gl.c.GLenum,
    id: gl.c.GLuint,
    severity: gl.c.GLenum,
    len: gl.c.GLsizei,
    msg: [*c]const gl.c.GLchar,
    user_param: ?*const anyopaque,
) callconv(gl_debug_proc_callconv) void {
    _ = user_param;

    const src_str: []const u8 = switch (src) {
        gl.c.GL_DEBUG_SOURCE_API => "OpenGL API",
        gl.c.GL_DEBUG_SOURCE_WINDOW_SYSTEM => "Window System",
        gl.c.GL_DEBUG_SOURCE_SHADER_COMPILER => "Shader Compiler",
        gl.c.GL_DEBUG_SOURCE_THIRD_PARTY => "Third Party",
        gl.c.GL_DEBUG_SOURCE_APPLICATION => "User",
        gl.c.GL_DEBUG_SOURCE_OTHER => "Other",
        else => "Unknown",
    };

    const typ_str: []const u8 = switch (typ) {
        gl.c.GL_DEBUG_TYPE_ERROR => "Error",
        gl.c.GL_DEBUG_TYPE_DEPRECATED_BEHAVIOR => "Deprecated Behavior",
        gl.c.GL_DEBUG_TYPE_UNDEFINED_BEHAVIOR => "Undefined Behavior",
        gl.c.GL_DEBUG_TYPE_PORTABILITY => "Portability Issue",
        gl.c.GL_DEBUG_TYPE_PERFORMANCE => "Performance Issue",
        gl.c.GL_DEBUG_TYPE_MARKER => "Marker",
        gl.c.GL_DEBUG_TYPE_PUSH_GROUP => "Group Push",
        gl.c.GL_DEBUG_TYPE_POP_GROUP => "Group Pop",
        gl.c.GL_DEBUG_TYPE_OTHER => "Other",
        else => "Unknown",
    };

    const msg_str = msg[0..@intCast(len)];

    (switch (severity) {
        gl.c.GL_DEBUG_SEVERITY_HIGH => log.err(
            "[{d}] ({s}: {s}) {s}",
            .{ id, src_str, typ_str, msg_str },
        ),
        gl.c.GL_DEBUG_SEVERITY_MEDIUM => log.warn(
            "[{d}] ({s}: {s}) {s}",
            .{ id, src_str, typ_str, msg_str },
        ),
        gl.c.GL_DEBUG_SEVERITY_LOW => log.info(
            "[{d}] ({s}: {s}) {s}",
            .{ id, src_str, typ_str, msg_str },
        ),
        gl.c.GL_DEBUG_SEVERITY_NOTIFICATION => log.debug(
            "[{d}] ({s}: {s}) {s}",
            .{ id, src_str, typ_str, msg_str },
        ),
        else => log.warn(
            "UNKNOWN SEVERITY [{d}] ({s}: {s}) {s}",
            .{ id, src_str, typ_str, msg_str },
        ),
    });
}

/// GLAD is generated against desktop OpenGL 4.3, so on GLES 3.1/3.2 it skips
/// loading functions gated behind VERSION_3_3..VERSION_4_3 even though GLES 3.1
/// provides them in core. Populate the ones Ghostty uses directly.
fn loadGlesProcs(ctx: *gl.glad.Context, getProcAddress: anytype) void {
    const fields = .{
        .{ "GenSamplers", "glGenSamplers" },
        .{ "DeleteSamplers", "glDeleteSamplers" },
        .{ "BindSampler", "glBindSampler" },
        .{ "SamplerParameteri", "glSamplerParameteri" },
        .{ "VertexAttribDivisor", "glVertexAttribDivisor" },
        .{ "BindVertexBuffer", "glBindVertexBuffer" },
        .{ "VertexAttribBinding", "glVertexAttribBinding" },
        .{ "VertexAttribFormat", "glVertexAttribFormat" },
        .{ "VertexAttribIFormat", "glVertexAttribIFormat" },
        .{ "VertexBindingDivisor", "glVertexBindingDivisor" },
        .{ "DebugMessageCallback", "glDebugMessageCallback" },
        .{ "FenceSync", "glFenceSync" },
        .{ "DeleteSync", "glDeleteSync" },
    };
    inline for (fields) |entry| {
        const field_name, const sym_name = entry;
        if (@field(ctx, field_name) == null) {
            @field(ctx, field_name) = @ptrCast(getProcAddress(sym_name));
        }
    }
}

/// Prepares the provided GL context, loading it with glad.
fn prepareContext(getProcAddress: anytype) !void {
    const version = try gl.glad.load(getProcAddress);
    const major = gl.glad.versionMajor(@intCast(version));
    const minor = gl.glad.versionMinor(@intCast(version));
    errdefer gl.glad.unload();
    log.info("loaded {s} {}.{}", .{ if (is_gles) "OpenGL ES" else "OpenGL", major, minor });

    // Need to check version before trying to enable it
    if (major < MIN_VERSION_MAJOR or
        (major == MIN_VERSION_MAJOR and minor < MIN_VERSION_MINOR))
    {
        log.warn(
            "{s} version is too old. Ghostty requires {s} {d}.{d}",
            .{
                if (is_gles) "OpenGL ES" else "OpenGL",
                if (is_gles) "OpenGL ES" else "OpenGL",
                MIN_VERSION_MAJOR,
                MIN_VERSION_MINOR,
            },
        );
        return error.OpenGLOutdated;
    }

    if (comptime is_gles) {
        loadGlesProcs(&gl.glad.context, getProcAddress);

        // GL_DEBUG_OUTPUT / GL_KHR_debug is optional on GLES 3.1 (core in 3.2).
        if (gl.glad.context.DebugMessageCallback) |cb| {
            gl.enable(gl.c.GL_DEBUG_OUTPUT) catch {};
            cb(glDebugMessageCallback, null);
        }

        // GL_FRAMEBUFFER_SRGB requires GL_EXT_sRGB_write_control on GLES;
        // GL_SRGB8_ALPHA8 FBOs automatically convert on write in GLES 3.x.
        gl.enable(gl.c.GL_FRAMEBUFFER_SRGB) catch |err| {
            log.debug("GL_FRAMEBUFFER_SRGB unavailable on GLES err={}", .{err});
        };
    } else {
        // Enable debug output for the context.
        try gl.enable(gl.c.GL_DEBUG_OUTPUT);

        // Register our debug message callback with the OpenGL context.
        gl.glad.context.DebugMessageCallback.?(glDebugMessageCallback, null);

        // Enable SRGB framebuffer for linear blending support.
        try gl.enable(gl.c.GL_FRAMEBUFFER_SRGB);
    }
}

/// Callback called by renderer.Thread when it begins. Called on the render
/// thread. The EGL context was created at `init` time on the main thread;
/// here we (re)bind it to this thread and load the thread-local glad
/// function pointers so all subsequent GL work on this thread is valid.
pub fn threadEnter(self: *OpenGL, surface: *apprt.Surface) !void {
    _ = surface;
    try self.device.display.makeCurrent(null, null, self.egl_context);
    // Load our function pointers for this thread's threadlocal.
    try prepareContext(&gl.egl.getProcAddress);
}

/// Callback called by renderer.Thread when it exits. Called on the render
/// thread; unbinds the context from this thread so it can be destroyed on
/// the main thread.
pub fn threadExit(self: *OpenGL) void {
    if (self.gl_pool) |pool| {
        pool.destroyGlResources();
        pool.unref();
        self.gl_pool = null;
    }
    self.device.display.releaseCurrent();
    gl.glad.unload();
}

/// Get the current size of the runtime surface.
pub fn surfaceSize(self: *const OpenGL) !struct { width: u32, height: u32 } {
    _ = self;
    var viewport: [4]gl.c.GLint = undefined;
    gl.glad.context.GetIntegerv.?(gl.c.GL_VIEWPORT, &viewport);
    return .{
        .width = @intCast(viewport[2]),
        .height = @intCast(viewport[3]),
    };
}

/// Set the GL viewport to cover the given size in device pixels.
///
/// This used to be automatically called by the GtkGLArea upon resizing,
/// but now we need to do this manually.
pub fn setViewport(self: *const OpenGL, width: u32, height: u32) void {
    _ = self;
    gl.viewport(0, 0, @intCast(width), @intCast(height)) catch |err| {
        log.warn("failed to set OpenGL viewport err={}", .{err});
    };
}

/// Actions taken before doing anything in `drawFrame`.
///
/// Right now there's nothing we need to do for OpenGL.
pub fn drawFrameStart(self: *OpenGL) void {
    _ = self;
}

/// Actions taken after `drawFrame` is done.
///
/// Right now there's nothing we need to do for OpenGL.
pub fn drawFrameEnd(self: *OpenGL) void {
    _ = self;
}

pub fn initShaders(
    self: *const OpenGL,
    alloc: Allocator,
    custom_shaders: []const [:0]const u8,
) !shaders.Shaders {
    _ = alloc;
    return try shaders.Shaders.init(
        self.alloc,
        custom_shaders,
    );
}

/// Initialize a new render target which can be presented by this API.
pub fn initTarget(self: *const OpenGL, width: usize, height: usize) !Target {
    _ = self;
    return Target.init(.{
        .width = width,
        .height = height,
    });
}

/// Blit the rendered sRGB target into a pooled RGBA8 texture in the shared
/// EGL context group (flipped vertically so GSK draws right-side-up) and
/// return it for zero-copy `GdkGLTexture` presentation.
fn exportGlTexture(self: *OpenGL, pool: *GlTexturePool, target: Target) !ExportedFrame.GlTexture {
    const w: u32 = @intCast(target.width);
    const h: u32 = @intCast(target.height);

    if (pool.blit_fbo == 0) {
        const fbo = try gl.Framebuffer.create();
        pool.blit_fbo = fbo.id;
    }

    const entry = try pool.acquireOrCreate(w, h);
    errdefer pool.recycle(entry);

    const blit_fbo: gl.Framebuffer = .{ .id = pool.blit_fbo };
    const tex: gl.Texture = .{ .id = entry.id };

    const srgb_toggled = if (is_gles)
        if (gl.disable(gl.c.GL_FRAMEBUFFER_SRGB)) |_| true else |_| false
    else blk: {
        try gl.disable(gl.c.GL_FRAMEBUFFER_SRGB);
        break :blk true;
    };
    defer if (srgb_toggled) gl.enable(gl.c.GL_FRAMEBUFFER_SRGB) catch |err| {
        log.err("Error re-enabling GL_FRAMEBUFFER_SRGB, err={}", .{err});
    };

    {
        const read_bind = try target.framebuffer.bind(.read);
        defer read_bind.unbind();

        const draw_bind = try blit_fbo.bind(.draw);
        defer draw_bind.unbind();

        try draw_bind.texture2D(.color0, .@"2d", tex, 0);

        try gl.blitFramebuffer(
            0,
            0,
            @intCast(w),
            @intCast(h),
            0,
            @intCast(h),
            @intCast(w),
            0,
            .{ .color_buffer_bit = true },
            .nearest,
        );
    }

    var sync: ?*anyopaque = null;
    if (gl.glad.context.FenceSync) |fence_sync| {
        if (fence_sync(gl.c.GL_SYNC_GPU_COMMANDS_COMPLETE, 0)) |s| {
            sync = @ptrCast(s);
            gl.flush();
        } else {
            gl.finish();
        }
    } else {
        gl.finish();
    }

    if (!self.gl_texture_logged) {
        self.gl_texture_logged = true;
        log.info("zero-copy GdkGLTexture presentation active (size={}x{}, gl_sync={})", .{ w, h, sync != null });
    }

    pool.ref();
    return .{
        .id = entry.id,
        .width = w,
        .height = h,
        .sync = sync,
        .pool = pool,
    };
}

/// Export a rendered target. Caller takes ownership
/// of the frame and is responsible for freeing it.
///
/// This runs on the render thread.
pub fn present(
    self: *OpenGL,
    target: Target,
    presentation_health: rendererpkg.Health,
) !ExportedFrame {
    if (comptime is_gles) {
        if (presentation_health == .healthy) {
            if (self.gl_pool) |pool| {
                if (self.exportGlTexture(pool, target)) |gl_tex| {
                    return .{ .gl_texture = gl_tex };
                } else |err| {
                    log.warn(
                        "failed to export GdkGLTexture, falling back to CPU readback err={}",
                        .{err},
                    );
                }
            }
        }
    } else if (presentation_health == .healthy) {
        if (target.exportDmabuf(self.device.display, self.egl_context)) |dmabuf| {
            return .{ .dmabuf = dmabuf };
        } else |err| {
            log.warn(
                "failed to export DMABUF, falling back to CPU presentation for this surface err={}",
                .{err},
            );
        }
    }

    return .{ .memory = .{
        .width = @intCast(target.width),
        .height = @intCast(target.height),
        .pixels = try target.readPixelsAlloc(self.alloc),
        .alloc = self.alloc,
    } };
}

/// A finished frame exported for presentation by the apprt.
pub const ExportedFrame = union(enum) {
    dmabuf: Dmabuf,
    gl_texture: GlTexture,
    memory: Memory,

    /// Zero-copy `GL_TEXTURE_2D` (`GL_RGBA8`, premultiplied sRGB, top-row-first)
    /// owned by a pooled texture shared with GTK's EGL context group.
    pub const GlTexture = struct {
        id: gl.c.GLuint,
        width: u32,
        height: u32,
        sync: ?*anyopaque,
        pool: *GlTexturePool,

        pub fn deinit(self: GlTexture) void {
            self.pool.recycle(.{
                .id = self.id,
                .width = self.width,
                .height = self.height,
                .sync = self.sync,
            });
            self.pool.unref();
        }
    };

    /// RGBA8 pixel data with premultiplied alpha, tightly packed
    /// (`width * 4` bytes per row), in CPU memory.
    pub const Memory = struct {
        width: u32,
        height: u32,
        pixels: []u8,
        alloc: Allocator,

        pub fn deinit(self: Memory) void {
            self.alloc.free(self.pixels);
        }
    };

    pub fn deinit(self: ExportedFrame) void {
        switch (self) {
            .dmabuf => |v| v.deinit(),
            .gl_texture => |v| v.deinit(),
            .memory => |v| v.deinit(),
        }
    }
};

/// Returns the options to use when constructing buffers.
pub inline fn bufferOptions(self: OpenGL) bufferpkg.Options {
    _ = self;
    return .{
        .target = .array,
        .usage = .dynamic_draw,
    };
}

pub const instanceBufferOptions = bufferOptions;
pub const uniformBufferOptions = bufferOptions;
pub const fgBufferOptions = bufferOptions;
pub const bgBufferOptions = bufferOptions;
pub const imageBufferOptions = bufferOptions;
pub const bgImageBufferOptions = bufferOptions;

/// Returns the options to use when constructing textures.
pub inline fn textureOptions(self: OpenGL) Texture.Options {
    _ = self;
    return .{
        .format = .rgba,
        .internal_format = .srgba,
        .target = .@"2d",
        .min_filter = .linear,
        .mag_filter = .linear,
        .wrap_s = .clamp_to_edge,
        .wrap_t = .clamp_to_edge,
    };
}

/// Returns the options to use when constructing samplers.
pub inline fn samplerOptions(self: OpenGL) Sampler.Options {
    _ = self;
    return .{
        .min_filter = .linear,
        .mag_filter = .linear,
        .wrap_s = .clamp_to_edge,
        .wrap_t = .clamp_to_edge,
    };
}

/// Pixel format for image texture options.
pub const ImageTextureFormat = enum {
    /// 1 byte per pixel grayscale.
    gray,
    /// 4 bytes per pixel RGBA.
    rgba,
    /// 4 bytes per pixel BGRA.
    bgra,

    fn toPixelFormat(self: ImageTextureFormat) gl.Texture.Format {
        return switch (self) {
            .gray => .red,
            .rgba => .rgba,
            .bgra => if (is_gles) .rgba else .bgra,
        };
    }
};

/// Returns the options to use when constructing textures for images.
pub inline fn imageTextureOptions(
    self: OpenGL,
    format: ImageTextureFormat,
    srgb: bool,
) Texture.Options {
    _ = self;
    return .{
        .format = format.toPixelFormat(),
        .internal_format = if (srgb) .srgba else .rgba,
        .target = .@"2d",
        // TODO: Generate mipmaps for image textures and use
        //       linear_mipmap_linear filtering so that they
        //       look good even when scaled way down.
        .min_filter = .linear,
        .mag_filter = .linear,
        // TODO: Separate out background image options, use
        //       repeating coordinate modes so we don't have
        //       to do the modulus in the shader.
        .wrap_s = .clamp_to_edge,
        .wrap_t = .clamp_to_edge,
        .swizzle_bgra = is_gles and format == .bgra,
    };
}

/// Initializes a Texture suitable for the provided font atlas.
pub fn initAtlasTexture(
    self: *const OpenGL,
    atlas: *const font.Atlas,
) Texture.Error!Texture {
    _ = self;
    const format: gl.Texture.Format, const internal_format: gl.Texture.InternalFormat =
        switch (atlas.format) {
            .grayscale => .{ .red, if (is_gles) @enumFromInt(gl.c.GL_R8) else .red },
            // `src/font/face/freetype.zig` uses FT_PIXEL_MODE_BGRA
            // https://freetype.org/freetype2/docs/reference/ft2-basic_types.html#ft_pixel_mode
            // This is a premultiplied-alpha sRGB format that cannot use the
            // graphics API srgba decoding which expects straight-alpha
            .bgra => .{ if (is_gles) .rgba else .bgra, .rgba },
            else => @panic("unsupported atlas format for OpenGL texture"),
        };

    return try Texture.init(
        .{
            .format = format,
            .internal_format = internal_format,
            .target = if (is_gles) .@"2d" else .rectangle,
            .min_filter = .nearest,
            .mag_filter = .nearest,
            .wrap_s = .clamp_to_edge,
            .wrap_t = .clamp_to_edge,
            .swizzle_bgra = is_gles and atlas.format == .bgra,
        },
        atlas.size,
        atlas.size,
        null,
    );
}

/// Begin a frame.
pub inline fn beginFrame(
    self: *const OpenGL,
    /// Once the frame has been completed, the `frameCompleted` method
    /// on the renderer is called with the health status of the frame.
    renderer: *Renderer,
    /// The target is presented via the provided renderer's API when completed.
    target: *Target,
) !Frame {
    _ = self;
    return try Frame.begin(.{}, renderer, target);
}
