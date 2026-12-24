//! How every account stands, on a computer made of stand-ins.
const std = @import("std");
const account_look = @import("account_look.zig");
const accounts = @import("accounts.zig");
const StandIn = @import("setup_stand_ins.zig").StandIn;

const testing = std.testing;
const allocator = testing.allocator;
const io = testing.io;
const expect = testing.expect;
const expectEqual = testing.expectEqual;
const expectEqualStrings = testing.expectEqualStrings;

fn save(place: accounts.Place, account: @import("account.zig").Account) !void {
    const saved = try accounts.save(allocator, io, place, account);
    if (saved != .done) return error.NotKept;
    allocator.free(saved.done);
}

test "account look: each account answers for itself, the agent as it is found first" {
    var computer = try StandIn.init();
    defer computer.deinit();
    try computer.put(.claude, .{ .version = "2.1.357 (Claude Code)" });
    const place: accounts.Place = .{ .folder = try computer.join("settings"), .home = computer.path };
    try save(place, .{ .agent = .claude, .name = "Work", .folder = "~/.claude-work", .variables = &.{.{ .name = "TOKEN", .value = "marker-of-a-secret", .secret = true }} });
    try save(place, .{ .agent = .claude, .name = "Broken", .variables = &.{.{ .name = "TOKEN", .value = "another-secret", .secret = true }} });
    // Its value is lost.
    const secrets = try computer.join("settings/" ++ accounts.secrets_name);
    const text = try std.Io.Dir.cwd().readFileAlloc(io, secrets, computer.arena.allocator(), .limited(1 << 16));
    const without = try std.mem.replaceOwned(u8, computer.arena.allocator(), text, "\"claude-3\"", "\"claude-9\"");
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = secrets, .data = without });

    const asked = try account_look.Asked.start(allocator, try computer.options(), place);
    defer asked.destroy();
    for (0..6000) |_| {
        if (asked.isDone()) break;
        try std.Io.sleep(io, .fromMilliseconds(10), .awake);
    }
    var found = asked.take() orelse return error.NeverAnswered;
    defer found.deinit();
    try expect(asked.take() == null);

    try expectEqualStrings("Claude Code", found.all[0].name);
    try expect(found.all[0].isUsual());
    try expectEqual(.ready, found.all[0].condition.?);
    try expectEqualStrings("Work", found.all[1].name);
    try expectEqual(.signed_out, found.all[1].condition.?);
    try expectEqualStrings("not signed in", found.all[1].words());
    try expectEqualStrings("", found.all[1].account.?.variables[0].value);
    try expectEqualStrings("Broken", found.all[2].name);
    try expect(found.all[2].condition == null);
    try expect(std.mem.indexOf(u8, found.all[2].words(), "The secret value of TOKEN is not on this computer") != null);
    // One without a folder of its own has the usual one's sign-in.
    try expectEqualStrings("", found.all[0].shares_with);
    try expectEqualStrings("", found.all[1].shares_with);
    try expectEqualStrings("Claude Code", found.all[2].shares_with);
    try expectEqual(.codex, found.all[3].provider);
    try expectEqual(.missing, found.all[3].condition.?);
}
