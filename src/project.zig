const std = @import("std");
const builtin = @import("builtin");

const Io = std.Io;
const Dir = Io.Dir;
const File = Io.File;
const Manifest = @import("manifest.zig").Manifest;

const contexts_dir_name = ".contexts";
const contexts_prefix = ".contexts/";
const manifest_name = "manifest.json";
const manifest_max_bytes: usize = 8 * 1024 * 1024;

const manifest_mode: File.Permissions = if (builtin.os.tag == .windows)
    .default_file
else
    @fromBackingInt(@intCast(0o644));

const context_mode: File.Permissions = if (builtin.os.tag == .windows)
    .default_file
else
    @fromBackingInt(@intCast(0o600));

const Platform = enum { windows, posix };

pub const ValidationError = error{
    EmptyPath,
    AbsolutePath,
    ParentComponent,
    InvalidPath,
};

pub const NormalizeError = std.mem.Allocator.Error || ValidationError;

pub const LoadError = std.mem.Allocator.Error || File.OpenError || File.Reader.Error ||
    error{ ManifestTooLarge, InvalidManifest };

pub const OpenError = std.mem.Allocator.Error || Dir.CreateDirPathError || Dir.OpenError ||
    LoadError;

pub const SaveError = std.mem.Allocator.Error || std.Io.Writer.Error ||
    Dir.CreateFileAtomicError || File.Writer.Error || File.SyncError ||
    File.Atomic.ReplaceError;

pub const CopyError = std.mem.Allocator.Error || ValidationError || File.OpenError ||
    Dir.CreateDirPathError || Dir.CreateFileAtomicError || File.Reader.Error ||
    File.Writer.Error || File.SyncError || File.Atomic.ReplaceError;

pub const Project = struct {
    allocator: std.mem.Allocator,
    io: Io,
    dir: Dir,
    contexts: Dir,
    manifest: Manifest,
    created_contexts: bool,

    pub fn open(allocator: std.mem.Allocator, io: Io, project_dir: Dir) OpenError!Project {
        const status = try project_dir.createDirPathStatus(io, contexts_dir_name, .default_dir);
        const contexts = try project_dir.openDir(io, contexts_dir_name, .{});
        errdefer contexts.close(io);

        var project: Project = .{
            .allocator = allocator,
            .io = io,
            .dir = project_dir,
            .contexts = contexts,
            .manifest = undefined,
            .created_contexts = status == .created,
        };
        project.manifest = try loadManifest(&project);
        errdefer project.manifest.deinit();

        return project;
    }

    pub fn deinit(self: *Project) void {
        self.manifest.deinit();
        self.contexts.close(self.io);
    }

    pub fn save(self: *Project) SaveError!void {
        const data = try self.manifest.marshal(self.allocator);
        defer self.allocator.free(data);

        var atomic = try self.contexts.createFileAtomic(self.io, manifest_name, .{
            .permissions = manifest_mode,
            .make_path = false,
            .replace = true,
        });
        defer atomic.deinit(self.io);

        try atomic.file.writeStreamingAll(self.io, data);
        try atomic.file.sync(self.io);
        try atomic.replace(self.io);
    }

    pub fn copyIn(
        self: *Project,
        source_abs: []const u8,
        manifest_path: []const u8,
    ) CopyError!void {
        const rel = try contextsRelative(self.allocator, manifest_path);
        defer self.allocator.free(rel);

        if (std.fs.path.dirname(rel)) |parent| {
            try self.contexts.createDirPath(self.io, parent);
        }

        const source = try Dir.openFileAbsolute(self.io, source_abs, .{ .allow_directory = false });
        defer source.close(self.io);

        var atomic = try self.contexts.createFileAtomic(self.io, rel, .{
            .permissions = context_mode,
            .make_path = false,
            .replace = true,
        });
        defer atomic.deinit(self.io);

        var read_buffer: [4096]u8 = undefined;
        var write_buffer: [4096]u8 = undefined;
        var reader = source.reader(self.io, &read_buffer);
        reader.mode = .positional_simple;
        var writer = atomic.file.writer(self.io, &write_buffer);

        _ = reader.interface.streamRemaining(&writer.interface) catch
            return transferError(&reader, &writer);
        writer.interface.flush() catch return transferError(&reader, &writer);
        try atomic.file.sync(self.io);
        try atomic.replace(self.io);
    }
};

fn loadManifest(self: *Project) LoadError!Manifest {
    const data = self.contexts.readFileAlloc(
        self.io,
        manifest_name,
        self.allocator,
        .limited(manifest_max_bytes + 1),
    ) catch |err| switch (err) {
        error.FileNotFound => {
            var empty: Manifest = undefined;
            try empty.init(self.allocator);
            return empty;
        },
        error.StreamTooLong => return error.ManifestTooLarge,
        else => |other| return other,
    };
    defer self.allocator.free(data);

    var loaded: Manifest = undefined;
    try loaded.init(self.allocator);
    defer loaded.deinit();

    loaded.unmarshal(data) catch return error.InvalidManifest;

    var normalized: Manifest = undefined;
    try normalized.init(self.allocator);
    errdefer normalized.deinit();

    var seen: std.StringHashMap(void) = .init(self.allocator);
    defer seen.deinit();

    var entries = loaded.contexts.iterator();
    while (entries.next()) |entry| {
        const stored = normalizeStoredPath(self.allocator, entry.value_ptr.path) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidManifest,
        };
        defer self.allocator.free(stored);

        try normalized.append(entry.key_ptr.*, entry.value_ptr.version, stored);

        const kept = normalized.contexts.get(entry.key_ptr.*).?;
        const gop = try seen.getOrPut(kept.path);
        if (gop.found_existing) return error.InvalidManifest;
    }

    return normalized;
}

pub fn validateRelative(rel: []const u8) ValidationError!void {
    return validateRelativeFor(currentPlatform(), rel);
}

fn validateRelativeFor(plt: Platform, rel: []const u8) ValidationError!void {
    if (rel.len == 0) return error.EmptyPath;
    if (std.mem.indexOfScalar(u8, rel, 0) != null) return error.InvalidPath;
    if (isAbsoluteFor(plt, rel)) return error.AbsolutePath;

    var it = std.mem.tokenizeAny(u8, rel, "/\\");
    var first = true;
    while (it.next()) |component| {
        if (std.mem.eql(u8, component, "..")) return error.ParentComponent;
        if (std.mem.eql(u8, component, ".")) return error.InvalidPath;
        if (plt == .windows and first and std.mem.indexOfScalar(u8, component, ':') != null) {
            return error.InvalidPath;
        }
        first = false;
    }
}

fn isAbsoluteFor(plt: Platform, rel: []const u8) bool {
    if (rel.len == 0) return false;
    if (rel[0] == '/' or rel[0] == '\\') return true;

    if (plt == .windows) {
        if (rel.len >= 2 and std.ascii.isAlphabetic(rel[0]) and rel[1] == ':') {
            if (rel.len == 2) return true;
            if (rel[2] == '/' or rel[2] == '\\') return true;
        }
    }

    return false;
}

pub fn normalizeRelative(allocator: std.mem.Allocator, rel: []const u8) NormalizeError![]u8 {
    return normalizeRelativeFor(allocator, currentPlatform(), rel);
}

fn normalizeRelativeFor(
    allocator: std.mem.Allocator,
    plt: Platform,
    rel: []const u8,
) NormalizeError![]u8 {
    try validateRelativeFor(plt, rel);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    var it = std.mem.tokenizeAny(u8, rel, "/\\");
    var first = true;
    while (it.next()) |component| {
        if (!first) try out.append(allocator, '/');
        try out.appendSlice(allocator, component);
        first = false;
    }

    return out.toOwnedSlice(allocator);
}

pub fn manifestPath(allocator: std.mem.Allocator, rel: []const u8) NormalizeError![]u8 {
    return manifestPathFor(allocator, currentPlatform(), rel);
}

fn manifestPathFor(
    allocator: std.mem.Allocator,
    plt: Platform,
    rel: []const u8,
) NormalizeError![]u8 {
    const normalized = try normalizeRelativeFor(allocator, plt, rel);
    defer allocator.free(normalized);

    const joined = try std.fmt.allocPrint(allocator, "{s}{s}", .{ contexts_prefix, normalized });
    errdefer allocator.free(joined);

    if (!isInsideContexts(joined)) return error.InvalidPath;
    return joined;
}

fn normalizeStoredPath(allocator: std.mem.Allocator, stored: []const u8) NormalizeError![]u8 {
    const separators = try allocator.dupe(u8, stored);
    defer allocator.free(separators);
    for (separators) |*byte| {
        if (byte.* == '\\') byte.* = '/';
    }

    const rel = if (std.mem.startsWith(u8, separators, contexts_prefix))
        separators[contexts_prefix.len..]
    else
        separators;

    return manifestPathFor(allocator, currentPlatform(), rel);
}

fn isInsideContexts(path: []const u8) bool {
    if (!std.mem.startsWith(u8, path, contexts_prefix)) return false;
    const rel = path[contexts_prefix.len..];
    if (rel.len == 0) return false;

    var it = std.mem.tokenizeScalar(u8, rel, '/');
    while (it.next()) |component| {
        if (std.mem.eql(u8, component, ".")) return false;
        if (std.mem.eql(u8, component, "..")) return false;
    }
    return true;
}

fn currentPlatform() Platform {
    return if (builtin.os.tag == .windows) .windows else .posix;
}

fn contextsRelative(allocator: std.mem.Allocator, manifest_path: []const u8) NormalizeError![]u8 {
    if (!std.mem.startsWith(u8, manifest_path, contexts_prefix)) return error.InvalidPath;
    return normalizeRelative(allocator, manifest_path[contexts_prefix.len..]);
}

fn transferError(reader: *File.Reader, writer: *File.Writer) CopyError {
    if (reader.err) |err| return err;
    if (writer.err) |err| return err;
    unreachable;
}

fn writeManifestFile(dir: Dir, data: []const u8) !void {
    try Dir.createDirPath(dir, std.testing.io, contexts_dir_name);
    try dir.writeFile(std.testing.io, .{
        .sub_path = contexts_dir_name ++ "/" ++ manifest_name,
        .data = data,
    });
}

fn readManifestFile(allocator: std.mem.Allocator, dir: Dir) ![]u8 {
    return dir.readFileAlloc(
        std.testing.io,
        contexts_dir_name ++ "/" ++ manifest_name,
        allocator,
        .limited(1 << 20),
    );
}

fn expectContext(manifest: *Manifest, name: []const u8, version: u64, path: []const u8) !void {
    const context = manifest.contexts.get(name) orelse return error.MissingContext;
    try std.testing.expectEqualStrings(name, context.name);
    try std.testing.expectEqual(version, context.version);
    try std.testing.expectEqualStrings(path, context.path);
}

test "missing manifest yields an empty manifest" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var project = try Project.open(allocator, io, tmp.dir);
    defer project.deinit();

    try std.testing.expectEqual(@as(usize, 0), project.manifest.contexts.count());
    try std.testing.expect(project.created_contexts);
    _ = try tmp.dir.statFile(io, contexts_dir_name, .{});
}

test "existing contexts directory without a manifest keeps the created flag clear" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try Dir.createDirPath(tmp.dir, io, contexts_dir_name);

    var project = try Project.open(allocator, io, tmp.dir);
    defer project.deinit();

    try std.testing.expectEqual(@as(usize, 0), project.manifest.contexts.count());
    try std.testing.expect(!project.created_contexts);
}

test "broken json returns InvalidManifest and does not overwrite the file" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeManifestFile(tmp.dir, "{");

    try std.testing.expectError(error.InvalidManifest, Project.open(allocator, io, tmp.dir));

    const data = try readManifestFile(allocator, tmp.dir);
    defer allocator.free(data);
    try std.testing.expectEqualStrings("{", data);
}

test "a manifest larger than the limit is rejected" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const oversized = try allocator.alloc(u8, manifest_max_bytes + 1);
    defer allocator.free(oversized);
    @memset(oversized, ' ');

    try writeManifestFile(tmp.dir, oversized);

    try std.testing.expectError(error.ManifestTooLarge, Project.open(allocator, io, tmp.dir));
}

test "validateRelative rejects empty, absolute, dot, dot-dot, NUL, and Windows drive prefixes" {
    try std.testing.expectError(error.EmptyPath, validateRelative(""));
    try std.testing.expectError(error.AbsolutePath, validateRelative("/absolute"));
    try std.testing.expectError(error.InvalidPath, validateRelative("."));
    try std.testing.expectError(error.InvalidPath, validateRelative("a/./b"));
    try std.testing.expectError(error.ParentComponent, validateRelative(".."));
    try std.testing.expectError(error.ParentComponent, validateRelative("a/../b"));
    try std.testing.expectError(error.InvalidPath, validateRelative("a\x00b"));

    try std.testing.expectError(error.AbsolutePath, validateRelativeFor(.windows, "C:/dir/a.md"));
    try std.testing.expectError(error.AbsolutePath, validateRelativeFor(.windows, "C:\\dir\\a.md"));
    try std.testing.expectError(error.InvalidPath, validateRelativeFor(.windows, "C:relative.md"));
    try std.testing.expectError(error.AbsolutePath, validateRelativeFor(.windows, "\\\\server\\share"));

    try validateRelativeFor(.posix, "C:relative.md");
}

test "validateRelative normalizes backslashes on all platforms" {
    const allocator = std.testing.allocator;

    try validateRelativeFor(.posix, "notes\\a.md");
    try validateRelativeFor(.windows, "notes\\a.md");
    try std.testing.expectError(error.ParentComponent, validateRelativeFor(.posix, "a\\..\\b"));

    const posix = try normalizeRelativeFor(allocator, .posix, "notes\\sub\\a.md");
    defer allocator.free(posix);
    try std.testing.expectEqualStrings("notes/sub/a.md", posix);

    const windows = try normalizeRelativeFor(allocator, .windows, "notes\\sub\\a.md");
    defer allocator.free(windows);
    try std.testing.expectEqualStrings("notes/sub/a.md", windows);

    const stored = try manifestPath(allocator, "notes\\a.md");
    defer allocator.free(stored);
    try std.testing.expectEqualStrings(".contexts/notes/a.md", stored);
}

test "duplicate paths in a manifest are InvalidManifest" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeManifestFile(tmp.dir,
        \\{
        \\  "one": {"version": 1, "path": ".contexts/same.md"},
        \\  "two": {"version": 2, "path": ".contexts\\same.md"}
        \\}
    );

    try std.testing.expectError(error.InvalidManifest, Project.open(allocator, io, tmp.dir));
}

test "load validates and normalizes stored paths" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeManifestFile(tmp.dir,
        \\{
        \\  "one": {"version": 1, "path": ".contexts\\sub\\a.md"},
        \\  "two": {"version": 2, "path": "b.md"}
        \\}
    );

    var project = try Project.open(allocator, io, tmp.dir);
    defer project.deinit();

    try expectContext(&project.manifest, "one", 1, ".contexts/sub/a.md");
    try expectContext(&project.manifest, "two", 2, ".contexts/b.md");
}

test "load rejects a manifest path that escapes contexts" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeManifestFile(tmp.dir,
        \\{"one": {"version": 1, "path": ".contexts/../escape.md"}}
    );

    try std.testing.expectError(error.InvalidManifest, Project.open(allocator, io, tmp.dir));
}

test "manifest save round-trips and leaves no temporary files" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    {
        var project = try Project.open(allocator, io, tmp.dir);
        defer project.deinit();

        try project.manifest.append("beta", 2, ".contexts/b.md");
        try project.manifest.append("alpha", 1, ".contexts/a.md");
        try project.save();
    }

    {
        var project = try Project.open(allocator, io, tmp.dir);
        defer project.deinit();

        try std.testing.expectEqual(@as(usize, 2), project.manifest.contexts.count());
        try expectContext(&project.manifest, "alpha", 1, ".contexts/a.md");
        try expectContext(&project.manifest, "beta", 2, ".contexts/b.md");
    }

    var contexts = try tmp.dir.openDir(io, contexts_dir_name, .{ .iterate = true });
    defer contexts.close(io);

    var iterator = contexts.iterate();
    var count: usize = 0;
    while (try iterator.next(io)) |entry| {
        count += 1;
        try std.testing.expectEqualStrings(manifest_name, entry.name);
    }
    try std.testing.expectEqual(@as(usize, 1), count);
}

test "manifest marshal sorts names and uses two-space indentation" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var project = try Project.open(allocator, io, tmp.dir);
    defer project.deinit();

    try project.manifest.append("zeta", 3, ".contexts/z.md");
    try project.manifest.append("alpha", 1, ".contexts/a.md");
    try project.manifest.append("beta", 2, ".contexts/b.md");
    try project.save();

    const data = try readManifestFile(allocator, tmp.dir);
    defer allocator.free(data);

    try std.testing.expectEqualStrings(
        \\{
        \\  "alpha": {
        \\    "version": 1,
        \\    "path": ".contexts/a.md"
        \\  },
        \\  "beta": {
        \\    "version": 2,
        \\    "path": ".contexts/b.md"
        \\  },
        \\  "zeta": {
        \\    "version": 3,
        \\    "path": ".contexts/z.md"
        \\  }
        \\}
    , data);
}

fn tmpAbsolutePath(allocator: std.mem.Allocator, dir: Dir) ![]u8 {
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const size = try dir.realPath(std.testing.io, &buffer);
    return allocator.dupe(u8, buffer[0..size]);
}

test "copyIn creates nested directories with private permissions and replaces contents" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const base = try tmpAbsolutePath(allocator, tmp.dir);
    defer allocator.free(base);

    const source = try std.fs.path.join(allocator, &.{ base, "source.txt" });
    defer allocator.free(source);
    try Dir.writeFile(Dir.cwd(), io, .{ .sub_path = source, .data = "first" });

    var project = try Project.open(allocator, io, tmp.dir);
    defer project.deinit();

    try project.copyIn(source, ".contexts/notes/a.md");

    const data = try tmp.dir.readFileAlloc(io, ".contexts/notes/a.md", allocator, .limited(1 << 20));
    defer allocator.free(data);
    try std.testing.expectEqualStrings("first", data);

    const stat = try tmp.dir.statFile(io, ".contexts/notes/a.md", .{});
    if (builtin.os.tag != .windows) {
        const mask: std.posix.mode_t = 0o777;
        try std.testing.expectEqual(
            @backingInt(context_mode) & mask,
            @backingInt(stat.permissions) & mask,
        );
    }

    try Dir.writeFile(Dir.cwd(), io, .{ .sub_path = source, .data = "second" });
    try project.copyIn(source, ".contexts/notes/a.md");

    const replaced = try tmp.dir.readFileAlloc(io, ".contexts/notes/a.md", allocator, .limited(1 << 20));
    defer allocator.free(replaced);
    try std.testing.expectEqualStrings("second", replaced);
}

test "copyIn rejects manifest paths outside contexts" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const base = try tmpAbsolutePath(allocator, tmp.dir);
    defer allocator.free(base);

    const source = try std.fs.path.join(allocator, &.{ base, "source.txt" });
    defer allocator.free(source);
    try Dir.writeFile(Dir.cwd(), io, .{ .sub_path = source, .data = "data" });

    var project = try Project.open(allocator, io, tmp.dir);
    defer project.deinit();

    try std.testing.expectError(error.InvalidPath, project.copyIn(source, "a.md"));
    try std.testing.expectError(error.EmptyPath, project.copyIn(source, ".contexts/"));
    try std.testing.expectError(error.ParentComponent, project.copyIn(source, ".contexts/../escape.md"));
    try std.testing.expectError(error.AbsolutePath, project.copyIn(source, ".contexts//absolute.md"));

    const missing = try std.fs.path.join(allocator, &.{ base, "missing.txt" });
    defer allocator.free(missing);
    try std.testing.expectError(error.FileNotFound, project.copyIn(missing, ".contexts/a.md"));
}
