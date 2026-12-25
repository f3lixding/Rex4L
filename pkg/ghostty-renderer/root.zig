const presentation = @import("src/RenderSurface.zig");
pub const RenderSurface = presentation.RenderSurface;
pub const MetalBridge = @import("src/MetalBridge.zig");
pub const memoryTexture = presentation.memoryTexture;
pub const memoryTextureFormat = presentation.memoryTextureFormat;
pub const memoryTextureDisplayP3 = presentation.memoryTextureDisplayP3;
pub const cursor = presentation.cursor;

test {
    _ = presentation;
}
