//! The table of what each maker offers: every row is whole, says when it was looked
//! up, and answers the card's question.
const std = @import("std");
const api = @import("api.zig");
const setup_offers = @import("setup_offers.zig");

const testing = std.testing;
const expect = testing.expect;

test "setup_offers: every row has a price, a page of its maker's and the day it was looked up" {
    for (&setup_offers.all) |*offer| {
        errdefer std.debug.print("the row of {s}\n", .{offer.name});
        try expect(offer.price.len > 0 and offer.price[offer.price.len - 1] == '.');
        try expect(std.mem.startsWith(u8, offer.page, "https://"));
        var buffer: [160]u8 = undefined;
        const checked = setup_offers.checkedWords(&buffer, offer);
        try expect(std.mem.startsWith(u8, checked, "Looked up on ") and std.mem.endsWith(u8, checked, " 2026."));
        if (offer.installs_here) {
            try expect(offer.download_mb.windows > 0 and offer.download_mb.macos > 0 and offer.download_mb.linux > 0);
            // Room for the download and for what comes out of it.
            try expect(offer.needs_free_mb.here() > offer.download_mb.here());
        }
    }
}

test "setup_offers: the room asked for is what each installer took on a clean computer, and a little more" {
    // The most that was gone while it ran, in MiB (`df`), on 2026-12-23.
    for ([_]struct { provider: api.Provider, windows: u64, linux: u64 }{
        .{ .provider = .claude, .windows = 940, .linux = 934 },
        .{ .provider = .codex, .windows = 774, .linux = 682 },
        .{ .provider = .antigravity, .windows = 638, .linux = 842 },
    }) |took| {
        errdefer std.debug.print("{s}\n", .{@tagName(took.provider)});
        const needs = setup_offers.of(took.provider).needs_free_mb;
        const mebibyte = 1024 * 1024;
        try expect(@as(u64, needs.windows) * 1000 * 1000 > took.windows * mebibyte);
        try expect(@as(u64, needs.linux) * 1000 * 1000 > took.linux * mebibyte);
    }
}

test "setup_offers: each answer leads to an agent that installs by itself, and none to one a free account can use" {
    for (std.enums.values(setup_offers.Account)) |account| {
        const offer = setup_offers.of(account.provider());
        try expect(api.isOffered(offer.provider));
        try expect(offer.installs_here);
        try expect(offer.why(account).len > 0);
    }
    try expect(setup_offers.of(setup_offers.Account.none.provider()).free);
}

test "setup_offers: nothing promises how much a plan is good for" {
    for (&setup_offers.all) |*offer| {
        for ([_][]const u8{ "unlimited", "enough for", "messages", "per day", "hours a" }) |promise| {
            try expect(std.ascii.findIgnoreCase(offer.price, promise) == null);
        }
    }
}

test "setup_offers: before Install is pressed a person reads whose it is, from where and how large" {
    for ([_]api.Provider{ .claude, .codex, .antigravity }) |provider| {
        const offer = setup_offers.of(provider);
        var buffer: [320]u8 = undefined;
        const said = setup_offers.whatIsRun(&buffer, provider);
        errdefer std.debug.print("{s}\n", .{said});
        try expect(std.mem.find(u8, said, offer.maker) != null);
        try expect(std.mem.find(u8, said, "https://") != null);
        try expect(std.mem.find(u8, said, " MB") != null);
        try expect(std.mem.find(u8, said, "administrator") != null);
        // Two of the three change the person's PATH: that is said before it happens.
        try testing.expectEqual(provider != .claude, std.mem.find(u8, said, "PATH") != null);
    }
    var buffer: [320]u8 = undefined;
    try expect(std.mem.find(u8, setup_offers.whatIsRun(&buffer, .gemini), "Node.js") != null);
}

test "setup_offers: how old one has to be stands in a sentence, with a parent's yes where that is enough" {
    var buffer: [160]u8 = undefined;
    try testing.expectEqualStrings("For people of 13 and older; under 18 with a parent's permission.", setup_offers.ageWords(&buffer, setup_offers.of(.codex)));
    try testing.expectEqualStrings("For people of 18 and older.", setup_offers.ageWords(&buffer, setup_offers.of(.antigravity)));
    try testing.expectEqualStrings("", setup_offers.ageWords(&buffer, setup_offers.of(.gemini)));
}
