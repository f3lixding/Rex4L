// Compatibility shim for the vendored font atlas.
pub fn copy(comptime T: type, dest: []T, source: []const T) void {
    @memcpy(dest[0..source.len], source);
}
