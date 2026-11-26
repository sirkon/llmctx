const std = @import("std");

const Io = std.Io;
const Dir = Io.Dir;

const log_module = @import("log.zig");
const store_module = @import("store.zig");
const project_module = @import("project.zig");
const manifest_module = @import("manifest.zig");

const Store = store_module.Store;
const Project = project_module.Project;
const Manifest = manifest_module.Manifest;

pub const UpgradeError = std.mem.Allocator.Error || log_module.Log.ListError ||
    project_module.OpenError || project_module.SaveError ||
    error{UpgradeFailed};

const Pending = struct {
    name: []const u8,
    path: []const u8,
    source: []const u8,
    version: u64,
    newer: bool,
};

pub fn run(
    store: *Store,
    allocator: std.mem.Allocator,
    io: Io,
    warn: *Io.Writer,
) UpgradeError!void {
    return runIn(Dir.cwd(), store, allocator, io, warn);
}

pub fn runIn(
    project_dir: Dir,
    store: *Store,
    allocator: std.mem.Allocator,
    io: Io,
    warn: *Io.Writer,
) UpgradeError!void {
    const latest = try store.list(allocator, "");
    defer log_module.freeList(allocator, latest);

    var by_name: std.StringHashMap(usize) = .init(allocator);
    defer by_name.deinit();
    for (latest, 0..) |item, position| {
        try by_name.put(item.name, position);
    }

    var project = try Project.open(allocator, io, project_dir);
    defer project.deinit();

    var pending: std.ArrayList(Pending) = .empty;
    defer pending.deinit(allocator);

    var entries = project.manifest.contexts.iterator();
    while (entries.next()) |entry| {
        const position = by_name.get(entry.key_ptr.*) orelse {
            warnMissingFromStorage(warn, entry.key_ptr.*);
            continue;
        };
        const current = latest[position];
        if (current.version == entry.value_ptr.version) continue;

        try pending.append(allocator, .{
            .name = entry.key_ptr.*,
            .path = entry.value_ptr.path,
            .source = current.path,
            .version = current.version,
            .newer = entry.value_ptr.version > current.version,
        });
    }

    var failed = false;
    var changed = false;
    for (pending.items) |action| {
        if (action.newer) warnNewerInProject(warn, action.name);

        const absolute = store.absolutePath(allocator, action.source) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                warnCopyFailure(warn, action.name, action.source, err);
                failed = true;
                continue;
            },
        };
        defer allocator.free(absolute);

        project.copyIn(absolute, action.path) catch |err| {
            warnCopyFailure(warn, action.name, absolute, err);
            failed = true;
            continue;
        };

        try project.manifest.append(action.name, action.version, action.path);
        changed = true;
    }

    if (failed) return error.UpgradeFailed;
    if (changed or project.created_contexts) try project.save();
}

fn warnMissingFromStorage(warn: *Io.Writer, name: []const u8) void {
    warn.print("warning: context '{s}' is missing from storage\n", .{name}) catch {};
}

fn warnNewerInProject(warn: *Io.Writer, name: []const u8) void {
    warn.print(
        "warning: context '{s}' is newer in the project; refreshing from storage\n",
        .{name},
    ) catch {};
}

fn warnCopyFailure(warn: *Io.Writer, name: []const u8, path: []const u8, err: anyerror) void {
    warn.print(
        "warning: cannot upgrade context '{s}' from {s}: {s}\n",
        .{ name, path, @errorName(err) },
    ) catch {};
}

const TestEnv = struct {
    allocator: std.mem.Allocator,
    tmp: std.testing.TmpDir,
    base: []u8,
    store_root: []u8,
    project: Dir,

    fn init(allocator: std.mem.Allocator) !TestEnv {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();

        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        const size = try tmp.dir.realPath(std.testing.io, &buffer);
        const base = try allocator.dupe(u8, buffer[0..size]);
        errdefer allocator.free(base);

        const store_root = try std.fs.path.join(allocator, &.{ base, "store" });
        errdefer allocator.free(store_root);

        try Dir.createDirPath(tmp.dir, std.testing.io, "project");
        const project = try tmp.dir.openDir(std.testing.io, "project", .{});
        errdefer project.close(std.testing.io);

        return .{
            .allocator = allocator,
            .tmp = tmp,
            .base = base,
            .store_root = store_root,
            .project = project,
        };
    }

    fn deinit(self: *TestEnv) void {
        self.project.close(std.testing.io);
        self.allocator.free(self.store_root);
        self.allocator.free(self.base);
        self.tmp.cleanup();
    }

    fn openStore(self: *TestEnv) !Store {
        return Store.open(self.allocator, std.testing.io, self.store_root);
    }

    fn writeSource(self: *TestEnv, contents: []const u8) ![]u8 {
        const path = try std.fs.path.join(self.allocator, &.{ self.base, "source.txt" });
        errdefer self.allocator.free(path);
        try Dir.writeFile(Dir.cwd(), std.testing.io, .{ .sub_path = path, .data = contents });
        return path;
    }

    fn createContext(self: *TestEnv, store: *Store, name: []const u8, contents: []const u8) !void {
        const source = try self.writeSource(contents);
        defer self.allocator.free(source);
        try store.create(name, "", source);
    }

    fn updateContext(self: *TestEnv, store: *Store, name: []const u8, contents: []const u8) !void {
        const source = try self.writeSource(contents);
        defer self.allocator.free(source);
        try store.update(name, source);
    }

    fn writeProjectFile(self: *TestEnv, rel: []const u8, contents: []const u8) !void {
        if (std.fs.path.dirname(rel)) |parent| {
            try self.project.createDirPath(std.testing.io, parent);
        }
        try self.project.writeFile(std.testing.io, .{ .sub_path = rel, .data = contents });
    }

    fn writeManifest(self: *TestEnv, contents: []const u8) !void {
        try self.writeProjectFile(".contexts/manifest.json", contents);
    }

    fn readProjectFile(self: *TestEnv, rel: []const u8) ![]u8 {
        return self.project.readFileAlloc(
            std.testing.io,
            rel,
            self.allocator,
            .limited(1 << 20),
        );
    }

    fn expectProjectFile(self: *TestEnv, rel: []const u8, contents: []const u8) !void {
        const data = try self.readProjectFile(rel);
        defer self.allocator.free(data);
        try std.testing.expectEqualStrings(contents, data);
    }

    fn loadManifest(self: *TestEnv) !Manifest {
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

test "upgrade copies an outdated version and updates the manifest" {
    const allocator = std.testing.allocator;

    var env = try TestEnv.init(allocator);
    defer env.deinit();

    var store = try env.openStore();
    defer store.deinit();

    var warn: Io.Writer.Allocating = .init(allocator);
    defer warn.deinit();

    try env.createContext(&store, "alpha", "one");
    try env.writeManifest(
        \\{"alpha": {"version": 1, "path": ".contexts/notes/a.md"}}
    );
    try env.writeProjectFile(".contexts/notes/a.md", "stale");

    try env.updateContext(&store, "alpha", "two");

    try runIn(env.project, &store, allocator, std.testing.io, &warn.writer);

    try std.testing.expectEqualStrings("", warn.written());
    try env.expectProjectFile(".contexts/notes/a.md", "two");

    var manifest = try env.loadManifest();
    defer manifest.deinit();
    try expectEntry(&manifest, "alpha", 2, ".contexts/notes/a.md");
}

test "upgrade skips a matching version without touching the file" {
    const allocator = std.testing.allocator;

    var env = try TestEnv.init(allocator);
    defer env.deinit();

    var store = try env.openStore();
    defer store.deinit();

    var warn: Io.Writer.Allocating = .init(allocator);
    defer warn.deinit();

    const original_manifest =
        \\{"alpha": {"version": 1, "path": ".contexts/notes/a.md"}}
    ;

    try env.createContext(&store, "alpha", "one");
    try env.writeManifest(original_manifest);
    try env.writeProjectFile(".contexts/notes/a.md", "drifted");

    try runIn(env.project, &store, allocator, std.testing.io, &warn.writer);

    try std.testing.expectEqualStrings("", warn.written());
    try env.expectProjectFile(".contexts/notes/a.md", "drifted");
    try env.expectProjectFile(".contexts/manifest.json", original_manifest);
}

test "upgrade replaces a project version newer than storage and warns" {
    const allocator = std.testing.allocator;

    var env = try TestEnv.init(allocator);
    defer env.deinit();

    var store = try env.openStore();
    defer store.deinit();

    var warn: Io.Writer.Allocating = .init(allocator);
    defer warn.deinit();

    try env.createContext(&store, "alpha", "one");
    try env.writeManifest(
        \\{"alpha": {"version": 5, "path": ".contexts/notes/a.md"}}
    );
    try env.writeProjectFile(".contexts/notes/a.md", "project-newer");

    try runIn(env.project, &store, allocator, std.testing.io, &warn.writer);

    try std.testing.expectEqualStrings(
        "warning: context 'alpha' is newer in the project; refreshing from storage\n",
        warn.written(),
    );
    try env.expectProjectFile(".contexts/notes/a.md", "one");

    var manifest = try env.loadManifest();
    defer manifest.deinit();
    try expectEntry(&manifest, "alpha", 1, ".contexts/notes/a.md");
}

test "upgrade warns about a context missing from storage and keeps entry and file" {
    const allocator = std.testing.allocator;

    var env = try TestEnv.init(allocator);
    defer env.deinit();

    var store = try env.openStore();
    defer store.deinit();

    var warn: Io.Writer.Allocating = .init(allocator);
    defer warn.deinit();

    const original_manifest =
        \\{"gone": {"version": 3, "path": ".contexts/gone.md"}}
    ;

    try env.writeManifest(original_manifest);
    try env.writeProjectFile(".contexts/gone.md", "keep");

    try runIn(env.project, &store, allocator, std.testing.io, &warn.writer);

    try std.testing.expectEqualStrings(
        "warning: context 'gone' is missing from storage\n",
        warn.written(),
    );
    try env.expectProjectFile(".contexts/gone.md", "keep");
    try env.expectProjectFile(".contexts/manifest.json", original_manifest);

    var manifest = try env.loadManifest();
    defer manifest.deinit();
    try expectEntry(&manifest, "gone", 3, ".contexts/gone.md");
}

test "upgrade continues after one copy error, copies the other file, leaves the manifest unchanged, and returns UpgradeFailed" {
    const allocator = std.testing.allocator;

    var env = try TestEnv.init(allocator);
    defer env.deinit();

    var store = try env.openStore();
    defer store.deinit();

    var warn: Io.Writer.Allocating = .init(allocator);
    defer warn.deinit();

    const original_manifest =
        \\{
        \\  "alpha": {"version": 1, "path": ".contexts/a.md"},
        \\  "beta": {"version": 1, "path": ".contexts/blocked/b.md"}
        \\}
    ;

    try env.createContext(&store, "alpha", "one");
    try env.createContext(&store, "beta", "one");

    try env.writeManifest(original_manifest);
    try env.writeProjectFile(".contexts/a.md", "old");
    try env.writeProjectFile(".contexts/blocked", "not a directory");

    try env.updateContext(&store, "alpha", "two");
    try env.updateContext(&store, "beta", "two");

    try std.testing.expectError(
        error.UpgradeFailed,
        runIn(env.project, &store, allocator, std.testing.io, &warn.writer),
    );

    try env.expectProjectFile(".contexts/a.md", "two");
    if (env.project.statFile(std.testing.io, ".contexts/blocked/b.md", .{})) |_| {
        return error.ExpectedMissingFile;
    } else |err| switch (err) {
        error.FileNotFound, error.NotDir => {},
        else => return err,
    }
    try env.expectProjectFile(".contexts/manifest.json", original_manifest);

    try std.testing.expect(std.mem.indexOf(u8, warn.written(), "'beta'") != null);
}

test "a second upgrade after a partial failure converges" {
    const allocator = std.testing.allocator;

    var env = try TestEnv.init(allocator);
    defer env.deinit();

    var store = try env.openStore();
    defer store.deinit();

    var warn: Io.Writer.Allocating = .init(allocator);
    defer warn.deinit();

    try env.createContext(&store, "alpha", "one");
    try env.createContext(&store, "beta", "one");

    try env.writeManifest(
        \\{
        \\  "alpha": {"version": 1, "path": ".contexts/a.md"},
        \\  "beta": {"version": 1, "path": ".contexts/blocked/b.md"}
        \\}
    );
    try env.writeProjectFile(".contexts/a.md", "old");
    try env.writeProjectFile(".contexts/blocked", "not a directory");

    try env.updateContext(&store, "alpha", "two");
    try env.updateContext(&store, "beta", "two");

    try std.testing.expectError(
        error.UpgradeFailed,
        runIn(env.project, &store, allocator, std.testing.io, &warn.writer),
    );

    try env.project.deleteFile(std.testing.io, ".contexts/blocked");

    var second_warn: Io.Writer.Allocating = .init(allocator);
    defer second_warn.deinit();

    try runIn(env.project, &store, allocator, std.testing.io, &second_warn.writer);

    try std.testing.expectEqualStrings("", second_warn.written());
    try env.expectProjectFile(".contexts/a.md", "two");
    try env.expectProjectFile(".contexts/blocked/b.md", "two");

    var manifest = try env.loadManifest();
    defer manifest.deinit();
    try expectEntry(&manifest, "alpha", 2, ".contexts/a.md");
    try expectEntry(&manifest, "beta", 2, ".contexts/blocked/b.md");
}

test "upgrade from an empty manifest creates .contexts and writes {}" {
    const allocator = std.testing.allocator;

    var env = try TestEnv.init(allocator);
    defer env.deinit();

    var store = try env.openStore();
    defer store.deinit();

    var warn: Io.Writer.Allocating = .init(allocator);
    defer warn.deinit();

    try runIn(env.project, &store, allocator, std.testing.io, &warn.writer);

    try std.testing.expectEqualStrings("", warn.written());
    try env.expectProjectFile(".contexts/manifest.json", "{}");
}

test "upgrade fails on a broken manifest before copying anything" {
    const allocator = std.testing.allocator;

    var env = try TestEnv.init(allocator);
    defer env.deinit();

    var store = try env.openStore();
    defer store.deinit();

    var warn: Io.Writer.Allocating = .init(allocator);
    defer warn.deinit();

    try env.createContext(&store, "alpha", "one");
    try env.writeProjectFile(".contexts/notes/a.md", "old");
    try env.writeManifest("{");

    try std.testing.expectError(
        error.InvalidManifest,
        runIn(env.project, &store, allocator, std.testing.io, &warn.writer),
    );

    try std.testing.expectEqualStrings("", warn.written());
    try env.expectProjectFile(".contexts/notes/a.md", "old");
}
