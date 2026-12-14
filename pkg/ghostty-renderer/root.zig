const presentation = @import("src/RenderSurface.zig");
pub const RenderSurface = presentation.RenderSurface;
pub const memoryTexture = presentation.memoryTexture;
pub const memoryTextureFormat = presentation.memoryTextureFormat;
pub const cursor = presentation.cursor;

test {
    _ = presentation;
}
