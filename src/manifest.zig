const std = @import("std");
const json = std.json;

pub const Context = struct {
    name: []const u8,
    version: u64,
    path: []const u8,
};

const Stored = struct {
    version: u64,
    path: []const u8,
};

pub const Manifest = struct {
    pub const ErrorUnmarshal = json.ParseError(json.Scanner);

    allocator: std.mem.Allocator,
    contexts: std.StringHashMap(Context),

    pub fn init(self: *Manifest, allocator: std.mem.Allocator) std.mem.Allocator.Error!void {
        self.allocator = allocator;
        self.contexts = std.StringHashMap(Context).init(allocator);
    }

    pub fn deinit(self: *Manifest) void {
        self.clear();
        self.contexts.deinit();
    }

    pub fn marshal(self: *Manifest, allocator: std.mem.Allocator) (std.Io.Writer.Error || std.mem.Allocator.Error)![]const u8 {
        var out: std.Io.Writer.Allocating = .init(allocator);
        errdefer out.deinit();

        const names = try allocator.alloc([]const u8, self.contexts.count());
        defer allocator.free(names);

        var index: usize = 0;
        var entries = self.contexts.iterator();
        while (entries.next()) |entry| : (index += 1) {
            names[index] = entry.key_ptr.*;
        }
        std.mem.sort([]const u8, names, {}, lessThanName);

        try writeManifest(&self.contexts, names, &out.writer);

        return try out.toOwnedSlice();
    }

    pub fn unmarshal(self: *Manifest, data: []const u8) ErrorUnmarshal!void {
        const parsed = try json.parseFromSlice(json.ArrayHashMap(Stored), self.allocator, data, .{
            .duplicate_field_behavior = .use_last,
            .ignore_unknown_fields = true,
        });
        defer parsed.deinit();

        var staged = std.StringHashMap(Context).init(self.allocator);
        errdefer {
            var staged_entries = staged.iterator();
            while (staged_entries.next()) |entry| {
                self.allocator.free(entry.value_ptr.name);
                self.allocator.free(entry.value_ptr.path);
            }
            staged.deinit();
        }

        var source = parsed.value.map.iterator();
        while (source.next()) |entry| {
            const name = try self.allocator.dupe(u8, entry.key_ptr.*);
            errdefer self.allocator.free(name);
            const path = try self.allocator.dupe(u8, entry.value_ptr.path);
            errdefer self.allocator.free(path);

            try putOwned(&staged, name, entry.value_ptr.version, path);
        }

        self.clear();
        self.contexts.deinit();
        self.contexts = staged;
    }

    pub fn append(self: *Manifest, name: []const u8, version: u64, path: []const u8) std.mem.Allocator.Error!void {
        const name_copy = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(name_copy);
        const path_copy = try self.allocator.dupe(u8, path);
        errdefer self.allocator.free(path_copy);

        try putOwned(&self.contexts, name_copy, version, path_copy);
    }

    pub fn clear(self: *Manifest) void {
        var entries = self.contexts.iterator();
        while (entries.next()) |entry| {
            self.allocator.free(entry.value_ptr.name);
            self.allocator.free(entry.value_ptr.path);
        }
        self.contexts.clearRetainingCapacity();
    }
};

fn writeManifest(
    contexts: *const std.StringHashMap(Context),
    names: []const []const u8,
    writer: *std.Io.Writer,
) std.Io.Writer.Error!void {
    var stringify: json.Stringify = .{
        .writer = writer,
        .options = .{ .whitespace = .indent_2 },
    };

    try stringify.beginObject();
    for (names) |name| {
        const context = contexts.get(name).?;
        try stringify.objectField(name);
        try stringify.write(Stored{
            .version = context.version,
            .path = context.path,
        });
    }
    try stringify.endObject();
}

fn putOwned(
    contexts: *std.StringHashMap(Context),
    name: []u8,
    version: u64,
    path: []u8,
) std.mem.Allocator.Error!void {
    const allocator = contexts.allocator;

    const gop = try contexts.getOrPut(name);
    if (gop.found_existing) {
        allocator.free(name);
        allocator.free(gop.value_ptr.path);
    }

    gop.value_ptr.* = .{
        .name = gop.key_ptr.*,
        .version = version,
        .path = path,
    };
}

fn lessThanName(_: void, lhs: []const u8, rhs: []const u8) bool {
    return std.mem.order(u8, lhs, rhs) == .lt;
}

fn expectContext(manifest: *Manifest, name: []const u8, version: u64, path: []const u8) !void {
    const context = manifest.contexts.get(name) orelse return error.MissingContext;
    try std.testing.expectEqualStrings(name, context.name);
    try std.testing.expectEqual(version, context.version);
    try std.testing.expectEqualStrings(path, context.path);
}

test "marshal writes indented json" {
    const allocator = std.testing.allocator;

    var manifest: Manifest = undefined;
    try manifest.init(allocator);
    defer manifest.deinit();

    try manifest.append("one", 1, ".contexts/one.md");

    const data = try manifest.marshal(allocator);
    defer allocator.free(data);

    try std.testing.expectEqualStrings(
        \\{
        \\  "one": {
        \\    "version": 1,
        \\    "path": ".contexts/one.md"
        \\  }
        \\}
    , data);
}

test "marshal writes empty manifest" {
    const allocator = std.testing.allocator;

    var manifest: Manifest = undefined;
    try manifest.init(allocator);
    defer manifest.deinit();

    const data = try manifest.marshal(allocator);
    defer allocator.free(data);

    try std.testing.expectEqualStrings("{}", data);
}

test "marshal sorts contexts by name" {
    const allocator = std.testing.allocator;

    var manifest: Manifest = undefined;
    try manifest.init(allocator);
    defer manifest.deinit();

    try manifest.append("zeta", 3, "z.md");
    try manifest.append("alpha", 1, "a.md");
    try manifest.append("beta", 2, "b.md");

    const data = try manifest.marshal(allocator);
    defer allocator.free(data);

    const alpha = std.mem.indexOf(u8, data, "\"alpha\"").?;
    const beta = std.mem.indexOf(u8, data, "\"beta\"").?;
    const zeta = std.mem.indexOf(u8, data, "\"zeta\"").?;
    try std.testing.expect(alpha < beta);
    try std.testing.expect(beta < zeta);
}

test "append replaces an existing context" {
    const allocator = std.testing.allocator;

    var manifest: Manifest = undefined;
    try manifest.init(allocator);
    defer manifest.deinit();

    try manifest.append("one", 1, "a.md");
    try manifest.append("one", 2, "b.md");

    try std.testing.expectEqual(@as(usize, 1), manifest.contexts.count());
    try expectContext(&manifest, "one", 2, "b.md");
}

test "unmarshal reads contexts" {
    const allocator = std.testing.allocator;

    var manifest: Manifest = undefined;
    try manifest.init(allocator);
    defer manifest.deinit();

    try manifest.unmarshal(
        \\{
        \\  "one": {
        \\    "version": 1,
        \\    "path": ".contexts/one.md"
        \\  },
        \\  "two": {
        \\    "version": 7,
        \\    "path": ".contexts/two.md"
        \\  }
        \\}
    );

    try std.testing.expectEqual(@as(usize, 2), manifest.contexts.count());
    try expectContext(&manifest, "one", 1, ".contexts/one.md");
    try expectContext(&manifest, "two", 7, ".contexts/two.md");
}

test "marshal and unmarshal round trip" {
    const allocator = std.testing.allocator;

    var original: Manifest = undefined;
    try original.init(allocator);
    defer original.deinit();

    try original.append("alpha", 1, "a.md");
    try original.append("beta", 2, "b.md");

    const data = try original.marshal(allocator);
    defer allocator.free(data);

    var restored: Manifest = undefined;
    try restored.init(allocator);
    defer restored.deinit();

    try restored.unmarshal(data);

    try std.testing.expectEqual(@as(usize, 2), restored.contexts.count());
    try expectContext(&restored, "alpha", 1, "a.md");
    try expectContext(&restored, "beta", 2, "b.md");
}

test "unmarshal replaces previous contents" {
    const allocator = std.testing.allocator;

    var manifest: Manifest = undefined;
    try manifest.init(allocator);
    defer manifest.deinit();

    try manifest.append("stale", 1, "stale.md");
    try manifest.unmarshal(
        \\{"fresh":{"version":2,"path":"fresh.md"}}
    );

    try std.testing.expectEqual(@as(usize, 1), manifest.contexts.count());
    try std.testing.expect(manifest.contexts.get("stale") == null);
    try expectContext(&manifest, "fresh", 2, "fresh.md");
}

test "unmarshal rejects malformed json" {
    const allocator = std.testing.allocator;

    var manifest: Manifest = undefined;
    try manifest.init(allocator);
    defer manifest.deinit();

    try std.testing.expectError(error.UnexpectedEndOfInput, manifest.unmarshal("{"));
}

test "unmarshal ignores unknown fields" {
    const allocator = std.testing.allocator;

    var manifest: Manifest = undefined;
    try manifest.init(allocator);
    defer manifest.deinit();

    try manifest.unmarshal(
        \\{"one":{"version":1,"path":"one.md","extra":true}}
    );

    try expectContext(&manifest, "one", 1, "one.md");
}
