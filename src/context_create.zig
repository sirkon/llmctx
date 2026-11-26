const store_module = @import("store.zig");
const Store = store_module.Store;

pub fn run(store: *Store, name: []const u8, descr: []const u8, source: []const u8) !void {
    return store.create(name, descr, source);
}
