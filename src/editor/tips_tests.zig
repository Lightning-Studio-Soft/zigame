//! The offers as data, and the rule that picks one: what happened, what was
//! said before, what is connected. Nothing here opens a window.
const std = @import("std");
const tips = @import("tips.zig");
const features = @import("../project/features.zig");
const feature_needs = @import("feature_needs.zig");
const settings = @import("settings.zig");

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const allocator = std.testing.allocator;

/// A computer where nothing was ever connected: git and an agent are there.
fn newComputer() feature_needs.Known {
    var known: feature_needs.Known = .{};
    for (std.enums.values(features.Need)) |need| known.states.set(need, switch (need) {
        .agent, .claude_code, .git => .there,
        .blender, .tripo, .certificate, .itch, .ffmpeg => .missing,
        .web_space => .unknown,
    });
    return known;
}

/// A computer with everything but `need`.
fn without(need: features.Need) feature_needs.Known {
    var known: feature_needs.Known = .{};
    for (std.enums.values(features.Need)) |each| known.states.set(each, if (each == need) .missing else .there);
    return known;
}

fn due(happened: []const tips.Moment, state: *const tips.State, known: *const feature_needs.Known) ?[]const u8 {
    var moments: tips.Moments = .empty;
    for (happened) |moment| moments.insert(moment);
    return if (tips.choose(moments, state, known)) |tip| tip.feature else null;
}

test "tips: every offer is of a feature in the list, in one short line, and says what it costs" {
    try expect(tips.all.len <= tips.max_tips);
    var said: tips.Moments = .empty;
    for (&tips.all, 0..) |*tip, index| {
        errdefer std.debug.print("the offer of \"{s}\"\n", .{tip.feature});
        const feature = features.find(tip.feature) orelse return error.NotInTheList;
        for (tips.all[index + 1 ..]) |*other| try expect(!std.mem.eql(u8, other.feature, tip.feature));
        try expect(tip.on.len > 0);
        for (tip.on) |moment| said.insert(moment);
        // One sentence that stands beside two buttons.
        try expect(tip.text.len <= 96);
        try expect(std.mem.endsWith(u8, tip.text, ".") and std.mem.indexOf(u8, tip.text, ". ") == null);
        // Nobody finds out about the bill later.
        for (feature.needs) |need| {
            if (!need.isPaid() or need == .agent or need == .claude_code) continue;
            try expect(tip.lacks == need);
            const bill: []const []const u8 = if (need == .certificate) &.{"paid by the year"} else &.{ "on your own account", "costs credits" };
            for (bill) |words| try expect(std.mem.indexOf(u8, tip.text, words) != null);
        }
    }
    // No moment is watched for nothing.
    try expectEqual(std.enums.values(tips.Moment).len, said.count());
}

test "tips: on a computer where nothing was ever connected each offer has its moment" {
    const known = newComputer();
    for (&tips.all) |*tip| {
        var state: tips.State = .{};
        for (&tips.all) |*other| if (other != tip) state.seen.add(other.feature);
        errdefer std.debug.print("the offer of \"{s}\" never comes\n", .{tip.feature});
        for (tip.on) |moment| try expectEqualStrings(tip.feature, due(&.{moment}, &state, &known) orelse "nothing");
    }
}

test "tips: nobody is offered what they have, or what cannot work here" {
    const state: tips.State = .{};
    var known = newComputer();
    known.states.set(.itch, .there);
    known.states.set(.certificate, .there);
    try expectEqual(null, due(&.{.built}, &state, &known));
    // Without git there are no copies for several agents, and no steps to go back to.
    known.states.set(.git, .missing);
    try expectEqual(null, due(&.{ .long_turn, .ten_checkpoints }, &state, &known));
}

test "tips: Tripo is offered to who asks for a model, or takes a Blender model back, without it" {
    const state: tips.State = .{};
    const lacking = without(.tripo);
    try expectEqualStrings("tripo", due(&.{.model_asked}, &state, &lacking) orelse "nothing");
    try expectEqualStrings("tripo", due(&.{.model_undone}, &state, &lacking) orelse "nothing");
    // Connected, or never looked: there is nothing to offer.
    var connected = lacking;
    connected.states.set(.tripo, .there);
    try expectEqual(null, due(&.{.model_asked}, &state, &connected));
    const unknown: feature_needs.Known = .{};
    try expectEqual(null, due(&.{.model_asked}, &state, &unknown));
}

test "tips: what the agent offered in this project is not offered once more" {
    const state: tips.State = .{};
    var known = newComputer();
    known.offered.insert(.tripo);
    try expectEqual(null, due(&.{.model_asked}, &state, &known));
    // The others are still to come.
    try expectEqualStrings("itch", due(&.{.built}, &state, &known) orelse "nothing");
}

test "tips: an offer that was had is not made again, and the next build has the next one" {
    var state: tips.State = .{};
    const known = newComputer();
    try expectEqualStrings("itch", due(&.{.built}, &state, &known) orelse "nothing");
    state.seen.add("itch");
    try expectEqualStrings("signing", due(&.{.built}, &state, &known) orelse "nothing");
    state.seen.add("signing");
    try expectEqual(null, due(&.{.built}, &state, &known));
    // The others are still to come.
    try expectEqualStrings("record", due(&.{ .built, .tests_passed }, &state, &known) orelse "nothing");
    try expectEqual(null, due(&.{}, &state, &known));
}

test "tips: several agents are offered only where they can work" {
    const state: tips.State = .{};
    const here = without(.tripo);
    try expectEqualStrings("lanes", due(&.{.long_turn}, &state, &here) orelse "nothing");
    const other_agent = without(.claude_code);
    try expectEqual(null, due(&.{.long_turn}, &state, &other_agent));
}

test "tips: the switch turns all of them off" {
    const state: tips.State = .{ .on = false };
    const known = without(.tripo);
    for (std.enums.values(tips.Moment)) |moment| try expectEqual(null, due(&.{moment}, &state, &known));
}

test "tips: editor.json keeps what was had, and reads what another version wrote" {
    var state: tips.State = .{ .on = false };
    state.seen.add("tripo");
    state.seen.add("tripo");
    state.seen.add("lanes");
    const text = try std.json.Stringify.valueAlloc(allocator, state, .{});
    defer allocator.free(text);
    try expectEqualStrings("{\"on\":false,\"seen\":[\"tripo\",\"lanes\"]}", text);
    const back = try std.json.parseFromSlice(tips.State, allocator, text, .{ .ignore_unknown_fields = true });
    defer back.deinit();
    try expect(std.meta.eql(state, back.value));
    // A tip this version does not know stays had; a name that is no name does not.
    const newer = try std.json.parseFromSlice(tips.State, allocator, "{\"seen\":[\"ragdolls\",\"\",\"a-name-that-is-longer-than-any-tip-ever-had\"],\"later\":1}", .{ .ignore_unknown_fields = true });
    defer newer.deinit();
    try expect(newer.value.on and newer.value.seen.has("ragdolls"));
    try expectEqual(1, newer.value.seen.count);
}

test "tips: a full list forgets its oldest, never its newest" {
    var seen: tips.Seen = .{};
    var buffer: [16]u8 = undefined;
    for (0..40) |index| seen.add(try std.fmt.bufPrint(&buffer, "tip-{d}", .{index}));
    try expect(seen.has("tip-39") and seen.has("tip-8") and !seen.has("tip-7"));
}

test "tips: a settings file from before the tips has them on" {
    const old: settings.Settings = .{};
    try expect(old.tips.on);
    try expectEqual(0, old.tips.seen.count);
}
