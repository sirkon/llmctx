const std = @import("std");
const Io = std.Io;
const dap = @import("dap");

const app_def = .{
    .apply = dap.Command(
        .{ .help = "Add given context into the current project.", .i18n = "apply" },
        .{
            .name = dap.Argument(dap.String){
                .help = "Existing context name.",
                .i18n = "apply_name",
            },
            .path = dap.Argument(dap.String){
                .help = "A file name to store context into.",
                .i18n = "apply_path",
                .completion = .{
                    .fs = .{ .root = ".contexts/" },
                },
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
            },
            .description = dap.Flag(dap.String){
                .short = "d",
                .help = "Description of context.",
                .i18n = "create_description",
            },
        },
    ),
    .update = dap.Command(
        .{ .help = "Update existing context in the storage.", .i18n = "update" },
        .{
            .name = dap.Argument(dap.String){
                .help = "An existing context name.",
                .i18n = "update_name",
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
            },
        },
    ),
    .modify = dap.Command(
        .{ .help = "Change name and/or description of the existing context.", .i18n = "modify" },
        .{
            .name = dap.Argument(dap.String){
                .help = "An existing context name.",
                .i18n = "modify_name",
            },
            .ctx_name = dap.Optional(dap.Flag(dap.String){
                .short = "n",
                .long = "name",
                .help = "Modified name.",
                .i18n = "modify_ctx_name",
            }),
            .ctx_description = dap.Optional(dap.Flag(dap.String){
                .short = "d",
                .long = "description",
                .help = "Modified description.",
                .i18n = "modify_ctx_description",
            }),
        },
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

const CLI = dap.generate(
    dap.App{ .name = app_name, .help = "LLM contexts management tool.", .help_renderer = .{ .highlight = .color } },
    app_def,
);

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);

    var diag: dap.Diag = .{};
    defer diag.deinit(arena);

    var cli = try CLI.parse(arena, init.minimal.environ, null, args[1..], &diag);
    defer CLI.deinit(&cli, arena);

    if (CLI.command(cli)) |cmd| switch (cmd) {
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
        else => |c| {
            std.debug.panic("command {any} is not supported yet", .{c});
        },
    };

    var stdout_buffer: [1024]u8 = undefined;
    var stdout_file_writer: Io.File.Writer = .init(.stdout(), init.io, &stdout_buffer);
    const stdout = &stdout_file_writer.interface;

    try run(args, stdout);
    try stdout.flush();
}

fn run(args: []const []const u8, stdout: *Io.Writer) Io.Writer.Error!void {
    _ = args;
    _ = stdout;
    return;
}

test "dap import is available" {
    _ = dap;
}

test "usage is printed" {
    var buffer: [128]u8 = undefined;
    var writer: Io.Writer = .fixed(&buffer);

    try run(&.{}, &writer);

    try std.testing.expectEqualStrings("llmctx\n\nUsage: llmctx <command>\n", writer.buffered());
}
