//! Fuzz target: `project.json` (`project/manifest.zig`) — the first file every
//! command reads, and every reader of it: the manifest, `zigame check`'s
//! diagnosis (which must agree with it), the input map, the theme and the
//! editor block. What loads is re-encoded and read again.
const std = @import("std");
const fuzz = @import("../fuzz.zig");
const common = @import("common.zig");
const manifest = @import("../../project/manifest.zig");
const action_map = @import("../../runtime/action_map.zig");
const action_context = @import("../../runtime/action_context.zig");
const action_memory = @import("../../runtime/action_memory.zig");
const haptics = @import("../../runtime/haptics.zig");
const rumble_patterns = @import("../../runtime/rumble_patterns.zig");
const trigger_feel = @import("../../runtime/trigger_feel.zig");
const scripting_input = @import("../../scripting/input.zig");
const theme = @import("../../ui/theme.zig");
const editor_settings = @import("../../project/editor_settings.zig");
const tag_colors = @import("../../project/tag_colors.zig");
const touch_layout = @import("../../project/touch_layout.zig");

const Allocator = std.mem.Allocator;
const Target = fuzz.Target;

/// `project.json` (`project/manifest.zig`): the first file every command reads.
pub const target = Target{
    .name = "project_json",
    .format = .json,
    .run = runProjectJson,
    .dictionary = &.{ "name", "version", "author", "icon", "start_scene", "physics", "gravity", "collision", "window", "audio", "rendering", "perf", "publish", "input", "theme", "editor", "seed", "fonts", "agent", "width", "height", "fullscreen", "vsync", "budget_ms", "post_process", "buses", "actions", "keys", "targets", "tag_colors", "snap", "cameras", "web", "touch", "stick", "buttons", "top", "label", "action", "contexts", "priority", "on", "alone", "menus", "trigger", "seconds", "delay", "combo", "tap", "hold", "double_tap", "repeat", "toggle", "reach", "curve", "round", "mouse_scale", "mouse_curve", "axes", "kind", "axis", "held", "player", "controls", "Left Ctrl+S", "rumbles", "beats", "lights", "#2b7bff", "lost_controller", "pause", "go_on", "drop_in", "feel", "resist", "weapon", "buzz", "from", "to", "strength", "hertz", "lefttrigger", "righttrigger", "paddle1", "touchpad", "local_players", "join_screen", "join_minimum", "join_actions", "keyboard_hands", "hand_names" },
};

/// What the controllers of a stranger's game are told: every pattern of its
/// own played to its end, each trigger's feel in bytes and in shakes, and its
/// settings, which read back as they were written.
fn tellControllers(allocator: Allocator, map: *const action_map.ActionMap) anyerror!void {
    const frame: f32 = 1.0 / 20.0;
    const longest = rumble_patterns.max_beats * @as(usize, @intFromFloat(rumble_patterns.max_beat_seconds / frame)) + 2;
    for (map.pads.rumbles.slice()) |*pattern| {
        var player: rumble_patterns.Player = .{};
        player.start(.{ .pad = 1 }, pattern.slice(), 1);
        for (0..longest) |_| {
            if (!player.isPlaying()) break;
            var out: [rumble_patterns.Player.max_playing]rumble_patterns.Began = undefined;
            for (player.step(frame, &out)) |*began| _ = haptics.Rumble.ofBeat(&began.beat).motors();
        } else return error.NeverEnds;
    }
    const pair = trigger_feel.pairOf(map, std.math.maxInt(action_context.Set), &.{}, 1);
    _ = trigger_feel.packet(&pair);
    var small: trigger_feel.Imitation = .{};
    for ([_]f32{ 0, 0.3, 0.7, 1, 0.2 }) |pull| {
        const shake = small.step(&pair.right, pull);
        if (!(shake >= 0 and shake <= 1)) return error.ShakeOutOfRange;
    }

    const first = try writtenPads(allocator, map);
    defer allocator.free(first);
    var again = action_map.fromManifestJson(allocator, first) catch |err| switch (err) {
        error.OutOfMemory => return err,
        error.Malformed => return common.oracleRefused("project.json: the engine does not read the controllers' settings it wrote", first, err),
    };
    defer again.deinit();
    const second = try writtenPads(allocator, &again);
    defer allocator.free(second);
    if (!std.mem.eql(u8, first, second)) return common.oracle("project.json: the controllers' settings read again were others", first, second);
}

fn writtenPads(allocator: Allocator, map: *const action_map.ActionMap) error{OutOfMemory}![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var jws: std.json.Stringify = .{ .writer = &out.writer };
    writeManifestOfPads(&jws, map) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

fn writeManifestOfPads(jws: *std.json.Stringify, map: *const action_map.ActionMap) std.json.Stringify.Error!void {
    try jws.beginObject();
    try jws.objectField("input");
    try jws.beginObject();
    try map.pads.write(jws);
    try jws.endObject();
    try jws.endObject();
}

/// Some frames with the map's first inputs going up and down and its contexts
/// coming and going: a stranger's chords, combos and curves give every action
/// a value, and an axis a finite one.
fn pressButtons(allocator: Allocator, map: *const action_map.ActionMap) anyerror!void {
    var snapshot: scripting_input.InputSnapshot = .{};
    var memory: action_memory.Memory = .{};
    defer memory.deinit();
    const actions = map.slice()[0..@min(map.slice().len, 8)];
    for (0..24) |frame| {
        snapshot.endFrame();
        for (actions, 1..) |*action, place| {
            const down = (frame / place) % 2 == 0;
            for (action.slice()) |*binding| {
                for (0..binding.cut_count) |part| snapshot.setKey(binding.held(part), down) catch {};
                if (binding.source == .axis) {
                    snapshot.setAxis(binding.main(), if (down) 0.7 else 0) catch {};
                } else snapshot.setKey(binding.main(), down) catch {};
            }
        }
        const asked: action_context.Set = @truncate(frame *% 0x2b1);
        memory.apply(allocator, map, &snapshot, asked, frame % 7 == 6);
        for (actions) |*action| {
            if (action.kind != .axis) continue;
            const value = snapshot.axis(action.getName());
            if (!(value >= -1 and value <= 1)) return error.AxisOutOfRange;
        }
    }
}

fn runProjectJson(allocator: Allocator, input: []const u8) anyerror!void {
    // The other readers of the same file: the input map, the theme, and the
    // page's touch controls over that input map (saying what they skip).
    var map = action_map.fromManifestJson(allocator, input) catch |err| switch (err) {
        error.OutOfMemory => return err,
        error.Malformed => action_map.builtin(),
    };
    defer map.deinit();
    var touch_problems: std.ArrayList([]u8) = .empty;
    defer {
        for (touch_problems.items) |line| allocator.free(line);
        touch_problems.deinit(allocator);
    }
    _ = try touch_layout.fromManifestJson(allocator, input, &map, &touch_problems);
    try pressButtons(allocator, &map);
    try tellControllers(allocator, &map);
    _ = theme.fromManifestJson(allocator, input) catch |err| if (err == error.OutOfMemory) return err;
    const problem = try manifest.diagnose(allocator, input);
    defer if (problem) |found| allocator.free(found.message);
    const parsed = manifest.parse(allocator, input) catch |err| {
        if (err == error.OutOfMemory) return err;
        // `zigame check` must name the reason a project will not open.
        if (problem == null) return common.oracleRefused("project.json: parse refused it but diagnose found nothing", input, err);
        return err;
    };
    defer parsed.deinit();
    if (problem) |found| {
        std.debug.print("\nfuzz oracle: project.json: diagnose says {s}\n", .{found.message});
        return common.oracleRefused("project.json: diagnose refused a manifest parse accepts", input, error.Accepted);
    }
    // The editor block is read leniently, field by field.
    _ = editor_settings.snapOf(parsed.value.editor);
    _ = editor_settings.bookmarksOf(parsed.value.editor);
    var problems: [16]tag_colors.Problem = undefined;
    _ = tag_colors.problems(parsed.value.editor, &problems);
    _ = tag_colors.resolve(parsed.value.editor, "enemy");
    // What the engine writes back (every settings op re-encodes the file).
    const first = try manifest.encode(allocator, parsed.value);
    defer allocator.free(first);
    const again = manifest.parse(allocator, first) catch |err| {
        if (err == error.OutOfMemory) return err;
        return common.oracleRefused("project.json: the engine does not read the manifest it wrote", first, err);
    };
    defer again.deinit();
    const second = try manifest.encode(allocator, again.value);
    defer allocator.free(second);
    if (!std.mem.eql(u8, first, second)) return common.oracle("project.json: re-encoding the re-read manifest wrote different bytes", first, second);
}
