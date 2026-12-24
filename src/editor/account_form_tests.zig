//! The form of one account, without its window: what it keeps, what it refuses and where it
//! says so, and that a secret never comes back into a field.
const std = @import("std");
const account_form = @import("account_form.zig");
const account_mod = @import("../agent/account.zig");
const accounts = @import("../agent/accounts.zig");
const StandIn = @import("../agent/setup_stand_ins.zig").StandIn;

const Form = account_form.Form;
const testing = std.testing;
const allocator = testing.allocator;
const io = testing.io;
const expect = testing.expect;
const expectEqual = testing.expectEqual;
const expectEqualStrings = testing.expectEqualStrings;

fn put(field: []u8, text: []const u8) void {
    @memset(field, 0);
    @memcpy(field[0..text.len], text);
}

fn placeOf(computer: *StandIn) !accounts.Place {
    return .{ .folder = try computer.join("settings"), .home = computer.path };
}

test "account form: what is typed is kept, and comes back into the fields without its secret" {
    var computer = try StandIn.init();
    defer computer.deinit();
    const place = try placeOf(&computer);
    const id = blk: {
        const form = try Form.create(allocator, .{ .agent = .claude, .variables = &.{
            .{ .name = "ANTHROPIC_BASE_URL", .value = "https://" },
            .{ .name = "ANTHROPIC_AUTH_TOKEN", .secret = true },
        } }, "");
        defer form.destroy();
        try expect(!form.isChange());
        put(&form.name, "  Router ");
        put(&form.folder, "~/.claude-router");
        put(&form.arguments, "--name \"Ada's game\"");
        put(&form.models, "claude-one, claude-two");
        put(&form.variables[0].value, "https://router.example.com");
        put(&form.variables[1].value, "marker-of-a-secret");
        // A row nobody filled in is no variable.
        form.variable_count = 3;
        break :blk form.save(place) orelse {
            std.debug.print("refused: {s}{s}\n", .{ form.problem_text[0..form.problem_len], form.failure });
            return error.Refused;
        };
    };
    defer allocator.free(id);
    try expectEqualStrings("claude-2", id);

    var book = try accounts.read(allocator, io, place);
    defer book.deinit();
    const kept = book.find(id).?.account;
    try expectEqualStrings("Router", kept.name);
    try expectEqualStrings("Ada's game", kept.arguments[1]);
    try expectEqualStrings("claude-two", kept.models[1]);
    try expectEqual(@as(usize, 2), kept.variables.len);

    const form = try Form.create(allocator, kept, "");
    defer form.destroy();
    try expect(form.isChange());
    try expect(form.variables[1].kept);
    try expect(std.mem.indexOf(u8, std.mem.asBytes(form), "marker-of-a-secret") == null);
    try expectEqualStrings("--name \"Ada's game\"", std.mem.sliceTo(&form.arguments, 0));
    // Saved with its field left alone, the secret stays.
    put(&form.name, "Router two");
    const again = form.save(place) orelse return error.Refused;
    defer allocator.free(again);
    try expectEqualStrings(id, again);
    var after = try accounts.read(allocator, io, place);
    defer after.deinit();
    var ready = try accounts.ready(allocator, io, place, after.find(id).?);
    defer if (ready == .set_up) ready.set_up.release();
    try expectEqualStrings("marker-of-a-secret", ready.set_up.account.variables[1].value);
}

test "account form: what is wrong is said at its own field, and nothing is written" {
    var computer = try StandIn.init();
    defer computer.deinit();
    const place = try placeOf(&computer);
    const Wrong = struct { field: account_mod.Field, name: []const u8 = "Work", folder: []const u8 = "", program: []const u8 = "", arguments: []const u8 = "", variable: []const u8 = "" };
    for ([_]Wrong{
        .{ .field = .name, .name = "" },
        .{ .field = .folder, .folder = "somewhere/else" },
        // A name alone would be the same account twice.
        .{ .field = .folder },
        .{ .field = .arguments, .arguments = "--" },
        .{ .field = .program, .program = "~/bin/nothing-here" },
        .{ .field = .arguments, .arguments = "--name \"open" },
        .{ .field = .variables, .variable = "NOT A NAME" },
        .{ .field = .variables, .variable = "CLAUDE_CONFIG_DIR" },
    }) |wrong| {
        errdefer std.debug.print("at {t}: {s}\n", .{ wrong.field, wrong.variable });
        const form = try Form.create(allocator, .{ .agent = .claude }, "");
        defer form.destroy();
        put(&form.name, wrong.name);
        put(&form.folder, wrong.folder);
        put(&form.program, wrong.program);
        put(&form.arguments, wrong.arguments);
        if (wrong.variable.len > 0) {
            form.variable_count = 1;
            put(&form.variables[0].name, wrong.variable);
            put(&form.variables[0].value, "1");
        }
        try expect(form.save(place) == null);
        try expectEqual(wrong.field, form.problem.?);
        try expect(form.problem_len > 0);
    }
    try expect(!computer.exists("settings/" ++ accounts.file_name));
}

test "account form: without a settings folder it says why nothing can be kept" {
    const form = try Form.create(allocator, .{ .agent = .codex, .name = "Work", .folder = "~/.codex-work" }, "");
    defer form.destroy();
    try expect(form.save(.none) == null);
    try expect(form.problem == null);
    try expect(std.mem.indexOf(u8, form.failure, "no settings folder") != null);
}
