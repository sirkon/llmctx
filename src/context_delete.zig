const std = @import("std");

const Io = std.Io;

const store_module = @import("store.zig");
const Store = store_module.Store;

pub fn run(store: *Store, name: []const u8, warn: *Io.Writer) !void {
    return store.delete(name, warn);
}
