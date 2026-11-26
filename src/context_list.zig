const std = @import("std");

const Io = std.Io;

const store_module = @import("store.zig");
const Store = store_module.Store;
const log_module = @import("log.zig");
const LLMContext = log_module.LLMContext;

pub fn run(store: *Store, allocator: std.mem.Allocator, io: Io) !void {
    const contexts = try store.list(allocator, "");
    defer log_module.freeList(allocator, contexts);

    var buffer: [0x1000]u8 = undefined;
    var stdout_writer = Io.File.stdout().writer(io, &buffer);
    const stdout = &stdout_writer.interface;
    try render(stdout, contexts);
    try stdout.flush();
}

fn render(writer: *Io.Writer, contexts: []const LLMContext) Io.Writer.Error!void {
    const width = nameWidth(contexts);
    for (contexts) |context| {
        try writer.writeAll(context.name);
        try writer.splatByteAll(' ', width - context.name.len + 2);
        try writer.writeAll("--");
        if (context.descr.len != 0) {
            try writer.writeByte(' ');
            try writer.writeAll(context.descr);
        }
        try writer.writeByte('\n');
    }
}

fn nameWidth(contexts: []const LLMContext) usize {
    var width: usize = 0;
    for (contexts) |context| {
        width = @max(width, context.name.len);
    }
    return width;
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

    fn writeSource(self: *TestEnv) ![]u8 {
        const name = try std.fmt.allocPrint(self.allocator, "source-{d}.txt", .{self.source_seq});
        self.source_seq += 1;
        defer self.allocator.free(name);

        const path = try std.fs.path.join(self.allocator, &.{ self.base, name });
        errdefer self.allocator.free(path);
        try Io.Dir.writeFile(Io.Dir.cwd(), std.testing.io, .{ .sub_path = path, .data = "body" });
        return path;
    }

    fn createContext(self: *TestEnv, store: *Store, name: []const u8, descr: []const u8) !void {
        const source = try self.writeSource();
        defer self.allocator.free(source);
        try store.create(name, descr, source);
    }
};

fn renderAll(allocator: std.mem.Allocator, contexts: []const LLMContext) ![]u8 {
    var buffer: Io.Writer.Allocating = .init(allocator);
    defer buffer.deinit();
    try render(&buffer.writer, contexts);
    return allocator.dupe(u8, buffer.written());
}

test "renders nothing for an empty store" {
    const allocator = std.testing.allocator;

    var env = try TestEnv.init(allocator);
    defer env.deinit();

    var store = try env.openStore();
    defer store.deinit();

    const contexts = try store.list(allocator, "");
    defer log_module.freeList(allocator, contexts);

    try std.testing.expectEqualStrings("", try renderAll(allocator, contexts));
}

test "pads names to the widest one and separates columns with two spaces" {
    const allocator = std.testing.allocator;

    var env = try TestEnv.init(allocator);
    defer env.deinit();

    var store = try env.openStore();
    defer store.deinit();

    try env.createContext(&store, "alpha", "first");
    try env.createContext(&store, "beta", "second");
    try env.createContext(&store, "gamma", "");

    const contexts = try store.list(allocator, "");
    defer log_module.freeList(allocator, contexts);

    const rendered = try renderAll(allocator, contexts);
    defer allocator.free(rendered);

    try std.testing.expectEqualStrings(
        "alpha  -- first\n" ++
            "beta   -- second\n" ++
            "gamma  --\n",
        rendered,
    );
}

test "widest name still gets two trailing spaces before the separator" {
    const allocator = std.testing.allocator;

    var env = try TestEnv.init(allocator);
    defer env.deinit();

    var store = try env.openStore();
    defer store.deinit();

    try env.createContext(&store, "solo", "context");

    const contexts = try store.list(allocator, "");
    defer log_module.freeList(allocator, contexts);

    const rendered = try renderAll(allocator, contexts);
    defer allocator.free(rendered);

    try std.testing.expectEqualStrings("solo  -- context\n", rendered);
}

test "keeps descriptions verbatim" {
    const allocator = std.testing.allocator;

    var env = try TestEnv.init(allocator);
    defer env.deinit();

    var store = try env.openStore();
    defer store.deinit();

    try env.createContext(&store, "tabbed", "a\tb");

    const contexts = try store.list(allocator, "");
    defer log_module.freeList(allocator, contexts);

    const rendered = try renderAll(allocator, contexts);
    defer allocator.free(rendered);

    try std.testing.expectEqualStrings("tabbed  -- a\tb\n", rendered);
}

test "lists contexts read-only through the store" {
    const allocator = std.testing.allocator;

    var env = try TestEnv.init(allocator);
    defer env.deinit();

    var writable = try env.openStore();
    try env.createContext(&writable, "alpha", "first");
    writable.deinit();

    var store = try Store.openReadOnly(allocator, std.testing.io, env.store_root);
    defer store.deinit();

    var buffer: Io.Writer.Allocating = .init(allocator);
    defer buffer.deinit();

    const contexts = try store.list(allocator, "");
    defer log_module.freeList(allocator, contexts);
    try render(&buffer.writer, contexts);
    try std.testing.expectEqualStrings("alpha  -- first\n", buffer.written());
}
