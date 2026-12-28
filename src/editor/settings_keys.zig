//! **A row that is one key of `project.json`**: read, drafted, checked, drawn and
//! written from its line in `settings_catalog.zig` (`Key`), which also says how a
//! new one is added.
//!
//! A page keeps the `Keys` of its rows. Apply writes what somebody changed on them
//! and nothing else, as one patch through the operation that the command and the
//! agent's tool use, so the rest of the file stays as it is, and so does what was
//! written there while the page was open.
//!
//! **A value the key has when it is left out is written by leaving it out**, and an
//! object of the block with nothing else in it goes with its last key: a
//! `rendering.resolution` that is there and says nothing is not the same as none.
const std = @import("std");
const ds = @import("dvui_ds");
const rows = @import("settings_rows.zig");
const catalog = @import("settings_catalog.zig");
const json_patch = @import("../project/json_patch.zig");
const manifest = @import("../project/manifest.zig");
const net_settings = @import("../project/net_settings.zig");
const perf_settings = @import("../project/perf_settings.zig");
const rendering_settings = @import("../project/rendering_settings.zig");
const Session = @import("../ops/ops.zig").Session;

const Allocator = std.mem.Allocator;
const Block = catalog.Block;
const Info = catalog.Info;
const Key = catalog.Key;
const Setting = catalog.Setting;

// ─── The blocks ─────────────────────────────────────────────────────────────

/// What a block holds, with the value each key has when it is left out.
fn Model(comptime block: Block) type {
    return switch (block) {
        .rendering => rendering_settings.Settings,
        .perf => perf_settings.Settings,
        .net => net_settings.Settings,
    };
}

/// The block as the file has it, its defaults filled in; null for one that depends
/// on another key. The caller frees it.
fn readBlock(block: Block, session: *Session, allocator: Allocator) ![]u8 {
    const ops = session.ops();
    return switch (block) {
        .rendering => ops.getRenderingSettings(allocator),
        .perf => ops.getPerfSettings(allocator),
        // `getNetSettings` says how far back the host looks when the file does not.
        .net => {
            const bytes = try session.project.readFile(allocator, manifest.file_name, manifest.max_bytes);
            defer allocator.free(bytes);
            const parsed = try manifest.parse(allocator, bytes);
            defer parsed.deinit();
            return std.json.Stringify.valueAlloc(allocator, parsed.value.netSettings(), .{});
        },
    };
}

/// Write a patch of the block: its one validation and its one write.
fn writeBlock(block: Block, session: *Session, patch: []const u8) !void {
    const ops = session.ops();
    return switch (block) {
        .rendering => ops.setRenderingSettings(patch),
        .perf => ops.setPerfSettings(patch),
        .net => ops.setNetSettings(patch),
    };
}

// ─── The rows ───────────────────────────────────────────────────────────────

/// What a row shows, up to a zero.
const Text = [32]u8;

/// The fields' own numbers among the settings' (`rows.fieldCell`).
const field_ids: usize = 0xb00;

/// Words beside a few values need more than a name does: most have a line of help.
const words_beside_values: f32 = 200;

const unsaved = "These settings could not be saved.";
/// Everybody in a match plays by the settings it began with.
pub const while_live = "A match is live. Leave it, then press Apply again.";

/// **The rows of `settings`**, each a key of `block`: what they show, and what the
/// file said when they were read.
pub fn Keys(comptime block: Block, comptime settings: []const Setting) type {
    return KeysIn(block, settings, Setting.info);
}

/// The same with the rows' lines from `infoOf`: a test has some of its own.
pub fn KeysIn(comptime block: Block, comptime settings: []const Setting, comptime infoOf: fn (Setting) Info) type {
    comptime {
        @setEvalBranchQuota(20_000);
        for (settings) |setting| check(block, setting, infoOf(setting));
    }
    return struct {
        const Self = @This();

        draft: [settings.len]Text = @splat(@splat(0)),
        saved: [settings.len]Text = @splat(@splat(0)),
        /// A value of the file's that its row has no button for: one more button,
        /// which stays until the sheet opens again, whatever is chosen meanwhile.
        own_values: [settings.len]Text = @splat(@splat(0)),
        read_ok: bool = false,
        /// Why Apply wrote nothing, and the row that is about.
        problem: []const u8 = "",
        problem_buffer: [160]u8 = @splat(0),
        problem_at: ?Setting = null,

        /// Read the rows from the file.
        pub fn show(self: *Self, session: *Session, allocator: Allocator) void {
            self.read_ok = false;
            self.problem = "These settings could not be read.";
            const json = readBlock(block, session, allocator) catch return;
            defer allocator.free(json);
            const parsed = std.json.parseFromSlice(Model(block), allocator, json, .{}) catch return;
            defer parsed.deinit();
            self.take(parsed.value);
        }

        /// The same from a block somebody else has read.
        pub fn take(self: *Self, value: Model(block)) void {
            inline for (settings, 0..) |setting, index| self.saved[index] = textOf(comptime infoOf(setting).key.?, value);
            self.draft = self.saved;
            self.own_values = @splat(@splat(0));
            self.forgetProblem();
            self.read_ok = true;
        }

        /// Show what a file without any of these keys does. Nothing is written.
        pub fn reset(self: *Self) void {
            inline for (settings, 0..) |setting, index| self.draft[index] = absentText(Model(block), comptime infoOf(setting).key.?);
            self.forgetProblem();
        }

        pub fn forgetProblem(self: *Self) void {
            self.problem = "";
            self.problem_at = null;
        }

        /// What `setting`'s row shows: hundredths of a key in `Key.percent`.
        pub fn text(self: *const Self, comptime setting: Setting) []const u8 {
            return textAt(&self.draft[comptime indexOf(setting)]);
        }

        /// What it showed when the file was read.
        pub fn savedText(self: *const Self, comptime setting: Setting) []const u8 {
            return textAt(&self.saved[comptime indexOf(setting)]);
        }

        pub fn set(self: *Self, comptime setting: Setting, value: []const u8) void {
            self.draft[comptime indexOf(setting)] = copied(value);
        }

        /// Whether the row shows what it does of a file without its key.
        pub fn atRest(self: *const Self, comptime setting: Setting) bool {
            const absent = absentText(Model(block), comptime infoOf(setting).key.?);
            return std.mem.eql(u8, self.text(setting), textAt(&absent));
        }

        /// The number in `setting`'s field, or null when it is none the file takes.
        pub fn number(self: *const Self, comptime setting: Setting) ?f64 {
            const key = comptime infoOf(setting).key.?;
            const typed = std.fmt.parseFloat(f64, trimmed(self.text(setting))) catch return null;
            return if (fits(Leaf(Model(block), key.path), key, typed)) typed else null;
        }

        // ─── Drawing ────────────────────────────────────────────────────────

        /// `setting`'s row in `card`, with the control its key has. True when the
        /// person used it.
        pub fn row(self: *Self, src: std.builtin.SourceLocation, card: *rows.Card, comptime setting: Setting) bool {
            var line = card.row(src, setting, comptime rowOptions(setting));
            defer line.end();
            return self.control(&line, setting, self.text(setting));
        }

        /// How that row is laid out, for a page that opens it itself.
        pub fn rowOptions(comptime setting: Setting) rows.RowOptions {
            const info = infoOf(setting);
            const beside: rows.RowOptions = .{ .name = info.name, .help = info.help };
            if (info.key.?.control != .choices) return beside;
            return .{ .name = info.name, .help = info.help, .control = .wide, .words_need = words_beside_values };
        }

        /// Only the control, in a row the page has opened, showing `shown`: what
        /// the row's text is, unless the page knows better.
        pub fn control(self: *Self, line: *rows.Row, comptime setting: Setting, shown: []const u8) bool {
            const key = comptime infoOf(setting).key.?;
            const tag = comptime tagOf(setting);
            switch (key.control) {
                .toggle => {
                    var on = std.mem.eql(u8, shown, "true");
                    if (!rows.switchCell(tag, &on)) return false;
                    self.set(setting, if (on) "true" else "false");
                    return true;
                },
                .choices => |choices| return self.choose(line, setting, choices, shown),
                .number, .variable => {
                    const typed = &self.draft[comptime indexOf(setting)];
                    const before = typed.*;
                    const placeholder = if (key.control == .number) key.control.number.empty else "Always";
                    _ = rows.fieldCell(@src(), field_ids + @backingInt(setting), tag, typed, .{ .width = rows.number_width, .placeholder = placeholder });
                    return !std.mem.eql(u8, textAt(&before), textAt(typed));
                },
            }
        }

        fn choose(self: *Self, line: *rows.Row, comptime setting: Setting, comptime choices: []const catalog.Choice, shown: []const u8) bool {
            const key = comptime infoOf(setting).key.?;
            const own = &self.own_values[comptime indexOf(setting)];
            for ([_][]const u8{ self.savedText(setting), self.text(setting) }) |value| {
                if (value.len > 0 and placeOf(choices, value) == null) own.* = copied(value);
            }
            var labels: [choices.len + 1][]const u8 = undefined;
            var tags: [choices.len + 1][]const u8 = undefined;
            inline for (choices, 0..) |choice, place| {
                labels[place] = choice.label;
                tags[place] = comptime tagOf(setting) ++ "." ++ choice.value;
            }
            var count: usize = choices.len;
            var buffer: [40]u8 = undefined;
            if (textAt(own).len > 0) {
                labels[count] = if (key.percent) std.fmt.bufPrint(&buffer, "{d}\u{a0}%", .{hundredths(textAt(own))}) catch textAt(own) else textAt(own);
                tags[count] = comptime tagOf(setting) ++ ".own";
                count += 1;
            }
            const chosen: ?usize = placeOf(choices, shown) orelse if (shown.len > 0) choices.len else null;
            const pressed = line.choose(labels[0..count], tags[0..count], chosen) orelse return false;
            self.set(setting, if (pressed < choices.len) choices[pressed].value else textAt(own));
            return true;
        }

        /// The bottom of a page that has nothing but these rows; its buttons' tags
        /// begin with `page`. True when Apply saved something.
        pub fn footer(self: *Self, src: std.builtin.SourceLocation, comptime page: []const u8, session: *Session, allocator: Allocator) bool {
            const bottom = rows.footer(src, self.problem, page ++ ".problem");
            defer bottom.end();
            if (ds.button(@src(), "Reset").tag(page ++ ".reset").variant(.ghost).size(.sm).draw()) self.reset();
            return rows.applyButton(@src(), "Apply", page ++ ".apply", self.read_ok) and self.apply(session, allocator);
        }

        // ─── Writing ────────────────────────────────────────────────────────

        /// Save what was changed on the rows. True when there was something and
        /// the file has it.
        pub fn apply(self: *Self, session: *Session, allocator: Allocator) bool {
            var arena_state: std.heap.ArenaAllocator = .init(allocator);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            const patch = self.changes(arena, session) catch return false;
            if (patch.count() == 0) {
                // The file may have moved on since the rows were read.
                const own_values = self.own_values;
                self.show(session, allocator);
                self.own_values = own_values;
                return false;
            }
            return self.send(arena, session, patch);
        }

        /// **What was changed on the rows, as a patch of the block**, in `arena`.
        /// An error has left the reason in `problem`.
        pub fn changes(self: *Self, arena: Allocator, session: *Session) error{Refused}!std.json.ObjectMap {
            self.forgetProblem();
            const stored = storedBlock(arena, session);
            var patch: std.json.ObjectMap = .empty;
            inline for (settings, 0..) |setting, index| {
                const key = comptime infoOf(setting).key.?;
                const typed = trimmed(textAt(&self.draft[index]));
                const shown = textAt(&self.saved[index]);
                if (!std.mem.eql(u8, typed, shown)) {
                    const wanted = try self.checked(setting, typed);
                    // A choice given up takes along what its row showed, not
                    // another that was written there since.
                    const given_up = key.control == .choices and textAt(&wanted).len == 0;
                    if (!std.mem.eql(u8, textAt(&wanted), shown) and !(given_up and saysOther(key, arena, stored, shown))) {
                        const value = jsonOf(Model(block), key, arena, textAt(&wanted)) catch return self.notSaved();
                        put(arena, &patch, key.path, value) catch return self.notSaved();
                    }
                }
            }
            var members = patch.iterator();
            while (members.next()) |member| {
                if (member.value_ptr.* != .object) continue;
                const empty = saysNothing(arena, stored, member.key_ptr.*, member.value_ptr.*) catch return self.notSaved();
                if (empty) member.value_ptr.* = .null;
            }
            return patch;
        }

        /// Save `patch`: these rows' `changes`, and what else the page has to say
        /// about the block.
        pub fn send(self: *Self, arena: Allocator, session: *Session, patch: std.json.ObjectMap) bool {
            var out: std.Io.Writer.Allocating = .init(arena);
            std.json.Stringify.value(std.json.Value{ .object = patch }, .{}, &out.writer) catch return self.failed();
            writeBlock(block, session, out.written()) catch |err| {
                _ = self.failed();
                if (block == .net and err == error.PlayInProgress) self.problem = while_live;
                return false;
            };
            return true;
        }

        fn failed(self: *Self) bool {
            self.problem = unsaved;
            return false;
        }

        fn notSaved(self: *Self) error{Refused} {
            self.problem = unsaved;
            return error.Refused;
        }

        /// `typed` as the row shows it once the file has it, or why it cannot have
        /// it.
        fn checked(self: *Self, comptime setting: Setting, typed: []const u8) error{Refused}!Text {
            const key = comptime infoOf(setting).key.?;
            switch (key.control) {
                .toggle, .choices => return copied(typed),
                .variable => {
                    const limit = @import("../components/variables.zig").max_name_len;
                    if (typed.len > limit) return self.refuse(setting, "use a name of at most {d} bytes.", .{limit});
                    return copied(typed);
                },
                .number => |range| {
                    if (typed.len == 0 and range.empty.len > 0) return copied("");
                    const Value = Leaf(Model(block), key.path);
                    const value = std.fmt.parseFloat(f64, typed) catch std.math.nan(f64);
                    if (fits(Value, key, value)) return printed(key, fileNumber(key, value));
                    // What is no number is no whole one either.
                    if (@typeInfo(Value) == .int and value != @trunc(value)) return self.refuse(setting, "enter a whole number.", .{});
                    if (std.math.isNan(value)) return self.refuse(setting, "enter a number.", .{});
                    return self.refuse(setting, "use {d} to {d}.", .{ shownNumber(key, range.least), shownNumber(key, range.most) });
                },
            }
        }

        /// Say why a value of `setting` is not saved.
        pub fn refuse(self: *Self, setting: Setting, comptime format: []const u8, args: anytype) error{Refused} {
            self.problem = std.fmt.bufPrint(&self.problem_buffer, "{s}: " ++ format, .{infoOf(setting).name} ++ args) catch "A value is outside what it may be.";
            self.problem_at = setting;
            return error.Refused;
        }

        /// The block as it stands in the file, with what this zigame does not know.
        fn storedBlock(arena: Allocator, session: *Session) ?std.json.Value {
            const bytes = session.project.readFile(arena, manifest.file_name, manifest.max_bytes) catch return null;
            const document = std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{}) catch return null;
            return if (document == .object) document.object.get(@tagName(block)) else null;
        }

        /// Whether the file has something else at `key` by now than its row showed.
        fn saysOther(comptime key: Key, arena: Allocator, stored: ?std.json.Value, shown: []const u8) bool {
            var value = stored orelse return false;
            var names = std.mem.splitScalar(u8, key.path, '.');
            while (names.next()) |name| {
                if (value != .object) return false;
                value = value.object.get(name) orelse return false;
            }
            const now = textIn(Model(block), key, arena, value) orelse return true;
            return !std.mem.eql(u8, textAt(&now), shown);
        }

        /// Whether nothing is left in the block's object `name` after `patch` but
        /// what its rows show without it.
        fn saysNothing(arena: Allocator, stored: ?std.json.Value, name: []const u8, patch: std.json.Value) error{OutOfMemory}!bool {
            var left: std.json.Value = .null;
            if (stored) |value| {
                if (value == .object) left = value.object.get(name) orelse .null;
            }
            json_patch.apply(arena, &left, patch) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.InvalidPatch => return false,
            };
            var members = left.object.iterator();
            while (members.next()) |member| {
                if (!rests(arena, name, member.key_ptr.*, member.value_ptr.*)) return false;
            }
            return true;
        }

        /// Whether `value` of the file's `object`.`name` is what its row shows
        /// without it. A key no row has says something.
        fn rests(arena: Allocator, object: []const u8, name: []const u8, value: std.json.Value) bool {
            inline for (settings) |setting| {
                const key = comptime infoOf(setting).key.?;
                const dot = comptime std.mem.indexOfScalar(u8, key.path, '.') orelse 0;
                if (dot > 0 and std.mem.eql(u8, object, key.path[0..dot]) and std.mem.eql(u8, name, key.path[dot + 1 ..])) {
                    const shown = textIn(Model(block), key, arena, value) orelse return false;
                    const absent = absentText(Model(block), key);
                    return std.mem.eql(u8, textAt(&shown), textAt(&absent));
                }
            }
            return false;
        }

        fn indexOf(comptime setting: Setting) usize {
            return std.mem.indexOfScalar(Setting, settings, setting) orelse @compileError(@tagName(setting) ++ " is not among this page's keys");
        }

        /// The tag of `setting`'s control; a value's button has the value after it,
        /// and the file's own "own".
        pub fn tagOf(comptime setting: Setting) []const u8 {
            return comptime (@tagName(infoOf(setting).page) ++ "." ++ @tagName(setting));
        }
    };
}

/// What does not fit the block's model does not compile.
fn check(comptime block: Block, comptime setting: Setting, comptime info: Info) void {
    const name = @tagName(setting);
    const key = info.key orelse @compileError(name ++ " has no `key` in settings_catalog.zig");
    if (key.block != block) @compileError(name ++ " is a key of " ++ @tagName(key.block) ++ ", not of " ++ @tagName(block));
    const Value = Leaf(Model(block), key.path);
    const kind = @typeInfo(Value);
    switch (key.control) {
        .toggle => if (Value != bool) @compileError(name ++ " has a switch, and " ++ key.path ++ " is not true or false"),
        .variable => if (Value != []const u8) @compileError(name ++ " needs a variable name"),
        .number => if (kind != .float and kind != .int) @compileError(name ++ " takes a number, and " ++ key.path ++ " is none"),
        .choices => |choices| if (kind == .@"enum") {
            for (choices) |choice| {
                if (!@hasField(Value, choice.value)) @compileError(name ++ ": " ++ key.path ++ " cannot be " ++ choice.value);
            }
            for (kind.@"enum".field_names) |value| {
                if (placeOf(choices, value) == null) @compileError(name ++ " has no button for " ++ value);
            }
        },
    }
}

fn placeOf(choices: []const catalog.Choice, value: []const u8) ?usize {
    for (choices, 0..) |choice, place| {
        if (std.mem.eql(u8, choice.value, value)) return place;
    }
    return null;
}

// ─── A key and its text ─────────────────────────────────────────────────────

fn textAt(text: *const Text) []const u8 {
    return std.mem.sliceTo(text, 0);
}

fn trimmed(text: []const u8) []const u8 {
    return std.mem.trim(u8, text, " \t");
}

/// `value` as a row's text, cut to what one holds.
fn copied(value: []const u8) Text {
    var text: Text = @splat(0);
    const length = @min(value.len, text.len - 1);
    @memcpy(text[0..length], value[0..length]);
    return text;
}

fn Bare(comptime Value: type) type {
    return switch (@typeInfo(Value)) {
        .optional => |optional| optional.child,
        else => Value,
    };
}

/// The type of the key at `path`, through the objects on the way.
fn Leaf(comptime Container: type, comptime path: []const u8) type {
    const dot = std.mem.indexOfScalar(u8, path, '.') orelse return Bare(@FieldType(Container, path));
    return Leaf(Bare(@FieldType(Container, path[0..dot])), path[dot + 1 ..]);
}

/// What `container` has at `path`; null when the key, or an object on the way to
/// it, is left out.
fn valueAt(comptime path: []const u8, container: anytype) ?Leaf(@TypeOf(container), path) {
    const dot = comptime std.mem.indexOfScalar(u8, path, '.') orelse path.len;
    const value = @field(container, path[0..dot]);
    if (dot == path.len) return value;
    const inside = if (@typeInfo(@TypeOf(value)) == .optional) (value orelse return null) else value;
    return valueAt(path[dot + 1 ..], inside);
}

/// What the model gives the key at `path` when it is left out.
fn defaultAt(comptime Container: type, comptime path: []const u8) ?Leaf(Container, path) {
    const dot = comptime std.mem.indexOfScalar(u8, path, '.') orelse path.len;
    if (dot == path.len) return @field(Container{}, path);
    return defaultAt(Bare(@FieldType(Container, path[0..dot])), path[dot + 1 ..]);
}

/// What `key`'s row shows of `container`.
fn textOf(comptime key: Key, container: anytype) Text {
    return if (valueAt(key.path, container)) |value| printed(key, value) else absentText(@TypeOf(container), key);
}

/// What it shows of `value`, the key's own in the file; null of one the key cannot
/// have.
fn textIn(comptime Container: type, comptime key: Key, arena: Allocator, value: std.json.Value) ?Text {
    return printed(key, std.json.parseFromValueLeaky(Leaf(Container, key.path), arena, value, .{}) catch return null);
}

/// What it shows of a file without the key.
fn absentText(comptime Container: type, comptime key: Key) Text {
    if (key.absent) |text| return copied(text);
    return if (defaultAt(Container, key.path)) |value| printed(key, value) else copied("");
}

/// `value`, as the file has it, in the row's words.
fn printed(comptime key: Key, value: anytype) Text {
    var text: Text = @splat(0);
    const room = text[0 .. text.len - 1];
    const written = switch (@typeInfo(@TypeOf(value))) {
        .bool => return copied(if (value) "true" else "false"),
        .@"enum" => return copied(@tagName(value)),
        .pointer => return copied(value),
        // A share's own digits are the file's: 0.67 is 0.67000002 as an f64.
        .float => if (key.percent) std.fmt.bufPrint(room, "{d}", .{shownShare(key, value)}) else std.fmt.bufPrint(room, "{d}", .{value}),
        .int => std.fmt.bufPrint(room, "{d}", .{value}),
        else => @compileError("no row shows a " ++ @typeName(@TypeOf(value))),
    };
    return if (written) |_| text else |_| @splat(0);
}

/// `value`, as the file has it, as its row says it.
fn shownNumber(comptime key: Key, value: f64) f64 {
    return if (key.percent) @round(value * 10_000) / 100 else value;
}

/// And back. What is typed has two decimals; a button's own value has them all.
fn fileNumber(comptime key: Key, shown: f64) f64 {
    if (!key.percent) return shown;
    return if (key.control == .number) @round(shown * 100) / 10_000 else shown / 100;
}

/// A share as its row's text. **The button of the file's own value writes that value
/// again**, so when two decimals are not all of it, the text has every digit:
/// 0.6666667 is no 66.67.
fn shownShare(comptime key: Key, share: anytype) f64 {
    const rounded = shownNumber(key, share);
    if (key.control == .number) return rounded;
    return if (@as(@TypeOf(share), @floatCast(fileNumber(key, rounded))) == share) rounded else @as(f64, share) * 100;
}

/// Such a text as its button says it.
fn hundredths(text: []const u8) f64 {
    return @round((std.fmt.parseFloat(f64, text) catch return 0) * 100) / 100;
}

/// Whether `shown`, as the row says it, is one the key may be.
fn fits(comptime Value: type, comptime key: Key, shown: f64) bool {
    const range = key.control.number;
    const wanted = fileNumber(key, shown);
    if (!std.math.isFinite(wanted)) return false;
    if (@typeInfo(Value) == .int) return wanted == @trunc(wanted) and wanted >= range.least and wanted <= range.most;
    // As exact as the model keeps it, or its own limit is out of its range.
    const held: f64 = @as(Value, @floatCast(wanted));
    return held >= range.least and held <= range.most;
}

/// A row's text as the file has it: null for what the key has when it is left out.
fn jsonOf(comptime Container: type, comptime key: Key, arena: Allocator, text: []const u8) error{OutOfMemory}!std.json.Value {
    const absent = absentText(Container, key);
    if (std.mem.eql(u8, text, textAt(&absent))) return .null;
    const Value = Leaf(Container, key.path);
    switch (@typeInfo(Value)) {
        .bool => return .{ .bool = std.mem.eql(u8, text, "true") },
        .@"enum", .pointer => return .{ .string = try arena.dupe(u8, text) },
        else => |kind| {
            const number = fileNumber(key, std.fmt.parseFloat(f64, text) catch return .null);
            // In the digits the model keeps: 0.6666667, not 0.6666666865348816.
            const kept = if (kind == .float) @as(Value, @floatCast(number)) else number;
            return .{ .number_string = try std.fmt.allocPrint(arena, "{d}", .{kept}) };
        },
    }
}

/// Put `value` at `path` of `object`, in objects of its own on the way.
fn put(arena: Allocator, object: *std.json.ObjectMap, comptime path: []const u8, value: std.json.Value) error{OutOfMemory}!void {
    const dot = comptime std.mem.indexOfScalar(u8, path, '.') orelse path.len;
    if (dot == path.len) return object.put(arena, path, value);
    const entry = try object.getOrPut(arena, path[0..dot]);
    if (!entry.found_existing) entry.value_ptr.* = .{ .object = .empty };
    return put(arena, &entry.value_ptr.object, path[dot + 1 ..], value);
}

test {
    _ = @import("settings_keys_tests.zig");
    _ = @import("settings_table_tests.zig");
}
