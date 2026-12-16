//! **The `/` completion list, measured**: the popup the composer opens over
//! the chat, with the built-in commands and every engine tool in it, run
//! through the editor's layout lint at 1.0 and 1.75 (docs/TESTING.md → "The UI
//! dump and lint"). The rows carry the tools' one-line descriptions, which are
//! longer than the built-ins' ever were; a description that does not fit its
//! row is an `elided` finding with the row's source line on it.
const std = @import("std");
const ops_mod = @import("../ops/ops.zig");
const chat_pane = @import("chat_pane.zig");
const context_mod = @import("context.zig");
const harness_mod = @import("pane_test_harness.zig");
const headless = @import("../gpu/headless.zig");
const ui_dump = @import("ui_dump.zig");

const ChatPane = chat_pane.ChatPane;
const Session = ops_mod.Session;
const Project = ops_mod.Project;
const allocator = std.testing.allocator;

const Fixture = struct {
    tmp: std.testing.TmpDir,
    session: *Session,
    pane: ChatPane,
    ctx: context_mod.Context = .{ .window = undefined, .now = 1, .dt = 0.016, .settle_pass = true, .text_input_active = false, .fps = 60, .frame_ms = 16 },

    fn init() !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        var project = try Project.createWithOptions(allocator, buffer[0..length], "empty", "slash popup", .{ .git = false });
        project.deinit();
        const session = try Session.open(allocator, std.testing.io, buffer[0..length]);
        errdefer session.deinit();
        try session.loadDefaultScene();
        return .{ .tmp = tmp, .session = session, .pane = try ChatPane.initDemo(allocator, session) };
    }

    fn deinit(self: *Fixture) void {
        self.pane.deinit();
        self.session.deinit();
        self.tmp.cleanup();
    }

    /// Put `text` in the composer, as if it had been typed.
    fn setComposer(self: *Fixture, text: []const u8) void {
        @memset(&self.pane.composer_buffer, 0);
        @memcpy(self.pane.composer_buffer[0..text.len], text);
    }

    pub fn draw(self: *Fixture) void {
        self.pane.draw(&self.ctx);
    }
};

/// Lint the chat pane with `typed` in the composer at `scale`; print every
/// finding with the widget it is on, and answer how many there were.
fn lintWith(typed: []const u8, scale: f32) !usize {
    // One LOGICAL window at both scales (a 520 x 720 chat column), as
    // `zigame ui lint` measures: the physical window grows with the scale.
    var harness = try harness_mod.openShared(allocator, @intFromFloat(520 * scale), @intFromFloat(720 * scale));
    defer harness.deinit();
    harness.scale = scale;
    var fixture = try Fixture.init();
    defer fixture.deinit();
    fixture.setComposer(typed);
    try harness.settle(&fixture, 4);
    try std.testing.expect(fixture.pane.mention != null);
    var lint = try harness.lintUi(&fixture, allocator);
    defer lint.findings.deinit();
    defer lint.dump.deinit();
    for (lint.findings.items) |finding| {
        std.debug.print("slash popup \"{s}\" @{d}: {s}:{d} {s}: {s} ({s} in {s})\n", .{ typed, scale, finding.src_file, finding.src_line, @tagName(finding.rule), finding.message, finding.widget, finding.parent });
    }
    // The picture, for a person reviewing the look (not a golden): the lint is
    // the measurement, this is what it measured.
    const pixels = try headless.readback(allocator, harness.device.instance, harness.device.device, harness.device.queue, &harness.target);
    defer allocator.free(pixels);
    var path_buffer: [96]u8 = undefined;
    const name = if (typed.len > 1) typed[1..] else "all";
    const path = try std.fmt.bufPrint(&path_buffer, ".zig-cache/ui-review/slash-popup-{s}@{d}.png", .{ name, scale });
    try ui_dump.writeShot(allocator, .{ .width = harness.width, .height = harness.height, .pixels = pixels }, path);
    return lint.findings.items.len;
}

test "the / completion list lints clean at 1.0 and 1.75" {
    for ([_]f32{ 1, 1.75 }) |scale| {
        // A bare `/` (the built-ins first), and a prefix that lists engine tools.
        for ([_][]const u8{ "/", "/s", "/list" }) |typed| {
            try std.testing.expectEqual(@as(usize, 0), try lintWith(typed, scale));
        }
    }
}
