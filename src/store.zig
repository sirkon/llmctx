const std = @import("std");
const builtin = @import("builtin");

const Io = std.Io;
const File = Io.File;
const Dir = Io.Dir;
const log_module = @import("log.zig");
const Log = log_module.Log;

const Environ = std.process.Environ;

pub const LLMContext = log_module.LLMContext;

pub const RootError = std.mem.Allocator.Error || error{CacheDirUnavailable};

pub const OpenError = std.mem.Allocator.Error || Dir.CreateDirPathError || Log.InitError ||
    error{RootNotAbsolute};

pub const OpenReadOnlyError = std.mem.Allocator.Error || Log.OpenReadOnlyError ||
    error{RootNotAbsolute};

pub const CopyError = std.mem.Allocator.Error || File.OpenError || Dir.CreateFileAtomicError ||
    File.Reader.Error || File.Writer.Error || File.SyncError || File.Atomic.ReplaceError ||
    File.Atomic.LinkError || error{ StoreFileConflict, InvalidFileName };

pub const CreateError = CopyError || Log.CreateError;

pub const UpdateError = CopyError || Log.UpdateError;

pub const DeleteError = std.mem.Allocator.Error || Log.HistoryError || Log.DeleteError ||
    Dir.DeleteFileError;

pub const RenameError = std.mem.Allocator.Error || Log.HistoryError || Log.RenameError ||
    Dir.DeleteFileError;

pub const RedescrError = std.mem.Allocator.Error || Log.RedescrError;

pub const PathError = std.mem.Allocator.Error || error{ PathEscapesRoot, RootNotAbsolute };

const base_max_bytes = 64;
const fallback_base = "context";
const copy_attempts = 1024;

const dir_mode: File.Permissions = if (builtin.os.tag == .windows) .default_dir else @fromBackingInt(@intCast(0o700));
const file_mode: File.Permissions = if (builtin.os.tag == .windows) .default_file else @fromBackingInt(@intCast(0o600));

const Platform = enum { windows, macos, posix };

const CacheDirs = struct {
    xdg_cache_home: ?[]const u8 = null,
    home: ?[]const u8 = null,
    local_app_data: ?[]const u8 = null,
};

pub const Store = struct {
    allocator: std.mem.Allocator,
    io: Io,
    root: []u8,
    log: Log,
    test_nanos: ?u64 = null,

    pub fn open(allocator: std.mem.Allocator, io: Io, root: []const u8) OpenError!Store {
        if (!std.fs.path.isAbsolute(root)) return error.RootNotAbsolute;

        const normalized = try std.fs.path.resolveAlloc(allocator, &.{root});
        errdefer allocator.free(normalized);

        _ = try Dir.createDirPathStatus(Dir.cwd(), io, normalized, dir_mode);

        const log_path = try std.fs.path.join(allocator, &.{ normalized, "ops.log" });
        defer allocator.free(log_path);

        var store: Store = .{
            .allocator = allocator,
            .io = io,
            .root = normalized,
            .log = undefined,
        };
        try store.log.init(allocator, io, log_path);
        errdefer store.log.deinit();

        store.log.file.setPermissions(io, file_mode) catch {};

        return store;
    }

    pub fn openReadOnly(
        allocator: std.mem.Allocator,
        io: Io,
        root: []const u8,
    ) OpenReadOnlyError!Store {
        if (!std.fs.path.isAbsolute(root)) return error.RootNotAbsolute;

        const normalized = try std.fs.path.resolveAlloc(allocator, &.{root});
        errdefer allocator.free(normalized);

        const log_path = try std.fs.path.join(allocator, &.{ normalized, "ops.log" });
        defer allocator.free(log_path);

        var store: Store = .{
            .allocator = allocator,
            .io = io,
            .root = normalized,
            .log = undefined,
        };
        try store.log.openReadOnly(allocator, io, log_path);

        return store;
    }

    pub fn deinit(self: *Store) void {
        self.log.deinit();
        self.allocator.free(self.root);
    }

    pub fn create(
        self: *Store,
        name: []const u8,
        descr: []const u8,
        source: []const u8,
    ) CreateError!void {
        try self.requireMissing(name);

        const copy = try self.copyIntoStore(source);
        defer self.allocator.free(copy);

        self.log.create(copy, name, descr) catch |err| {
            Dir.deleteFileAbsolute(self.io, copy) catch {};
            return err;
        };
    }

    pub fn update(self: *Store, name: []const u8, source: []const u8) UpdateError!void {
        try self.requireExisting(name);

        const copy = try self.copyIntoStore(source);
        defer self.allocator.free(copy);

        self.log.update(copy, name) catch |err| {
            Dir.deleteFileAbsolute(self.io, copy) catch {};
            return err;
        };
    }

    pub fn delete(self: *Store, name: []const u8, warn: *Io.Writer) DeleteError!void {
        const versions = try self.history(self.allocator, name);
        defer log_module.freeList(self.allocator, versions);

        try self.log.delete(name);

        try self.removeHistoryFiles(versions, null, warn);
    }

    pub fn rename(
        self: *Store,
        name: []const u8,
        new_name: []const u8,
        warn: *Io.Writer,
    ) RenameError!void {
        const versions = try self.history(self.allocator, name);
        defer log_module.freeList(self.allocator, versions);
        if (versions.len == 0) return error.NotFound;

        if (std.mem.eql(u8, new_name, name)) return;

        try self.log.rename(name, new_name);

        const kept = versions.len - 1;
        try self.removeHistoryFiles(versions, kept, warn);
        self.warnMissingKeptFile(new_name, versions[kept].path, warn);
    }

    pub fn redescr(self: *Store, name: []const u8, descr: []const u8) RedescrError!void {
        return self.log.redescr(name, descr);
    }

    fn removeHistoryFiles(
        self: *Store,
        versions: []const LLMContext,
        keep: ?usize,
        warn: *Io.Writer,
    ) std.mem.Allocator.Error!void {
        var index = versions.len;
        while (index > 0) {
            index -= 1;
            if (!shouldRemove(versions, keep, index)) continue;
            try self.removeVersionFile(versions[index].path, warn);
        }
    }

    fn removeVersionFile(
        self: *Store,
        stored: []const u8,
        warn: *Io.Writer,
    ) std.mem.Allocator.Error!void {
        const path = self.absolutePath(self.allocator, stored) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                warnRemoveFailure(warn, stored, err);
                return;
            },
        };
        defer self.allocator.free(path);

        Dir.deleteFileAbsolute(self.io, path) catch |err| switch (err) {
            error.FileNotFound => {},
            else => warnRemoveFailure(warn, path, err),
        };
    }

    fn warnMissingKeptFile(
        self: *Store,
        new_name: []const u8,
        stored: []const u8,
        warn: *Io.Writer,
    ) void {
        const path = self.absolutePath(self.allocator, stored) catch |err| switch (err) {
            error.OutOfMemory => return,
            else => {
                warnMissingFile(warn, new_name, stored);
                return;
            },
        };
        defer self.allocator.free(path);

        _ = Dir.statFile(Dir.cwd(), self.io, path, .{}) catch |err| switch (err) {
            error.FileNotFound => warnMissingFile(warn, new_name, stored),
            else => {},
        };
    }

    fn requireMissing(self: *Store, name: []const u8) CreateError!void {
        if (self.read(self.allocator, name)) |context| {
            var existing = context;
            existing.deinit(self.allocator);
            return error.NameExists;
        } else |err| switch (err) {
            error.NotFound => {},
            else => |other| return other,
        }
    }

    fn requireExisting(self: *Store, name: []const u8) UpdateError!void {
        if (self.read(self.allocator, name)) |context| {
            var existing = context;
            existing.deinit(self.allocator);
        } else |err| switch (err) {
            error.NotFound => return error.NotFound,
            else => |other| return other,
        }
    }

    fn copyIntoStore(self: *Store, source: []const u8) CopyError![]u8 {
        const base = try sanitizedBase(self.allocator, source);
        defer self.allocator.free(base);

        const root_dir = try Dir.openDirAbsolute(self.io, self.root, .{});
        defer root_dir.close(self.io);

        var nanos = self.timestampNanos();
        var attempt: usize = 0;
        while (attempt < copy_attempts) : (attempt += 1) {
            const name = try std.fmt.allocPrint(self.allocator, "{s}.{d}", .{ base, nanos });
            defer self.allocator.free(name);

            const dest = try std.fs.path.join(self.allocator, &.{ self.root, name });
            errdefer self.allocator.free(dest);

            const source_file = try Dir.cwd().openFile(self.io, source, .{ .allow_directory = false });
            defer source_file.close(self.io);

            var atomic = try root_dir.createFileAtomic(self.io, name, .{
                .permissions = file_mode,
                .make_path = false,
                .replace = false,
            });
            defer atomic.deinit(self.io);

            var read_buffer: [4096]u8 = undefined;
            var write_buffer: [4096]u8 = undefined;
            var reader = source_file.reader(self.io, &read_buffer);
            reader.mode = .positional_simple;
            var writer = atomic.file.writer(self.io, &write_buffer);

            _ = reader.interface.streamRemaining(&writer.interface) catch
                return transferError(&reader, &writer);
            writer.interface.flush() catch return transferError(&reader, &writer);
            try atomic.file.sync(self.io);

            atomic.link(self.io) catch |err| switch (err) {
                error.PathAlreadyExists => {
                    self.allocator.free(dest);
                    nanos +%= 1;
                    continue;
                },
                else => |other| return other,
            };

            return dest;
        }

        return error.StoreFileConflict;
    }

    fn transferError(reader: *File.Reader, writer: *File.Writer) CopyError {
        if (reader.err) |err| return err;
        if (writer.err) |err| return err;
        unreachable;
    }

    fn timestampNanos(self: *Store) u64 {
        if (self.test_nanos) |value| return value;
        const now = Io.Clock.real.now(self.io).toNanoseconds();
        if (now <= 0) return 0;
        return @intCast(now);
    }

    pub fn read(self: *Store, allocator: std.mem.Allocator, name: []const u8) Log.ReadError!LLMContext {
        return self.log.read(allocator, name);
    }

    pub fn list(self: *Store, allocator: std.mem.Allocator, prefix: []const u8) Log.ListError![]LLMContext {
        return self.log.list(allocator, prefix);
    }

    pub fn history(
        self: *Store,
        allocator: std.mem.Allocator,
        name: []const u8,
    ) Log.HistoryError![]LLMContext {
        return self.log.history(allocator, name);
    }

    pub fn absolutePath(
        self: *Store,
        allocator: std.mem.Allocator,
        stored: []const u8,
    ) PathError![]u8 {
        const resolved = if (std.fs.path.isAbsolute(stored))
            try std.fs.path.resolveAlloc(allocator, &.{stored})
        else
            try std.fs.path.resolveAlloc(allocator, &.{ self.root, stored });
        errdefer allocator.free(resolved);

        if (!std.fs.path.isAbsolute(self.root)) return error.RootNotAbsolute;
        if (resolved.len <= self.root.len) return error.PathEscapesRoot;
        if (!std.mem.startsWith(u8, resolved, self.root)) return error.PathEscapesRoot;
        if (!std.fs.path.isSep(resolved[self.root.len])) return error.PathEscapesRoot;

        return resolved;
    }
};

fn sanitizedBase(allocator: std.mem.Allocator, source: []const u8) std.mem.Allocator.Error![]u8 {
    const raw = std.fs.path.basename(source);
    const length = @min(raw.len, base_max_bytes);
    const base = try allocator.alloc(u8, length);
    for (raw[0..length], 0..) |byte, index| {
        base[index] = switch (byte) {
            'A'...'Z', 'a'...'z', '0'...'9', '.', '_', '-' => byte,
            else => '_',
        };
    }

    if (base.len == 0 or std.mem.eql(u8, base, ".") or std.mem.eql(u8, base, "..")) {
        allocator.free(base);
        return allocator.dupe(u8, fallback_base);
    }
    return base;
}

fn shouldRemove(versions: []const LLMContext, keep: ?usize, index: usize) bool {
    if (keep) |kept| {
        if (index == kept) return false;
        if (std.mem.eql(u8, versions[index].path, versions[kept].path)) return false;
    }
    for (versions[0..index]) |earlier| {
        if (std.mem.eql(u8, earlier.path, versions[index].path)) return false;
    }
    return true;
}

fn warnRemoveFailure(warn: *Io.Writer, path: []const u8, err: anyerror) void {
    warn.print("warning: cannot remove {s}: {s}\n", .{ path, @errorName(err) }) catch {};
}

fn warnMissingFile(warn: *Io.Writer, name: []const u8, path: []const u8) void {
    warn.print("warning: context '{s}' points to a missing file: {s}\n", .{ name, path }) catch {};
}

pub fn defaultRoot(allocator: std.mem.Allocator, environ: Environ) RootError![]u8 {
    const xdg = try envValue(allocator, environ, "XDG_CACHE_HOME");
    defer if (xdg) |value| allocator.free(value);
    const home = try envValue(allocator, environ, "HOME");
    defer if (home) |value| allocator.free(value);
    const local_app_data = try envValue(allocator, environ, "LOCALAPPDATA");
    defer if (local_app_data) |value| allocator.free(value);

    const cache = try selectCacheDir(allocator, platform(), .{
        .xdg_cache_home = xdg,
        .home = home,
        .local_app_data = local_app_data,
    });
    defer allocator.free(cache);

    return std.fs.path.join(allocator, &.{ cache, "llmctx" });
}

fn platform() Platform {
    return switch (builtin.os.tag) {
        .windows => .windows,
        .macos => .macos,
        else => .posix,
    };
}

fn selectCacheDir(allocator: std.mem.Allocator, plt: Platform, dirs: CacheDirs) RootError![]u8 {
    switch (plt) {
        .windows => {
            const base = nonEmpty(dirs.local_app_data) orelse return error.CacheDirUnavailable;
            return allocator.dupe(u8, base);
        },
        .macos, .posix => {
            if (nonEmpty(dirs.xdg_cache_home)) |xdg| {
                if (std.fs.path.isAbsolute(xdg)) return allocator.dupe(u8, xdg);
            }
            const home = nonEmpty(dirs.home) orelse return error.CacheDirUnavailable;
            const leaf = if (plt == .macos) "Library/Caches" else ".cache";
            return std.fs.path.join(allocator, &.{ home, leaf });
        },
    }
}

fn nonEmpty(value: ?[]const u8) ?[]const u8 {
    const slice = value orelse return null;
    return if (slice.len == 0) null else slice;
}

fn envValue(
    allocator: std.mem.Allocator,
    environ: Environ,
    key: []const u8,
) std.mem.Allocator.Error!?[]u8 {
    return Environ.getAlloc(environ, allocator, key) catch |err| switch (err) {
        error.EnvironmentVariableMissing => null,
        error.InvalidWtf8 => null,
        error.OutOfMemory => return error.OutOfMemory,
    };
}

const TestStore = struct {
    tmp: std.testing.TmpDir,
    base: []u8,
    root: []u8,
    allocator: std.mem.Allocator,

    fn init(allocator: std.mem.Allocator) !TestStore {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        const size = try tmp.dir.realPath(std.testing.io, &buffer);
        const base = try allocator.dupe(u8, buffer[0..size]);
        errdefer allocator.free(base);
        const root = try std.fs.path.join(allocator, &.{ base, "store" });
        return .{ .tmp = tmp, .base = base, .root = root, .allocator = allocator };
    }

    fn deinit(self: *TestStore) void {
        self.allocator.free(self.root);
        self.allocator.free(self.base);
        self.tmp.cleanup();
    }

    fn open(self: *TestStore) !Store {
        return Store.open(self.allocator, std.testing.io, self.root);
    }

    fn writeSource(self: *TestStore, name: []const u8, contents: []const u8) ![]u8 {
        const path = try std.fs.path.join(self.allocator, &.{ self.base, name });
        errdefer self.allocator.free(path);
        try Dir.writeFile(Dir.cwd(), std.testing.io, .{ .sub_path = path, .data = contents });
        return path;
    }

    fn readSource(self: *TestStore, name: []const u8) ![]u8 {
        const path = try std.fs.path.join(self.allocator, &.{ self.root, name });
        defer self.allocator.free(path);
        return Dir.readFileAlloc(Dir.cwd(), std.testing.io, path, self.allocator, .limited(1 << 20));
    }

    fn sourceExists(self: *TestStore, name: []const u8) !bool {
        const path = try std.fs.path.join(self.allocator, &.{ self.root, name });
        defer self.allocator.free(path);
        _ = Dir.statFile(Dir.cwd(), std.testing.io, path, .{}) catch |err| switch (err) {
            error.FileNotFound => return false,
            else => |other| return other,
        };
        return true;
    }

    fn countFiles(self: *TestStore) !usize {
        const dir = try Dir.openDirAbsolute(std.testing.io, self.root, .{ .iterate = true });
        defer dir.close(std.testing.io);

        var iterator = dir.iterate();
        var count: usize = 0;
        while (try iterator.next(std.testing.io)) |entry| {
            if (entry.kind == .file) count += 1;
        }
        return count;
    }

    fn expectFiles(self: *TestStore, expected: usize) !void {
        try std.testing.expectEqual(expected, try self.countFiles());
    }
};

fn testEnviron(comptime entries: []const [*:0]const u8) Environ {
    if (comptime builtin.os.tag == .windows) return Environ.empty;
    const Storage = struct {
        var terminated: [entries.len:null]?[*:0]const u8 = init: {
            var value: [entries.len:null]?[*:0]const u8 = undefined;
            for (entries, 0..) |entry, index| value[index] = entry;
            break :init value;
        };
    };
    return .{ .block = .{ .slice = &Storage.terminated } };
}

fn modeBits(permissions: File.Permissions) u32 {
    return @as(u32, @intCast(@backingInt(permissions))) & 0o777;
}

fn expectRoot(expected: []const u8, environ: Environ) !void {
    const root = try defaultRoot(std.testing.allocator, environ);
    defer std.testing.allocator.free(root);
    try std.testing.expectEqualStrings(expected, root);
}

test "defaultRoot prefers an absolute XDG_CACHE_HOME" {
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest;
    try expectRoot("/var/cache/llmctx", testEnviron(&.{
        "XDG_CACHE_HOME=/var/cache",
        "HOME=/home/user",
    }));
}

test "defaultRoot ignores empty and relative XDG_CACHE_HOME" {
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest;

    const fallback: []const u8 = if (builtin.os.tag == .macos)
        "/home/user/Library/Caches/llmctx"
    else
        "/home/user/.cache/llmctx";

    try expectRoot(fallback, testEnviron(&.{
        "XDG_CACHE_HOME=",
        "HOME=/home/user",
    }));
    try expectRoot(fallback, testEnviron(&.{
        "XDG_CACHE_HOME=relative/cache",
        "HOME=/home/user",
    }));
}

test "defaultRoot falls back to HOME/.cache" {
    if (comptime builtin.os.tag == .windows or builtin.os.tag == .macos) return error.SkipZigTest;
    try expectRoot("/home/user/.cache/llmctx", testEnviron(&.{
        "HOME=/home/user",
    }));
}

test "defaultRoot returns CacheDirUnavailable without the required variables" {
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest;
    try std.testing.expectError(error.CacheDirUnavailable, defaultRoot(std.testing.allocator, testEnviron(&.{})));
    try std.testing.expectError(error.CacheDirUnavailable, defaultRoot(std.testing.allocator, testEnviron(&.{
        "XDG_CACHE_HOME=relative/cache",
    })));
}

test "cache dir selection respects platform precedence" {
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;

    const windows = try selectCacheDir(allocator, .windows, .{
        .local_app_data = "C:/Users/me/AppData/Local",
        .xdg_cache_home = "/xdg",
        .home = "/home/me",
    });
    defer allocator.free(windows);
    try std.testing.expectEqualStrings("C:/Users/me/AppData/Local", windows);

    try std.testing.expectError(error.CacheDirUnavailable, selectCacheDir(allocator, .windows, .{
        .xdg_cache_home = "/xdg",
        .home = "/home/me",
    }));

    const macos = try selectCacheDir(allocator, .macos, .{ .xdg_cache_home = "/xdg", .home = "/home/me" });
    defer allocator.free(macos);
    try std.testing.expectEqualStrings("/xdg", macos);

    const macos_home = try selectCacheDir(allocator, .macos, .{ .home = "/home/me" });
    defer allocator.free(macos_home);
    try std.testing.expectEqualStrings("/home/me/Library/Caches", macos_home);
}

test "open rejects a relative root" {
    try std.testing.expectError(
        error.RootNotAbsolute,
        Store.open(std.testing.allocator, std.testing.io, "relative/store"),
    );
}

test "open creates the root with mode 0700" {
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;

    var test_store = try TestStore.init(allocator);
    defer test_store.deinit();

    var store = try test_store.open();
    defer store.deinit();

    const stat = try Dir.statFile(Dir.cwd(), std.testing.io, store.root, .{});
    try std.testing.expectEqual(File.Kind.directory, stat.kind);
    try std.testing.expectEqual(@as(u32, 0o700), modeBits(stat.permissions));
}

test "open sets ops.log to 0600" {
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;

    var test_store = try TestStore.init(allocator);
    defer test_store.deinit();

    var store = try test_store.open();
    defer store.deinit();

    const stat = try Dir.statFile(Dir.cwd(), std.testing.io, store.log.path, .{});
    try std.testing.expectEqual(File.Kind.file, stat.kind);
    try std.testing.expectEqual(@as(u32, 0o600), modeBits(stat.permissions));
}

test "open maps a locked log to Locked" {
    const allocator = std.testing.allocator;

    var test_store = try TestStore.init(allocator);
    defer test_store.deinit();

    var first = try test_store.open();
    defer first.deinit();

    if (Store.open(allocator, std.testing.io, test_store.root)) |second| {
        var store = second;
        store.deinit();
        return error.SkipZigTest;
    } else |err| {
        try std.testing.expectEqual(error.Locked, err);
    }
}

test "absolutePath joins relative paths to the root" {
    const allocator = std.testing.allocator;

    var test_store = try TestStore.init(allocator);
    defer test_store.deinit();

    var store = try test_store.open();
    defer store.deinit();

    const path = try store.absolutePath(allocator, "MAILBOX.md.1");
    defer allocator.free(path);

    const expected = try std.fs.path.join(allocator, &.{ store.root, "MAILBOX.md.1" });
    defer allocator.free(expected);

    try std.testing.expectEqualStrings(expected, path);
    try std.testing.expect(std.fs.path.isAbsolute(path));
}

test "absolutePath accepts normalized paths inside the root" {
    const allocator = std.testing.allocator;

    var test_store = try TestStore.init(allocator);
    defer test_store.deinit();

    var store = try test_store.open();
    defer store.deinit();

    const input = try std.fs.path.join(allocator, &.{ store.root, ".", "nested", "..", "file" });
    defer allocator.free(input);

    const path = try store.absolutePath(allocator, input);
    defer allocator.free(path);

    const expected = try std.fs.path.join(allocator, &.{ store.root, "file" });
    defer allocator.free(expected);

    try std.testing.expectEqualStrings(expected, path);
}

test "absolutePath rejects escapes and sibling prefixes" {
    const allocator = std.testing.allocator;

    var test_store = try TestStore.init(allocator);
    defer test_store.deinit();

    var store = try test_store.open();
    defer store.deinit();

    try std.testing.expectError(error.PathEscapesRoot, store.absolutePath(allocator, "../outside"));
    try std.testing.expectError(error.PathEscapesRoot, store.absolutePath(allocator, "nested/../../outside"));
    try std.testing.expectError(error.PathEscapesRoot, store.absolutePath(allocator, store.root));
    try std.testing.expectError(error.PathEscapesRoot, store.absolutePath(allocator, "/outside/file"));

    const sibling = try std.fmt.allocPrint(allocator, "{s}2/file", .{store.root});
    defer allocator.free(sibling);
    try std.testing.expectError(error.PathEscapesRoot, store.absolutePath(allocator, sibling));
}

test "read, list and history pass through to the log" {
    const allocator = std.testing.allocator;

    var test_store = try TestStore.init(allocator);
    defer test_store.deinit();

    var store = try test_store.open();
    defer store.deinit();

    const path = try store.absolutePath(allocator, "alpha.1");
    defer allocator.free(path);

    try store.log.create(path, "alpha", "first");

    var context = try store.read(allocator, "alpha");
    defer context.deinit(allocator);
    try std.testing.expectEqualStrings("alpha", context.name);
    try std.testing.expectEqualStrings("first", context.descr);
    try std.testing.expectEqualStrings(path, context.path);
    try std.testing.expectEqual(@as(u64, 1), context.version);

    const listed = try store.list(allocator, "");
    defer log_module.freeList(allocator, listed);
    try std.testing.expectEqual(@as(usize, 1), listed.len);

    const versions = try store.history(allocator, "alpha");
    defer log_module.freeList(allocator, versions);
    try std.testing.expectEqual(@as(usize, 1), versions.len);

    try std.testing.expectError(error.NotFound, store.read(allocator, "missing"));
    try std.testing.expectError(error.NotFound, store.history(allocator, "missing"));
}
test "create stores a file as <base>.<digits>" {
    const allocator = std.testing.allocator;

    var test_store = try TestStore.init(allocator);
    defer test_store.deinit();

    var store = try test_store.open();
    defer store.deinit();
    store.test_nanos = 1234;

    const source = try test_store.writeSource("MAILBOX.md", "hello world");
    defer allocator.free(source);

    try store.create("alpha", "first", source);

    var context = try store.read(allocator, "alpha");
    defer context.deinit(allocator);
    try std.testing.expectEqualStrings("alpha", context.name);
    try std.testing.expectEqualStrings("first", context.descr);
    try std.testing.expectEqual(@as(u64, 1), context.version);
    try std.testing.expect(std.fs.path.isAbsolute(context.path));
    try std.testing.expect(std.mem.startsWith(u8, context.path, store.root));
    try std.testing.expectEqualStrings("MAILBOX.md.1234", std.fs.path.basename(context.path));

    const contents = try test_store.readSource("MAILBOX.md.1234");
    defer allocator.free(contents);
    try std.testing.expectEqualStrings("hello world", contents);
}

test "create stores the copy with mode 0600" {
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;

    var test_store = try TestStore.init(allocator);
    defer test_store.deinit();

    var store = try test_store.open();
    defer store.deinit();
    store.test_nanos = 5;

    const source = try test_store.writeSource("notes.txt", "data");
    defer allocator.free(source);

    try store.create("alpha", "", source);

    const path = try std.fs.path.join(allocator, &.{ store.root, "notes.txt.5" });
    defer allocator.free(path);
    const stat = try Dir.statFile(Dir.cwd(), std.testing.io, path, .{});
    try std.testing.expectEqual(@as(u32, 0o600), modeBits(stat.permissions));
}

test "create sanitizes unsafe bytes and maps an empty basename to context" {
    const allocator = std.testing.allocator;

    var test_store = try TestStore.init(allocator);
    defer test_store.deinit();

    var store = try test_store.open();
    defer store.deinit();
    store.test_nanos = 7;

    const source = try test_store.writeSource("we ird@name!.txt", "x");
    defer allocator.free(source);

    try store.create("unsafe", "", source);

    var context = try store.read(allocator, "unsafe");
    defer context.deinit(allocator);
    try std.testing.expectEqualStrings("we_ird_name_.txt.7", std.fs.path.basename(context.path));

    for ([_][]const u8{ "", ".", ".." }) |source_name| {
        const base = try sanitizedBase(allocator, source_name);
        defer allocator.free(base);
        try std.testing.expectEqualStrings(fallback_base, base);
    }
}

test "sanitizedBase caps the base at 64 bytes" {
    const allocator = std.testing.allocator;

    var long: [base_max_bytes + 10]u8 = undefined;
    @memset(&long, 'a');
    const base = try sanitizedBase(allocator, &long);
    defer allocator.free(base);

    try std.testing.expectEqual(@as(usize, base_max_bytes), base.len);
    try std.testing.expectEqualSlices(u8, long[0..base_max_bytes], base);
}

test "two creates with the same source in the same nanosecond get different files" {
    const allocator = std.testing.allocator;

    var test_store = try TestStore.init(allocator);
    defer test_store.deinit();

    var store = try test_store.open();
    defer store.deinit();
    store.test_nanos = 42;

    const source = try test_store.writeSource("notes.txt", "same");
    defer allocator.free(source);

    try store.create("one", "", source);
    try store.create("two", "", source);

    var first = try store.read(allocator, "one");
    defer first.deinit(allocator);
    var second = try store.read(allocator, "two");
    defer second.deinit(allocator);

    try std.testing.expectEqualStrings("notes.txt.42", std.fs.path.basename(first.path));
    try std.testing.expectEqualStrings("notes.txt.43", std.fs.path.basename(second.path));
    try test_store.expectFiles(3);
}

test "update creates a second file with version 2 and history returns both paths" {
    const allocator = std.testing.allocator;

    var test_store = try TestStore.init(allocator);
    defer test_store.deinit();

    var store = try test_store.open();
    defer store.deinit();
    store.test_nanos = 100;

    const source = try test_store.writeSource("notes.txt", "first");
    defer allocator.free(source);

    try store.create("alpha", "original", source);
    try store.update("alpha", source);

    var context = try store.read(allocator, "alpha");
    defer context.deinit(allocator);
    try std.testing.expectEqual(@as(u64, 2), context.version);
    try std.testing.expectEqualStrings("notes.txt.101", std.fs.path.basename(context.path));

    const versions = try store.history(allocator, "alpha");
    defer log_module.freeList(allocator, versions);
    try std.testing.expectEqual(@as(usize, 2), versions.len);

    var seen_first = false;
    var seen_second = false;
    for (versions) |version| {
        const base = std.fs.path.basename(version.path);
        if (std.mem.eql(u8, base, "notes.txt.100")) seen_first = true;
        if (std.mem.eql(u8, base, "notes.txt.101")) seen_second = true;
        try std.testing.expect(try test_store.sourceExists(base));
    }
    try std.testing.expect(seen_first);
    try std.testing.expect(seen_second);
}

test "create on an existing name does not copy a file" {
    const allocator = std.testing.allocator;

    var test_store = try TestStore.init(allocator);
    defer test_store.deinit();

    var store = try test_store.open();
    defer store.deinit();
    store.test_nanos = 1;

    const source = try test_store.writeSource("notes.txt", "first");
    defer allocator.free(source);
    const other = try test_store.writeSource("other.txt", "second");
    defer allocator.free(other);

    try store.create("alpha", "", source);
    try test_store.expectFiles(2);

    try std.testing.expectError(error.NameExists, store.create("alpha", "", other));
    try test_store.expectFiles(2);
}

test "create leaves no registered copy when the log write fails" {
    const allocator = std.testing.allocator;

    var test_store = try TestStore.init(allocator);
    defer test_store.deinit();

    var store = try test_store.open();
    defer store.deinit();
    store.test_nanos = 1;

    const source = try test_store.writeSource("notes.txt", "first");
    defer allocator.free(source);

    store.log.poisoned = true;

    try std.testing.expectError(error.LogUnusable, store.create("alpha", "", source));
    try test_store.expectFiles(1);
    try std.testing.expectError(error.NotFound, store.read(allocator, "alpha"));
}

test "update leaves no registered copy when the log write fails" {
    const allocator = std.testing.allocator;

    var test_store = try TestStore.init(allocator);
    defer test_store.deinit();

    var store = try test_store.open();
    defer store.deinit();
    store.test_nanos = 1;

    const source = try test_store.writeSource("notes.txt", "first");
    defer allocator.free(source);

    try store.create("alpha", "", source);
    store.test_nanos = 2;

    store.log.poisoned = true;

    try std.testing.expectError(error.LogUnusable, store.update("alpha", source));
    try test_store.expectFiles(2);

    store.log.poisoned = false;
    const versions = try store.history(allocator, "alpha");
    defer log_module.freeList(allocator, versions);
    try std.testing.expectEqual(@as(usize, 1), versions.len);
    try std.testing.expectEqualStrings("notes.txt.1", std.fs.path.basename(versions[0].path));
}

test "copyIntoStore rejects a directory source with IsDir" {
    var test_store = try TestStore.init(std.testing.allocator);
    defer test_store.deinit();

    var store = try test_store.open();
    defer store.deinit();

    try std.testing.expectError(error.IsDir, store.copyIntoStore(test_store.base));
}

test "delete removes every history file" {
    const allocator = std.testing.allocator;

    var test_store = try TestStore.init(allocator);
    defer test_store.deinit();

    var store = try test_store.open();
    defer store.deinit();
    store.test_nanos = 200;

    const source = try test_store.writeSource("notes.txt", "first");
    defer allocator.free(source);

    try store.create("alpha", "", source);
    try store.update("alpha", source);
    try test_store.expectFiles(3);

    var warn: Io.Writer.Allocating = .init(allocator);
    defer warn.deinit();

    try store.delete("alpha", &warn.writer);

    try test_store.expectFiles(1);
    try std.testing.expectEqualStrings("", warn.written());
    try std.testing.expectError(error.NotFound, store.read(allocator, "alpha"));
    try std.testing.expectError(error.NotFound, store.history(allocator, "alpha"));
}

test "delete treats an already missing file as success" {
    const allocator = std.testing.allocator;

    var test_store = try TestStore.init(allocator);
    defer test_store.deinit();

    var store = try test_store.open();
    defer store.deinit();
    store.test_nanos = 300;

    const source = try test_store.writeSource("notes.txt", "first");
    defer allocator.free(source);

    try store.create("alpha", "", source);
    try store.update("alpha", source);

    const stale = try store.absolutePath(allocator, "notes.txt.300");
    defer allocator.free(stale);
    try Dir.deleteFileAbsolute(std.testing.io, stale);

    var warn: Io.Writer.Allocating = .init(allocator);
    defer warn.deinit();

    try store.delete("alpha", &warn.writer);

    try test_store.expectFiles(1);
    try std.testing.expectEqualStrings("", warn.written());
}

test "delete warns about paths outside the root and does not remove them" {
    const allocator = std.testing.allocator;

    var test_store = try TestStore.init(allocator);
    defer test_store.deinit();

    var store = try test_store.open();
    defer store.deinit();

    const outside = try test_store.writeSource("outside.txt", "keep");
    defer allocator.free(outside);
    try store.log.create(outside, "foreign", "");

    var warn: Io.Writer.Allocating = .init(allocator);
    defer warn.deinit();

    try store.delete("foreign", &warn.writer);

    const expected = try std.fmt.allocPrint(
        allocator,
        "warning: cannot remove {s}: PathEscapesRoot\n",
        .{outside},
    );
    defer allocator.free(expected);
    try std.testing.expectEqualStrings(expected, warn.written());

    _ = try Dir.statFile(Dir.cwd(), std.testing.io, outside, .{});
    try std.testing.expectError(error.NotFound, store.read(allocator, "foreign"));
}

test "delete skips duplicate version paths and warns for foreign failure paths" {
    const allocator = std.testing.allocator;

    var test_store = try TestStore.init(allocator);
    defer test_store.deinit();

    var store = try test_store.open();
    defer store.deinit();

    const shared = try store.absolutePath(allocator, "shared.1");
    defer allocator.free(shared);
    try Dir.writeFile(Dir.cwd(), std.testing.io, .{ .sub_path = shared, .data = "once" });
    try store.log.create(shared, "dup", "");
    try store.log.update(shared, "dup");

    var duplicate_warn: Io.Writer.Allocating = .init(allocator);
    defer duplicate_warn.deinit();

    try store.delete("dup", &duplicate_warn.writer);
    try std.testing.expectEqualStrings("", duplicate_warn.written());
    _ = Dir.statFile(Dir.cwd(), std.testing.io, shared, .{}) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };

    const blocked = try store.absolutePath(allocator, "blocked");
    defer allocator.free(blocked);
    try Dir.createDirAbsolute(std.testing.io, blocked, dir_mode);
    defer Dir.deleteDirAbsolute(std.testing.io, blocked) catch {};
    try store.log.create(blocked, "blocked", "");

    var failure_warn: Io.Writer.Allocating = .init(allocator);
    defer failure_warn.deinit();

    try store.delete("blocked", &failure_warn.writer);

    const expected = try std.fmt.allocPrint(
        allocator,
        "warning: cannot remove {s}: IsDir\n",
        .{blocked},
    );
    defer allocator.free(expected);
    try std.testing.expectEqualStrings(expected, failure_warn.written());

    const stat = try Dir.statFile(Dir.cwd(), std.testing.io, blocked, .{});
    try std.testing.expectEqual(File.Kind.directory, stat.kind);
}

test "rename keeps only the latest version file and starts the new epoch" {
    const allocator = std.testing.allocator;

    var test_store = try TestStore.init(allocator);
    defer test_store.deinit();

    var store = try test_store.open();
    defer store.deinit();
    store.test_nanos = 400;

    const source = try test_store.writeSource("notes.txt", "first");
    defer allocator.free(source);

    try store.create("alpha", "original", source);
    try store.update("alpha", source);

    var warn: Io.Writer.Allocating = .init(allocator);
    defer warn.deinit();

    try store.rename("alpha", "beta", &warn.writer);

    try test_store.expectFiles(2);
    try std.testing.expectEqualStrings("", warn.written());
    try std.testing.expectError(error.NotFound, store.read(allocator, "alpha"));

    var context = try store.read(allocator, "beta");
    defer context.deinit(allocator);
    try std.testing.expectEqualStrings("beta", context.name);
    try std.testing.expectEqualStrings("original", context.descr);
    try std.testing.expectEqual(@as(u64, 2), context.version);
    try std.testing.expectEqualStrings("notes.txt.401", std.fs.path.basename(context.path));

    const versions = try store.history(allocator, "beta");
    defer log_module.freeList(allocator, versions);
    try std.testing.expectEqual(@as(usize, 1), versions.len);
    try std.testing.expectEqualStrings(context.path, versions[0].path);
}

test "rename to an occupied name leaves all files untouched" {
    const allocator = std.testing.allocator;

    var test_store = try TestStore.init(allocator);
    defer test_store.deinit();

    var store = try test_store.open();
    defer store.deinit();
    store.test_nanos = 500;

    const source = try test_store.writeSource("notes.txt", "first");
    defer allocator.free(source);
    const other = try test_store.writeSource("other.txt", "second");
    defer allocator.free(other);

    try store.create("alpha", "", source);
    try store.create("beta", "", other);
    try test_store.expectFiles(3);

    var warn: Io.Writer.Allocating = .init(allocator);
    defer warn.deinit();

    try std.testing.expectError(error.NameExists, store.rename("alpha", "beta", &warn.writer));

    try test_store.expectFiles(3);
    try std.testing.expectEqualStrings("", warn.written());

    var alpha = try store.read(allocator, "alpha");
    defer alpha.deinit(allocator);
    try std.testing.expectEqualStrings("notes.txt.500", std.fs.path.basename(alpha.path));

    var beta = try store.read(allocator, "beta");
    defer beta.deinit(allocator);
    try std.testing.expectEqualStrings("other.txt.500", std.fs.path.basename(beta.path));
}

test "rename to the same name writes no log record and deletes no files" {
    const allocator = std.testing.allocator;

    var test_store = try TestStore.init(allocator);
    defer test_store.deinit();

    var store = try test_store.open();
    defer store.deinit();
    store.test_nanos = 600;

    const source = try test_store.writeSource("notes.txt", "first");
    defer allocator.free(source);

    try store.create("alpha", "", source);
    try store.update("alpha", source);
    try test_store.expectFiles(3);

    const before = try Dir.statFile(Dir.cwd(), std.testing.io, store.log.path, .{});

    var warn: Io.Writer.Allocating = .init(allocator);
    defer warn.deinit();

    try store.rename("alpha", "alpha", &warn.writer);

    const after = try Dir.statFile(Dir.cwd(), std.testing.io, store.log.path, .{});
    try std.testing.expectEqual(before.size, after.size);
    try test_store.expectFiles(3);

    const versions = try store.history(allocator, "alpha");
    defer log_module.freeList(allocator, versions);
    try std.testing.expectEqual(@as(usize, 2), versions.len);
    try std.testing.expectEqualStrings("", warn.written());
}

test "redescr changes no files" {
    const allocator = std.testing.allocator;

    var test_store = try TestStore.init(allocator);
    defer test_store.deinit();

    var store = try test_store.open();
    defer store.deinit();
    store.test_nanos = 700;

    const source = try test_store.writeSource("notes.txt", "first");
    defer allocator.free(source);

    try store.create("alpha", "original", source);
    try store.update("alpha", source);
    try test_store.expectFiles(3);

    const versions = try store.history(allocator, "alpha");
    defer log_module.freeList(allocator, versions);
    const latest_path = try allocator.dupe(u8, versions[versions.len - 1].path);
    defer allocator.free(latest_path);

    try store.redescr("alpha", "updated");

    try test_store.expectFiles(3);

    var context = try store.read(allocator, "alpha");
    defer context.deinit(allocator);
    try std.testing.expectEqualStrings("updated", context.descr);
    try std.testing.expectEqual(@as(u64, 2), context.version);
    try std.testing.expectEqualStrings(latest_path, context.path);

    const contents = try Dir.readFileAlloc(
        Dir.cwd(),
        std.testing.io,
        context.path,
        allocator,
        .limited(1 << 20),
    );
    defer allocator.free(contents);
    try std.testing.expectEqualStrings("first", contents);
}

test "rename warns when the kept file is missing" {
    const allocator = std.testing.allocator;

    var test_store = try TestStore.init(allocator);
    defer test_store.deinit();

    var store = try test_store.open();
    defer store.deinit();
    store.test_nanos = 800;

    const source = try test_store.writeSource("notes.txt", "first");
    defer allocator.free(source);

    try store.create("alpha", "", source);

    var context = try store.read(allocator, "alpha");
    defer context.deinit(allocator);
    const kept_path = try allocator.dupe(u8, context.path);
    defer allocator.free(kept_path);

    try Dir.deleteFileAbsolute(std.testing.io, kept_path);

    var warn: Io.Writer.Allocating = .init(allocator);
    defer warn.deinit();

    try store.rename("alpha", "beta", &warn.writer);

    const expected = try std.fmt.allocPrint(
        allocator,
        "warning: context 'beta' points to a missing file: {s}\n",
        .{kept_path},
    );
    defer allocator.free(expected);
    try std.testing.expectEqualStrings(expected, warn.written());
    try test_store.expectFiles(1);

    const versions = try store.history(allocator, "beta");
    defer log_module.freeList(allocator, versions);
    try std.testing.expectEqual(@as(usize, 1), versions.len);
    try std.testing.expectEqualStrings(kept_path, versions[0].path);
}

test "openReadOnly rejects a relative root" {
    try std.testing.expectError(
        error.RootNotAbsolute,
        Store.openReadOnly(std.testing.allocator, std.testing.io, "relative/store"),
    );
}

test "openReadOnly does not create the root or the log" {
    const allocator = std.testing.allocator;

    var test_store = try TestStore.init(allocator);
    defer test_store.deinit();

    try std.testing.expectError(
        error.FileNotFound,
        Store.openReadOnly(allocator, std.testing.io, test_store.root),
    );
    try std.testing.expectError(
        error.FileNotFound,
        Dir.statFile(Dir.cwd(), std.testing.io, test_store.root, .{}),
    );
}

test "openReadOnly reads while a writable store holds the lock" {
    const allocator = std.testing.allocator;

    var test_store = try TestStore.init(allocator);
    defer test_store.deinit();

    var writer = try test_store.open();
    defer writer.deinit();

    const source = try test_store.writeSource("notes.txt", "first");
    defer allocator.free(source);
    try writer.create("alpha", "described", source);

    var reader = try Store.openReadOnly(allocator, std.testing.io, test_store.root);
    defer reader.deinit();

    const contexts = try reader.list(allocator, "");
    defer log_module.freeList(allocator, contexts);
    try std.testing.expectEqual(@as(usize, 1), contexts.len);
    try std.testing.expectEqualStrings("alpha", contexts[0].name);
    try std.testing.expectEqualStrings("described", contexts[0].descr);
}
