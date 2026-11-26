const std = @import("std");
const Io = std.Io;
const dap = @import("dap");

const store_module = @import("store.zig");
const context_create = @import("context_create.zig");
const context_update = @import("context_update.zig");
const context_delete = @import("context_delete.zig");
const context_modify = @import("context_modify.zig");
const context_list = @import("context_list.zig");
const project_apply = @import("project_apply.zig");
const project_upgrade = @import("project_upgrade.zig");

const Store = store_module.Store;

const app_def = .{
    .apply = dap.Command(
        .{ .help = "Add given context into the current project.", .i18n = "apply" },
        .{
            .name = dap.Argument(dap.String){
                .help = "Existing context name.",
                .i18n = "apply_name",
                .validation = validateName,
                .completion = dap.Completion.custom(completeContextNames),
            },
            .path = dap.Argument(dap.String){
                .help = "A file name to store context into.",
                .i18n = "apply_path",
                .validation = dap.Validate.stringNotEmpty,
                .completion = dap.Completion.fs(.{ .root = ".contexts" }),
            },
        },
    ),
    .upgrade = dap.Command(
        .{ .help = "Upgrade project's contexts to their latest versions.", .i18n = "upgrade" },
        .{},
    ),
    .create = dap.Command(
        .{ .help = "Create new context in the storage.", .i18n = "create" },
        .{
            .path = dap.Argument(dap.String){
                .help = "Context file path.",
                .i18n = "create_path",
            },
            .name = dap.Flag(dap.String){
                .short = "n",
                .help = "Name to stash context under.",
                .i18n = "create_name",
                .validation = validateName,
            },
            .description = dap.Flag(dap.String){
                .short = "d",
                .help = "Description of context.",
                .i18n = "create_description",
                .validation = validateDescription,
            },
        },
    ),
    .update = dap.Command(
        .{ .help = "Update existing context in the storage.", .i18n = "update" },
        .{
            .name = dap.Argument(dap.String){
                .help = "An existing context name.",
                .i18n = "update_name",
                .validation = validateName,
                .completion = dap.Completion.custom(completeContextNames),
            },
            .path = dap.Argument(dap.String){
                .help = "Context file path.",
                .i18n = "update_path",
            },
        },
    ),
    .delete = dap.Command(
        .{ .help = "Remove given context from the storage.", .i18n = "delete" },
        .{
            .name = dap.Argument(dap.String){
                .help = "An existing context name.",
                .i18n = "delete_name",
                .validation = validateName,
                .completion = dap.Completion.custom(completeContextNames),
            },
        },
    ),
    .modify = dap.Command(
        .{ .help = "Change name and/or description of the existing context.", .i18n = "modify" },
        .{
            .name = dap.Argument(dap.String){
                .help = "An existing context name.",
                .i18n = "modify_name",
                .validation = validateName,
                .completion = dap.Completion.custom(completeContextNames),
            },
            .ctx_name = dap.Optional(dap.Flag(dap.String){
                .short = "n",
                .long = "name",
                .help = "Modified name.",
                .i18n = "modify_ctx_name",
                .validation = validateName,
            }),
            .ctx_description = dap.Optional(dap.Flag(dap.String){
                .short = "d",
                .long = "description",
                .help = "Modified description.",
                .i18n = "modify_ctx_description",
                .validation = validateDescription,
            }),
        },
    ),
    .list = dap.Command(
        .{ .help = "List all contexts in the storage.", .i18n = "list" },
        .{},
    ),
    .completion = dap.Command(
        .{ .help = "Show or install shell completion script.", .i18n = "completion" },
        .{
            .shell = dap.Argument(dap.Completion.ShellType){
                .help = "Shell type.",
                .i18n = "completion_shell",
            },
            .install = dap.Flag(bool){
                .short = "i",
                .help = "Install script instead of showing it.",
                .i18n = "completion_install",
            },
        },
    ),
};

const app_name = "llmctx";

var process_state: ?std.process.Init = null;

const CLI = dap.generate(
    dap.App{ .name = app_name, .help = "LLM contexts management tool.", .help_renderer = .{ .highlight = .color } },
    app_def,
);

const Subject = struct {
    name: []const u8 = "",
    path: []const u8 = "",
    manifest: []const u8 = ".contexts/manifest.json",
};

fn reportError(warn: *Io.Writer, err: anyerror, subject: Subject) void {
    (switch (err) {
        error.NameExists => warn.print(
            "error: context '{s}' already exists\n",
            .{subject.name},
        ),
        error.NotFound => warn.print(
            "error: context '{s}' not found\n",
            .{subject.name},
        ),
        error.Locked => warn.print(
            "error: storage is busy, another llmctx process is running\n",
            .{},
        ),
        error.CacheDirUnavailable => warn.print(
            "error: cannot determine cache directory, set XDG_CACHE_HOME or HOME\n",
            .{},
        ),
        error.PathClaimed => warn.print(
            "error: path '{s}' is already used by another context\n",
            .{subject.path},
        ),
        error.InvalidManifest => warn.print(
            "error: invalid manifest: {s}\n",
            .{subject.manifest},
        ),
        error.ManifestTooLarge => warn.print(
            "error: manifest is too large: {s}\n",
            .{subject.manifest},
        ),
        error.PathEscapesRoot => warn.print(
            "error: stored path escapes the storage root\n",
            .{},
        ),
        error.ContextFileMissing => warn.print(
            "error: a stored context file is missing\n",
            .{},
        ),
        error.UpgradeFailed => warn.print(
            "error: upgrade failed, see warnings above\n",
            .{},
        ),
        error.NothingToModify => warn.print(
            "error: nothing to modify\n",
            .{},
        ),
        else => warn.print("error: {s}\n", .{@errorName(err)}),
    }) catch {};
}

fn subjectOf(cmd: anytype, manifest: []const u8) Subject {
    return switch (cmd) {
        .create => |c| .{ .name = c.name, .path = c.path, .manifest = manifest },
        .update => |c| .{ .name = c.name, .path = c.path, .manifest = manifest },
        .delete => |c| .{ .name = c.name, .manifest = manifest },
        .modify => |c| .{ .name = c.name, .manifest = manifest },
        .apply => |c| .{ .name = c.name, .path = c.path, .manifest = manifest },
        .upgrade => .{ .manifest = manifest },
        .list => .{ .manifest = manifest },
        .completion => .{},
    };
}

fn dispatch(
    store: *Store,
    arena: std.mem.Allocator,
    io: Io,
    cmd: anytype,
    warn: *Io.Writer,
) !void {
    switch (cmd) {
        .create => |c| try context_create.run(store, c.name, c.description, c.path),
        .update => |c| try context_update.run(store, c.name, c.path),
        .delete => |c| try context_delete.run(store, c.name, warn),
        .modify => |c| try context_modify.run(store, c.name, c.ctx_name, c.ctx_description, warn),
        .apply => |c| try project_apply.run(store, arena, io, c.name, c.path, warn),
        .upgrade => try project_upgrade.run(store, arena, io, warn),
        .list => unreachable,
        .completion => unreachable,
    }
}

fn execute(
    arena: std.mem.Allocator,
    init: std.process.Init,
    cmd: anytype,
    warn: *Io.Writer,
) !void {
    const root = try store_module.defaultRoot(arena, init.minimal.environ);
    var store = try Store.open(arena, init.io, root);
    defer store.deinit();

    try dispatch(&store, arena, init.io, cmd, warn);
}

fn runList(arena: std.mem.Allocator, init: std.process.Init) !void {
    const root = try store_module.defaultRoot(arena, init.minimal.environ);
    var store = Store.openReadOnly(arena, init.io, root) catch |err| switch (err) {
        error.FileNotFound => return,
        else => |other| return other,
    };
    defer store.deinit();

    try context_list.run(&store, arena, init.io);
}

fn projectManifestPath(arena: std.mem.Allocator, io: Io) []const u8 {
    const cwd = std.process.currentPathAlloc(io, arena) catch return ".contexts/manifest.json";
    return std.fs.path.join(arena, &.{ cwd, ".contexts", "manifest.json" }) catch
        ".contexts/manifest.json";
}

pub fn main(init: std.process.Init) !void {
    process_state = init;

    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);

    var diag: dap.Diag = .{};
    defer diag.deinit(arena);

    var cli = try CLI.parse(arena, init.minimal.environ, null, args[1..], &diag);
    defer CLI.deinit(&cli, arena);

    var stderr_buffer: [1024]u8 = undefined;
    var stderr_file_writer: Io.File.Writer = .init(.stderr(), init.io, &stderr_buffer);
    const stderr = &stderr_file_writer.interface;
    defer stderr.flush() catch {};

    const cmd = CLI.command(cli) orelse return;
    switch (cmd) {
        .completion => |c| {
            const completion = CLI.completion(
                arena,
                app_name,
                switch (c.shell.view) {
                    .bash => .bash,
                    .zsh => .zsh,
                    .fish => .fish,
                },
                &CLI.default_locale,
            );
            if (!c.install) {
                try completion.show(init.io);
                return;
            }

            try completion.install(init.io, init.minimal.environ);
            return;
        },
        .list => {
            runList(arena, init) catch |err| {
                reportError(stderr, err, .{});
                stderr.flush() catch {};
                std.process.exit(1);
            };
        },
        else => |c| {
            const subject = subjectOf(c, projectManifestPath(arena, init.io));
            execute(arena, init, c, stderr) catch |err| {
                reportError(stderr, err, subject);
                stderr.flush() catch {};
                std.process.exit(1);
            };
        },
    }
}

fn completeContextNames(
    allocator: std.mem.Allocator,
    cur: []const u8,
    line: []const []const u8,
) anyerror![]const dap.Completion.Suggestion {
    _ = cur;
    _ = line;

    const init = process_state orelse
        return allocator.alloc(dap.Completion.Suggestion, 0);
    const root = store_module.defaultRoot(allocator, init.minimal.environ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.CacheDirUnavailable => return allocator.alloc(dap.Completion.Suggestion, 0),
    };
    defer allocator.free(root);

    return contextNameSuggestions(allocator, init.io, root);
}

fn contextNameSuggestions(
    allocator: std.mem.Allocator,
    io: Io,
    root: []const u8,
) std.mem.Allocator.Error![]const dap.Completion.Suggestion {
    var store = Store.openReadOnly(allocator, io, root) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return allocator.alloc(dap.Completion.Suggestion, 0),
    };
    defer store.deinit();

    const contexts = store.list(allocator, "") catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
    };
    errdefer {
        for (contexts) |context| {
            allocator.free(context.name);
            allocator.free(context.descr);
            allocator.free(context.path);
        }
        allocator.free(contexts);
    }

    const suggestions = try allocator.alloc(dap.Completion.Suggestion, contexts.len);
    for (contexts, 0..) |context, index| {
        suggestions[index] = .{
            .value = context.name,
            .help = if (context.descr.len == 0) null else context.descr,
        };
        allocator.free(context.path);
    }

    allocator.free(contexts);
    return suggestions;
}

fn validateName(allocator: std.mem.Allocator, value: []const u8) std.mem.Allocator.Error!?[]const u8 {
    if (value.len == 0) {
        return try allocator.dupe(u8, "name must not be empty");
    }

    if (!std.ascii.isAlphanumeric(value[0])) {
        return try std.fmt.allocPrint(
            allocator,
            "name must start with a letter or a digit, got '{c}'",
            .{value[0]},
        );
    }

    if (!std.ascii.isAlphanumeric(value[value.len - 1])) {
        return try std.fmt.allocPrint(
            allocator,
            "name must end with a letter or a digit, got '{c}'",
            .{value[value.len - 1]},
        );
    }

    if (value.len > 2) {
        for (value[1 .. value.len - 1]) |c| {
            if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '-') {
                return try std.fmt.allocPrint(
                    allocator,
                    "name may contain only letters, digits, '_' and '-', got '{c}'",
                    .{c},
                );
            }
        }
    }

    return null;
}

fn validateDescription(
    allocator: std.mem.Allocator,
    value: []const u8,
) std.mem.Allocator.Error!?[]const u8 {
    if (value.len == 0) {
        return try allocator.dupe(u8, "value must not be empty");
    }

    for (value) |c| {
        if (c < 0x20) {
            return try std.fmt.allocPrint(
                allocator,
                "description must not contain control characters, got 0x{x:0>2}",
                .{c},
            );
        }
    }

    return null;
}

test "dap import is available" {
    _ = dap;
}

test "validateName accepts valid names" {
    const allocator = std.testing.allocator;

    const valid = [_][]const u8{
        "a",   "Z",   "0",    "abc",   "ABC",   "a1",
        "a_b", "a-b", "A0_z", "a-B_9", "name1", "x",
    };

    for (valid) |name| {
        try std.testing.expectEqual(@as(?[]const u8, null), try validateName(allocator, name));
    }
}

test "validateName rejects invalid names" {
    const allocator = std.testing.allocator;

    const invalid = [_][]const u8{
        "",    "_",   "-",   "_a",  "-a",    "a_",
        "a-",  "a b", "a.b", "a/b", "a+b",   "a:b",
        "a\n", "_a_", "a__", "a--", "a b c",
        "ä",
    };

    for (invalid) |name| {
        const msg = try validateName(allocator, name);
        try std.testing.expect(msg != null);
        try std.testing.expect(msg.?.len != 0);
        allocator.free(msg.?);
    }
}

test "validateDescription accepts printable descriptions" {
    const allocator = std.testing.allocator;

    const valid = [_][]const u8{
        "a", "plain text", "with 'quotes' and - dashes", "utf8: \xc3\xa4",
    };

    for (valid) |value| {
        try std.testing.expectEqual(
            @as(?[]const u8, null),
            try validateDescription(allocator, value),
        );
    }
}

test "validateDescription rejects empty and control characters" {
    const allocator = std.testing.allocator;

    const invalid = [_][]const u8{
        "", "a\nb", "a\tb", "a\rb", "\x1b[31mred\x1b[0m", "\x00",
    };

    for (invalid) |value| {
        const msg = try validateDescription(allocator, value);
        try std.testing.expect(msg != null);
        try std.testing.expect(msg.?.len != 0);
        allocator.free(msg.?);
    }
}

test "reportError renders every row of the error table" {
    const allocator = std.testing.allocator;
    const subject: Subject = .{
        .name = "demo",
        .path = ".contexts/demo.md",
        .manifest = "/tmp/project/.contexts/manifest.json",
    };

    const Case = struct {
        err: anyerror,
        expected: []const u8,
    };
    const cases = [_]Case{
        .{ .err = error.NameExists, .expected = "error: context 'demo' already exists\n" },
        .{ .err = error.NotFound, .expected = "error: context 'demo' not found\n" },
        .{
            .err = error.Locked,
            .expected = "error: storage is busy, another llmctx process is running\n",
        },
        .{
            .err = error.CacheDirUnavailable,
            .expected = "error: cannot determine cache directory, set XDG_CACHE_HOME or HOME\n",
        },
        .{
            .err = error.PathClaimed,
            .expected = "error: path '.contexts/demo.md' is already used by another context\n",
        },
        .{
            .err = error.InvalidManifest,
            .expected = "error: invalid manifest: /tmp/project/.contexts/manifest.json\n",
        },
        .{
            .err = error.ManifestTooLarge,
            .expected = "error: manifest is too large: /tmp/project/.contexts/manifest.json\n",
        },
        .{
            .err = error.PathEscapesRoot,
            .expected = "error: stored path escapes the storage root\n",
        },
        .{
            .err = error.ContextFileMissing,
            .expected = "error: a stored context file is missing\n",
        },
        .{
            .err = error.UpgradeFailed,
            .expected = "error: upgrade failed, see warnings above\n",
        },
        .{ .err = error.NothingToModify, .expected = "error: nothing to modify\n" },
        .{ .err = error.SomeUnexpectedFailure, .expected = "error: SomeUnexpectedFailure\n" },
    };

    for (cases) |case| {
        var buffer: Io.Writer.Allocating = .init(allocator);
        defer buffer.deinit();

        reportError(&buffer.writer, case.err, subject);
        try std.testing.expectEqualStrings(case.expected, buffer.written());
    }
}

const CompletionTestEnv = struct {
    tmp: std.testing.TmpDir,
    base: []u8,
    root: []u8,
    allocator: std.mem.Allocator,

    fn init(allocator: std.mem.Allocator) !CompletionTestEnv {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        const size = try tmp.dir.realPath(std.testing.io, &buffer);
        const base = try allocator.dupe(u8, buffer[0..size]);
        errdefer allocator.free(base);
        const root = try std.fs.path.join(allocator, &.{ base, "store" });
        return .{ .tmp = tmp, .base = base, .root = root, .allocator = allocator };
    }

    fn deinit(self: *CompletionTestEnv) void {
        self.allocator.free(self.root);
        self.allocator.free(self.base);
        self.tmp.cleanup();
    }

    fn writeSource(self: *CompletionTestEnv) ![]u8 {
        const path = try std.fs.path.join(self.allocator, &.{ self.base, "source.txt" });
        errdefer self.allocator.free(path);
        try Io.Dir.writeFile(Io.Dir.cwd(), std.testing.io, .{
            .sub_path = path,
            .data = "body",
        });
        return path;
    }
};

fn freeCompletion(
    allocator: std.mem.Allocator,
    suggestions: []const dap.Completion.Suggestion,
) void {
    for (suggestions) |suggestion| {
        allocator.free(suggestion.value);
        if (suggestion.help) |help| allocator.free(help);
    }
    allocator.free(suggestions);
}

test "contextNameSuggestions lists names with descriptions" {
    const allocator = std.testing.allocator;

    var env = try CompletionTestEnv.init(allocator);
    defer env.deinit();

    const source = try env.writeSource();
    defer allocator.free(source);

    var store = try Store.open(allocator, std.testing.io, env.root);
    try store.create("beta", "second context", source);
    try store.create("alpha", "", source);
    store.deinit();

    const suggestions = try contextNameSuggestions(allocator, std.testing.io, env.root);
    defer freeCompletion(allocator, suggestions);

    try std.testing.expectEqual(@as(usize, 2), suggestions.len);
    try std.testing.expectEqualStrings("alpha", suggestions[0].value);
    try std.testing.expect(suggestions[0].help == null);
    try std.testing.expectEqualStrings("beta", suggestions[1].value);
    try std.testing.expectEqualStrings("second context", suggestions[1].help.?);
}

test "contextNameSuggestions returns no candidates for an empty store" {
    const allocator = std.testing.allocator;

    var env = try CompletionTestEnv.init(allocator);
    defer env.deinit();

    var store = try Store.open(allocator, std.testing.io, env.root);
    store.deinit();

    const suggestions = try contextNameSuggestions(allocator, std.testing.io, env.root);
    defer freeCompletion(allocator, suggestions);
    try std.testing.expectEqual(@as(usize, 0), suggestions.len);
}

test "contextNameSuggestions swallows a missing store" {
    const allocator = std.testing.allocator;

    var env = try CompletionTestEnv.init(allocator);
    defer env.deinit();

    const suggestions = try contextNameSuggestions(allocator, std.testing.io, env.root);
    defer freeCompletion(allocator, suggestions);
    try std.testing.expectEqual(@as(usize, 0), suggestions.len);
    try std.testing.expectError(
        error.FileNotFound,
        Io.Dir.statFile(Io.Dir.cwd(), std.testing.io, env.root, .{}),
    );
}

test "completeContextNames returns no candidates without a cache directory" {
    const allocator = std.testing.allocator;

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    var environ_map = std.process.Environ.Map.init(allocator);
    defer environ_map.deinit();

    const saved = process_state;
    defer process_state = saved;
    process_state = .{
        .minimal = .{ .environ = .empty, .args = undefined },
        .arena = &arena_state,
        .gpa = allocator,
        .io = std.testing.io,
        .environ_map = &environ_map,
        .preopens = .empty,
    };

    const suggestions = try completeContextNames(allocator, "al", &.{});
    defer freeCompletion(allocator, suggestions);
    try std.testing.expectEqual(@as(usize, 0), suggestions.len);
}
