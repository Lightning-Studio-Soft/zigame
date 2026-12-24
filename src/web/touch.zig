//! **The page's touch controls, as the page draws them** (docs/WEB.md ->
//! "Touch controls"). `project/touch_layout.zig` decides the layout in the
//! input map's names; this writes it in the page's numbers, so the page never
//! reads an input map:
//!
//! ```json
//! {"enabled":true,
//!  "stick":{"kind":"axes","side":"left"},
//!  "buttons":[{"action":"jump","label":"Jump","pad":0},{"action":"dash","label":"Dash","key":56}],
//!  "top":[{"action":"pause","label":"Pause","pad":9}],
//!  "skip":"Skip",
//!  "theme":{"accent":"#528df1","surface":"#212534","text":"#eceff6"}}
//! ```
//!
//! - `stick`: `{"kind":"axes","side":"left"|"right"}` (the virtual pad's
//!   stick, analogue), `{"kind":"dpad"}`, `{"kind":"keys","keys":[l,r,u,d]}`
//!   (key-table indexes, -1 for none), or `null`;
//! - a button sends `pad` (a **Standard Gamepad** button index, as
//!   `zigame_web_gamepad` takes it), `trigger` (`"left"`/`"right"`, pulled all
//!   the way) or `key` (a `keys.table` index, as `zigame_web_key` takes it);
//! - `skip`: what the button says that is there while a film can be skipped;
//!   what it sends is the film's to say, frame by frame (`codeOf`);
//! - `theme`: the game's own colours (`project.json` -> `theme`), so the
//!   controls look like its screens;
//! - `size` (1.5), `opacity` (0.6) and `mirrored` (true): how the player has
//!   them (docs/CONTROLS.md -> "The options"), each only when they changed it.
//!
//! `{"enabled":false}` is `"touch": false`: no controls.
const std = @import("std");
const touch_layout = @import("../project/touch_layout.zig");
const theme_mod = @import("../ui/theme.zig");
const keys = @import("keys.zig");
const pads = @import("pads.zig");

const Layout = touch_layout.Layout;
const Writer = std.Io.Writer;
const log = @import("../util/log.zig").scoped(.web);

/// How this player has them: the options `touch.size`, `touch.opacity` and
/// `touch.mirrored`.
pub const Look = struct {
    size: f32 = 1,
    opacity: f32 = 1,
    /// The stick on the right, the buttons on the left.
    mirrored: bool = false,
};

/// Write `layout` as the page's JSON, coloured by `theme`. A button whose key
/// the page's key table lacks is left out (logged: it could never be pressed).
pub fn write(layout: *const Layout, look: Look, theme: *const theme_mod.Theme, out: *Writer) Writer.Error!void {
    var json: std.json.Stringify = .{ .writer = out };
    try json.beginObject();
    try json.objectField("enabled");
    try json.write(layout.enabled);
    if (!layout.enabled) return json.endObject();

    try json.objectField("stick");
    switch (layout.stick) {
        .none => try json.write(null),
        .left, .right => {
            try json.beginObject();
            try json.objectField("kind");
            try json.write("axes");
            try json.objectField("side");
            try json.write(@tagName(layout.stick));
            try json.endObject();
        },
        .dpad => {
            try json.beginObject();
            try json.objectField("kind");
            try json.write("dpad");
            try json.endObject();
        },
        .keys => {
            try json.beginObject();
            try json.objectField("kind");
            try json.write("keys");
            try json.objectField("keys");
            try json.beginArray();
            for (&layout.stick_keys) |*name| {
                const index: i64 = if (name.len == 0) -1 else if (keys.indexOfName(name.slice())) |found| found else blk: {
                    log.warn("touch: the stick's key \"{s}\" is no key a page can send", .{name.slice()});
                    break :blk -1;
                };
                try json.write(index);
            }
            try json.endArray();
            try json.endObject();
        },
    }
    try json.objectField("buttons");
    try writeButtons(&json, layout.mainButtons());
    try json.objectField("top");
    try writeButtons(&json, layout.topButtons());
    try json.objectField("skip");
    try json.write(layout.skip.slice());

    inline for (.{ "size", "opacity" }) |field| {
        const value: f32 = @field(look, field);
        if (value != 1) {
            try json.objectField(field);
            // Steps of a tenth, not what a tenth is in binary.
            try json.print("{d}", .{@round(value * 100) / 100});
        }
    }
    if (look.mirrored) {
        try json.objectField("mirrored");
        try json.write(true);
    }

    try json.objectField("theme");
    try json.beginObject();
    inline for (.{ "accent", "surface", "text" }) |field| {
        try json.objectField(field);
        var hex: [7]u8 = undefined;
        try json.write(colourHex(@field(theme, field), &hex));
    }
    try json.endObject();
    try json.endObject();
}

/// **What a control sends, as one number**, for the button that comes and goes
/// (`zigame_web_touch_skip`): 1 more than its Standard Gamepad button, 101 for the
/// left and 102 for the right trigger, 1001 more than its place in the key table;
/// 0 for what no page can send.
pub fn codeOf(send: *const touch_layout.Send) u32 {
    return switch (send.*) {
        .button => 1 + standardIndex(send.name()),
        .trigger => if (isLeft(send.name())) 101 else 102,
        .key => if (keys.indexOfName(send.name())) |index| 1001 + index else 0,
    };
}

fn isLeft(trigger: []const u8) bool {
    return std.ascii.startsWithIgnoreCase(trigger, "left");
}

fn writeButtons(json: *std.json.Stringify, buttons: []const touch_layout.Button) Writer.Error!void {
    try json.beginArray();
    for (buttons) |*button| {
        const send = &button.send;
        const key_index: ?u32 = switch (send.*) {
            .key => keys.indexOfName(send.name()) orelse {
                log.warn("touch: \"{s}\" presses the key \"{s}\", which is no key a page can send; it is left out", .{ button.action.slice(), send.name() });
                continue;
            },
            else => null,
        };
        try json.beginObject();
        try json.objectField("action");
        try json.write(button.action.slice());
        try json.objectField("label");
        try json.write(button.label.slice());
        switch (send.*) {
            .button => {
                try json.objectField("pad");
                try json.write(standardIndex(send.name()));
            },
            .trigger => {
                try json.objectField("trigger");
                try json.write(if (isLeft(send.name())) "left" else "right");
            },
            .key => {
                try json.objectField("key");
                try json.write(key_index.?);
            },
        }
        try json.endObject();
    }
    try json.endArray();
}

/// The Standard Gamepad index of an engine button name (`pads.standard_buttons`).
/// A name `touch_layout.sendFor` accepted is always there.
fn standardIndex(name: []const u8) u32 {
    for (pads.standard_buttons, 0..) |known, index| {
        const button = known orelse continue;
        if (std.ascii.eqlIgnoreCase(button, name)) return @intCast(index);
    }
    return 0;
}

/// `#rrggbb` for a theme colour (alpha is the page's to choose).
fn colourHex(colour: theme_mod.Color, out: *[7]u8) []const u8 {
    out[0] = '#';
    for (0..3) |channel| {
        const raw = colour[channel];
        const value = if (std.math.isFinite(raw)) std.math.clamp(raw, 0, 1) else 0;
        const byte: u8 = @intFromFloat(@round(value * 255));
        _ = std.fmt.bufPrint(out[1 + channel * 2 ..][0..2], "{x:0>2}", .{byte}) catch unreachable;
    }
    return out;
}

test {
    _ = @import("touch_tests.zig");
}
