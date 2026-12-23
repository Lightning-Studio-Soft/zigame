//! **"New in 1.1", once after an update**: a card at the top of the chat with the
//! four best things that came, and **Show me what's new**, which opens the sheet
//! "What zigame can do" on its own entry for them (`features_sheet.zig`).
//!
//! It is for somebody who had an earlier zigame. A first launch has the tour
//! instead, and keeps at once that this version is no news (`due`): its cards
//! can be up until the tour is over, and then nothing tells it from an update.
//! The card waits while another one is up, and is kept as seen the moment it
//! shows, so it never comes twice. A chat that was put back opens at its newest
//! message: it goes up to the card, and back down when the card is closed.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const layout = @import("layout.zig");
const motion = @import("motion.zig");
const theme_dvui = @import("theme_dvui.zig");
const features_sheet = @import("features_sheet.zig");
const feature_icons = @import("feature_icons.zig");
const tour_steps = @import("tour_steps.zig");
const engine_release = @import("../package/engine_release.zig");
const chat_waiting = @import("chat_waiting.zig");
const chat_pane = @import("chat_pane.zig");

const ChatPane = chat_pane.ChatPane;

pub const card_tag = "news.card";
pub const show_tag = "news.show";
pub const close_tag = "news.close";

/// **The four best things of the newest version**, by key, the best first. A
/// version that brings features chooses again (`whats_new_tests.zig` holds each
/// of them to be new).
pub const best = [_][]const u8{ "landscape", "performance", "player_controls", "plan_first" };

/// Where the card is, in this run.
pub const Card = enum {
    none,
    /// Drawn, and on its way into view.
    coming,
    up,
};

/// What a start does about the news.
pub const Due = enum {
    nothing,
    /// A first launch: seen, without a card.
    keep,
    card,
};

/// `seen` is the version whose news was had, "" for none yet; `newest` the one
/// the list tells of.
pub fn due(seen: []const u8, tour_done: bool, newest: ?[]const u8) Due {
    const version = newest orelse return .nothing;
    if (seen.len > 0 and !features_sheet.later(version, seen)) return .nothing;
    return if (tour_done) .card else .keep;
}

/// Whether another card or line has the person's attention.
fn waits(self: *const ChatPane) bool {
    return chat_waiting.standingBesides(self, .news);
}

/// Decide once a start: on the first frame, the card on the first with nothing
/// else up.
fn raise(self: *ChatPane) void {
    if (self.news_card != .none) return;
    const store = self.settings_store orelse return;
    const current = &store.current;
    const newest = features_sheet.newest();
    switch (due(current.news_seen.slice(), current.tour_done, newest)) {
        .nothing => return,
        .keep => {},
        .card => {
            if (waits(self)) return;
            self.news_card = .coming;
        },
    }
    current.news_seen = .of(newest.?);
}

/// The card was answered: gone, and the chat back at its newest message.
fn close(self: *ChatPane) void {
    self.news_card = .none;
    self.scroll.asked = .end;
}

/// The card, when it is due.
pub fn draw(self: *ChatPane) void {
    raise(self);
    if (self.news_card == .none or waits(self)) return;
    const theme = ds.tokens.current;
    const fade = motion.fadeIn("news_card", .sheet);
    defer fade.restore();
    const frame = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .horizontal, .tag = card_tag });
    defer frame.deinit();
    if (self.news_card == .coming) {
        // Until it was laid out once: a short chat that has just grown by a card
        // would count as being at its end, and follow it.
        self.scroll.asked = .top;
        if (dvui.minSizeGet(frame.data().id) != null) self.news_card = .up;
    }
    const card = ds.card(@src()).variant(.outlined).gap(theme.space_sm).padding(theme.space_md).expand(.horizontal).draw();
    defer card.deinit();
    {
        const head = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .horizontal });
        defer head.deinit();
        const line = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal });
        defer line.deinit();
        var buffer: [32]u8 = undefined;
        ds.label(@src(), std.fmt.bufPrint(&buffer, "New in {s}", .{features_sheet.newest() orelse ""}) catch "New").style(.title).padding(0).gravityY(0.5).draw();
        ds.spacer(@src());
        if (ds.iconButton(@src(), "close_news", ds.icons.x).tag(close_tag).variant(.ghost).size(.sm).gravityY(0.5).draw()) close(self);
    }
    {
        const list = dvui.box(@src(), .{ .dir = .vertical, .gap = layout.snap(theme.space_2xs) }, .{ .expand = .horizontal });
        defer list.deinit();
        for (best, 0..) |key, index| {
            const feature = tour_steps.find(key) orelse continue;
            const line = dvui.box(@src(), .{ .dir = .horizontal, .gap = layout.snap(theme.space_sm) }, .{ .id_extra = index, .expand = .horizontal });
            defer line.deinit();
            ds.icon(@src(), .namedIcon("news", feature_icons.of(feature))).style(.accent).size(.md).gravityY(0.5).draw();
            theme_dvui.words(@src(), feature.name, .{
                .padding = .{},
                .gravity_y = 0.5,
                .font = ds.font(theme.font_size_md),
                .color_text = .{ .color = theme.text_primary },
            });
        }
    }
    const foot = dvui.box(@src(), .{ .dir = .vertical }, .{});
    defer foot.deinit();
    if (ds.button(@src(), "Show me what's new").variant(.filled).size(.sm).tag(show_tag).draw()) {
        self.sheet_request = .{ .which = .news };
        close(self);
    }
}

test {
    _ = @import("whats_new_tests.zig");
}
