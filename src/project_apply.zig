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

pub const ApplyError = std.mem.Allocator.Error || log_module.Log.ReadError ||
    project_module.ValidationError || project_module.OpenError ||
    store_module.PathError || Dir.StatFileError || project_module.CopyError ||
    project_module.SaveError || error{ PathClaimed, ContextFileMissing };

pub fn run(
    store: *Store,
    allocator: std.mem.Allocator,
    io: Io,
    name: []const u8,
    rel_path: []const u8,
    warn: *Io.Writer,
) ApplyError!void {
    return runIn(Dir.cwd(), store, allocator, io, name, rel_path, warn);
}

pub fn runIn(
    project_dir: Dir,
    store: *Store,
    allocator: std.mem.Allocator,
    io: Io,
    name: []const u8,
    rel_path: []const u8,
    warn: *Io.Writer,
) ApplyError!void {
    var latest = try store.read(allocator, name);
    defer latest.deinit(allocator);

    try project_module.validateRelative(rel_path);

    var project = try Project.open(allocator, io, project_dir);
    defer project.deinit();

    const stored = try project_module.manifestPath(allocator, rel_path);
    defer allocator.free(stored);

    if (claimedByOther(&project.manifest, name, stored)) return error.PathClaimed;

    const source = try store.absolutePath(allocator, latest.path);
    defer allocator.free(source);

    _ = Dir.statFile(Dir.cwd(), io, source, .{}) catch |err| switch (err) {
        error.FileNotFound => {
            warnStoredFileMissing(warn, name, source);
            return error.ContextFileMissing;
        },
        else => |other| return other,
    };

    const previous = try changedPath(allocator, &project.manifest, name, stored);
    defer if (previous) |path| allocator.free(path);

    try project.copyIn(source, stored);

    try project.manifest.append(name, latest.version, stored);

    try project.save();

    if (previous) |path| {
        if (!claimedByOther(&project.manifest, name, path)) {
            removeStoredFile(&project, path, warn);
        }
    }
}

fn claimedByOther(manifest: *Manifest, name: []const u8, path: []const u8) bool {
    var entries = manifest.contexts.iterator();
    while (entries.next()) |entry| {
        if (std.mem.eql(u8, entry.key_ptr.*, name)) continue;
        if (std.mem.eql(u8, entry.value_ptr.path, path)) return true;
    }
    return false;
}

fn changedPath(
    allocator: std.mem.Allocator,
    manifest: *Manifest,
    name: []const u8,
    stored: []const u8,
) std.mem.Allocator.Error!?[]u8 {
    const existing = manifest.contexts.get(name) orelse return null;
    if (std.mem.eql(u8, existing.path, stored)) return null;
    return try allocator.dupe(u8, existing.path);
}

fn removeStoredFile(project: *Project, stored: []const u8, warn: *Io.Writer) void {
    if (!std.mem.startsWith(u8, stored, ".contexts/")) {
        warnRemoveFailure(warn, stored, error.InvalidPath);
        return;
    }

    const rel = stored[".contexts/".len..];
    project.contexts.deleteFile(project.io, rel) catch |err| switch (err) {
        error.FileNotFound => {},
        else => warnRemoveFailure(warn, stored, err),
    };
}

fn warnStoredFileMissing(warn: *Io.Writer, name: []const u8, path: []const u8) void {
    warn.print(
        "warning: context '{s}' points to a missing file: {s}\n",
        .{ name, path },
    ) catch {};
}

fn warnRemoveFailure(warn: *Io.Writer, path: []const u8, err: anyerror) void {
    warn.print("warning: cannot remove {s}: {s}\n", .{ path, @errorName(err) }) catch {};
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

    fn readProjectFile(self: *TestEnv, rel: []const u8) ![]u8 {
        return self.project.readFileAlloc(
            std.testing.io,
            rel,
            self.allocator,
            .limited(1 << 20),
        );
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

test "apply creates .contexts, the manifest, and the latest version file" {
    const allocator = std.testing.allocator;

    var env = try TestEnv.init(allocator);
    defer env.deinit();

    var store = try env.openStore();
    defer store.deinit();

    try env.createContext(&store, "alpha", "first");

    var warn: Io.Writer.Allocating = .init(allocator);
    defer warn.deinit();

    try runIn(env.project, &store, allocator, std.testing.io, "alpha", "notes.md", &warn.writer);
    try std.testing.expectEqualStrings("", warn.written());

    const data = try env.readProjectFile(".contexts/notes.md");
    defer allocator.free(data);
    try std.testing.expectEqualStrings("first", data);

    var manifest = try env.loadManifest();
    defer manifest.deinit();
    try std.testing.expectEqual(@as(usize, 1), manifest.contexts.count());
    try expectEntry(&manifest, "alpha", 1, ".contexts/notes.md");
}

test "apply twice refreshes the file and keeps one manifest entry" {
    const allocator = std.testing.allocator;

    var env = try TestEnv.init(allocator);
    defer env.deinit();

    var store = try env.openStore();
    defer store.deinit();

    var warn: Io.Writer.Allocating = .init(allocator);
    defer warn.deinit();

    try env.createContext(&store, "alpha", "first");
    try runIn(env.project, &store, allocator, std.testing.io, "alpha", "notes.md", &warn.writer);

    try env.updateContext(&store, "alpha", "second");
    try runIn(env.project, &store, allocator, std.testing.io, "alpha", "notes.md", &warn.writer);

    try std.testing.expectEqualStrings("", warn.written());

    const data = try env.readProjectFile(".contexts/notes.md");
    defer allocator.free(data);
    try std.testing.expectEqualStrings("second", data);

    var manifest = try env.loadManifest();
    defer manifest.deinit();
    try std.testing.expectEqual(@as(usize, 1), manifest.contexts.count());
    try expectEntry(&manifest, "alpha", 2, ".contexts/notes.md");
}

test "apply with a new path moves the file and removes the old one" {
    const allocator = std.testing.allocator;

    var env = try TestEnv.init(allocator);
    defer env.deinit();

    var store = try env.openStore();
    defer store.deinit();

    var warn: Io.Writer.Allocating = .init(allocator);
    defer warn.deinit();

    try env.createContext(&store, "alpha", "first");
    try runIn(env.project, &store, allocator, std.testing.io, "alpha", "old.md", &warn.writer);
    try runIn(env.project, &store, allocator, std.testing.io, "alpha", "new.md", &warn.writer);

    try std.testing.expectEqualStrings("", warn.written());

    const data = try env.readProjectFile(".contexts/new.md");
    defer allocator.free(data);
    try std.testing.expectEqualStrings("first", data);

    try std.testing.expectError(
        error.FileNotFound,
        env.project.statFile(std.testing.io, ".contexts/old.md", .{}),
    );

    var manifest = try env.loadManifest();
    defer manifest.deinit();
    try std.testing.expectEqual(@as(usize, 1), manifest.contexts.count());
    try expectEntry(&manifest, "alpha", 1, ".contexts/new.md");
}

test "apply rejects a path claimed by another context" {
    const allocator = std.testing.allocator;

    var env = try TestEnv.init(allocator);
    defer env.deinit();

    var store = try env.openStore();
    defer store.deinit();

    var warn: Io.Writer.Allocating = .init(allocator);
    defer warn.deinit();

    try env.createContext(&store, "alpha", "alpha");
    try env.createContext(&store, "beta", "beta");

    try runIn(env.project, &store, allocator, std.testing.io, "alpha", "shared.md", &warn.writer);

    try std.testing.expectError(
        error.PathClaimed,
        runIn(env.project, &store, allocator, std.testing.io, "beta", "shared.md", &warn.writer),
    );

    const data = try env.readProjectFile(".contexts/shared.md");
    defer allocator.free(data);
    try std.testing.expectEqualStrings("alpha", data);

    var manifest = try env.loadManifest();
    defer manifest.deinit();
    try std.testing.expectEqual(@as(usize, 1), manifest.contexts.count());
    try expectEntry(&manifest, "alpha", 1, ".contexts/shared.md");
}

test "apply with a missing context returns NotFound and does not create .contexts" {
    const allocator = std.testing.allocator;

    var env = try TestEnv.init(allocator);
    defer env.deinit();

    var store = try env.openStore();
    defer store.deinit();

    var warn: Io.Writer.Allocating = .init(allocator);
    defer warn.deinit();

    try std.testing.expectError(
        error.NotFound,
        runIn(env.project, &store, allocator, std.testing.io, "missing", "notes.md", &warn.writer),
    );

    try std.testing.expectError(
        error.FileNotFound,
        env.tmp.dir.statFile(std.testing.io, "project/.contexts", .{}),
    );
}

test "apply creates nested directories for notes/a.md" {
    const allocator = std.testing.allocator;

    var env = try TestEnv.init(allocator);
    defer env.deinit();

    var store = try env.openStore();
    defer store.deinit();

    var warn: Io.Writer.Allocating = .init(allocator);
    defer warn.deinit();

    try env.createContext(&store, "alpha", "nested");
    try runIn(env.project, &store, allocator, std.testing.io, "alpha", "notes/a.md", &warn.writer);

    const data = try env.readProjectFile(".contexts/notes/a.md");
    defer allocator.free(data);
    try std.testing.expectEqualStrings("nested", data);

    var manifest = try env.loadManifest();
    defer manifest.deinit();
    try expectEntry(&manifest, "alpha", 1, ".contexts/notes/a.md");
}

test "apply rejects absolute paths and paths containing dot-dot" {
    const allocator = std.testing.allocator;

    var env = try TestEnv.init(allocator);
    defer env.deinit();

    var store = try env.openStore();
    defer store.deinit();

    var warn: Io.Writer.Allocating = .init(allocator);
    defer warn.deinit();

    try env.createContext(&store, "alpha", "first");

    try std.testing.expectError(
        error.AbsolutePath,
        runIn(env.project, &store, allocator, std.testing.io, "alpha", "/absolute.md", &warn.writer),
    );
    try std.testing.expectError(
        error.ParentComponent,
        runIn(env.project, &store, allocator, std.testing.io, "alpha", "../escape.md", &warn.writer),
    );

    try std.testing.expectError(
        error.FileNotFound,
        env.tmp.dir.statFile(std.testing.io, "project/.contexts", .{}),
    );
}

test "apply warns and fails with ContextFileMissing when the stored file is absent" {
    const allocator = std.testing.allocator;

    var env = try TestEnv.init(allocator);
    defer env.deinit();

    var store = try env.openStore();
    defer store.deinit();

    var warn: Io.Writer.Allocating = .init(allocator);
    defer warn.deinit();

    try env.createContext(&store, "alpha", "first");

    var context = try store.read(allocator, "alpha");
    defer context.deinit(allocator);
    const stored_path = try allocator.dupe(u8, context.path);
    defer allocator.free(stored_path);
    try Dir.deleteFileAbsolute(std.testing.io, stored_path);

    try std.testing.expectError(
        error.ContextFileMissing,
        runIn(env.project, &store, allocator, std.testing.io, "alpha", "notes.md", &warn.writer),
    );

    const expected = try std.fmt.allocPrint(
        allocator,
        "warning: context 'alpha' points to a missing file: {s}\n",
        .{stored_path},
    );
    defer allocator.free(expected);
    try std.testing.expectEqualStrings(expected, warn.written());

    try std.testing.expectError(
        error.FileNotFound,
        env.project.statFile(std.testing.io, ".contexts/manifest.json", .{}),
    );
}
