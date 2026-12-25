//! macOS Metal -> GTK GL presentation. Created and published on the GTK
//! thread; only the private CGL context and borrowed target reach workers.
const gdk = @import("gdk");
const gobject = @import("gobject");
const Self = @This();
const Context = opaque {};
pub const Image = opaque {};
extern fn rex_blit_create() ?*Context;
extern fn rex_blit(ctx: *Context, surface: *anyopaque, w: c_int, h: c_int) ?*Image;
extern fn rex_image_id(image: *Image) c_uint;
extern fn rex_image_destroy(image: ?*anyopaque) void;
extern fn CGLReleaseContext(ctx: *Context) void;

share: *gdk.GLContext,
worker: *Context,
color: *gdk.ColorState,

pub fn init(display: *gdk.Display) !Self {
    const previous = gdk.GLContext.getCurrent();
    const share = display.createGlContext(null) orelse return error.NoGLContext;
    errdefer share.as(gobject.Object).unref();
    defer if (previous) |ctx| ctx.makeCurrent() else gdk.GLContext.clearCurrent();
    if (share.realize(null) == 0) return error.NoGLContext;
    share.makeCurrent();
    if (gdk.GLContext.getCurrent() != share) return error.NoGLContext;
    const color = try @import("RenderSurface.zig").displayP3();
    errdefer color.unref();
    return .{ .share = share, .worker = rex_blit_create() orelse return error.NoSharedContext, .color = color };
}

pub fn deinit(self: Self) void {
    CGLReleaseContext(self.worker);
    self.share.as(gobject.Object).unref();
    self.color.unref();
}

pub fn copy(self: Self, surface: *anyopaque, w: c_int, h: c_int) ?*Image {
    return rex_blit(self.worker, surface, w, h);
}

pub fn discard(image: *Image) void {
    rex_image_destroy(image);
}

/// GDK takes over the image and may outlive both the pane and the bridge.
pub fn texture(self: Self, image: *Image, w: c_int, h: c_int) *gdk.Texture {
    const builder = gdk.GLTextureBuilder.new();
    defer builder.unref();
    builder.setContext(self.share);
    builder.setId(rex_image_id(image));
    builder.setWidth(w);
    builder.setHeight(h);
    builder.setFormat(.r8g8b8a8_premultiplied);
    builder.setColorState(self.color);
    return builder.build(rex_image_destroy, image);
}
