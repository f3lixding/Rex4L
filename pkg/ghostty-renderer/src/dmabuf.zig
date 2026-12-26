//! Linux GTK presentation. Only the GTK thread queries the display or
//! builds a texture. No EGL context is needed to release a snapshot.
const std = @import("std");
const gdk = @import("gdk");
const glib = @import("glib");
const Dmabuf = @import("ghostty-vt").Dmabuf;

pub fn supported(display: *gdk.Display) bool {
    return glib.getenv("REX4L_GL_READBACK") == null and display.getDmabufFormats().getNFormats() != 0;
}

/// Consumes all plane fds, including on unsupported modifiers and failures.
pub fn texture(display: *gdk.Display, frame: Dmabuf) !*gdk.Texture {
    errdefer frame.deinit();
    if (display.getDmabufFormats().contains(frame.fourcc, frame.modifier) == 0) return error.UnsupportedDmabuf;

    const builder = gdk.DmabufTextureBuilder.new();
    defer builder.unref();
    builder.setDisplay(display);
    builder.setWidth(frame.width);
    builder.setHeight(frame.height);
    builder.setFourcc(frame.fourcc);
    builder.setModifier(frame.modifier);
    builder.setPremultiplied(@intFromBool(frame.premultiplied));
    builder.setNPlanes(frame.planes.count);
    for (0..frame.planes.count) |i| {
        builder.setFd(@intCast(i), frame.planes.fds[i]);
        builder.setStride(@intCast(i), @intCast(frame.planes.strides[i]));
        builder.setOffset(@intCast(i), @intCast(frame.planes.offsets[i]));
    }

    const holder = try std.heap.c_allocator.create(Dmabuf);
    errdefer std.heap.c_allocator.destroy(holder);
    holder.* = frame;
    return builder.build(destroy, holder, null) orelse error.DmabufImportFailed;
}

fn destroy(data: ?*anyopaque) callconv(.c) void {
    const frame: *Dmabuf = @ptrCast(@alignCast(data orelse return));
    frame.deinit();
    std.heap.c_allocator.destroy(frame);
}
