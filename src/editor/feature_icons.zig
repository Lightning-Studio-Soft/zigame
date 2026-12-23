//! **A picture for each feature of the list**, for the sheet "What zigame can
//! do" and what else shows one. The list itself (`project/features.zig`) knows no
//! editor code. A new feature without a row here has its area's icon.
const std = @import("std");
const ds = @import("dvui_ds");
const features = @import("../project/features.zig");

const Area = features.Area;
const icons = ds.icons;

/// The icon of `feature`: SVG bytes of the design system's set.
pub fn of(feature: *const features.Feature) []const u8 {
    for (&table) |*row| {
        if (std.mem.eql(u8, row.key, feature.key)) return row.icon;
    }
    return ofArea(feature.area);
}

/// The icon of an area.
pub fn ofArea(area: Area) []const u8 {
    return switch (area) {
        .make => icons.gamepad_2,
        .look => icons.palette,
        .play => icons.play,
        .players => icons.users,
        .agent => icons.bot,
        .back => icons.history,
        .share => icons.package,
        .zigame => icons.app_window,
    };
}

const table = [_]struct { key: []const u8, icon: []const u8 }{
    .{ .key = "describe", .icon = icons.message_square },
    .{ .key = "templates", .icon = icons.layout_template },
    .{ .key = "levels", .icon = icons.layers },
    .{ .key = "behaviours", .icon = icons.coins },
    .{ .key = "screens", .icon = icons.app_window },
    .{ .key = "place", .icon = icons.move_3d },
    .{ .key = "prefabs", .icon = icons.boxes },
    .{ .key = "copies", .icon = icons.copy_plus },
    .{ .key = "scripts", .icon = icons.code },
    .{ .key = "physics", .icon = icons.atom },
    .{ .key = "vehicles", .icon = icons.car },
    .{ .key = "bodies", .icon = icons.bone },
    .{ .key = "enemies", .icon = icons.ghost },
    .{ .key = "fighting", .icon = icons.swords },
    .{ .key = "landscape", .icon = icons.mountain },
    .{ .key = "planets", .icon = icons.earth },
    .{ .key = "two_d", .icon = icons.grid_2x2 },
    .{ .key = "packages", .icon = icons.puzzle },
    .{ .key = "blender", .icon = icons.box },
    .{ .key = "tripo", .icon = icons.image },
    .{ .key = "sounds", .icon = icons.music },
    .{ .key = "art_style", .icon = icons.palette },
    .{ .key = "kits", .icon = icons.download },
    .{ .key = "import", .icon = icons.folder_input },
    .{ .key = "materials", .icon = icons.gem },
    .{ .key = "surfaces", .icon = icons.brick_wall },
    .{ .key = "wear", .icon = icons.cloud_rain },
    .{ .key = "decals", .icon = icons.sticker },
    .{ .key = "light", .icon = icons.sun },
    .{ .key = "effects", .icon = icons.wand_sparkles },
    .{ .key = "particles", .icon = icons.flame },
    .{ .key = "animation", .icon = icons.person_standing },
    .{ .key = "limbs", .icon = icons.footprints },
    .{ .key = "camera", .icon = icons.video },
    .{ .key = "play", .icon = icons.play },
    .{ .key = "record", .icon = icons.clapperboard },
    .{ .key = "pictures", .icon = icons.camera },
    .{ .key = "tests", .icon = icons.flask_conical },
    .{ .key = "replays", .icon = icons.rewind },
    .{ .key = "faults", .icon = icons.bug },
    .{ .key = "performance", .icon = icons.gauge },
    .{ .key = "texture_memory", .icon = icons.memory_stick },
    .{ .key = "controls", .icon = icons.keyboard },
    .{ .key = "same_screen", .icon = icons.users },
    .{ .key = "online", .icon = icons.globe },
    .{ .key = "player_controls", .icon = icons.sliders_horizontal },
    .{ .key = "everybody", .icon = icons.captions },
    .{ .key = "lanes", .icon = icons.split },
    .{ .key = "agent", .icon = icons.bot },
    .{ .key = "answers", .icon = icons.info },
    .{ .key = "plan_first", .icon = icons.list_checks },
    .{ .key = "attach", .icon = icons.paperclip },
    .{ .key = "commands", .icon = icons.square_slash },
    .{ .key = "permissions", .icon = icons.shield_check },
    .{ .key = "turbo", .icon = icons.moon },
    .{ .key = "terminal", .icon = icons.terminal },
    .{ .key = "undo", .icon = icons.undo_2 },
    .{ .key = "history", .icon = icons.history },
    .{ .key = "versions", .icon = icons.git_compare },
    .{ .key = "publish", .icon = icons.package },
    .{ .key = "web", .icon = icons.app_window },
    .{ .key = "itch", .icon = icons.cloud_upload },
    .{ .key = "signing", .icon = icons.badge_check },
    .{ .key = "game_updates", .icon = icons.refresh_cw },
    .{ .key = "player_saves", .icon = icons.save },
    .{ .key = "identity", .icon = icons.tag },
    .{ .key = "settings", .icon = icons.settings },
    .{ .key = "appearance", .icon = icons.accessibility },
    .{ .key = "shortcuts", .icon = icons.keyboard },
    .{ .key = "updates", .icon = icons.circle_arrow_up },
    .{ .key = "upgrade", .icon = icons.package_check },
    .{ .key = "behaviour", .icon = icons.toggle_left },
    .{ .key = "trust", .icon = icons.lock },
};

test "feature_icons: every row is about a feature of the list, once" {
    for (&table, 0..) |*row, index| {
        try std.testing.expect(features.find(row.key) != null);
        for (table[0..index]) |*other| try std.testing.expect(!std.mem.eql(u8, row.key, other.key));
    }
}
