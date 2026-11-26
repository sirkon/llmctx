const std = @import("std");

const Io = std.Io;
const Dir = Io.Dir;

const log_module = @import("log.zig");
const Store = @import("store.zig").Store;
const Manifest = @import("manifest.zig").Manifest;
const project_apply = @import("project_apply.zig");
const project_upgrade = @import("project_upgrade.zig");

test {
    _ = @import("log.zig");
    _ = @import("manifest.zig");
    _ = @import("store.zig");
    _ = @import("project.zig");
    _ = @import("project_apply.zig");
    _ = @import("project_upgrade.zig");
    _ = @import("context_create.zig");
    _ = @import("context_update.zig");
    _ = @import("context_delete.zig");
    _ = @import("context_modify.zig");
    _ = @import("context_list.zig");
}

const Env = struct {
    allocator: std.mem.Allocator,
    tmp: std.testing.TmpDir,
    base: []u8,
    store_root: []u8,
    source: []u8,
    project: Dir,

    fn init(allocator: std.mem.Allocator) !Env {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();

        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        const size = try tmp.dir.realPath(std.testing.io, &buffer);
        const base = try allocator.dupe(u8, buffer[0..size]);
        errdefer allocator.free(base);

        const store_root = try std.fs.path.join(allocator, &.{ base, "store" });
        errdefer allocator.free(store_root);

        const source = try std.fs.path.join(allocator, &.{ base, "source.txt" });
        errdefer allocator.free(source);

        try Dir.createDirPath(tmp.dir, std.testing.io, "project");
        const project = try tmp.dir.openDir(std.testing.io, "project", .{});
        errdefer project.close(std.testing.io);

        return .{
            .allocator = allocator,
            .tmp = tmp,
            .base = base,
            .store_root = store_root,
            .source = source,
            .project = project,
        };
    }

    fn deinit(self: *Env) void {
        self.project.close(std.testing.io);
        self.allocator.free(self.source);
        self.allocator.free(self.store_root);
        self.allocator.free(self.base);
        self.tmp.cleanup();
    }

    fn writeSource(self: *Env, contents: []const u8) !void {
        try Dir.writeFile(Dir.cwd(), std.testing.io, .{
            .sub_path = self.source,
            .data = contents,
        });
    }

    fn readProjectFile(self: *Env, rel: []const u8) ![]u8 {
        return self.project.readFileAlloc(
            std.testing.io,
            rel,
            self.allocator,
            .limited(1 << 20),
        );
    }

    fn loadManifest(self: *Env) !Manifest {
        const data = try self.readProjectFile(".contexts/manifest.json");
        defer self.allocator.free(data);

        var manifest: Manifest = undefined;
        try manifest.init(self.allocator);
        errdefer manifest.deinit();
        try manifest.unmarshal(data);
        return manifest;
    }
};

fn expectEntry(manifest: *Manifest, name: []const u8, version: u64, path: []const u8) !void {
    const entry = manifest.contexts.get(name) orelse return error.MissingEntry;
    try std.testing.expectEqualStrings(name, entry.name);
    try std.testing.expectEqual(version, entry.version);
    try std.testing.expectEqualStrings(path, entry.path);
}

test "end to end: create, apply, update, upgrade, rename, delete" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var env = try Env.init(allocator);
    defer env.deinit();

    var store = try Store.open(allocator, io, env.store_root);
    defer store.deinit();

    try env.writeSource("first");
    try store.create("demo", "Demo context", env.source);

    var apply_warn: Io.Writer.Allocating = .init(allocator);
    defer apply_warn.deinit();
    try project_apply.runIn(
        env.project,
        &store,
        allocator,
        io,
        "demo",
        "notes/demo.md",
        &apply_warn.writer,
    );
    try std.testing.expectEqualStrings("", apply_warn.written());

    {
        const data = try env.readProjectFile(".contexts/notes/demo.md");
        defer allocator.free(data);
        try std.testing.expectEqualStrings("first", data);

        var manifest = try env.loadManifest();
        defer manifest.deinit();
        try std.testing.expectEqual(@as(usize, 1), manifest.contexts.count());
        try expectEntry(&manifest, "demo", 1, ".contexts/notes/demo.md");
    }

    var context = try store.read(allocator, "demo");
    defer context.deinit(allocator);
    try std.testing.expectEqualStrings("Demo context", context.descr);
    try std.testing.expectEqual(@as(u64, 1), context.version);

    try env.writeSource("second");
    try store.update("demo", env.source);

    var upgrade_warn: Io.Writer.Allocating = .init(allocator);
    defer upgrade_warn.deinit();
    try project_upgrade.runIn(env.project, &store, allocator, io, &upgrade_warn.writer);
    try std.testing.expectEqualStrings("", upgrade_warn.written());

    {
        const data = try env.readProjectFile(".contexts/notes/demo.md");
        defer allocator.free(data);
        try std.testing.expectEqualStrings("second", data);

        var manifest = try env.loadManifest();
        defer manifest.deinit();
        try std.testing.expectEqual(@as(usize, 1), manifest.contexts.count());
        try expectEntry(&manifest, "demo", 2, ".contexts/notes/demo.md");
    }

    var rename_warn: Io.Writer.Allocating = .init(allocator);
    defer rename_warn.deinit();
    try store.rename("demo", "renamed", &rename_warn.writer);
    try std.testing.expectEqualStrings("", rename_warn.written());

    try project_apply.runIn(
        env.project,
        &store,
        allocator,
        io,
        "renamed",
        "notes/renamed.md",
        &apply_warn.writer,
    );
    try std.testing.expectEqualStrings("", apply_warn.written());

    {
        const data = try env.readProjectFile(".contexts/notes/renamed.md");
        defer allocator.free(data);
        try std.testing.expectEqualStrings("second", data);

        const stale = try env.readProjectFile(".contexts/notes/demo.md");
        defer allocator.free(stale);
        try std.testing.expectEqualStrings("second", stale);

        var manifest = try env.loadManifest();
        defer manifest.deinit();
        try std.testing.expectEqual(@as(usize, 2), manifest.contexts.count());
        try expectEntry(&manifest, "demo", 2, ".contexts/notes/demo.md");
        try expectEntry(&manifest, "renamed", 2, ".contexts/notes/renamed.md");
    }

    var delete_warn: Io.Writer.Allocating = .init(allocator);
    defer delete_warn.deinit();
    try store.delete("renamed", &delete_warn.writer);
    try std.testing.expectEqualStrings("", delete_warn.written());

    const remaining = try store.list(allocator, "");
    defer log_module.freeList(allocator, remaining);
    try std.testing.expectEqual(@as(usize, 0), remaining.len);

    try project_upgrade.runIn(env.project, &store, allocator, io, &upgrade_warn.writer);
    try std.testing.expect(std.mem.indexOf(
        u8,
        upgrade_warn.written(),
        "warning: context 'renamed' is missing from storage\n",
    ) != null);
    try std.testing.expect(std.mem.indexOf(
        u8,
        upgrade_warn.written(),
        "warning: context 'demo' is missing from storage\n",
    ) != null);

    const kept = try env.readProjectFile(".contexts/notes/renamed.md");
    defer allocator.free(kept);
    try std.testing.expectEqualStrings("second", kept);

    const orphan = try env.readProjectFile(".contexts/notes/demo.md");
    defer allocator.free(orphan);
    try std.testing.expectEqualStrings("second", orphan);

    var manifest = try env.loadManifest();
    defer manifest.deinit();
    try std.testing.expectEqual(@as(usize, 2), manifest.contexts.count());
    try expectEntry(&manifest, "renamed", 2, ".contexts/notes/renamed.md");
    try expectEntry(&manifest, "demo", 2, ".contexts/notes/demo.md");
}
