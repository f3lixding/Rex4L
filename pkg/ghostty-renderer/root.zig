const presentation = @import("src/presentation.zig");
pub const FontConfig = @import("font-config");
pub const RenderSurface = presentation.RenderSurface;
pub const dmabuf = @import("src/dmabuf.zig");
pub const MetalBridge = @import("src/MetalBridge.zig");
pub const memoryTexture = presentation.memoryTexture;
pub const memoryTextureFormat = presentation.memoryTextureFormat;
pub const memoryTextureDisplayP3 = presentation.memoryTextureDisplayP3;
pub const cursor = presentation.cursor;

test {
    _ = presentation;
}
