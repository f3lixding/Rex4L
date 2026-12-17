//! Rotate the entire horizontal strip, including GTK's input coordinates.
//! Keeping one row layout lets a side strip stay as narrow as a top bar.
const gtk = @import("gtk");
const gsk = @import("gsk");
const gobject = @import("gobject");

pub const SideStrip = extern struct {
    const Self = @This();

    pub const Parent = gtk.Widget;
    parent_instance: Parent,
    clockwise: bool,

    pub const Class = extern struct {
        pub const Instance = Self;
        parent_class: Parent.Class,
        var parent: *Parent.Class = undefined;
    };

    pub const getGObjectType = gobject.ext.defineClass(Self, .{
        .name = "Rex4LSideStrip",
        .classInit = &classInit,
        .parent_class = &Class.parent,
    });

    fn classInit(class: *Class) callconv(.c) void {
        gtk.Widget.virtual_methods.measure.implement(class, &measure);
        gtk.Widget.virtual_methods.size_allocate.implement(class, &allocate);
        gobject.Object.virtual_methods.dispose.implement(class, &dispose);
    }

    pub fn new(child: *gtk.Widget, clockwise: bool) *gtk.Widget {
        const self = gobject.ext.newInstance(Self, .{});
        self.clockwise = clockwise;
        const widget = gobject.ext.as(gtk.Widget, self);
        child.setParent(widget);
        return widget;
    }

    fn measure(self: *Self, axis: gtk.Orientation, size: c_int, minimum: ?*c_int, natural: ?*c_int, min_baseline: ?*c_int, nat_baseline: ?*c_int) callconv(.c) void {
        const child = gobject.ext.as(gtk.Widget, self).getFirstChild() orelse return;
        child.measure(if (axis == .horizontal) .vertical else .horizontal, size, minimum, natural, null, null);
        if (min_baseline) |b| b.* = -1;
        if (nat_baseline) |b| b.* = -1;
    }

    fn allocate(self: *Self, width: c_int, height: c_int, _: c_int) callconv(.c) void {
        const child = gobject.ext.as(gtk.Widget, self).getFirstChild() orelse return;
        const origin = gsk.Transform.translate(null, &.{
            .f_x = if (self.clockwise) @floatFromInt(width) else 0,
            .f_y = if (self.clockwise) 0 else @floatFromInt(height),
        });
        child.allocate(height, width, -1, gsk.Transform.rotate(origin, if (self.clockwise) 90 else -90));
    }

    fn dispose(self: *Self) callconv(.c) void {
        const widget = gobject.ext.as(gtk.Widget, self);
        if (widget.getFirstChild()) |child| child.unparent();
        gobject.Object.virtual_methods.dispose.call(Class.parent, widget);
    }
};

test "side strip rotates the allocated row within its requested thickness" {
    const testing = @import("std").testing;
    if (gtk.initCheck() == 0) return error.SkipZigTest;
    for ([_]bool{ false, true }) |clockwise| {
        const row = gtk.Box.new(.horizontal, 0).as(gtk.Widget);
        row.setSizeRequest(100, 28);
        const strip = SideStrip.new(row, clockwise);
        _ = strip.as(gobject.Object).refSink();
        defer strip.as(gobject.Object).unref();
        var minimum: c_int = 0;
        strip.measure(.horizontal, -1, &minimum, null, null, null);
        try testing.expectEqual(28, minimum);
        strip.allocate(28, 600, -1, null);
        try testing.expectEqual(600, row.getWidth());
        try testing.expectEqual(28, row.getHeight());
        var origin: @import("graphene").Point = undefined;
        try testing.expect(row.computePoint(strip, &.{ .f_x = 0, .f_y = 0 }, &origin) != 0);
        try testing.expectApproxEqAbs(@as(f32, if (clockwise) 28 else 0), origin.f_x, 0.001);
        try testing.expectApproxEqAbs(@as(f32, if (clockwise) 0 else 600), origin.f_y, 0.001);
    }
}
