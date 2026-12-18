//! Tests for what the updater window says (`model.zig`): every job's steps,
//! the bar, each failure's words and the buttons it offers.
const std = @import("std");
const model = @import("model.zig");
const window = @import("../package/update_engine_window.zig");

const State = model.State;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const expectEqualSlices = std.testing.expectEqualSlices;

fn update(kind: @import("../package/update_engine.zig").Kind) State {
    return .init(.{ .job = .update, .kind = kind, .from = .of("1.1.0"), .to = .of("1.1.1") });
}

test "an update shows its five steps, one under way at a time, and the bar fills with them" {
    var state = update(.windows_folder);
    var buffer: [model.max_steps]model.Step = undefined;
    try expectEqualSlices(model.Step, &.{ .verify, .unpack, .check, .place, .start }, state.steps(&buffer));
    try expectEqual(@as(f32, 0), state.fraction());
    try expectEqual(model.Mark.waiting, state.mark(.verify));

    state.reach(.verify);
    try expectEqual(model.Mark.now, state.mark(.verify));
    const first = state.fraction();
    state.reach(.place);
    try expectEqual(model.Mark.done, state.mark(.unpack));
    try expectEqual(model.Mark.now, state.mark(.place));
    try expectEqual(model.Mark.waiting, state.mark(.start));
    try expect(state.fraction() > first);
    // The window never steps back, and a step this job does not show is ignored.
    state.reach(.verify);
    state.reach(.msi_install);
    try expectEqual(model.Mark.now, state.mark(.place));
    state.reach(.start);
    try expect(state.fraction() < 1);
    try expect(state.fraction() > 0.8);

    var words: [160]u8 = undefined;
    try expectEqualStrings("Updating zigame to 1.1.1", state.headline(&words));
    try expectEqualStrings("Starting zigame 1.1.1", state.stepWords(.start, &words));
    // Nothing to press while it works: it is never stopped half way.
    var buttons: [3]model.Button = undefined;
    try expectEqual(@as(usize, 0), state.buttons(&buttons).len);
}

test "each kind of install names its own steps" {
    var words: [160]u8 = undefined;
    const app = update(.macos_app);
    try expectEqualStrings("Checking the app's signature", app.stepWords(.check, &words));
    const appimage = update(.linux_appimage);
    try expectEqualStrings("Copying the new AppImage", appimage.stepWords(.unpack, &words));
    const folder = update(.linux_folder);
    try expectEqualStrings("Unpacking", folder.stepWords(.unpack, &words));
    try expectEqualStrings("Checking the program", folder.stepWords(.check, &words));

    var buffer: [model.max_steps]model.Step = undefined;
    const msi: State = .init(.{ .job = .msi_update, .kind = .windows_msi, .from = .of("1.1.0"), .to = .of("1.1.1") });
    try expectEqualSlices(model.Step, &.{ .wait_close, .verify, .msi_install, .start }, msi.steps(&buffer));
    try expectEqualStrings("Waiting for zigame to close", msi.stepWords(.wait_close, &words));
    const back_app: State = .init(.{ .job = .go_back, .kind = .macos_app, .from = .of("1.1.1"), .to = .of("1.1.0") });
    try expectEqualSlices(model.Step, &.{ .check_kept, .check, .place, .start }, back_app.steps(&buffer));
    try expectEqualStrings("Checking the kept zigame 1.1.0", back_app.stepWords(.check_kept, &words));
}

test "the return after failed starts says why in its headline" {
    var words: [160]u8 = undefined;
    const back: State = .init(.{ .job = .went_back_by_itself, .kind = .linux_folder, .from = .of("1.1.1"), .to = .of("1.1.0") });
    try expectEqualStrings("zigame 1.1.1 closed twice at start, so zigame is going back to 1.1.0", back.headline(&words));
    const asked: State = .init(.{ .job = .go_back, .kind = .linux_folder, .from = .of("1.1.1"), .to = .of("1.1.0") });
    try expectEqualStrings("Going back to zigame 1.1.0", asked.headline(&words));
}

test "a new version that closed at start offers Go back, the release page and Close, in plain words" {
    var state = update(.linux_folder);
    state.reach(.start);
    state.fail(.exited, .of("1.1.0"));
    var words: [240]u8 = undefined;
    try expectEqualStrings("zigame 1.1.1 closed while starting", state.headline(&words));
    const sentence = state.failureWords(&words);
    try expect(std.mem.indexOf(u8, sentence, "go back to zigame 1.1.0") != null);
    try expect(std.mem.indexOf(u8, sentence, "twice") != null);
    var buttons: [3]model.Button = undefined;
    try expectEqualSlices(model.Button, &.{ .go_back, .release_page, .close }, state.buttons(&buttons));
    try expectEqualStrings("Go back to 1.1.0", state.buttonWords(.go_back, &words));
    try expectEqualStrings("Open release page", state.buttonWords(.release_page, &words));
    try expectEqualStrings("Close", state.buttonWords(.close, &words));
}

test "with no version kept there is no Go back, and a refused swap says what is still installed" {
    var state = update(.windows_folder);
    state.reach(.verify);
    state.fail(.{ .swap = .refused }, .{});
    var buttons: [3]model.Button = undefined;
    try expectEqualSlices(model.Button, &.{ .release_page, .close }, state.buttons(&buttons));
    var words: [240]u8 = undefined;
    try expectEqualStrings("zigame 1.1.1 was not installed", state.headline(&words));
    try expect(std.mem.indexOf(u8, state.failureWords(&words), "zigame 1.1.0 is still installed: Close opens it.") != null);
}

test "a Go back whose kept version is refused says it was deleted, and offers no Go back" {
    var state: State = .init(.{ .job = .go_back, .kind = .macos_app, .from = .of("1.1.1"), .to = .of("1.1.0") });
    state.reach(.check);
    // The swap deleted the kept version: none is kept any more.
    state.fail(.{ .swap = .kept_refused }, .{});
    var buttons: [3]model.Button = undefined;
    try expectEqualSlices(model.Button, &.{ .release_page, .close }, state.buttons(&buttons));
    var words: [240]u8 = undefined;
    try expectEqualStrings("zigame did not go back to 1.1.0", state.headline(&words));
    try expectEqualStrings("The kept zigame 1.1.0 did not pass its check, so it was deleted. zigame 1.1.1 is still installed: Close opens it.", state.failureWords(&words));
}

test "a window that has not opened after the wait says how long, and that it closes when it opens" {
    var state = update(.linux_appimage);
    state.reach(.start);
    state.fail(.too_long, .of("1.1.0"));
    var words: [240]u8 = undefined;
    try expectEqualStrings("zigame 1.1.1 has not opened yet", state.headline(&words));
    try expect(std.mem.indexOf(u8, state.failureWords(&words), "after 2 minutes") != null);
}

test "every failure has a headline and words, and none of them is cut" {
    const failures = [_]window.Failure{ .{ .swap = .refused }, .{ .swap = .kept_refused }, .{ .swap = .failed }, .{ .swap = .in_use }, .{ .swap = .damaged }, .{ .swap = .msi_gave_up }, .not_started, .exited, .too_long };
    for ([_]window.Job{ .update, .go_back, .went_back_by_itself, .msi_update }) |job| for (failures) |failure| {
        var state: State = .init(.{ .job = job, .kind = .windows_folder, .from = .of("10.20.300-rc.12"), .to = .of("10.20.301-rc.12") });
        state.fail(failure, .of("10.20.299-rc.12"));
        var words: [320]u8 = undefined;
        const headline = state.headline(&words);
        try expect(headline.len > 0 and headline.len < words.len);
        const sentence = state.failureWords(&words);
        try expect(sentence.len > 0 and sentence.len < words.len);
        try expect(std.mem.endsWith(u8, sentence, "."));
    };
}

test "the notes link is the version's own release page" {
    var words: [160]u8 = undefined;
    const state = update(.linux_folder);
    try expectEqualStrings("https://github.com/Lightning-Studio-Soft/zigame/releases/tag/v1.1.1", state.notesPage(&words));
}
