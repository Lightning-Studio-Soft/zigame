//! **The web page's touch controls** (`project.json` → `web.touch`,
//! docs/PROJECT_FORMAT.md → "Touch controls", docs/WEB.md → "Touch controls").
//!
//! A phone has no keys and no pad, so the page draws a stick and a few buttons
//! over the game — and which ones is the GAME's to say, in its own files:
//!
//! ```json
//! "web": { "touch": {
//!   "stick": "left",
//!   "buttons": [ { "action": "jump", "label": "Jump" }, "fire" ],
//!   "top": [ "pause" ]
//! } }
//! ```
//!
//! Each control presses an **action** of the input map, so the page sends
//! what that action is bound to: its gamepad button (the page's virtual pad),
//! else its trigger, else its key. A game therefore needs no touch code at
//! all, and a project with no `web.touch` gets a layout derived from its input
//! map (`derive`): the stick on the left stick, its digital actions as
//! buttons, a pause-like one in the top row. `"touch": false` turns it off.
//!
//! Lenient like the input map's reader: a part it cannot use is skipped (that
//! part's default plays) and, when asked, said in one sentence each — what
//! `zigame check` prints. Pure data, no I/O: browser-clean.
const std = @import("std");
const action_map = @import("../runtime/action_map.zig");
const json_depth = @import("../util/json_depth.zig");

const ActionMap = action_map.ActionMap;
const Action = action_map.Action;
const Allocator = std.mem.Allocator;

/// Buttons in the main cluster (the bottom-right corner): six fit a thumb.
pub const max_buttons: usize = 6;
/// Small buttons along the top edge (pause, a map, a menu).
pub const max_top: usize = 3;
/// Longest label, in bytes; a longer one is cut on a character boundary.
pub const max_label_len: usize = 24;

/// What the stick sends.
pub const Stick = enum {
    /// The pad's left stick, analogue (`leftx`, `lefty`).
    left,
    /// The pad's right stick, analogue (`rightx`, `righty`).
    right,
    /// The pad's d-pad, one or two directions at a time.
    dpad,
    /// Keys, one per direction (`Layout.stick_keys`).
    keys,
    /// No stick.
    none,
};

/// The directions of a key stick, in `Layout.stick_keys` order.
pub const directions = [_][]const u8{ "left", "right", "up", "down" };

/// A short name or label, stored in place (a layout never allocates).
pub const Name = struct {
    bytes: [32]u8 = @splat(0),
    len: u8 = 0,

    /// `text`, cut to `limit` bytes on a UTF-8 character boundary.
    pub fn init(text: []const u8, limit: usize) Name {
        var end = @min(text.len, limit, 32);
        if (end < text.len) {
            // Never keep the first bytes of a character whose rest is cut.
            while (end > 0 and text[end] & 0b1100_0000 == 0b1000_0000) end -= 1;
        }
        var name: Name = .{ .len = @intCast(end) };
        @memcpy(name.bytes[0..end], text[0..end]);
        return name;
    }

    pub fn slice(self: *const Name) []const u8 {
        return self.bytes[0..self.len];
    }
};

/// What a touch control sends for its action, in the input map's vocabulary.
pub const Send = union(enum) {
    /// A gamepad button by name (`south`, `start`): the page's virtual pad.
    button: Name,
    /// A trigger pulled all the way (`lefttrigger`, `righttrigger`).
    trigger: Name,
    /// A key by its SDL name (`Space`, `Left Shift`).
    key: Name,

    /// The button, trigger or key name.
    pub fn name(self: *const Send) []const u8 {
        return switch (self.*) {
            inline else => |*value| value.slice(),
        };
    }
};

/// One touch button.
pub const Button = struct {
    /// The action it presses, as the input map spells it.
    action: Name = .{},
    /// What it says.
    label: Name = .{},
    send: Send = .{ .key = .{} },
};

/// The whole overlay.
pub const Layout = struct {
    /// False: `"touch": false` — the page shows no controls at all.
    enabled: bool = true,
    stick: Stick = .none,
    /// For `.keys`: the key for left, right, up and down (`directions`); an
    /// empty name presses nothing that way.
    stick_keys: [directions.len]Name = @splat(.{}),
    buttons: [max_buttons]Button = @splat(.{}),
    button_count: u8 = 0,
    top: [max_top]Button = @splat(.{}),
    top_count: u8 = 0,
    /// What the button says that is there only while a film can be skipped
    /// (docs/STORY.md → "Skipping").
    skip: Name = .init("Skip", max_label_len),

    /// The main cluster, in order: the first is the biggest, nearest the corner.
    pub fn mainButtons(self: *const Layout) []const Button {
        return self.buttons[0..self.button_count];
    }

    /// The top row, in order from the right edge.
    pub fn topButtons(self: *const Layout) []const Button {
        return self.top[0..self.top_count];
    }
};

/// Where `zigame check` hears about what was skipped: one owned sentence each.
pub const Problems = ?*std.ArrayList([]u8);

/// The part of `project.json` this reader cares about; everything else is
/// someone else's (the readers coexist, as `action_map` explains).
const ManifestWeb = struct {
    web: ?std.json.Value = null,
};

/// **The touch layout `project.json` asks for**, over `map` (the same file's
/// input map). Never fails on the file: what cannot be used is skipped, the
/// default fills in, and `problems` (when not null) gets one sentence for
/// each — owned by `allocator`, the caller frees them. A file that is not
/// JSON at all gets the default and no sentence (`check` reports the manifest
/// itself).
pub fn fromManifestJson(allocator: Allocator, text: []const u8, map: *const ActionMap, problems: Problems) error{OutOfMemory}!Layout {
    if (json_depth.exceeds(text, json_depth.max_depth)) return derive(map);
    const parsed = std.json.parseFromSlice(ManifestWeb, allocator, text, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return derive(map),
    };
    defer parsed.deinit();
    var said: Said = .{ .allocator = allocator, .lines = problems };
    const web = parsed.value.web orelse return derive(map);
    const block = switch (web) {
        .object => |object| object,
        .null => return derive(map),
        else => {
            try said.add("\"web\" is an object (its \"touch\" is the page's touch controls); it is ignored", .{});
            return derive(map);
        },
    };
    const touch = block.get("touch") orelse return derive(map);
    return switch (touch) {
        .bool => |on| if (on) derive(map) else .{ .enabled = false },
        .null => derive(map),
        .object => |object| try readBlock(object, map, &said),
        else => blk: {
            try said.add("web.touch is false (no touch controls), true (the default ones) or an object of \"stick\", \"buttons\" and \"top\"; the default controls are used", .{});
            break :blk derive(map);
        },
    };
}

/// **The layout a project gets without `web.touch`**, from its input map:
/// the left stick when a game action reads it (else the d-pad, else the keys
/// of actions called left/right/up/down, else the left stick the menus read);
/// every other digital action that a control can press, in the map's order,
/// as a button — a menu one (start, back, Escape) in the top row. What is no
/// control of the player's (`input.controls`) gets none.
pub fn derive(map: *const ActionMap) Layout {
    var layout: Layout = .{};
    layout.stick = defaultStick(map, &layout.stick_keys);
    for (map.slice()) |*action| {
        if (action.kind != .digital or isUiAction(action)) continue;
        // The menus' own are always there: `pause` has its button.
        if (!action.player and !action_map.isMenuAction(action.getName())) continue;
        if (isMovement(action)) continue;
        const send = sendFor(action) orelse continue;
        const button: Button = .{ .action = Name.init(action.getName(), 32), .label = labelFor(action.getName()), .send = send };
        if (isMenu(action)) {
            if (layout.top_count < max_top) {
                layout.top[layout.top_count] = button;
                layout.top_count += 1;
            }
        } else if (layout.button_count < max_buttons) {
            layout.buttons[layout.button_count] = button;
            layout.button_count += 1;
        }
    }
    return layout;
}

/// **What a control pressing `action` sends**: its first gamepad button, else
/// its first trigger, else its first key — the positive end of an axis
/// action. Null when it is bound only to the mouse, a stick or a chord, which
/// no touch button can press.
pub fn sendFor(action: *const Action) ?Send {
    for (action.slice()) |*binding| {
        if (binding.source == .button and binding.sign > 0 and !binding.isChord() and action_map.isKnownButton(binding.getName()))
            return .{ .button = Name.init(binding.getName(), 32) };
    }
    for (action.slice()) |*binding| {
        if (binding.source == .axis and binding.sign > 0 and !binding.isChord() and isTrigger(binding.getName()))
            return .{ .trigger = Name.init(binding.getName(), 32) };
    }
    for (action.slice()) |*binding| {
        if (binding.source == .key and binding.sign > 0 and !binding.isChord() and binding.name_len > 0)
            return .{ .key = Name.init(binding.getName(), 32) };
    }
    return null;
}

/// "throw_bomb" → "Throw bomb": the action's name in words, cut to fit.
pub fn labelFor(action_name: []const u8) Name {
    var name = Name.init(action_name, max_label_len);
    for (name.bytes[0..name.len]) |*byte| {
        if (byte.* == '_' or byte.* == '-') byte.* = ' ';
    }
    if (name.len > 0) name.bytes[0] = std.ascii.toUpper(name.bytes[0]);
    return name;
}

// ─── The block ─────────────────────────────────────────────────────────────

const Said = struct {
    allocator: Allocator,
    lines: Problems,

    fn add(self: *Said, comptime format: []const u8, args: anytype) error{OutOfMemory}!void {
        const list = self.lines orelse return;
        const line = try std.fmt.allocPrint(self.allocator, format, args);
        errdefer self.allocator.free(line);
        try list.append(self.allocator, line);
    }
};

const block_keys = [_][]const u8{ "stick", "buttons", "top" };

fn readBlock(object: std.json.ObjectMap, map: *const ActionMap, said: *Said) error{OutOfMemory}!Layout {
    var layout = derive(map);
    var keys = object.iterator();
    while (keys.next()) |entry| {
        const known = for (block_keys) |key| {
            if (std.mem.eql(u8, key, entry.key_ptr.*)) break true;
        } else false;
        if (!known) try said.add("web.touch has no \"{s}\" (it has \"stick\", \"buttons\" and \"top\"); it is ignored", .{entry.key_ptr.*});
    }
    if (object.get("stick")) |value| try readStick(value, &layout, said);
    if (object.get("buttons")) |value| {
        if (try readButtons(value, "buttons", &layout.buttons, map, said)) |count| layout.button_count = count;
    }
    if (object.get("top")) |value| {
        if (try readButtons(value, "top", &layout.top, map, said)) |count| layout.top_count = count;
    }
    return layout;
}

fn readStick(value: std.json.Value, layout: *Layout, said: *Said) error{OutOfMemory}!void {
    switch (value) {
        .null => return,
        .string => |text| {
            inline for (.{ Stick.left, Stick.right, Stick.dpad, Stick.none }) |kind| {
                if (std.mem.eql(u8, text, @tagName(kind))) {
                    layout.stick = kind;
                    return;
                }
            }
            try said.add("web.touch.stick \"{s}\" is not a stick: \"left\", \"right\", \"dpad\", \"none\" or {{\"left\": key, \"right\": key, \"up\": key, \"down\": key}}; the default stick is used", .{text});
        },
        .object => |object| {
            var keys: [directions.len]Name = @splat(.{});
            var found: usize = 0;
            var entries = object.iterator();
            while (entries.next()) |entry| {
                const index = directionIndex(entry.key_ptr.*) orelse {
                    try said.add("web.touch.stick has no direction \"{s}\" (left, right, up, down); it is ignored", .{entry.key_ptr.*});
                    continue;
                };
                const key = switch (entry.value_ptr.*) {
                    .string => |text| text,
                    else => "",
                };
                if (key.len == 0 or key.len > action_map.max_binding_len) {
                    try said.add("web.touch.stick.{s} is a key name, such as \"Left\" or \"A\"; it is ignored", .{entry.key_ptr.*});
                    continue;
                }
                keys[index] = Name.init(key, 32);
                found += 1;
            }
            if (found == 0) return;
            layout.stick = .keys;
            layout.stick_keys = keys;
        },
        else => try said.add("web.touch.stick is \"left\", \"right\", \"dpad\", \"none\" or an object of keys; the default stick is used", .{}),
    }
}

/// Read a list of buttons into `out`; null when the value is not a list (the
/// default stays), else how many were kept.
fn readButtons(value: std.json.Value, comptime field: []const u8, out: anytype, map: *const ActionMap, said: *Said) error{OutOfMemory}!?u8 {
    const items = switch (value) {
        .null => return null,
        .array => |array| array.items,
        else => {
            try said.add("web.touch." ++ field ++ " is a list of actions, such as [\"jump\", {{\"action\": \"fire\", \"label\": \"Fire\"}}]; the default is used", .{});
            return null;
        },
    };
    var count: usize = 0;
    for (items, 0..) |item, index| {
        var label: ?[]const u8 = null;
        const name = switch (item) {
            .string => |text| text,
            .object => |object| blk: {
                if (object.get("label")) |given| switch (given) {
                    .string => |text| label = text,
                    else => {},
                };
                const action = object.get("action") orelse {
                    try said.add("web.touch." ++ field ++ "[{d}] has no \"action\"; it is left out", .{index});
                    continue;
                };
                break :blk switch (action) {
                    .string => |text| text,
                    else => {
                        try said.add("web.touch." ++ field ++ "[{d}].action is an action's name; it is left out", .{index});
                        continue;
                    },
                };
            },
            else => {
                try said.add("web.touch." ++ field ++ "[{d}] is not an action's name or {{\"action\": …, \"label\": …}}; it is left out", .{index});
                continue;
            },
        };
        const action = map.find(name) orelse {
            try said.add("web.touch." ++ field ++ " names \"{s}\", which is not an action in the input map; it is left out", .{name});
            continue;
        };
        const send = sendFor(action) orelse {
            try said.add("web.touch." ++ field ++ " names \"{s}\", which is bound to nothing a touch control can press (a gamepad button, a trigger or a key); it is left out", .{name});
            continue;
        };
        if (count == out.len) {
            try said.add("web.touch." ++ field ++ " has room for {d}: \"{s}\" and anything after it are left out", .{ out.len, name });
            break;
        }
        const text = label orelse "";
        if (text.len > max_label_len) {
            try said.add("web.touch." ++ field ++ "[{d}]'s label is cut to {d} bytes", .{ index, max_label_len });
        }
        out[count] = .{
            .action = Name.init(action.getName(), 32),
            .label = if (text.len == 0) labelFor(action.getName()) else Name.init(text, max_label_len),
            .send = send,
        };
        count += 1;
    }
    return @intCast(count);
}

// ─── What the default reads in a map ───────────────────────────────────────

/// The `ui_` actions (the menu's and the join screen's): never buttons of their own.
fn isUiAction(action: *const Action) bool {
    return std.ascii.startsWithIgnoreCase(action.getName(), action_map.defaults.ui_prefix);
}

fn isTrigger(name: []const u8) bool {
    return std.ascii.eqlIgnoreCase(name, "lefttrigger") or std.ascii.eqlIgnoreCase(name, "righttrigger");
}

fn isDpad(name: []const u8) bool {
    return std.ascii.startsWithIgnoreCase(name, "dp");
}

fn isLeftStick(name: []const u8) bool {
    return std.ascii.eqlIgnoreCase(name, "leftx") or std.ascii.eqlIgnoreCase(name, "lefty");
}

fn isRightStick(name: []const u8) bool {
    return std.ascii.eqlIgnoreCase(name, "rightx") or std.ascii.eqlIgnoreCase(name, "righty");
}

fn directionIndex(name: []const u8) ?usize {
    for (directions, 0..) |direction, index| {
        if (std.mem.eql(u8, direction, name)) return index;
    }
    return null;
}

fn isDirectionName(name: []const u8) bool {
    for (directions) |direction| {
        if (std.ascii.eqlIgnoreCase(direction, name)) return true;
    }
    return false;
}

/// A digital action the stick already presses: one named after a direction,
/// or one bound to the d-pad or the left stick and to no other button.
fn isMovement(action: *const Action) bool {
    if (isDirectionName(action.getName())) return true;
    var moves = false;
    for (action.slice()) |*binding| {
        const name = binding.getName();
        switch (binding.source) {
            .button => if (isDpad(name)) {
                moves = true;
            } else return false,
            .axis => if (isLeftStick(name)) {
                moves = true;
            } else if (isTrigger(name)) return false,
            else => {},
        }
    }
    return moves;
}

/// A menu action (pause, a map): bound to start, back, guide or Escape, and to
/// no face button. It goes in the top row.
fn isMenu(action: *const Action) bool {
    var menu = false;
    for (action.slice()) |*binding| {
        const name = binding.getName();
        switch (binding.source) {
            .button => if (std.ascii.eqlIgnoreCase(name, "start") or std.ascii.eqlIgnoreCase(name, "back") or std.ascii.eqlIgnoreCase(name, "guide")) {
                menu = true;
            } else return false,
            .key => if (std.ascii.eqlIgnoreCase(name, "Escape")) {
                menu = true;
            },
            else => {},
        }
    }
    return menu;
}

fn defaultStick(map: *const ActionMap, keys: *[directions.len]Name) Stick {
    var left = false;
    var dpad = false;
    var right = false;
    for (map.slice()) |*action| {
        if (isUiAction(action) or !action.player) continue;
        for (action.slice()) |*binding| {
            const name = binding.getName();
            switch (binding.source) {
                .axis => {
                    if (isLeftStick(name)) left = true;
                    if (isRightStick(name)) right = true;
                },
                .button => if (isDpad(name)) {
                    dpad = true;
                },
                else => {},
            }
        }
    }
    if (left) return .left;
    if (dpad) return .dpad;
    // A keyboard-only game: the keys of its left/right/up/down actions.
    var found: usize = 0;
    for (directions, 0..) |direction, index| {
        const action = map.find(direction) orelse continue;
        if (!action.player) continue;
        for (action.slice()) |*binding| {
            if (binding.source != .key or binding.sign < 0 or binding.name_len == 0 or binding.isChord()) continue;
            keys[index] = Name.init(binding.getName(), 32);
            found += 1;
            break;
        }
    }
    if (found >= 2) return .keys;
    keys.* = @splat(.{});
    if (right) return .right;
    // The menus' `ui_` actions read the left stick.
    return .left;
}

test {
    _ = @import("touch_layout_tests.zig");
}
