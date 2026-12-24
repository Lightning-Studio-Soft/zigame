//! **Settings → Network**: how an online match of the game behaves (`project.json`
//! → `net`, docs/PROJECT_FORMAT.md → "Network"; what each key does is in
//! docs/NETWORKING.md → "The lockstep tick rate", "Who is told" and "Fair hits").
//!
//! Its rows are keys and nothing more, so `settings_keys.zig` does the work.
//! Everybody in a match plays by the file they started with, so while one is live
//! nothing here is saved.
const std = @import("std");
const dvui = @import("dvui");
const rows = @import("settings_rows.zig");
const settings_keys = @import("settings_keys.zig");
const Session = @import("../ops/ops.zig").Session;

const Keys = settings_keys.Keys(.net, &.{ .lockstep_rate, .player_traffic, .told_distance, .told_by_sight, .fair_hits, .cover_time, .look_back });

pub const Page = struct {
    keys: Keys = .{},
    scroll: dvui.ScrollInfo = .{},

    pub fn show(self: *Page, session: *Session, allocator: std.mem.Allocator) void {
        self.keys.show(session, allocator);
    }

    /// True when Apply saved something.
    pub fn draw(self: *Page, session: *Session, allocator: std.mem.Allocator, height: f32) bool {
        {
            const body = rows.body(@src(), &self.scroll, height - rows.footerHeight(), "network.viewport");
            defer body.end();
            {
                var card = rows.card(@src(), 0, "What is sent");
                defer card.end();
                _ = self.keys.row(@src(), &card, .lockstep_rate);
                _ = self.keys.row(@src(), &card, .player_traffic);
            }
            {
                var card = rows.card(@src(), 1, "What a player is told");
                defer card.end();
                _ = self.keys.row(@src(), &card, .told_distance);
                _ = self.keys.row(@src(), &card, .told_by_sight);
            }
            var card = rows.card(@src(), 2, "Hits");
            defer card.end();
            _ = self.keys.row(@src(), &card, .fair_hits);
            _ = self.keys.row(@src(), &card, .cover_time);
            _ = self.keys.row(@src(), &card, .look_back);
        }
        return self.keys.footer(@src(), "network", session, allocator);
    }
};
