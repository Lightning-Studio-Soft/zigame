//! **The `/input` sheet's Local play card**: the join screen's switch, the
//! keyboard's hands and what takes a seat (docs/PROJECT_FORMAT.md → "One keyboard, two people").
//!
//! Every control writes through `set_input_map`, the op `zigame input <dir>
//! hands|join_actions`, the agent's tool and Lua reach, so a click here and a
//! line in `project.json` are one thing. The card is drawn while the project
//! has more than one player at this machine, or has any of these set (so a
//! setting left over is still where a person can take it out); a game for one
//! has nothing to split and no seat to take.
//!
//! - **Keyboard**: whole, or split into hands by the prefixes the project's
//!   actions already spell (`p1_`, `p2_`) — one click each way, and one to add
//!   a hand the actions name that is not one yet.
//! - **A hand's label**: a field per hand, what its seat card on the join
//!   screen says ("Left hand" when left empty). Enter or leaving the field
//!   writes it.
//! - **Joins with**: the action names that take a seat, separated by spaces or
//!   commas; empty is the defaults (`ui_accept`, `ui_join_start`).
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const layout = @import("layout.zig");
const theme_dvui = @import("theme_dvui.zig");
const action_map = @import("../runtime/action_map.zig");
const drawer = @import("inspect_drawer.zig");
const Session = @import("../ops/ops.zig").Session;
const log = @import("../util/log.zig").scoped(.input);

const ActionMap = action_map.ActionMap;
const max_hands = action_map.max_hands;

/// The card, for tests and `zigame ui dump`.
pub const card_tag = "input-local-play";
/// The box around the join screen's switch (a checkbox carries no tag).
pub const join_screen_tag = "input-join-screen";
/// "Split: p1_ · p2_": the keyboard into the hands the actions name.
pub const split_tag = "input-split-keyboard";
/// "Whole keyboard": no hands.
pub const whole_tag = "input-whole-keyboard";
/// "Add p3_": one more hand the actions name.
pub const add_hand_tag = "input-add-hand";
/// One field per hand for its label.
pub const hand_name_tags = [max_hands][]const u8{ "input-hand-name-1", "input-hand-name-2", "input-hand-name-3", "input-hand-name-4" };
/// The join actions' field.
pub const join_actions_tag = "input-join-actions";

/// The width of the caption column: the action cards' lanes'.
pub const lane_label_width = @import("input_sheet.zig").lane_label_width;
/// The card's cell key, past every action card's and the Controllers card's.
const card_cell: usize = std.math.maxInt(u32) - 1;
/// The fields' ids (`drawer.textFieldEx` keys its focus on them, so they are
/// apart from every other field the editor draws).
const name_field_id: usize = 0x1d10;
const join_field_id: usize = 0x1d20;

/// A hand's label, and room for the terminating zero.
pub const name_bytes = action_map.max_name_len + 1;
/// Every join action spelled out with a space between, and the zero.
pub const join_bytes = action_map.max_join_actions * (action_map.max_name_len + 1) + 1;

/// **Whether the sheet draws the card**: more than one player here, or any of
/// its settings off its default.
pub fn shown(map: *const ActionMap) bool {
    return map.local_players > 1 or map.hand_count > 0 or map.join_action_count > 0 or !map.join_screen;
}

/// **The hand prefix an action name begins with**, or null: letters, then
/// digits, then `_`, then the rest of the name (`p1_light` → `p1_`,
/// `player2_jump` → `player2_`). What a fighting game's actions look like
/// (docs/PROJECT_FORMAT.md → "One keyboard, two people").
pub fn handPrefix(name: []const u8) ?[]const u8 {
    var at: usize = 0;
    while (at < name.len and std.ascii.isAlphabetic(name[at])) at += 1;
    if (at == 0) return null;
    const digits = at;
    while (at < name.len and std.ascii.isDigit(name[at])) at += 1;
    if (at == digits or at >= name.len or name[at] != '_') return null;
    if (at + 1 >= name.len or at + 1 > action_map.max_prefix_len) return null;
    return name[0 .. at + 1];
}

/// The hand prefixes a map's actions spell, sorted, at most `max_hands`.
pub const Prefixes = struct {
    items: [max_hands][action_map.max_prefix_len]u8 = undefined,
    lens: [max_hands]usize = @splat(0),
    count: usize = 0,

    pub fn get(self: *const Prefixes, index: usize) []const u8 {
        return self.items[index][0..self.lens[index]];
    }

    fn has(self: *const Prefixes, prefix: []const u8) bool {
        for (0..self.count) |index| {
            if (std.ascii.eqlIgnoreCase(self.get(index), prefix)) return true;
        }
        return false;
    }

    /// Put `prefix` in its sorted place; past `max_hands` the last goes.
    fn add(self: *Prefixes, prefix: []const u8) void {
        if (self.has(prefix)) return;
        var at = self.count;
        while (at > 0 and std.mem.lessThan(u8, prefix, self.get(at - 1))) at -= 1;
        if (at == max_hands) return;
        var index = @min(self.count, max_hands - 1);
        while (index > at) : (index -= 1) {
            self.items[index] = self.items[index - 1];
            self.lens[index] = self.lens[index - 1];
        }
        @memcpy(self.items[at][0..prefix.len], prefix);
        self.lens[at] = prefix.len;
        self.count = @min(self.count + 1, max_hands);
    }

    /// Every prefix of `map`'s actions (`handPrefix`).
    pub fn of(map: *const ActionMap) Prefixes {
        var found: Prefixes = .{};
        for (map.slice()) |*action| {
            if (handPrefix(action.getName())) |prefix| found.add(prefix);
        }
        return found;
    }
};

/// The first prefix of `found` that is not a hand of `map` yet, or null.
pub fn nextHand(map: *const ActionMap, found: *const Prefixes) ?[]const u8 {
    if (map.hand_count >= max_hands) return null;
    for (0..found.count) |index| {
        const prefix = found.get(index);
        var taken = false;
        for (0..map.hand_count) |hand| {
            if (std.ascii.eqlIgnoreCase(map.handPrefix(hand), prefix)) taken = true;
        }
        if (!taken) return prefix;
    }
    return null;
}

/// **The join actions a field spells**: names between spaces and commas.
/// Null for more than `max_join_actions` or a name too long — what the op
/// would refuse, said before it is asked.
pub fn parseJoinActions(typed: []const u8, out: *[action_map.max_join_actions][]const u8) ?[]const []const u8 {
    var count: usize = 0;
    var words = std.mem.tokenizeAny(u8, typed, " ,\t");
    while (words.next()) |word| {
        if (count == out.len or word.len > action_map.max_name_len) return null;
        out[count] = word;
        count += 1;
    }
    return out[0..count];
}

/// `buffer` up to its zero.
fn text(buffer: []const u8) []const u8 {
    return std.mem.sliceTo(buffer, 0);
}

/// Fill `buffer` with `value` and a zero.
fn fill(buffer: []u8, value: []const u8) void {
    const length = @min(value.len, buffer.len - 1);
    @memcpy(buffer[0..length], value[0..length]);
    @memset(buffer[length..], 0);
}

/// **What the join screen calls hand `index` of `count` with no label of its
/// own** — `ActionMap.handName`'s fallback, for the field's placeholder, which
/// must say what clearing a label gives even while the old one is still in
/// the map (`input_sheet_local_play_tests` holds the two together).
pub fn defaultHandName(count: usize, index: usize) []const u8 {
    if (count == 2) return if (index == 0) "Left hand" else "Right hand";
    const numbered = [_][]const u8{ "Hand 1", "Hand 2", "Hand 3", "Hand 4" };
    return numbered[@min(index, numbered.len - 1)];
}

/// The card's own state: the fields' text while a person types in them.
pub const Card = struct {
    names: [max_hands][name_bytes]u8 = @splat(@splat(0)),
    join: [join_bytes]u8 = @splat(0),
    /// Which field had the keyboard last frame: that one keeps what is typed,
    /// every other is read from the map again.
    name_focused: [max_hands]bool = @splat(false),
    join_focused: bool = false,
    /// `InputSheet.narrow`.
    narrow: bool = false,
    /// A caption for the strip, written by the last write.
    caption: [96]u8 = @splat(0),
    caption_len: usize = 0,

    fn note(self: *Card, comptime format: []const u8, args: anytype) []const u8 {
        const written = std.fmt.bufPrint(&self.caption, format, args) catch "Changed local play";
        self.caption_len = written.len;
        return self.caption[0..self.caption_len];
    }

    /// The fields nobody is typing in, read from the map.
    fn refill(self: *Card, map: *const ActionMap) void {
        for (0..max_hands) |index| {
            if (self.name_focused[index]) continue;
            fill(&self.names[index], if (index < map.hand_count) map.hands[index].name.slice() else "");
        }
        if (self.join_focused) return;
        var spelled: std.Io.Writer = .fixed(self.join[0 .. self.join.len - 1]);
        for (map.join_actions[0..@min(map.join_action_count, action_map.max_join_actions)], 0..) |*name, index| {
            if (index > 0) spelled.writeAll(" ") catch break;
            spelled.writeAll(name.slice()) catch break;
        }
        @memset(self.join[spelled.end..], 0);
    }

    /// **The card.** A caption for the strip when it wrote something.
    pub fn draw(self: *Card, session: *Session) ?[]const u8 {
        const theme = ds.tokens.current;
        const map = &session.input_map;
        self.refill(map);
        var written: ?[]const u8 = null;

        // The same snapped cell the action cards sit in, keyed past them.
        var cell = layout.snappedRow(@src(), card_cell);
        defer cell.deinit();
        var card = dvui.box(@src(), .{ .dir = .vertical, .gap = theme.space_2xs }, .{
            .expand = .both,
            .background = true,
            .color_fill = .{ .color = theme.surface_2 },
            .corners = dvui.CornerRect.round(theme.radius_md),
            .padding = ds.paddingXY(layout.snap(theme.space_sm), layout.snap(theme.space_sm)),
            .tag = card_tag,
        });
        defer card.deinit();

        {
            // Exactly one control height, as the Controllers card's head.
            var head = headLine(@src());
            defer head.deinit();
            dvui.labelNoFmt(@src(), "Local play", .{}, .{
                .font = ds.fontMedium(theme.font_size_md),
                .color_text = .{ .color = theme_dvui.onGlass(.primary) },
                .gravity_y = 0.5,
            });
            if (self.narrow) {
                head.deinit();
                head = headLine(@src());
            } else ds.spacer(@src());
            var switch_box = dvui.box(@src(), .{ .dir = .horizontal }, .{ .gravity_y = 0.5, .tag = join_screen_tag });
            defer switch_box.deinit();
            var on = map.join_screen;
            if (ds.checkbox(@src(), &on).size(.sm).label("Join screen").draw()) {
                session.ops().setInputMap(.{ .action = "", .join_screen = on }) catch |err| {
                    log.err("/input: join screen: {s}", .{@errorName(err)});
                };
                written = self.note("Turned the join screen {s}", .{if (on) "on" else "off"});
            }
        }

        // ⚠ The lanes in a box of their own under the head, as the
        // Controllers card's pad lines: a head with a title and a switch is
        // not a row of the caption table (`ui_lint.column`).
        var lanes = dvui.box(@src(), .{ .dir = .vertical, .gap = theme.space_2xs }, .{ .expand = .horizontal });
        defer lanes.deinit();
        if (self.drawKeyboard(session)) |caption| written = caption;
        for (0..@min(map.hand_count, max_hands)) |index| {
            if (self.drawHand(session, index)) |caption| written = caption;
        }
        if (self.drawJoinActions(session)) |caption| written = caption;
        return written;
    }

    fn headLine(src: std.builtin.SourceLocation) *dvui.BoxWidget {
        return dvui.box(src, .{ .dir = .horizontal, .gap = ds.tokens.current.space_sm }, .{
            .expand = .horizontal,
            .min_size_content = .{ .w = 0, .h = layout.control_height },
            .max_size_content = .{ .w = dvui.max_float_safe, .h = layout.control_height },
        });
    }

    fn lane(self: *const Card, src: std.builtin.SourceLocation, index: usize) *dvui.BoxWidget {
        return dvui.box(src, .{ .dir = if (self.narrow) .vertical else .horizontal, .gap = ds.tokens.current.space_2xs }, .{
            .id_extra = index,
            .expand = .horizontal,
            .min_size_content = .{ .w = 0, .h = layout.control_height },
        });
    }

    /// Where a lane's words stand in it (`InputSheet.beside`).
    fn beside(self: *const Card) f32 {
        return if (self.narrow) 0 else 0.5;
    }

    fn laneCaption(self: *const Card, src: std.builtin.SourceLocation, index: usize, words: []const u8) void {
        const theme = ds.tokens.current;
        dvui.labelNoFmt(src, words, .{ .ellipsize = true }, .{
            .id_extra = index,
            .font = ds.font(theme.font_size_md),
            .color_text = .{ .color = theme_dvui.onGlass(.weak) },
            .min_size_content = .{ .w = lane_label_width, .h = 0 },
            .max_size_content = .{ .w = lane_label_width, .h = dvui.max_float_safe },
            .gravity_y = self.beside(),
        });
    }

    /// Whole or split, and the buttons that change it.
    fn drawKeyboard(self: *Card, session: *Session) ?[]const u8 {
        const theme = ds.tokens.current;
        const map = &session.input_map;
        const found = Prefixes.of(map);
        var row = self.lane(@src(), 0);
        defer row.deinit();
        self.laneCaption(@src(), 0, "Keyboard");
        var state_buffer: [48]u8 = undefined;
        const state: []const u8 = if (map.hand_count > 0)
            std.fmt.bufPrint(&state_buffer, "Split into {d} hands", .{map.hand_count}) catch "Split"
        else if (found.count >= 2)
            "Whole, player 1's"
        else
            "Whole. Name actions p1_…, p2_… to split it";
        const said: dvui.Options = .{
            .expand = .horizontal,
            .font = ds.font(theme.font_size_md),
            .color_text = .{ .color = theme_dvui.onGlass(.muted) },
            .gravity_y = self.beside(),
        };
        if (self.narrow) theme_dvui.words(@src(), state, said) else dvui.labelNoFmt(@src(), state, .{ .ellipsize = true }, said);
        if (map.hand_count == 0) {
            if (found.count < 2) return null;
            var label_buffer: [64]u8 = undefined;
            const label = std.fmt.bufPrint(&label_buffer, "Split: {s} · {s}{s}", .{
                found.get(0),
                found.get(1),
                if (found.count > 2) " …" else "",
            }) catch "Split";
            if (!button(label, split_tag)) return null;
            var prefixes: [max_hands][]const u8 = undefined;
            for (0..found.count) |index| prefixes[index] = found.get(index);
            session.ops().setInputMap(.{ .action = "", .keyboard_hands = prefixes[0..found.count] }) catch |err| {
                log.err("/input: keyboard hands: {s}", .{@errorName(err)});
                return self.note("The keyboard was not split: {s}", .{@errorName(err)});
            };
            return self.note("Split the keyboard into {d} hands", .{found.count});
        }
        var result: ?[]const u8 = null;
        if (nextHand(map, &found)) |prefix| {
            var label_buffer: [32]u8 = undefined;
            const label = std.fmt.bufPrint(&label_buffer, "Add {s}", .{prefix}) catch "Add a hand";
            if (button(label, add_hand_tag)) {
                // Copied: the op writes the hands these slices point into.
                var prefix_bytes: [max_hands][action_map.max_prefix_len + 1]u8 = undefined;
                var label_bytes: [max_hands][name_bytes]u8 = undefined;
                var prefixes: [max_hands][]const u8 = undefined;
                var names: [max_hands][]const u8 = undefined;
                const count = @min(map.hand_count, max_hands - 1);
                for (0..count) |index| {
                    fill(&prefix_bytes[index], map.handPrefix(index));
                    prefixes[index] = text(&prefix_bytes[index]);
                    fill(&label_bytes[index], map.hands[index].name.slice());
                    names[index] = text(&label_bytes[index]);
                }
                fill(&prefix_bytes[count], prefix);
                prefixes[count] = text(&prefix_bytes[count]);
                session.ops().setInputMap(.{ .action = "", .keyboard_hands = prefixes[0 .. count + 1], .hand_names = names[0..count] }) catch |err| {
                    log.err("/input: add a hand: {s}", .{@errorName(err)});
                    return self.note("No hand added: {s}", .{@errorName(err)});
                };
                result = self.note("Added the hand {s}", .{prefixes[count]});
            }
        }
        if (button("Whole keyboard", whole_tag)) {
            session.ops().setInputMap(.{ .action = "", .keyboard_hands = &.{} }) catch |err| {
                log.err("/input: whole keyboard: {s}", .{@errorName(err)});
                return self.note("The keyboard stays split: {s}", .{@errorName(err)});
            };
            result = self.note("The keyboard is whole again", .{});
        }
        return result;
    }

    /// One hand: its prefix in the caption column, its label in a field.
    fn drawHand(self: *Card, session: *Session, index: usize) ?[]const u8 {
        const map = &session.input_map;
        var row = self.lane(@src(), index + 1);
        defer row.deinit();
        self.laneCaption(@src(), index + 1, map.handPrefix(index));
        var cell = fieldCell(@src(), self.beside(), index);
        const result = drawer.textFieldEx(@src(), name_field_id + index, &self.names[index], .{
            // What the join screen says when the field is left empty.
            .placeholder = defaultHandName(map.hand_count, index),
            .tag = hand_name_tags[index],
        });
        cell.deinit();
        const left = self.name_focused[index] and !result.focused;
        self.name_focused[index] = result.focused;
        if (!result.enter_pressed and !left) return null;
        const typed = std.mem.trim(u8, text(&self.names[index]), " ");
        if (std.mem.eql(u8, typed, map.hands[index].name.slice())) return null;
        if (typed.len > action_map.max_name_len) return self.note("A hand's label is up to {d} letters", .{action_map.max_name_len});
        var names: [max_hands][]const u8 = undefined;
        var kept: [max_hands][name_bytes]u8 = undefined;
        const count = @min(map.hand_count, max_hands);
        for (0..count) |hand| {
            fill(&kept[hand], if (hand == index) typed else map.hands[hand].name.slice());
            names[hand] = text(&kept[hand]);
        }
        session.ops().setInputMap(.{ .action = "", .hand_names = names[0..count] }) catch |err| {
            log.err("/input: hand label: {s}", .{@errorName(err)});
            return self.note("The label was not set: {s}", .{@errorName(err)});
        };
        return if (typed.len == 0)
            self.note("Hand {s} is called {s} again", .{ map.handPrefix(index), map.handName(index) })
        else
            self.note("Hand {s} is called {s}", .{ map.handPrefix(index), typed });
    }

    /// What takes a seat: a field of names, empty for the defaults.
    fn drawJoinActions(self: *Card, session: *Session) ?[]const u8 {
        const map = &session.input_map;
        const index = max_hands + 1;
        var row = self.lane(@src(), index);
        defer row.deinit();
        self.laneCaption(@src(), index, "Joins with");
        var cell = fieldCell(@src(), self.beside(), index);
        const result = drawer.textFieldEx(@src(), join_field_id, &self.join, .{
            // What takes one when the field is left empty.
            .placeholder = "ui_accept ui_join_start",
            .tag = join_actions_tag,
        });
        cell.deinit();
        const left = self.join_focused and !result.focused;
        self.join_focused = result.focused;
        if (!result.enter_pressed and !left) return null;
        var names: [action_map.max_join_actions][]const u8 = undefined;
        const parsed = parseJoinActions(text(&self.join), &names) orelse
            return self.note("Up to {d} action names, each up to {d} letters", .{ action_map.max_join_actions, action_map.max_name_len });
        // Unchanged: nothing to write.
        const current = map.join_actions[0..@min(map.join_action_count, action_map.max_join_actions)];
        if (parsed.len == current.len) {
            var same = true;
            for (parsed, current) |name, *had| {
                if (!std.mem.eql(u8, name, had.slice())) same = false;
            }
            if (same) return null;
        }
        // Copied: the op writes the map, and the field is read again after.
        var copy: [join_bytes]u8 = undefined;
        @memcpy(&copy, &self.join);
        const copied = parseJoinActions(text(&copy), &names) orelse return null;
        session.ops().setInputMap(.{ .action = "", .join_actions = copied }) catch |err| {
            log.err("/input: join actions: {s}", .{@errorName(err)});
            return self.note("The join actions were not set: {s}", .{@errorName(err)});
        };
        return if (copied.len == 0)
            self.note("The join screen takes the default actions again", .{})
        else
            self.note("The join screen takes {d} action{s}", .{ copied.len, if (copied.len == 1) "" else "s" });
    }
};

/// **The cell a lane's field sits in**: the row's first value starts where
/// the other lanes' do, and the field's own margin is inside it
/// (`ui_lint.column`).
fn fieldCell(src: std.builtin.SourceLocation, gravity_y: f32, index: usize) *dvui.BoxWidget {
    return dvui.box(src, .{ .dir = .horizontal }, .{ .id_extra = index, .expand = .horizontal, .gravity_y = gravity_y });
}

/// A small outlined button with a tag, as the Controllers card's.
fn button(label: []const u8, tag: []const u8) bool {
    return ds.button(@src(), label)
        .variant(.outlined)
        .size(.sm)
        .tag(tag)
        .draw();
}

test {
    _ = @import("input_sheet_local_play_tests.zig");
}
