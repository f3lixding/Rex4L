//! Small, single-color marks on a 16px grid. Use GTK's foreground so icon
//! colors follow the palette and hover state without requiring an icon font.
const gtk = @import("gtk");
const gdk = @import("gdk");
const cairo = @import("cairo");

const Mark = enum { layers, grid, monitor };

pub fn new(comptime mark: Mark) *gtk.Widget {
    const area = gtk.DrawingArea.new();
    area.setContentWidth(16);
    area.setContentHeight(16);
    const widget = area.as(gtk.Widget);
    widget.setValign(.center);
    widget.setCanTarget(0);
    area.setDrawFunc(struct {
        fn draw(canvas: *gtk.DrawingArea, cr: *cairo.Context, _: c_int, _: c_int, _: ?*anyopaque) callconv(.c) void {
            var color: gdk.RGBA = undefined;
            canvas.as(gtk.Widget).getStyleContext().getColor(&color);
            cr.setSourceRgba(color.f_red, color.f_green, color.f_blue, color.f_alpha);
            cr.setLineJoin(.round);
            cr.setLineCap(.round);
            cr.setLineWidth(1.4);
            switch (mark) {
                .layers => {
                    cr.moveTo(8, 1);
                    cr.lineTo(15.5, 5);
                    cr.lineTo(8, 9);
                    cr.lineTo(0.5, 5);
                    cr.fill();
                    inline for (.{ 8.25, 11.5 }) |y| {
                        cr.moveTo(1.5, y);
                        cr.lineTo(8, y + 3.5);
                        cr.lineTo(14.5, y);
                        cr.stroke();
                    }
                },
                .grid => {
                    for ([_]f64{ 2.5, 9.5 }) |x| for ([_]f64{ 2.5, 9.5 }) |y| {
                        cr.rectangle(x, y, 4, 4);
                        cr.stroke();
                    };
                },
                .monitor => {
                    cr.rectangle(1.5, 2.5, 13, 9);
                    cr.moveTo(8, 11.5);
                    cr.lineTo(8, 14);
                    cr.moveTo(5.5, 14);
                    cr.lineTo(10.5, 14);
                    cr.stroke();
                },
            }
        }
    }.draw, null, null);
    return widget;
}
