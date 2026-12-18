//! **What the updater window says** (docs/PACKAGING.md → "The updater
//! window"), at each moment of an update, a Go back or the return after
//! failed starts: the headline, the steps and which one is under way, the
//! progress bar's fill, a failure in plain words and the buttons it offers.
//! Pure: the door's calls change a `State`, every state is tested in the core
//! tier, and `view.zig` draws it.
const std = @import("std");
const window = @import("../package/update_engine_window.zig");
const swap = @import("../package/update_engine_swap.zig");
const engine = @import("../package/update_engine.zig");
const engine_release = @import("../package/engine_release.zig");
const handover = @import("../package/update_engine_handover.zig");

pub const Step = window.Step;
pub const Version = engine_release.Version;

/// The buttons a failure offers, in the order they are drawn.
pub const Button = enum {
    /// **Go back to <kept>**: the version the last update replaced.
    go_back,
    /// **Open release page**: the version's page on GitHub, in the browser.
    release_page,
    /// **Close**.
    close,
};

/// How a step is drawn.
pub const Mark = enum { done, now, waiting };

/// Most steps a job shows.
pub const max_steps = 5;

pub const State = struct {
    opening: window.Opening,
    /// The step under way; null before the first.
    step: ?Step = null,
    /// What went wrong, once something did.
    failure: ?window.Failure = null,
    /// The version Go back puts back ("" for none).
    kept: Version = .{},

    pub fn init(opening: window.Opening) State {
        return .{ .opening = opening };
    }

    /// A step was reached. One this job does not show is ignored, and the
    /// window never steps back.
    pub fn reach(self: *State, step: Step) void {
        var buffer: [max_steps]Step = undefined;
        const list = self.steps(&buffer);
        const index = indexOf(list, step) orelse return;
        if (self.step) |now| if (indexOf(list, now)) |at| if (at > index) return;
        self.step = step;
    }

    pub fn fail(self: *State, failure: window.Failure, kept: Version) void {
        self.failure = failure;
        self.kept = kept;
    }

    /// The steps this job shows, in order.
    pub fn steps(self: *const State, buffer: *[max_steps]Step) []const Step {
        const mac = self.opening.kind == .macos_app;
        const list: []const Step = switch (self.opening.job) {
            .update => &.{ .verify, .unpack, .check, .place, .start },
            .msi_update => &.{ .wait_close, .verify, .msi_install, .start },
            .go_back, .went_back_by_itself => if (self.opening.kind == .windows_msi)
                &.{ .wait_close, .check_kept, .msi_install, .start }
            else if (mac)
                &.{ .check_kept, .check, .place, .start }
            else
                &.{ .check_kept, .place, .start },
        };
        @memcpy(buffer[0..list.len], list);
        return buffer[0..list.len];
    }

    pub fn mark(self: *const State, step: Step) Mark {
        var buffer: [max_steps]Step = undefined;
        const list = self.steps(&buffer);
        const now = self.step orelse return .waiting;
        const at = indexOf(list, now) orelse return .waiting;
        const index = indexOf(list, step) orelse return .waiting;
        if (index < at) return .done;
        if (index == at) return .now;
        return .waiting;
    }

    /// The bar's fill, 0 to 1: the steps behind, and half of the one under way.
    pub fn fraction(self: *const State) f32 {
        var buffer: [max_steps]Step = undefined;
        const list = self.steps(&buffer);
        const now = self.step orelse return 0;
        const at = indexOf(list, now) orelse return 0;
        const behind: f32 = @floatFromInt(at);
        return @min(1, (behind + 0.5) / @as(f32, @floatFromInt(list.len)));
    }

    /// The window's title line.
    pub fn headline(self: *const State, buffer: []u8) []const u8 {
        const to = self.opening.to.slice();
        const from = self.opening.from.slice();
        if (self.failure) |failure| return switch (failure) {
            .swap => |outcome| if (outcome == .damaged)
                print(buffer, "zigame needs reinstalling", .{})
            else if (self.goingBack())
                print(buffer, "zigame did not go back to {s}", .{to})
            else
                print(buffer, "zigame {s} was not installed", .{to}),
            .not_started => print(buffer, "zigame {s} could not be started", .{to}),
            .exited => print(buffer, "zigame {s} closed while starting", .{to}),
            .too_long => print(buffer, "zigame {s} has not opened yet", .{to}),
        };
        return switch (self.opening.job) {
            .update, .msi_update => print(buffer, "Updating zigame to {s}", .{to}),
            .go_back => print(buffer, "Going back to zigame {s}", .{to}),
            .went_back_by_itself => print(buffer, "zigame {s} closed twice at start, so zigame is going back to {s}", .{ from, to }),
        };
    }

    fn goingBack(self: *const State) bool {
        return switch (self.opening.job) {
            .go_back, .went_back_by_itself => true,
            .update, .msi_update => false,
        };
    }

    /// The words for one step.
    pub fn stepWords(self: *const State, step: Step, buffer: []u8) []const u8 {
        const kind = self.opening.kind;
        return switch (step) {
            .wait_close => print(buffer, "Waiting for zigame to close", .{}),
            .verify => print(buffer, "Verifying the download", .{}),
            .unpack => if (kind == .linux_appimage)
                print(buffer, "Copying the new AppImage", .{})
            else
                print(buffer, "Unpacking", .{}),
            .check => if (kind == .macos_app)
                print(buffer, "Checking the app's signature", .{})
            else
                print(buffer, "Checking the program", .{}),
            .check_kept => print(buffer, "Checking the kept zigame {s}", .{self.opening.to.slice()}),
            .msi_install => print(buffer, "Windows Installer is installing it", .{}),
            .place => print(buffer, "Putting it in place", .{}),
            .start => print(buffer, "Starting zigame {s}", .{self.opening.to.slice()}),
        };
    }

    /// What went wrong, and what is true now, in a sentence or two ("" before
    /// a failure).
    pub fn failureWords(self: *const State, buffer: []u8) []const u8 {
        const failure = self.failure orelse return buffer[0..0];
        const from = self.opening.from.slice();
        const kept = self.kept.slice();
        return switch (failure) {
            .swap => |outcome| switch (outcome) {
                .damaged => print(buffer, "An update was cut short and could not be put back. Download zigame again from the release page.", .{}),
                .in_use => print(buffer, "Another zigame window of this install is open, so nothing was changed. Close it, then try again. zigame {s} is still installed: Close opens it.", .{from}),
                .msi_gave_up => print(buffer, "Another zigame of this install stayed open, so Windows Installer did not install it. Close every zigame, then use Update and restart.", .{}),
                .refused => print(buffer, "What was waiting is no longer what was signed and checked, so it was deleted. zigame {s} is still installed: Close opens it.", .{from}),
                .kept_refused => print(buffer, "The kept zigame {s} did not pass its check, so it was deleted. zigame {s} is still installed: Close opens it.", .{ self.opening.to.slice(), from }),
                else => print(buffer, "It could not be put in place, and nothing was changed. zigame {s} is still installed: Close opens it.", .{from}),
            },
            .not_started => print(buffer, "It is installed, but it could not be started. Open zigame again the way you usually do.", .{}),
            .exited => if (kept.len > 0)
                print(buffer, "It closed before its window opened. Open it again, or go back to zigame {s}. If it closes at start twice, the next start goes back to {s} by itself.", .{ kept, kept })
            else
                print(buffer, "It closed before its window opened. Open zigame again the way you usually do.", .{}),
            .too_long => print(buffer, "Its window has not opened after {d} minutes. It may still be starting: this window closes when it opens.", .{@divTrunc(handover.wait_seconds, 60)}),
        };
    }

    /// The buttons drawn now: none while the work runs (it is never stopped
    /// half way), and after a failure Go back (when a version is kept),
    /// Open release page and Close.
    pub fn buttons(self: *const State, buffer: *[3]Button) []const Button {
        if (self.failure == null) return buffer[0..0];
        var count: usize = 0;
        if (self.kept.len > 0) {
            buffer[count] = .go_back;
            count += 1;
        }
        buffer[count] = .release_page;
        buffer[count + 1] = .close;
        return buffer[0 .. count + 2];
    }

    pub fn buttonWords(self: *const State, button: Button, buffer: []u8) []const u8 {
        return switch (button) {
            .go_back => print(buffer, "Go back to {s}", .{self.kept.slice()}),
            .release_page => print(buffer, "Open release page", .{}),
            .close => print(buffer, "Close", .{}),
        };
    }

    /// The link under the steps.
    pub const notes_words = "Release notes";

    /// The page of the version going in: its notes.
    pub fn notesPage(self: *const State, buffer: []u8) []const u8 {
        const to = self.opening.to.slice();
        if (!engine_release.validVersion(to)) return print(buffer, "{s}", .{engine_release.latest_page});
        return print(buffer, "{s}tag/v{s}", .{ engine_release.page_prefix, to });
    }
};

fn indexOf(list: []const Step, step: Step) ?usize {
    return std.mem.indexOfScalar(Step, list, step);
}

/// `format` into `buffer`, cut at its end.
fn print(buffer: []u8, comptime format: []const u8, arguments: anytype) []const u8 {
    return std.fmt.bufPrint(buffer, format, arguments) catch buffer;
}

test {
    _ = @import("model_tests.zig");
}
