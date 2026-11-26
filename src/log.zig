const std = @import("std");

const Io = std.Io;
const File = Io.File;
const Dir = Io.Dir;

const Crc32c = std.hash.crc.@"CRC-32/ISCSI";

const op_create: u8 = 1;
const op_update: u8 = 2;
const op_delete: u8 = 3;
const op_rename: u8 = 4;
const op_redescr: u8 = 5;

const checksum_size: usize = 4;
const max_uvarint_size: usize = 10;

pub const LLMContext = struct {
    name: []const u8,
    descr: []const u8,
    path: []const u8,
    version: u64,

    pub fn deinit(self: LLMContext, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        allocator.free(self.descr);
        allocator.free(self.path);
    }
};

pub fn freeList(allocator: std.mem.Allocator, list: []LLMContext) void {
    for (list) |item| item.deinit(allocator);
    allocator.free(list);
}

const Cursor = struct {
    bytes: []const u8,
    pos: usize = 0,

    fn byte(self: *Cursor) error{Corrupt}!u8 {
        if (self.pos >= self.bytes.len) return error.Corrupt;
        defer self.pos += 1;
        return self.bytes[self.pos];
    }

    fn uvarint(self: *Cursor) error{Corrupt}!u64 {
        var result: u64 = 0;
        var index: usize = 0;
        while (index < max_uvarint_size) : (index += 1) {
            const b = try self.byte();
            if (index == max_uvarint_size - 1 and b > 1) return error.Corrupt;
            result |= @as(u64, b & 0x7f) << @intCast(index * 7);
            if (b & 0x80 == 0) return result;
        }
        return error.Corrupt;
    }

    fn string(self: *Cursor) error{Corrupt}![]const u8 {
        const len = try self.uvarint();
        const remaining = self.bytes.len - self.pos;
        if (len > remaining) return error.Corrupt;
        const start = self.pos;
        self.pos += @intCast(len);
        return self.bytes[start..self.pos];
    }

    fn atEnd(self: Cursor) bool {
        return self.pos == self.bytes.len;
    }
};

const Encoder = struct {
    list: *std.ArrayList(u8),
    allocator: std.mem.Allocator,

    fn byte(self: *Encoder, value: u8) std.mem.Allocator.Error!void {
        try self.list.append(self.allocator, value);
    }

    fn uvarint(self: *Encoder, value: u64) std.mem.Allocator.Error!void {
        var rest = value;
        while (true) {
            var b: u8 = @truncate(rest & 0x7f);
            rest >>= 7;
            if (rest != 0) b |= 0x80;
            try self.byte(b);
            if (rest == 0) return;
        }
    }

    fn string(self: *Encoder, value: []const u8) std.mem.Allocator.Error!void {
        try self.uvarint(@intCast(value.len));
        try self.list.appendSlice(self.allocator, value);
    }
};

fn uvarintSize(value: u64) usize {
    var rest = value;
    var size: usize = 1;
    while (rest >= 0x80) : (rest >>= 7) size += 1;
    return size;
}

fn writeUvarint(buffer: []u8, value: u64) usize {
    var rest = value;
    var size: usize = 0;
    while (true) {
        var b: u8 = @truncate(rest & 0x7f);
        rest >>= 7;
        if (rest != 0) b |= 0x80;
        buffer[size] = b;
        size += 1;
        if (rest == 0) return size;
    }
}

fn checksum(op: u8, payload: []const u8) u32 {
    const op_bytes = [1]u8{op};
    var hasher = Crc32c.init();
    hasher.update(&op_bytes);
    hasher.update(payload);
    return hasher.final();
}

fn lessByName(_: void, lhs: *const LLMContext, rhs: *const LLMContext) bool {
    return std.mem.order(u8, lhs.name, rhs.name) == .lt;
}

const HistoryState = struct {
    id: u64,
    descr: []const u8,
    path: []const u8,
    version: u64,
    latest: usize,
};

const HistoryVersion = struct {
    id: u64,
    descr: []const u8,
    path: []const u8,
    version: u64,
};

pub const Log = struct {
    allocator: std.mem.Allocator,
    io: Io,
    path: []u8,
    file: File,
    end: u64,
    contexts: std.StringHashMapUnmanaged(LLMContext),
    locked: bool,
    poisoned: bool,
    read_only: bool = false,
    scratch: std.ArrayList(u8),

    pub const InitError = File.OpenError || File.LockError || File.StatError ||
        File.ReadPositionalError || File.SetLengthError || File.SyncError ||
        std.mem.Allocator.Error || error{Locked};

    pub const CreateError = std.mem.Allocator.Error || File.WritePositionalError ||
        File.SyncError || error{ LogUnusable, NameExists };

    pub const ReadError = std.mem.Allocator.Error || error{NotFound};

    pub const ListError = std.mem.Allocator.Error;

    pub const HistoryError = std.mem.Allocator.Error || File.ReadPositionalError ||
        error{ Corrupt, NotFound };

    pub const UpdateError = std.mem.Allocator.Error || File.WritePositionalError ||
        File.SyncError || error{ LogUnusable, NotFound, VersionOverflow };

    pub const DeleteError = std.mem.Allocator.Error || File.WritePositionalError ||
        File.SyncError || error{ LogUnusable, NotFound };

    pub const RenameError = std.mem.Allocator.Error || File.WritePositionalError ||
        File.SyncError || error{ LogUnusable, NotFound, NameExists };

    pub const RedescrError = std.mem.Allocator.Error || File.WritePositionalError ||
        File.SyncError || error{ LogUnusable, NotFound };

    pub const SquashError = std.mem.Allocator.Error || File.OpenError || File.LockError ||
        File.StatError || File.WritePositionalError || File.SyncError ||
        Dir.DeleteFileError || Dir.RenameError || error{ LogUnusable, Locked };

    const TruncateError = File.SetLengthError || File.SyncError;
    const ReplayError = File.StatError || File.ReadPositionalError || TruncateError ||
        std.mem.Allocator.Error;
    const EncodeError = std.mem.Allocator.Error;
    const WriteError = File.WritePositionalError;
    const FinishError = File.SyncError;
    const DecodeError = std.mem.Allocator.Error || error{Corrupt};

    pub fn init(self: *Log, allocator: std.mem.Allocator, io: Io, log_file_path: []const u8) InitError!void {
        self.* = .{
            .allocator = allocator,
            .io = io,
            .path = &.{},
            .file = undefined,
            .end = 0,
            .contexts = .empty,
            .locked = false,
            .poisoned = false,
            .scratch = .empty,
        };

        const file = try Dir.createFileAbsolute(io, log_file_path, .{ .read = true, .truncate = false });
        self.file = file;
        errdefer self.releaseResources();

        self.path = try allocator.dupe(u8, log_file_path);

        var unsupported = false;
        self.locked = file.tryLock(io, .exclusive) catch |err| switch (err) {
            error.FileLocksUnsupported => blk: {
                unsupported = true;
                break :blk false;
            },
            else => return err,
        };
        if (!self.locked and !unsupported) return error.Locked;

        try self.replay();
    }

    pub const OpenReadOnlyError = File.OpenError || ReplayError;

    pub fn openReadOnly(
        self: *Log,
        allocator: std.mem.Allocator,
        io: Io,
        log_file_path: []const u8,
    ) OpenReadOnlyError!void {
        self.* = .{
            .allocator = allocator,
            .io = io,
            .path = &.{},
            .file = undefined,
            .end = 0,
            .contexts = .empty,
            .locked = false,
            .poisoned = false,
            .read_only = true,
            .scratch = .empty,
        };

        const file = try Dir.openFileAbsolute(io, log_file_path, .{
            .mode = .read_only,
            .allow_directory = false,
        });
        self.file = file;
        errdefer self.releaseResources();

        self.path = try allocator.dupe(u8, log_file_path);

        try self.replay();
    }

    pub fn deinit(self: *Log) void {
        self.releaseResources();
    }

    pub fn create(self: *Log, path: []const u8, name: []const u8, descr: []const u8) CreateError!void {
        try self.ensureUsable();
        if (self.contexts.contains(name)) return error.NameExists;

        var record_len: usize = 0;
        {
            const name_copy = try self.allocator.dupe(u8, name);
            errdefer self.allocator.free(name_copy);
            const descr_copy = try self.allocator.dupe(u8, descr);
            errdefer self.allocator.free(descr_copy);
            const path_copy = try self.allocator.dupe(u8, path);
            errdefer self.allocator.free(path_copy);
            try self.contexts.ensureUnusedCapacity(self.allocator, 1);

            const record = try self.encodeCreate(name, descr, path, 1);
            try self.writeRecord(record);

            self.contexts.putAssumeCapacity(name_copy, .{
                .name = name_copy,
                .descr = descr_copy,
                .path = path_copy,
                .version = 1,
            });
            record_len = record.len;
        }
        try self.finishRecord(record_len);
    }

    pub fn read(self: *Log, allocator: std.mem.Allocator, name: []const u8) ReadError!LLMContext {
        const entry = self.contexts.get(name) orelse return error.NotFound;

        const name_copy = try allocator.dupe(u8, entry.name);
        errdefer allocator.free(name_copy);
        const descr_copy = try allocator.dupe(u8, entry.descr);
        errdefer allocator.free(descr_copy);
        const path_copy = try allocator.dupe(u8, entry.path);
        errdefer allocator.free(path_copy);

        return .{
            .name = name_copy,
            .descr = descr_copy,
            .path = path_copy,
            .version = entry.version,
        };
    }

    pub fn list(self: *Log, allocator: std.mem.Allocator, prefix: []const u8) ListError![]LLMContext {
        var matched: std.ArrayList(*const LLMContext) = .empty;
        defer matched.deinit(self.allocator);

        var it = self.contexts.iterator();
        while (it.next()) |entry| {
            if (std.mem.startsWith(u8, entry.key_ptr.*, prefix)) {
                try matched.append(self.allocator, entry.value_ptr);
            }
        }
        std.mem.sort(*const LLMContext, matched.items, {}, lessByName);

        const result = try allocator.alloc(LLMContext, matched.items.len);
        var filled: usize = 0;
        errdefer {
            for (result[0..filled]) |item| item.deinit(allocator);
            allocator.free(result);
        }

        for (matched.items, 0..) |entry, index| {
            const name_copy = try allocator.dupe(u8, entry.name);
            errdefer allocator.free(name_copy);
            const descr_copy = try allocator.dupe(u8, entry.descr);
            errdefer allocator.free(descr_copy);
            const path_copy = try allocator.dupe(u8, entry.path);
            errdefer allocator.free(path_copy);

            result[index] = .{
                .name = name_copy,
                .descr = descr_copy,
                .path = path_copy,
                .version = entry.version,
            };
            filled += 1;
        }
        return result;
    }

    pub fn history(self: *Log, allocator: std.mem.Allocator, name: []const u8) HistoryError![]LLMContext {
        if (self.end == 0) return error.NotFound;

        const size: usize = @intCast(self.end);
        const data = try allocator.alloc(u8, size);
        defer allocator.free(data);
        if (try self.file.readPositionalAll(self.io, data, 0) != size) return error.Corrupt;

        var states: std.StringHashMapUnmanaged(HistoryState) = .empty;
        defer states.deinit(self.allocator);
        var versions: std.ArrayList(HistoryVersion) = .empty;
        defer versions.deinit(self.allocator);
        var next_id: u64 = 0;

        var pos: usize = 0;
        while (pos < data.len) {
            if (data.len - pos < checksum_size + 1) return error.Corrupt;
            pos += checksum_size;
            const op = data[pos];
            pos += 1;

            var cursor: Cursor = .{ .bytes = data, .pos = pos };
            const payload_len = try cursor.uvarint();
            const remaining: u64 = @intCast(data.len - cursor.pos);
            if (payload_len > remaining) return error.Corrupt;
            const payload_size: usize = @intCast(payload_len);
            const payload = data[cursor.pos .. cursor.pos + payload_size];
            try self.collectHistory(&states, &versions, &next_id, op, payload);
            pos = cursor.pos + payload_size;
        }

        const state = states.get(name) orelse return error.NotFound;

        var result: std.ArrayList(LLMContext) = .empty;
        errdefer {
            for (result.items) |item| item.deinit(allocator);
            result.deinit(allocator);
        }

        for (versions.items) |version| {
            if (version.id != state.id) continue;

            const name_copy = try allocator.dupe(u8, name);
            errdefer allocator.free(name_copy);
            const descr_copy = try allocator.dupe(u8, version.descr);
            errdefer allocator.free(descr_copy);
            const path_copy = try allocator.dupe(u8, version.path);
            errdefer allocator.free(path_copy);

            try result.append(allocator, .{
                .name = name_copy,
                .descr = descr_copy,
                .path = path_copy,
                .version = version.version,
            });
        }
        return result.toOwnedSlice(allocator);
    }

    pub fn update(self: *Log, path: []const u8, name: []const u8) UpdateError!void {
        try self.ensureUsable();
        const entry = self.contexts.getPtr(name) orelse return error.NotFound;
        if (entry.version == std.math.maxInt(u64)) return error.VersionOverflow;
        const new_version = entry.version + 1;

        var record_len: usize = 0;
        {
            const path_copy = try self.allocator.dupe(u8, path);
            errdefer self.allocator.free(path_copy);

            const record = try self.encodeUpdate(name, path, new_version);
            try self.writeRecord(record);

            const target = self.contexts.getPtr(name).?;
            self.allocator.free(target.path);
            target.path = path_copy;
            target.version = new_version;
            record_len = record.len;
        }
        try self.finishRecord(record_len);
    }

    pub fn delete(self: *Log, name: []const u8) DeleteError!void {
        try self.ensureUsable();
        if (!self.contexts.contains(name)) return error.NotFound;

        const record = try self.encodeDelete(name);
        try self.writeRecord(record);

        const removed = self.contexts.fetchRemove(name).?;
        self.allocator.free(removed.key);
        self.allocator.free(removed.value.descr);
        self.allocator.free(removed.value.path);

        try self.finishRecord(record.len);
    }

    pub fn rename(self: *Log, name: []const u8, new_name: []const u8) RenameError!void {
        try self.ensureUsable();
        if (!self.contexts.contains(name)) return error.NotFound;
        if (!std.mem.eql(u8, new_name, name) and self.contexts.contains(new_name)) return error.NameExists;

        var record_len: usize = 0;
        {
            const name_copy = try self.allocator.dupe(u8, new_name);
            errdefer self.allocator.free(name_copy);
            try self.contexts.ensureUnusedCapacity(self.allocator, 1);

            const record = try self.encodeRename(name, new_name);
            try self.writeRecord(record);

            const removed = self.contexts.fetchRemove(name).?;
            self.allocator.free(removed.key);
            self.contexts.putAssumeCapacity(name_copy, .{
                .name = name_copy,
                .descr = removed.value.descr,
                .path = removed.value.path,
                .version = removed.value.version,
            });
            record_len = record.len;
        }
        try self.finishRecord(record_len);
    }

    pub fn redescr(self: *Log, name: []const u8, new_descr: []const u8) RedescrError!void {
        try self.ensureUsable();
        if (!self.contexts.contains(name)) return error.NotFound;

        var record_len: usize = 0;
        {
            const descr_copy = try self.allocator.dupe(u8, new_descr);
            errdefer self.allocator.free(descr_copy);

            const record = try self.encodeRedescr(name, new_descr);
            try self.writeRecord(record);

            const target = self.contexts.getPtr(name).?;
            self.allocator.free(target.descr);
            target.descr = descr_copy;
            record_len = record.len;
        }
        try self.finishRecord(record_len);
    }

    pub fn squash(self: *Log) SquashError!void {
        try self.ensureUsable();

        const tmp_path = try std.fmt.allocPrint(self.allocator, "{s}.squash.tmp", .{self.path});
        defer self.allocator.free(tmp_path);

        Dir.deleteFileAbsolute(self.io, tmp_path) catch |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        };

        var entries: std.ArrayList(*const LLMContext) = .empty;
        defer entries.deinit(self.allocator);
        var it = self.contexts.iterator();
        while (it.next()) |entry| try entries.append(self.allocator, entry.value_ptr);
        std.mem.sort(*const LLMContext, entries.items, {}, lessByName);

        const tmp_file = try Dir.createFileAbsolute(self.io, tmp_path, .{ .truncate = true });
        var tmp_open = true;
        defer if (tmp_open) tmp_file.close(self.io);

        var offset: u64 = 0;
        for (entries.items) |entry| {
            const record = try self.encodeCreate(entry.name, entry.descr, entry.path, entry.version);
            try tmp_file.writePositionalAll(self.io, record, offset);
            offset += record.len;
        }
        try tmp_file.sync(self.io);
        tmp_file.close(self.io);
        tmp_open = false;

        Dir.renameAbsolute(tmp_path, self.path, self.io) catch |err| {
            self.poisoned = true;
            return err;
        };

        const reopened = Dir.createFileAbsolute(self.io, self.path, .{ .read = true, .truncate = false }) catch |err| {
            self.poisoned = true;
            return err;
        };

        var unsupported = false;
        const locked = reopened.tryLock(self.io, .exclusive) catch |err| switch (err) {
            error.FileLocksUnsupported => blk: {
                unsupported = true;
                break :blk false;
            },
            else => {
                reopened.close(self.io);
                self.poisoned = true;
                return err;
            },
        };
        if (!locked and !unsupported) {
            reopened.close(self.io);
            self.poisoned = true;
            return error.Locked;
        }

        const stat = reopened.stat(self.io) catch |err| {
            if (locked) reopened.unlock(self.io);
            reopened.close(self.io);
            self.poisoned = true;
            return err;
        };

        if (self.locked) self.file.unlock(self.io);
        self.file.close(self.io);
        self.file = reopened;
        self.locked = locked;
        self.end = stat.size;
    }

    fn releaseResources(self: *Log) void {
        self.clearContexts();
        self.scratch.deinit(self.allocator);
        self.scratch = .empty;
        if (self.path.len > 0) self.allocator.free(self.path);
        self.path = &.{};
        if (self.locked) {
            self.file.unlock(self.io);
            self.locked = false;
        }
        self.file.close(self.io);
    }

    fn clearContexts(self: *Log) void {
        var it = self.contexts.iterator();
        while (it.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            self.allocator.free(entry.value_ptr.descr);
            self.allocator.free(entry.value_ptr.path);
        }
        self.contexts.deinit(self.allocator);
        self.contexts = .empty;
    }

    fn collectHistory(
        self: *Log,
        states: *std.StringHashMapUnmanaged(HistoryState),
        versions: *std.ArrayList(HistoryVersion),
        next_id: *u64,
        op: u8,
        payload: []const u8,
    ) HistoryError!void {
        var cursor: Cursor = .{ .bytes = payload };

        switch (op) {
            op_create => {
                const name = try cursor.string();
                const descr = try cursor.string();
                const path = try cursor.string();
                const version = try cursor.uvarint();
                if (!cursor.atEnd()) return error.Corrupt;
                if (states.contains(name)) return error.Corrupt;

                const id = next_id.*;
                next_id.* += 1;
                const gop = try states.getOrPut(self.allocator, name);
                gop.value_ptr.* = .{
                    .id = id,
                    .descr = descr,
                    .path = path,
                    .version = version,
                    .latest = versions.items.len,
                };
                try versions.append(self.allocator, .{
                    .id = id,
                    .descr = descr,
                    .path = path,
                    .version = version,
                });
            },
            op_update => {
                const name = try cursor.string();
                const path = try cursor.string();
                const version = try cursor.uvarint();
                if (!cursor.atEnd()) return error.Corrupt;
                const state = states.getPtr(name) orelse return error.Corrupt;

                state.path = path;
                state.version = version;
                state.latest = versions.items.len;
                try versions.append(self.allocator, .{
                    .id = state.id,
                    .descr = state.descr,
                    .path = path,
                    .version = version,
                });
            },
            op_delete => {
                const name = try cursor.string();
                if (!cursor.atEnd()) return error.Corrupt;
                _ = states.fetchRemove(name) orelse return error.Corrupt;
            },
            op_rename => {
                const name = try cursor.string();
                const new_name = try cursor.string();
                if (!cursor.atEnd()) return error.Corrupt;

                const state = states.getPtr(name) orelse return error.Corrupt;
                if (!std.mem.eql(u8, new_name, name) and states.contains(new_name)) return error.Corrupt;

                const moved = state.*;
                _ = states.fetchRemove(name).?;

                const id = next_id.*;
                next_id.* += 1;

                const gop = try states.getOrPut(self.allocator, new_name);
                gop.value_ptr.* = .{
                    .id = id,
                    .descr = moved.descr,
                    .path = moved.path,
                    .version = moved.version,
                    .latest = versions.items.len,
                };
                try versions.append(self.allocator, .{
                    .id = id,
                    .descr = moved.descr,
                    .path = moved.path,
                    .version = moved.version,
                });
            },
            op_redescr => {
                const name = try cursor.string();
                const new_descr = try cursor.string();
                if (!cursor.atEnd()) return error.Corrupt;

                const state = states.getPtr(name) orelse return error.Corrupt;
                versions.items[state.latest].descr = new_descr;
                state.descr = new_descr;
            },
            else => return error.Corrupt,
        }
    }

    fn ensureUsable(self: *const Log) error{LogUnusable}!void {
        if (self.poisoned or self.read_only) return error.LogUnusable;
    }

    fn replay(self: *Log) ReplayError!void {
        const stat = try self.file.stat(self.io);
        const file_size = stat.size;

        var pos: u64 = 0;
        var valid: u64 = 0;
        var checksum_bytes: [checksum_size]u8 = undefined;
        var op_bytes: [1]u8 = undefined;
        var len_bytes: [max_uvarint_size]u8 = undefined;

        while (pos < file_size) {
            const start = pos;

            if (file_size - pos < checksum_size) return self.endAt(start);
            const checksum_read = try self.file.readPositionalAll(self.io, &checksum_bytes, pos);
            if (checksum_read != checksum_bytes.len) return self.endAt(start);
            const stored = std.mem.readInt(u32, &checksum_bytes, .little);
            pos += checksum_size;

            if (file_size - pos < 1) return self.endAt(start);
            const op_read = try self.file.readPositionalAll(self.io, &op_bytes, pos);
            if (op_read != 1) return self.endAt(start);
            const op = op_bytes[0];
            pos += 1;

            const available = @min(@as(u64, max_uvarint_size), file_size - pos);
            const wanted: usize = @intCast(available);
            const len_read = try self.file.readPositionalAll(self.io, len_bytes[0..wanted], pos);
            if (len_read != wanted) return self.endAt(start);

            var payload_len: u64 = 0;
            var consumed: usize = 0;
            var complete = false;
            while (consumed < wanted) : (consumed += 1) {
                const b = len_bytes[consumed];
                if (consumed == max_uvarint_size - 1 and b > 1) return self.endAt(start);
                payload_len |= @as(u64, b & 0x7f) << @intCast(consumed * 7);
                if (b & 0x80 == 0) {
                    consumed += 1;
                    complete = true;
                    break;
                }
            }
            if (!complete) return self.endAt(start);
            pos += consumed;

            if (payload_len > file_size - pos) return self.endAt(start);
            const payload_size: usize = @intCast(payload_len);
            try self.scratch.resize(self.allocator, payload_size);
            const payload_read = try self.file.readPositionalAll(self.io, self.scratch.items, pos);
            if (payload_read != payload_size) return self.endAt(start);

            if (checksum(op, self.scratch.items) != stored) return self.endAt(start);

            self.applyRecord(op, self.scratch.items) catch |err| switch (err) {
                error.Corrupt => return self.endAt(start),
                error.OutOfMemory => return error.OutOfMemory,
            };

            pos += payload_len;
            valid = pos;
        }

        self.end = valid;
    }

    fn endAt(self: *Log, start: u64) ReplayError!void {
        if (self.read_only) {
            self.end = start;
            return;
        }
        return self.truncateTo(start);
    }

    fn truncateTo(self: *Log, start: u64) TruncateError!void {
        try self.file.setLength(self.io, start);
        try self.file.sync(self.io);
        self.end = start;
    }

    fn applyRecord(self: *Log, op: u8, payload: []const u8) DecodeError!void {
        var cursor: Cursor = .{ .bytes = payload };

        switch (op) {
            op_create => {
                const name = try cursor.string();
                const descr = try cursor.string();
                const path = try cursor.string();
                const version = try cursor.uvarint();
                if (!cursor.atEnd()) return error.Corrupt;
                if (self.contexts.contains(name)) return error.Corrupt;

                const name_copy = try self.allocator.dupe(u8, name);
                errdefer self.allocator.free(name_copy);
                const descr_copy = try self.allocator.dupe(u8, descr);
                errdefer self.allocator.free(descr_copy);
                const path_copy = try self.allocator.dupe(u8, path);
                errdefer self.allocator.free(path_copy);
                try self.contexts.ensureUnusedCapacity(self.allocator, 1);

                self.contexts.putAssumeCapacity(name_copy, .{
                    .name = name_copy,
                    .descr = descr_copy,
                    .path = path_copy,
                    .version = version,
                });
            },
            op_update => {
                const name = try cursor.string();
                const path = try cursor.string();
                const version = try cursor.uvarint();
                if (!cursor.atEnd()) return error.Corrupt;

                const entry = self.contexts.getPtr(name) orelse return error.Corrupt;
                if (entry.version == std.math.maxInt(u64)) return error.Corrupt;

                const path_copy = try self.allocator.dupe(u8, path);
                errdefer self.allocator.free(path_copy);

                self.allocator.free(entry.path);
                entry.path = path_copy;
                entry.version = version;
            },
            op_delete => {
                const name = try cursor.string();
                if (!cursor.atEnd()) return error.Corrupt;
                if (!self.contexts.contains(name)) return error.Corrupt;

                const removed = self.contexts.fetchRemove(name).?;
                self.allocator.free(removed.key);
                self.allocator.free(removed.value.descr);
                self.allocator.free(removed.value.path);
            },
            op_rename => {
                const name = try cursor.string();
                const new_name = try cursor.string();
                if (!cursor.atEnd()) return error.Corrupt;

                try self.applyRename(name, new_name);
            },
            op_redescr => {
                const name = try cursor.string();
                const new_descr = try cursor.string();
                if (!cursor.atEnd()) return error.Corrupt;

                try self.applyRedescr(name, new_descr);
            },
            else => return error.Corrupt,
        }
    }

    fn applyRename(self: *Log, name: []const u8, new_name: []const u8) DecodeError!void {
        const entry = self.contexts.getPtr(name) orelse return error.Corrupt;
        const version = entry.version;
        const path = entry.path;
        const descr = entry.descr;

        if (!std.mem.eql(u8, new_name, name) and self.contexts.contains(new_name)) {
            return error.Corrupt;
        }

        const name_copy = try self.allocator.dupe(u8, new_name);
        errdefer self.allocator.free(name_copy);
        try self.contexts.ensureUnusedCapacity(self.allocator, 1);

        const removed = self.contexts.fetchRemove(name).?;
        self.allocator.free(removed.key);
        self.contexts.putAssumeCapacity(name_copy, .{
            .name = name_copy,
            .descr = descr,
            .path = path,
            .version = version,
        });
    }

    fn applyRedescr(self: *Log, name: []const u8, new_descr: []const u8) DecodeError!void {
        const target = self.contexts.getPtr(name) orelse return error.Corrupt;
        const descr_copy = try self.allocator.dupe(u8, new_descr);
        self.allocator.free(target.descr);
        target.descr = descr_copy;
    }

    fn encodeCreate(self: *Log, name: []const u8, descr: []const u8, path: []const u8, version: u64) EncodeError![]const u8 {
        self.scratch.clearRetainingCapacity();
        var encoder: Encoder = .{ .list = &self.scratch, .allocator = self.allocator };
        try encoder.string(name);
        try encoder.string(descr);
        try encoder.string(path);
        try encoder.uvarint(version);
        return self.finalizeRecord(op_create);
    }

    fn encodeUpdate(self: *Log, name: []const u8, path: []const u8, version: u64) EncodeError![]const u8 {
        self.scratch.clearRetainingCapacity();
        var encoder: Encoder = .{ .list = &self.scratch, .allocator = self.allocator };
        try encoder.string(name);
        try encoder.string(path);
        try encoder.uvarint(version);
        return self.finalizeRecord(op_update);
    }

    fn encodeDelete(self: *Log, name: []const u8) EncodeError![]const u8 {
        self.scratch.clearRetainingCapacity();
        var encoder: Encoder = .{ .list = &self.scratch, .allocator = self.allocator };
        try encoder.string(name);
        return self.finalizeRecord(op_delete);
    }

    fn encodeRename(self: *Log, name: []const u8, new_name: []const u8) EncodeError![]const u8 {
        self.scratch.clearRetainingCapacity();
        var encoder: Encoder = .{ .list = &self.scratch, .allocator = self.allocator };
        try encoder.string(name);
        try encoder.string(new_name);
        return self.finalizeRecord(op_rename);
    }

    fn encodeRedescr(self: *Log, name: []const u8, new_descr: []const u8) EncodeError![]const u8 {
        self.scratch.clearRetainingCapacity();
        var encoder: Encoder = .{ .list = &self.scratch, .allocator = self.allocator };
        try encoder.string(name);
        try encoder.string(new_descr);
        return self.finalizeRecord(op_redescr);
    }

    fn finalizeRecord(self: *Log, op: u8) EncodeError![]const u8 {
        const payload_len = self.scratch.items.len;
        const header_len = checksum_size + 1 + uvarintSize(payload_len);
        try self.scratch.resize(self.allocator, header_len + payload_len);
        std.mem.copyBackwards(u8, self.scratch.items[header_len..], self.scratch.items[0..payload_len]);

        self.scratch.items[checksum_size] = op;
        const written = writeUvarint(self.scratch.items[checksum_size + 1 .. header_len], payload_len);
        std.debug.assert(written == header_len - checksum_size - 1);

        const value = checksum(op, self.scratch.items[header_len..]);
        var value_bytes: [checksum_size]u8 = undefined;
        std.mem.writeInt(u32, &value_bytes, value, .little);
        @memcpy(self.scratch.items[0..checksum_size], &value_bytes);

        return self.scratch.items;
    }

    fn writeRecord(self: *Log, record: []const u8) WriteError!void {
        self.file.writePositionalAll(self.io, record, self.end) catch |err| {
            self.file.setLength(self.io, self.end) catch {
                self.poisoned = true;
            };
            return err;
        };
    }

    fn finishRecord(self: *Log, len: usize) FinishError!void {
        self.end += len;
        self.file.sync(self.io) catch |err| {
            self.poisoned = true;
            return err;
        };
    }
};

const testing = std.testing;

fn writeFileBytes(path: []const u8, data: []const u8) !void {
    const file = try Dir.createFileAbsolute(testing.io, path, .{ .truncate = true });
    defer file.close(testing.io);
    try file.writeStreamingAll(testing.io, data);
}

fn truncateFile(path: []const u8, size: u64) !void {
    const file = try Dir.createFileAbsolute(testing.io, path, .{ .read = true, .truncate = false });
    defer file.close(testing.io);
    try file.setLength(testing.io, size);
    try file.sync(testing.io);
}

const TestFile = struct {
    tmp: testing.TmpDir,
    path: []u8,
    allocator: std.mem.Allocator,

    fn init(allocator: std.mem.Allocator) !TestFile {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        const size = try tmp.dir.realPath(testing.io, &buffer);
        const path = try std.fs.path.join(allocator, &.{ buffer[0..size], "log" });
        return .{ .tmp = tmp, .path = path, .allocator = allocator };
    }

    fn deinit(self: *TestFile) void {
        self.allocator.free(self.path);
        self.tmp.cleanup();
    }

    fn open(self: *TestFile) !Log {
        var log: Log = undefined;
        try log.init(self.allocator, testing.io, self.path);
        return log;
    }

    fn bytes(self: *TestFile) ![]u8 {
        return Dir.cwd().readFileAlloc(testing.io, self.path, self.allocator, .limited(1 << 20));
    }

    fn writeBytes(self: *TestFile, data: []const u8) !void {
        try writeFileBytes(self.path, data);
    }

    fn tmpPath(self: *TestFile) ![]u8 {
        return std.fmt.allocPrint(self.allocator, "{s}.squash.tmp", .{self.path});
    }
};

fn expectFileBytes(allocator: std.mem.Allocator, file: *TestFile, expected: []const u8) !void {
    const bytes = try file.bytes();
    defer allocator.free(bytes);
    try testing.expectEqualSlices(u8, expected, bytes);
}

const PayloadBuilder = struct {
    fn create(allocator: std.mem.Allocator, name: []const u8, descr: []const u8, path: []const u8, version: u64) ![]u8 {
        var list: std.ArrayList(u8) = .empty;
        errdefer list.deinit(allocator);
        var encoder: Encoder = .{ .list = &list, .allocator = allocator };
        try encoder.string(name);
        try encoder.string(descr);
        try encoder.string(path);
        try encoder.uvarint(version);
        return list.toOwnedSlice(allocator);
    }

    fn update(allocator: std.mem.Allocator, name: []const u8, path: []const u8, version: u64) ![]u8 {
        var list: std.ArrayList(u8) = .empty;
        errdefer list.deinit(allocator);
        var encoder: Encoder = .{ .list = &list, .allocator = allocator };
        try encoder.string(name);
        try encoder.string(path);
        try encoder.uvarint(version);
        return list.toOwnedSlice(allocator);
    }

    fn delete(allocator: std.mem.Allocator, name: []const u8) ![]u8 {
        var list: std.ArrayList(u8) = .empty;
        errdefer list.deinit(allocator);
        var encoder: Encoder = .{ .list = &list, .allocator = allocator };
        try encoder.string(name);
        return list.toOwnedSlice(allocator);
    }

    fn rename(allocator: std.mem.Allocator, name: []const u8, new_name: []const u8) ![]u8 {
        var list: std.ArrayList(u8) = .empty;
        errdefer list.deinit(allocator);
        var encoder: Encoder = .{ .list = &list, .allocator = allocator };
        try encoder.string(name);
        try encoder.string(new_name);
        return list.toOwnedSlice(allocator);
    }

    fn redescr(allocator: std.mem.Allocator, name: []const u8, new_descr: []const u8) ![]u8 {
        var list: std.ArrayList(u8) = .empty;
        errdefer list.deinit(allocator);
        var encoder: Encoder = .{ .list = &list, .allocator = allocator };
        try encoder.string(name);
        try encoder.string(new_descr);
        return list.toOwnedSlice(allocator);
    }
};

fn buildRecord(allocator: std.mem.Allocator, op: u8, payload: []const u8) ![]u8 {
    var list: std.ArrayList(u8) = .empty;
    errdefer list.deinit(allocator);
    try list.resize(allocator, checksum_size);
    try list.append(allocator, op);
    var len_bytes: [max_uvarint_size]u8 = undefined;
    const len_size = writeUvarint(&len_bytes, payload.len);
    try list.appendSlice(allocator, len_bytes[0..len_size]);
    try list.appendSlice(allocator, payload);

    var crc_bytes: [checksum_size]u8 = undefined;
    std.mem.writeInt(u32, &crc_bytes, checksum(op, payload), .little);
    @memcpy(list.items[0..checksum_size], &crc_bytes);
    return list.toOwnedSlice(allocator);
}

fn concat(allocator: std.mem.Allocator, parts: []const []const u8) ![]u8 {
    var list: std.ArrayList(u8) = .empty;
    errdefer list.deinit(allocator);
    for (parts) |part| try list.appendSlice(allocator, part);
    return list.toOwnedSlice(allocator);
}

fn recordCreate(allocator: std.mem.Allocator, name: []const u8, descr: []const u8, path: []const u8, version: u64) ![]u8 {
    const payload = try PayloadBuilder.create(allocator, name, descr, path, version);
    defer allocator.free(payload);
    return buildRecord(allocator, op_create, payload);
}

fn recordUpdate(allocator: std.mem.Allocator, name: []const u8, path: []const u8, version: u64) ![]u8 {
    const payload = try PayloadBuilder.update(allocator, name, path, version);
    defer allocator.free(payload);
    return buildRecord(allocator, op_update, payload);
}

fn recordDelete(allocator: std.mem.Allocator, name: []const u8) ![]u8 {
    const payload = try PayloadBuilder.delete(allocator, name);
    defer allocator.free(payload);
    return buildRecord(allocator, op_delete, payload);
}

fn recordRename(allocator: std.mem.Allocator, name: []const u8, new_name: []const u8) ![]u8 {
    const payload = try PayloadBuilder.rename(allocator, name, new_name);
    defer allocator.free(payload);
    return buildRecord(allocator, op_rename, payload);
}

fn recordRedescr(allocator: std.mem.Allocator, name: []const u8, new_descr: []const u8) ![]u8 {
    const payload = try PayloadBuilder.redescr(allocator, name, new_descr);
    defer allocator.free(payload);
    return buildRecord(allocator, op_redescr, payload);
}

fn expectTruncatedTo(allocator: std.mem.Allocator, data: []const u8, valid_len: u64) !void {
    var file = try TestFile.init(allocator);
    defer file.deinit();
    try file.writeBytes(data);

    var log = try file.open();
    try testing.expectEqual(valid_len, log.end);
    try expectFileBytes(allocator, &file, data[0..valid_len]);

    try log.create("probe-path", "probe", "probe-descr");
    try testing.expect(log.end > valid_len);
    log.deinit();

    var again = try file.open();
    defer again.deinit();
    const bytes = try file.bytes();
    defer allocator.free(bytes);
    try testing.expectEqualSlices(u8, data[0..valid_len], bytes[0..@intCast(valid_len)]);
    try expectContext(&again, allocator, "probe", "probe-descr", "probe-path", 1);
}

fn expectContext(log: *Log, allocator: std.mem.Allocator, name: []const u8, descr: []const u8, path: []const u8, version: u64) !void {
    var ctx = try log.read(allocator, name);
    defer ctx.deinit(allocator);
    try testing.expectEqualStrings(name, ctx.name);
    try testing.expectEqualStrings(descr, ctx.descr);
    try testing.expectEqualStrings(path, ctx.path);
    try testing.expectEqual(version, ctx.version);
}

test "uvarint boundaries round-trip" {
    const allocator = testing.allocator;
    const values = [_]u64{ 0, 1, 127, 128, 16383, 16384, std.math.maxInt(u64) };
    for (values) |value| {
        var list: std.ArrayList(u8) = .empty;
        defer list.deinit(allocator);
        var encoder: Encoder = .{ .list = &list, .allocator = allocator };
        try encoder.uvarint(value);
        try testing.expectEqual(uvarintSize(value), list.items.len);

        var cursor: Cursor = .{ .bytes = list.items };
        try testing.expectEqual(value, try cursor.uvarint());
        try testing.expect(cursor.atEnd());
    }
    try testing.expectEqual(@as(usize, 10), uvarintSize(std.math.maxInt(u64)));
}

test "string round-trip" {
    const allocator = testing.allocator;
    const big = try allocator.alloc(u8, 64 * 1024);
    defer allocator.free(big);
    @memset(big, 'x');

    const values = [_][]const u8{ "", "hello", big };
    for (values) |value| {
        var list: std.ArrayList(u8) = .empty;
        defer list.deinit(allocator);
        var encoder: Encoder = .{ .list = &list, .allocator = allocator };
        try encoder.string(value);

        var cursor: Cursor = .{ .bytes = list.items };
        try testing.expectEqualStrings(value, try cursor.string());
        try testing.expect(cursor.atEnd());
    }
}

test "crc32c check value" {
    try testing.expectEqual(@as(u32, 0xE3069283), Crc32c.hash("123456789"));
}

test "streamed checksum matches concatenation" {
    const payload = "hello world";
    var concatenated: [1 + payload.len]u8 = undefined;
    concatenated[0] = op_rename;
    @memcpy(concatenated[1..], payload);
    try testing.expectEqual(Crc32c.hash(&concatenated), checksum(op_rename, payload));
}

test "golden create record layout" {
    const allocator = testing.allocator;
    var file = try TestFile.init(allocator);
    defer file.deinit();

    var log = try file.open();
    defer log.deinit();
    try log.create("p", "n", "d");

    const payload = [7]u8{ 0x01, 'n', 0x01, 'd', 0x01, 'p', 0x01 };
    var expected: [checksum_size + 1 + 1 + payload.len]u8 = undefined;
    expected[4] = op_create;
    expected[5] = payload.len;
    @memcpy(expected[6..], &payload);

    var hasher = Crc32c.init();
    hasher.update(&.{op_create});
    hasher.update(&payload);
    std.mem.writeInt(u32, expected[0..4], hasher.final(), .little);

    try expectFileBytes(allocator, &file, &expected);
}

test "empty file is a valid empty log" {
    const allocator = testing.allocator;
    var file = try TestFile.init(allocator);
    defer file.deinit();
    try file.writeBytes("");

    var log = try file.open();
    defer log.deinit();
    try testing.expectEqual(@as(u64, 0), log.end);
    try expectFileBytes(allocator, &file, "");

    const list = try log.list(allocator, "");
    defer freeList(allocator, list);
    try testing.expectEqual(@as(usize, 0), list.len);
}

test "file ending at a record boundary is clean" {
    const allocator = testing.allocator;
    var file = try TestFile.init(allocator);
    defer file.deinit();

    var log = try file.open();
    try log.create("p", "n", "d");
    const end = log.end;
    log.deinit();

    var again = try file.open();
    defer again.deinit();
    try testing.expectEqual(end, again.end);
}

test "truncated checksum is discarded" {
    const allocator = testing.allocator;
    const record = try recordCreate(allocator, "n", "d", "p", 1);
    defer allocator.free(record);

    var count: usize = 1;
    while (count < checksum_size) : (count += 1) {
        try expectTruncatedTo(allocator, record[0..count], 0);
    }
}

test "missing operation code is discarded" {
    const allocator = testing.allocator;
    const record = try recordCreate(allocator, "n", "d", "p", 1);
    defer allocator.free(record);

    try expectTruncatedTo(allocator, record[0..checksum_size], 0);
}

test "incomplete length varint is discarded" {
    const allocator = testing.allocator;
    const record = try recordCreate(allocator, "n", "d", "p", 1);
    defer allocator.free(record);

    const data = try concat(allocator, &.{ record[0 .. checksum_size + 1], "\x80" });
    defer allocator.free(data);
    try expectTruncatedTo(allocator, data, 0);
}

test "length exceeding the remainder is discarded" {
    const allocator = testing.allocator;
    const record = try recordCreate(allocator, "n", "d", "p", 1);
    defer allocator.free(record);

    const data = try concat(allocator, &.{ record[0 .. checksum_size + 1], "\x64" });
    defer allocator.free(data);
    try expectTruncatedTo(allocator, data, 0);
}

test "truncated payload is discarded" {
    const allocator = testing.allocator;
    const record = try recordCreate(allocator, "n", "d", "p", 1);
    defer allocator.free(record);

    const data = try concat(allocator, &.{ record[0 .. checksum_size + 1], "\x05", "ab" });
    defer allocator.free(data);
    try expectTruncatedTo(allocator, data, 0);
}

test "flipped payload bit is discarded" {
    const allocator = testing.allocator;
    const record = try recordCreate(allocator, "n", "d", "p", 1);
    defer allocator.free(record);

    const data = try allocator.dupe(u8, record);
    defer allocator.free(data);
    data[data.len - 1] ^= 0x01;
    try expectTruncatedTo(allocator, data, 0);
}

test "corrupted checksum is discarded" {
    const allocator = testing.allocator;
    const record = try recordCreate(allocator, "n", "d", "p", 1);
    defer allocator.free(record);

    const data = try allocator.dupe(u8, record);
    defer allocator.free(data);
    data[0] ^= 0x01;
    try expectTruncatedTo(allocator, data, 0);
}

test "unknown operation code is discarded" {
    const allocator = testing.allocator;
    const payload = try PayloadBuilder.create(allocator, "n", "d", "p", 1);
    defer allocator.free(payload);

    inline for (.{ 0, 6, 7 }) |op| {
        const record = try buildRecord(allocator, op, payload);
        defer allocator.free(record);
        try expectTruncatedTo(allocator, record, 0);
    }
}

test "garbage after a valid prefix is truncated and later appends" {
    const allocator = testing.allocator;
    const record = try recordCreate(allocator, "a", "da", "pa", 1);
    defer allocator.free(record);
    const data = try concat(allocator, &.{ record, "xyz" });
    defer allocator.free(data);

    var file = try TestFile.init(allocator);
    defer file.deinit();
    try file.writeBytes(data);

    var log = try file.open();
    try testing.expectEqual(record.len, log.end);
    try expectFileBytes(allocator, &file, record);

    try log.create("pb", "b", "db");
    try testing.expect(log.end > record.len);
    log.deinit();

    var again = try file.open();
    defer again.deinit();
    try expectContext(&again, allocator, "a", "da", "pa", 1);
    try expectContext(&again, allocator, "b", "db", "pb", 1);
}

test "duplicate create in replay is truncated" {
    const allocator = testing.allocator;
    const first = try recordCreate(allocator, "a", "d1", "p1", 1);
    defer allocator.free(first);
    const second = try recordCreate(allocator, "a", "d2", "p2", 2);
    defer allocator.free(second);
    const data = try concat(allocator, &.{ first, second });
    defer allocator.free(data);

    var file = try TestFile.init(allocator);
    defer file.deinit();
    try file.writeBytes(data);

    var log = try file.open();
    defer log.deinit();
    try testing.expectEqual(first.len, log.end);
    try expectContext(&log, allocator, "a", "d1", "p1", 1);
}

test "replay of operations on missing entries is truncated" {
    const allocator = testing.allocator;

    const update_record = try recordUpdate(allocator, "a", "p", 2);
    defer allocator.free(update_record);
    try expectTruncatedTo(allocator, update_record, 0);

    const delete_record = try recordDelete(allocator, "a");
    defer allocator.free(delete_record);
    try expectTruncatedTo(allocator, delete_record, 0);

    const rename_record = try recordRename(allocator, "a", "b");
    defer allocator.free(rename_record);
    try expectTruncatedTo(allocator, rename_record, 0);

    const redescr_record = try recordRedescr(allocator, "a", "x");
    defer allocator.free(redescr_record);
    try expectTruncatedTo(allocator, redescr_record, 0);
}

test "replay of an overflowing update is truncated" {
    const allocator = testing.allocator;
    const create_record = try recordCreate(allocator, "a", "d", "p", std.math.maxInt(u64));
    defer allocator.free(create_record);
    const update_record = try recordUpdate(allocator, "a", "q", 0);
    defer allocator.free(update_record);
    const data = try concat(allocator, &.{ create_record, update_record });
    defer allocator.free(data);

    var file = try TestFile.init(allocator);
    defer file.deinit();
    try file.writeBytes(data);

    var log = try file.open();
    defer log.deinit();
    try testing.expectEqual(create_record.len, log.end);
    try expectContext(&log, allocator, "a", "d", "p", std.math.maxInt(u64));
}

test "replay rejects malformed rename and redescr payloads" {
    const allocator = testing.allocator;
    const create_record = try recordCreate(allocator, "a", "d", "p", 1);
    defer allocator.free(create_record);

    const rename_payload = try PayloadBuilder.rename(allocator, "a", "b");
    defer allocator.free(rename_payload);
    const rename_trailing = try concat(allocator, &.{ rename_payload, "!" });
    defer allocator.free(rename_trailing);
    const bad_rename = try buildRecord(allocator, op_rename, rename_trailing);
    defer allocator.free(bad_rename);

    const redescr_payload = try PayloadBuilder.redescr(allocator, "a", "x");
    defer allocator.free(redescr_payload);
    const redescr_trailing = try concat(allocator, &.{ redescr_payload, "!" });
    defer allocator.free(redescr_trailing);
    const bad_redescr = try buildRecord(allocator, op_redescr, redescr_trailing);
    defer allocator.free(bad_redescr);

    const missing_field_payload = try PayloadBuilder.delete(allocator, "a");
    defer allocator.free(missing_field_payload);
    const missing_rename_field = try buildRecord(allocator, op_rename, missing_field_payload);
    defer allocator.free(missing_rename_field);
    const missing_redescr_field = try buildRecord(allocator, op_redescr, missing_field_payload);
    defer allocator.free(missing_redescr_field);

    inline for (.{ bad_rename, bad_redescr, missing_rename_field, missing_redescr_field }) |bad| {
        const data = try concat(allocator, &.{ create_record, bad });
        defer allocator.free(data);
        try expectTruncatedTo(allocator, data, create_record.len);
    }
}

test "replay rejects trailing bytes and overlong strings" {
    const allocator = testing.allocator;

    const valid_payload = try PayloadBuilder.create(allocator, "a", "d", "p", 1);
    defer allocator.free(valid_payload);
    const with_trailing = try concat(allocator, &.{ valid_payload, "!" });
    defer allocator.free(with_trailing);
    const trailing_record = try buildRecord(allocator, op_create, with_trailing);
    defer allocator.free(trailing_record);
    try expectTruncatedTo(allocator, trailing_record, 0);

    const overlong = try concat(allocator, &.{ "\x0a", "abc" });
    defer allocator.free(overlong);
    const overlong_record = try buildRecord(allocator, op_create, overlong);
    defer allocator.free(overlong_record);
    try expectTruncatedTo(allocator, overlong_record, 0);
}

test "all operation payloads round-trip through replay" {
    const allocator = testing.allocator;

    const create_record = try recordCreate(allocator, "a", "da", "pa", 1);
    defer allocator.free(create_record);
    const update_record = try recordUpdate(allocator, "a", "pb", 2);
    defer allocator.free(update_record);
    const rename_record = try recordRename(allocator, "a", "b");
    defer allocator.free(rename_record);
    const redescr_record = try recordRedescr(allocator, "b", "db");
    defer allocator.free(redescr_record);
    const other_record = try recordCreate(allocator, "c", "dc", "pc", 1);
    defer allocator.free(other_record);
    const delete_record = try recordDelete(allocator, "c");
    defer allocator.free(delete_record);

    const data = try concat(allocator, &.{
        create_record,
        update_record,
        rename_record,
        redescr_record,
        other_record,
        delete_record,
    });
    defer allocator.free(data);

    var file = try TestFile.init(allocator);
    defer file.deinit();
    try file.writeBytes(data);

    var log = try file.open();
    defer log.deinit();
    try testing.expectEqual(data.len, log.end);
    try expectContext(&log, allocator, "b", "db", "pb", 2);
    try testing.expectError(error.NotFound, log.read(allocator, "a"));
    try testing.expectError(error.NotFound, log.read(allocator, "c"));
}

test "live create, update and redescr versions" {
    const allocator = testing.allocator;
    var file = try TestFile.init(allocator);
    defer file.deinit();

    var log = try file.open();
    try log.create("p1", "one", "d1");
    try expectContext(&log, allocator, "one", "d1", "p1", 1);

    try log.update("p2", "one");
    try expectContext(&log, allocator, "one", "d1", "p2", 2);

    try log.update("p3", "one");
    try expectContext(&log, allocator, "one", "d1", "p3", 3);

    try log.redescr("one", "d2");
    try expectContext(&log, allocator, "one", "d2", "p3", 3);

    try log.squash();
    try expectContext(&log, allocator, "one", "d2", "p3", 3);
    log.deinit();

    var again = try file.open();
    defer again.deinit();
    try expectContext(&again, allocator, "one", "d2", "p3", 3);
}

test "update of a max version context overflows without writing" {
    const allocator = testing.allocator;
    var file = try TestFile.init(allocator);
    defer file.deinit();

    const record = try recordCreate(allocator, "n", "d", "p", std.math.maxInt(u64));
    defer allocator.free(record);
    try file.writeBytes(record);

    var log = try file.open();
    defer log.deinit();

    const before = try file.bytes();
    defer allocator.free(before);

    try testing.expectError(error.VersionOverflow, log.update("q", "n"));

    const after = try file.bytes();
    defer allocator.free(after);
    try testing.expectEqualSlices(u8, before, after);
    try expectContext(&log, allocator, "n", "d", "p", std.math.maxInt(u64));
}

test "live operations report errors" {
    const allocator = testing.allocator;
    var file = try TestFile.init(allocator);
    defer file.deinit();

    var log = try file.open();
    defer log.deinit();

    try log.create("p1", "one", "d1");
    try testing.expectError(error.NameExists, log.create("p2", "one", "d2"));
    try testing.expectError(error.NotFound, log.update("p", "missing"));
    try testing.expectError(error.NotFound, log.delete("missing"));
    try testing.expectError(error.NotFound, log.read(allocator, "missing"));
    try testing.expectError(error.NotFound, log.redescr("missing", "x"));
    try testing.expectError(error.NotFound, log.rename("missing", "x"));

    try log.create("p2", "two", "d2");
    try testing.expectError(error.NameExists, log.rename("one", "two"));

    try log.delete("two");
    try testing.expectError(error.NotFound, log.read(allocator, "two"));
}

test "rename to the same name appends a record and leaves one history version" {
    const allocator = testing.allocator;
    var file = try TestFile.init(allocator);
    defer file.deinit();

    var log = try file.open();
    defer log.deinit();

    try log.create("p", "one", "d");
    const before = log.end;
    try log.rename("one", "one");
    try testing.expect(log.end > before);
    try expectContext(&log, allocator, "one", "d", "p", 1);

    const history = try log.history(allocator, "one");
    defer freeList(allocator, history);
    try testing.expectEqual(@as(usize, 1), history.len);
    try testing.expectEqualStrings("one", history[0].name);
    try testing.expectEqualStrings("d", history[0].descr);
    try testing.expectEqualStrings("p", history[0].path);
    try testing.expectEqual(@as(u64, 1), history[0].version);
}

test "redescr to the same description is allowed and appends" {
    const allocator = testing.allocator;
    var file = try TestFile.init(allocator);
    defer file.deinit();

    var log = try file.open();
    defer log.deinit();

    try log.create("p", "one", "d");
    const before = log.end;
    try log.redescr("one", "d");
    try testing.expect(log.end > before);
    try expectContext(&log, allocator, "one", "d", "p", 1);
}

test "rename keeps description and version" {
    const allocator = testing.allocator;
    var file = try TestFile.init(allocator);
    defer file.deinit();

    var log = try file.open();
    try log.create("p", "one", "d");
    try log.update("q", "one");
    try log.rename("one", "uno");
    try expectContext(&log, allocator, "uno", "d", "q", 2);
    log.deinit();

    var again = try file.open();
    defer again.deinit();
    try expectContext(&again, allocator, "uno", "d", "q", 2);
}

test "redescr replaces the description and keeps the name" {
    const allocator = testing.allocator;
    var file = try TestFile.init(allocator);
    defer file.deinit();

    var log = try file.open();
    try log.create("p", "one", "d1");
    try log.redescr("one", "");
    try expectContext(&log, allocator, "one", "", "p", 1);
    try log.redescr("one", "d2");
    try expectContext(&log, allocator, "one", "d2", "p", 1);
    log.deinit();

    var again = try file.open();
    defer again.deinit();
    try expectContext(&again, allocator, "one", "d2", "p", 1);
}

test "redescr then rename keeps the description across reopening" {
    const allocator = testing.allocator;
    var file = try TestFile.init(allocator);
    defer file.deinit();

    var log = try file.open();
    try log.create("p", "one", "d1");
    try log.redescr("one", "d2");
    try log.rename("one", "uno");
    try expectContext(&log, allocator, "uno", "d2", "p", 1);
    log.deinit();

    var again = try file.open();
    defer again.deinit();
    try expectContext(&again, allocator, "uno", "d2", "p", 1);

    const history = try again.history(allocator, "uno");
    defer freeList(allocator, history);
    try testing.expectEqual(@as(usize, 1), history.len);
    try testing.expectEqualStrings("uno", history[0].name);
    try testing.expectEqualStrings("d2", history[0].descr);
    try testing.expectEqualStrings("p", history[0].path);
    try testing.expectEqual(@as(u64, 1), history[0].version);
}

test "rename then redescr keeps both across reopening" {
    const allocator = testing.allocator;
    var file = try TestFile.init(allocator);
    defer file.deinit();

    var log = try file.open();
    try log.create("p", "one", "d1");
    try log.rename("one", "uno");
    try log.redescr("uno", "d2");
    try expectContext(&log, allocator, "uno", "d2", "p", 1);
    log.deinit();

    var again = try file.open();
    defer again.deinit();
    try expectContext(&again, allocator, "uno", "d2", "p", 1);
    try testing.expectError(error.NotFound, again.read(allocator, "one"));

    const history = try again.history(allocator, "uno");
    defer freeList(allocator, history);
    try testing.expectEqual(@as(usize, 1), history.len);
    try testing.expectEqualStrings("uno", history[0].name);
    try testing.expectEqualStrings("d2", history[0].descr);
    try testing.expectEqualStrings("p", history[0].path);
    try testing.expectEqual(@as(u64, 1), history[0].version);
}

test "empty names, descriptions and paths are accepted" {
    const allocator = testing.allocator;
    var file = try TestFile.init(allocator);
    defer file.deinit();

    var log = try file.open();
    try log.create("", "", "");
    try expectContext(&log, allocator, "", "", "", 1);

    try log.update("", "");
    try expectContext(&log, allocator, "", "", "", 2);

    try log.redescr("", "");
    try expectContext(&log, allocator, "", "", "", 2);
    log.deinit();

    var again = try file.open();
    defer again.deinit();
    try expectContext(&again, allocator, "", "", "", 2);
}

test "read and list results are independent of mutations" {
    const allocator = testing.allocator;
    var file = try TestFile.init(allocator);
    defer file.deinit();

    var log = try file.open();
    defer log.deinit();

    try log.create("p1", "one", "d1");
    var snapshot = try log.read(allocator, "one");
    defer snapshot.deinit(allocator);
    const listed = try log.list(allocator, "");
    defer freeList(allocator, listed);

    try log.update("p2", "one");
    try log.rename("one", "uno");
    try log.redescr("uno", "d2");
    try log.create("p3", "three", "d3");

    try testing.expectEqualStrings("one", snapshot.name);
    try testing.expectEqualStrings("d1", snapshot.descr);
    try testing.expectEqualStrings("p1", snapshot.path);
    try testing.expectEqual(@as(u64, 1), snapshot.version);

    try testing.expectEqual(@as(usize, 1), listed.len);
    try testing.expectEqualStrings("one", listed[0].name);
    try testing.expectEqualStrings("d1", listed[0].descr);
    try testing.expectEqualStrings("p1", listed[0].path);
    try testing.expectEqual(@as(u64, 1), listed[0].version);

    try expectContext(&log, allocator, "uno", "d2", "p2", 2);
}

test "list filters by prefix and sorts by bytes" {
    const allocator = testing.allocator;
    var file = try TestFile.init(allocator);
    defer file.deinit();

    var log = try file.open();
    defer log.deinit();

    const names = [_][]const u8{ "b", "A", "a!", "a", "abc", "z" };
    for (names) |name| try log.create("p", name, "");

    const all = try log.list(allocator, "");
    defer freeList(allocator, all);
    const expected = [_][]const u8{ "A", "a", "a!", "abc", "b", "z" };
    try testing.expectEqual(expected.len, all.len);
    for (expected, 0..) |name, index| try testing.expectEqualStrings(name, all[index].name);

    const prefixed = try log.list(allocator, "a");
    defer freeList(allocator, prefixed);
    try testing.expectEqual(@as(usize, 3), prefixed.len);
    try testing.expectEqualStrings("a", prefixed[0].name);
    try testing.expectEqualStrings("a!", prefixed[1].name);
    try testing.expectEqualStrings("abc", prefixed[2].name);

    const none = try log.list(allocator, "zzz");
    defer freeList(allocator, none);
    try testing.expectEqual(@as(usize, 0), none.len);
}

test "history returns every version of a context" {
    const allocator = testing.allocator;
    var file = try TestFile.init(allocator);
    defer file.deinit();

    var log = try file.open();
    defer log.deinit();

    try log.create("p1", "one", "d1");
    try log.create("q1", "two", "e1");
    try log.update("p2", "one");
    try log.update("q2", "two");
    try log.redescr("one", "d2");

    const one = try log.history(allocator, "one");
    defer freeList(allocator, one);
    try testing.expectEqual(@as(usize, 2), one.len);
    try testing.expectEqualStrings("one", one[0].name);
    try testing.expectEqualStrings("d1", one[0].descr);
    try testing.expectEqualStrings("p1", one[0].path);
    try testing.expectEqual(@as(u64, 1), one[0].version);
    try testing.expectEqualStrings("one", one[1].name);
    try testing.expectEqualStrings("d2", one[1].descr);
    try testing.expectEqualStrings("p2", one[1].path);
    try testing.expectEqual(@as(u64, 2), one[1].version);

    const two = try log.history(allocator, "two");
    defer freeList(allocator, two);
    try testing.expectEqual(@as(usize, 2), two.len);
    try testing.expectEqualStrings("q1", two[0].path);
    try testing.expectEqual(@as(u64, 1), two[0].version);
    try testing.expectEqualStrings("q2", two[1].path);
    try testing.expectEqual(@as(u64, 2), two[1].version);

    try testing.expectError(error.NotFound, log.history(allocator, "missing"));
}

test "rename starts a new history epoch" {
    const allocator = testing.allocator;
    var file = try TestFile.init(allocator);
    defer file.deinit();

    var log = try file.open();
    defer log.deinit();

    try log.create("p1", "one", "d1");
    try log.create("q1", "two", "e1");
    try log.update("p2", "one");
    try log.rename("one", "uno");
    try log.redescr("uno", "d2");

    try testing.expectError(error.NotFound, log.history(allocator, "one"));

    const renamed = try log.history(allocator, "uno");
    defer freeList(allocator, renamed);
    try testing.expectEqual(@as(usize, 1), renamed.len);
    try testing.expectEqualStrings("uno", renamed[0].name);
    try testing.expectEqualStrings("d2", renamed[0].descr);
    try testing.expectEqualStrings("p2", renamed[0].path);
    try testing.expectEqual(@as(u64, 2), renamed[0].version);

    try log.delete("uno");
    try testing.expectError(error.NotFound, log.history(allocator, "uno"));

    try log.create("p3", "uno", "d3");
    const recreated = try log.history(allocator, "uno");
    defer freeList(allocator, recreated);
    try testing.expectEqual(@as(usize, 1), recreated.len);
    try testing.expectEqualStrings("p3", recreated[0].path);
    try testing.expectEqualStrings("d3", recreated[0].descr);
    try testing.expectEqual(@as(u64, 1), recreated[0].version);
}

test "rename preserves version and description" {
    const allocator = testing.allocator;
    var file = try TestFile.init(allocator);
    defer file.deinit();

    var log = try file.open();
    defer log.deinit();

    try log.create("p1", "one", "d1");
    try log.update("p2", "one");
    try log.rename("one", "uno");

    const renamed = try log.history(allocator, "uno");
    defer freeList(allocator, renamed);
    try testing.expectEqual(@as(usize, 1), renamed.len);
    try testing.expectEqualStrings("d1", renamed[0].descr);
    try testing.expectEqualStrings("p2", renamed[0].path);
    try testing.expectEqual(@as(u64, 2), renamed[0].version);

    try log.update("p3", "uno");
    try expectContext(&log, allocator, "uno", "d1", "p3", 3);
}

test "rename then update keeps both new-epoch versions" {
    const allocator = testing.allocator;
    var file = try TestFile.init(allocator);
    defer file.deinit();

    var log = try file.open();
    defer log.deinit();

    try log.create("p1", "one", "d1");
    try log.update("p2", "one");
    try log.rename("one", "uno");
    try log.update("p3", "uno");

    const history = try log.history(allocator, "uno");
    defer freeList(allocator, history);
    try testing.expectEqual(@as(usize, 2), history.len);
    try testing.expectEqualStrings("uno", history[0].name);
    try testing.expectEqualStrings("d1", history[0].descr);
    try testing.expectEqualStrings("p2", history[0].path);
    try testing.expectEqual(@as(u64, 2), history[0].version);
    try testing.expectEqualStrings("uno", history[1].name);
    try testing.expectEqualStrings("d1", history[1].descr);
    try testing.expectEqualStrings("p3", history[1].path);
    try testing.expectEqual(@as(u64, 3), history[1].version);
}

test "rename survives squash and reopen" {
    const allocator = testing.allocator;
    var file = try TestFile.init(allocator);
    defer file.deinit();

    var log = try file.open();
    try log.create("p1", "one", "d1");
    try log.update("p2", "one");
    try log.rename("one", "uno");
    try log.squash();

    const squashed = try log.history(allocator, "uno");
    defer freeList(allocator, squashed);
    try testing.expectEqual(@as(usize, 1), squashed.len);
    try testing.expectEqualStrings("uno", squashed[0].name);
    try testing.expectEqualStrings("d1", squashed[0].descr);
    try testing.expectEqualStrings("p2", squashed[0].path);
    try testing.expectEqual(@as(u64, 2), squashed[0].version);
    log.deinit();

    var again = try file.open();
    defer again.deinit();
    try expectContext(&again, allocator, "uno", "d1", "p2", 2);
    try testing.expectError(error.NotFound, again.history(allocator, "one"));

    const reloaded = try again.history(allocator, "uno");
    defer freeList(allocator, reloaded);
    try testing.expectEqual(@as(usize, 1), reloaded.len);
    try testing.expectEqualStrings("p2", reloaded[0].path);
    try testing.expectEqual(@as(u64, 2), reloaded[0].version);
}

test "history is rebuilt from the compacted log" {
    const allocator = testing.allocator;
    var file = try TestFile.init(allocator);
    defer file.deinit();

    var log = try file.open();
    try log.create("p1", "one", "d1");
    try log.update("p2", "one");
    try log.squash();

    const squashed = try log.history(allocator, "one");
    defer freeList(allocator, squashed);
    try testing.expectEqual(@as(usize, 1), squashed.len);
    try testing.expectEqualStrings("p2", squashed[0].path);
    try testing.expectEqual(@as(u64, 2), squashed[0].version);
    log.deinit();

    var again = try file.open();
    defer again.deinit();
    const reloaded = try again.history(allocator, "one");
    defer freeList(allocator, reloaded);
    try testing.expectEqual(@as(usize, 1), reloaded.len);
    try testing.expectEqualStrings("p2", reloaded[0].path);
    try testing.expectEqualStrings("d1", reloaded[0].descr);
    try testing.expectEqual(@as(u64, 2), reloaded[0].version);
}

test "history after rename and redescr survives squash" {
    const allocator = testing.allocator;
    var file = try TestFile.init(allocator);
    defer file.deinit();

    var log = try file.open();
    try log.create("p1", "one", "d1");
    try log.update("p2", "one");
    try log.rename("one", "uno");
    try log.redescr("uno", "d2");
    try log.squash();

    const squashed = try log.history(allocator, "uno");
    defer freeList(allocator, squashed);
    try testing.expectEqual(@as(usize, 1), squashed.len);
    try testing.expectEqualStrings("uno", squashed[0].name);
    try testing.expectEqualStrings("d2", squashed[0].descr);
    try testing.expectEqualStrings("p2", squashed[0].path);
    try testing.expectEqual(@as(u64, 2), squashed[0].version);
    log.deinit();

    var again = try file.open();
    defer again.deinit();
    try expectContext(&again, allocator, "uno", "d2", "p2", 2);
    try testing.expectError(error.NotFound, again.history(allocator, "one"));

    const reloaded = try again.history(allocator, "uno");
    defer freeList(allocator, reloaded);
    try testing.expectEqual(@as(usize, 1), reloaded.len);
    try testing.expectEqualStrings("d2", reloaded[0].descr);
}

test "squash compacts live entries and preserves state" {
    const allocator = testing.allocator;
    var file = try TestFile.init(allocator);
    defer file.deinit();

    var log = try file.open();
    try log.create("p1", "one", "d1");
    try log.create("p2", "two", "d2");
    try log.create("p3", "three", "d3");
    try log.delete("two");
    try log.update("p1b", "one");
    log.deinit();

    const before = try file.bytes();
    defer allocator.free(before);

    var log2 = try file.open();
    try log2.squash();
    try expectContext(&log2, allocator, "one", "d1", "p1b", 2);
    try expectContext(&log2, allocator, "three", "d3", "p3", 1);

    const after = try file.bytes();
    defer allocator.free(after);
    try testing.expect(after.len < before.len);

    const tmp_path = try file.tmpPath();
    defer allocator.free(tmp_path);
    try testing.expectError(error.FileNotFound, Dir.deleteFileAbsolute(testing.io, tmp_path));

    log2.deinit();

    var log3 = try file.open();
    defer log3.deinit();
    const listed = try log3.list(allocator, "");
    defer freeList(allocator, listed);
    try testing.expectEqual(@as(usize, 2), listed.len);
    try testing.expectEqualStrings("one", listed[0].name);
    try testing.expectEqualStrings("three", listed[1].name);
}

test "squash removes a stale temporary file" {
    const allocator = testing.allocator;
    var file = try TestFile.init(allocator);
    defer file.deinit();

    const tmp_path = try file.tmpPath();
    defer allocator.free(tmp_path);

    var log = try file.open();
    defer log.deinit();
    try log.create("p", "n", "d");
    try writeFileBytes(tmp_path, "stale");

    try log.squash();
    try testing.expectError(error.FileNotFound, Dir.deleteFileAbsolute(testing.io, tmp_path));
    try expectContext(&log, allocator, "n", "d", "p", 1);
}

test "squash failure before rename leaves the log usable" {
    const allocator = testing.allocator;
    var file = try TestFile.init(allocator);
    defer file.deinit();

    const tmp_path = try file.tmpPath();
    defer allocator.free(tmp_path);

    var log = try file.open();
    defer log.deinit();
    try log.create("p", "n", "d");

    try Dir.createDirAbsolute(testing.io, tmp_path, .default_dir);
    defer Dir.deleteDirAbsolute(testing.io, tmp_path) catch {};

    try testing.expectError(error.IsDir, log.squash());
    try expectContext(&log, allocator, "n", "d", "p", 1);
    try log.create("q", "m", "e");
    try expectContext(&log, allocator, "m", "e", "q", 1);
}

test "init, mutate, deinit, init yields the same state" {
    const allocator = testing.allocator;
    var file = try TestFile.init(allocator);
    defer file.deinit();

    var log = try file.open();
    try log.create("p", "n", "d");
    try log.create("q", "m", "e");
    log.deinit();

    var again = try file.open();
    defer again.deinit();
    try expectContext(&again, allocator, "n", "d", "p", 1);
    try expectContext(&again, allocator, "m", "e", "q", 1);
}

test "init after external truncation appends at the truncated end" {
    const allocator = testing.allocator;
    var file = try TestFile.init(allocator);
    defer file.deinit();

    var log = try file.open();
    try log.create("p1", "one", "d1");
    const first_len = log.end;
    try log.create("p2", "two", "d2");
    log.deinit();

    try truncateFile(file.path, first_len);

    var again = try file.open();
    try testing.expectEqual(first_len, again.end);
    const listed = try again.list(allocator, "");
    defer freeList(allocator, listed);
    try testing.expectEqual(@as(usize, 1), listed.len);
    try testing.expectEqualStrings("one", listed[0].name);

    try again.create("p3", "three", "d3");
    try testing.expect(again.end > first_len);
    again.deinit();

    var third = try file.open();
    defer third.deinit();
    const final_list = try third.list(allocator, "");
    defer freeList(allocator, final_list);
    try testing.expectEqual(@as(usize, 2), final_list.len);
}

test "second init fails while the first is live" {
    const allocator = testing.allocator;
    var file = try TestFile.init(allocator);
    defer file.deinit();

    var log = try file.open();
    try log.create("p", "n", "d");

    var second: Log = undefined;
    try testing.expectError(error.Locked, second.init(allocator, testing.io, file.path));

    log.deinit();

    var third = try file.open();
    defer third.deinit();
    try expectContext(&third, allocator, "n", "d", "p", 1);
}

test "openReadOnly keeps a partial tail without truncating" {
    const allocator = testing.allocator;
    const record = try recordCreate(allocator, "a", "da", "pa", 1);
    defer allocator.free(record);
    const data = try concat(allocator, &.{ record, "xyz" });
    defer allocator.free(data);

    var file = try TestFile.init(allocator);
    defer file.deinit();
    try file.writeBytes(data);

    var log: Log = undefined;
    try log.openReadOnly(allocator, testing.io, file.path);
    defer log.deinit();

    try testing.expectEqual(record.len, log.end);
    try expectFileBytes(allocator, &file, data);
    try expectContext(&log, allocator, "a", "da", "pa", 1);
}

test "openReadOnly succeeds while the writable log is locked" {
    const allocator = testing.allocator;
    var file = try TestFile.init(allocator);
    defer file.deinit();

    var writer = try file.open();
    try writer.create("p", "n", "d");

    var reader: Log = undefined;
    try reader.openReadOnly(allocator, testing.io, file.path);
    defer reader.deinit();

    const listed = try reader.list(allocator, "");
    defer freeList(allocator, listed);
    try testing.expectEqual(@as(usize, 1), listed.len);
    try testing.expectEqualStrings("n", listed[0].name);

    writer.deinit();
}

test "openReadOnly does not create a missing log" {
    const allocator = testing.allocator;
    var file = try TestFile.init(allocator);
    defer file.deinit();

    var log: Log = undefined;
    try testing.expectError(
        error.FileNotFound,
        log.openReadOnly(allocator, testing.io, file.path),
    );
    try testing.expectError(
        error.FileNotFound,
        Dir.statFile(Dir.cwd(), testing.io, file.path, .{}),
    );
}

test "openReadOnly rejects every write" {
    const allocator = testing.allocator;
    var file = try TestFile.init(allocator);
    defer file.deinit();
    try file.writeBytes("");

    var log: Log = undefined;
    try log.openReadOnly(allocator, testing.io, file.path);
    defer log.deinit();

    try testing.expectError(error.LogUnusable, log.create("p", "n", "d"));
    try testing.expectError(error.LogUnusable, log.update("p", "n"));
    try testing.expectError(error.LogUnusable, log.delete("n"));
    try testing.expectError(error.LogUnusable, log.rename("n", "m"));
    try testing.expectError(error.LogUnusable, log.redescr("n", "d"));
    try testing.expectError(error.LogUnusable, log.squash());
}
