const std = @import("std");

const Io = std.Io;
const Dir = Io.Dir;

const store_module = @import("store.zig");
const create_module = @import("context_create.zig");
const update_module = @import("context_update.zig");
const delete_module = @import("context_delete.zig");

const Store = store_module.Store;

pub fn run(
    store: *Store,
    name: []const u8,
    new_name: ?[]const u8,
    new_descr: ?[]const u8,
    warn: *Io.Writer,
) !void {
    if (new_name == null and new_descr == null) return error.NothingToModify;

    if (new_name) |value| try store.rename(name, value, warn);

    const current_name = new_name orelse name;
    if (new_descr) |value| try store.redescr(current_name, value);
}

const TestEnv = struct {
    allocator: std.mem.Allocator,
    tmp: std.testing.TmpDir,
    base: []u8,
    store_root: []u8,
    source_seq: usize = 0,

    fn init(allocator: std.mem.Allocator) !TestEnv {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();

        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        const size = try tmp.dir.realPath(std.testing.io, &buffer);
        const base = try allocator.dupe(u8, buffer[0..size]);
        errdefer allocator.free(base);

        const store_root = try std.fs.path.join(allocator, &.{ base, "store" });
        errdefer allocator.free(store_root);

        return .{
            .allocator = allocator,
            .tmp = tmp,
            .base = base,
            .store_root = store_root,
        };
    }

    fn deinit(self: *TestEnv) void {
        self.allocator.free(self.store_root);
        self.allocator.free(self.base);
        self.tmp.cleanup();
    }

    fn openStore(self: *TestEnv) !Store {
        return Store.open(self.allocator, std.testing.io, self.store_root);
    }

    fn writeSource(self: *TestEnv, contents: []const u8) ![]u8 {
        const name = try std.fmt.allocPrint(self.allocator, "source-{d}.txt", .{self.source_seq});
        self.source_seq += 1;
        defer self.allocator.free(name);

        const path = try std.fs.path.join(self.allocator, &.{ self.base, name });
        errdefer self.allocator.free(path);
        try Dir.writeFile(Dir.cwd(), std.testing.io, .{ .sub_path = path, .data = contents });
        return path;
    }

    fn createContext(
        self: *TestEnv,
        store: *Store,
        name: []const u8,
        descr: []const u8,
        contents: []const u8,
    ) !void {
        const source = try self.writeSource(contents);
        defer self.allocator.free(source);
        try store.create(name, descr, source);
    }
};

fn expectContext(
    store: *Store,
    name: []const u8,
    descr: []const u8,
    version: u64,
) !void {
    const allocator = std.testing.allocator;
    var context = try store.read(allocator, name);
    defer context.deinit(allocator);

    try std.testing.expectEqualStrings(name, context.name);
    try std.testing.expectEqualStrings(descr, context.descr);
    try std.testing.expectEqual(version, context.version);
}

test "create wrapper stores the context" {
    const allocator = std.testing.allocator;

    var env = try TestEnv.init(allocator);
    defer env.deinit();

    var store = try env.openStore();
    defer store.deinit();

    const source = try env.writeSource("hello");
    defer allocator.free(source);

    try create_module.run(&store, "alpha", "first", source);
    try expectContext(&store, "alpha", "first", 1);
}

test "create wrapper propagates NameExists" {
    const allocator = std.testing.allocator;

    var env = try TestEnv.init(allocator);
    defer env.deinit();

    var store = try env.openStore();
    defer store.deinit();

    try env.createContext(&store, "alpha", "first", "one");

    const source = try env.writeSource("two");
    defer allocator.free(source);

    try std.testing.expectError(
        error.NameExists,
        create_module.run(&store, "alpha", "second", source),
    );
    try expectContext(&store, "alpha", "first", 1);
}

test "update wrapper stores a new version" {
    const allocator = std.testing.allocator;

    var env = try TestEnv.init(allocator);
    defer env.deinit();

    var store = try env.openStore();
    defer store.deinit();

    try env.createContext(&store, "alpha", "first", "one");

    const source = try env.writeSource("two");
    defer allocator.free(source);

    try update_module.run(&store, "alpha", source);
    try expectContext(&store, "alpha", "first", 2);
}

test "update wrapper propagates NotFound" {
    const allocator = std.testing.allocator;

    var env = try TestEnv.init(allocator);
    defer env.deinit();

    var store = try env.openStore();
    defer store.deinit();

    const source = try env.writeSource("one");
    defer allocator.free(source);

    try std.testing.expectError(
        error.NotFound,
        update_module.run(&store, "missing", source),
    );
}

test "delete wrapper removes the context" {
    const allocator = std.testing.allocator;

    var env = try TestEnv.init(allocator);
    defer env.deinit();

    var store = try env.openStore();
    defer store.deinit();

    try env.createContext(&store, "alpha", "first", "one");

    var warn: Io.Writer.Allocating = .init(allocator);
    defer warn.deinit();

    try delete_module.run(&store, "alpha", &warn.writer);
    try std.testing.expectEqualStrings("", warn.written());
    try std.testing.expectError(error.NotFound, store.read(allocator, "alpha"));
}

test "delete wrapper propagates NotFound" {
    const allocator = std.testing.allocator;

    var env = try TestEnv.init(allocator);
    defer env.deinit();

    var store = try env.openStore();
    defer store.deinit();

    var warn: Io.Writer.Allocating = .init(allocator);
    defer warn.deinit();

    try std.testing.expectError(
        error.NotFound,
        delete_module.run(&store, "missing", &warn.writer),
    );
}

test "rename wrapper renames the context" {
    const allocator = std.testing.allocator;

    var env = try TestEnv.init(allocator);
    defer env.deinit();

    var store = try env.openStore();
    defer store.deinit();

    try env.createContext(&store, "alpha", "first", "one");

    var warn: Io.Writer.Allocating = .init(allocator);
    defer warn.deinit();

    try store.rename("alpha", "beta", &warn.writer);
    try std.testing.expectEqualStrings("", warn.written());
    try expectContext(&store, "beta", "first", 1);
    try std.testing.expectError(error.NotFound, store.read(allocator, "alpha"));
}

test "rename wrapper propagates NameExists" {
    const allocator = std.testing.allocator;

    var env = try TestEnv.init(allocator);
    defer env.deinit();

    var store = try env.openStore();
    defer store.deinit();

    try env.createContext(&store, "alpha", "first", "one");
    try env.createContext(&store, "beta", "second", "two");

    var warn: Io.Writer.Allocating = .init(allocator);
    defer warn.deinit();

    try std.testing.expectError(
        error.NameExists,
        store.rename("alpha", "beta", &warn.writer),
    );
    try expectContext(&store, "alpha", "first", 1);
    try expectContext(&store, "beta", "second", 1);
}

test "redescr wrapper updates the description" {
    const allocator = std.testing.allocator;

    var env = try TestEnv.init(allocator);
    defer env.deinit();

    var store = try env.openStore();
    defer store.deinit();

    try env.createContext(&store, "alpha", "first", "one");

    try store.redescr("alpha", "second");
    try expectContext(&store, "alpha", "second", 1);
}

test "redescr wrapper propagates NotFound" {
    const allocator = std.testing.allocator;

    var env = try TestEnv.init(allocator);
    defer env.deinit();

    var store = try env.openStore();
    defer store.deinit();

    try std.testing.expectError(
        error.NotFound,
        store.redescr("missing", "descr"),
    );
}

test "modify with neither option returns NothingToModify" {
    const allocator = std.testing.allocator;

    var env = try TestEnv.init(allocator);
    defer env.deinit();

    var store = try env.openStore();
    defer store.deinit();

    var warn: Io.Writer.Allocating = .init(allocator);
    defer warn.deinit();

    try std.testing.expectError(
        error.NothingToModify,
        run(&store, "alpha", null, null, &warn.writer),
    );
}

test "modify applies rename before redescr" {
    const allocator = std.testing.allocator;

    var env = try TestEnv.init(allocator);
    defer env.deinit();

    var warn: Io.Writer.Allocating = .init(allocator);
    defer warn.deinit();

    {
        var store = try env.openStore();
        defer store.deinit();

        try env.createContext(&store, "alpha", "first", "one");
        try run(&store, "alpha", "beta", "second", &warn.writer);
        try std.testing.expectEqualStrings("", warn.written());
    }

    var reopened = try env.openStore();
    defer reopened.deinit();

    try expectContext(&reopened, "beta", "second", 1);
    try std.testing.expectError(error.NotFound, reopened.read(allocator, "alpha"));
}

test "modify stops when rename fails" {
    const allocator = std.testing.allocator;

    var env = try TestEnv.init(allocator);
    defer env.deinit();

    var store = try env.openStore();
    defer store.deinit();

    try env.createContext(&store, "alpha", "first", "one");
    try env.createContext(&store, "beta", "second", "two");

    var warn: Io.Writer.Allocating = .init(allocator);
    defer warn.deinit();

    try std.testing.expectError(
        error.NameExists,
        run(&store, "alpha", "beta", "third", &warn.writer),
    );

    try expectContext(&store, "alpha", "first", 1);
    try expectContext(&store, "beta", "second", 1);
}

test "modify returns the redescr error after a successful rename" {
    const allocator = std.testing.allocator;

    var env = try TestEnv.init(allocator);
    defer env.deinit();

    var store = try env.openStore();
    defer store.deinit();

    try env.createContext(&store, "alpha", "first", "one");

    var warn: Io.Writer.Allocating = .init(allocator);
    defer warn.deinit();

    try store.rename("alpha", "beta", &warn.writer);
    store.log.poisoned = true;

    try std.testing.expectError(
        error.LogUnusable,
        run(&store, "beta", "beta", "second", &warn.writer),
    );

    try expectContext(&store, "beta", "first", 1);
}
