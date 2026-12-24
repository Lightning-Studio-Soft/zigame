//! `.replay` files — the bug-report format (docs/TESTING.md → "Replays").
//!
//! A replay is **JSON Lines**: the first line is a header, every later line is
//! one recorded thing that happened at a frame. It is a plain text file on
//! purpose: a user attaches it to a chat message, an agent reads it with its
//! file reader, `git diff` shows what changed, and a hand-written one is a
//! perfectly good regression test.
//!
//! ```jsonl
//! {"zigame_replay":1,"project":"Platformer","project_hash":"6f1c…","scene":"scenes/main.json","seed":1,"step":0.016666668,"engine":"1.0.0"}
//! {"frame":0,"kind":"action","name":"right","phase":"press","frames":30}
//! {"frame":30,"kind":"action","name":"jump","phase":"press","frames":1}
//! {"frame":120,"digest":"9a3c1f0e77b21d04"}
//! ```
//!
//! The header is what makes a replay **verifiable**, not just repeatable: the
//! project hash and the seed say which build and which randomness produced it,
//! and the `digest` rows are checkpoints a replay run compares against. A run
//! whose digest diverges says at which frame — which is the first useful fact
//! about any non-deterministic bug.
const std = @import("std");
const input_mod = @import("input.zig");
const input_map = @import("../runtime/input_map.zig");
const formats = @import("../project/formats.zig");
const json_depth = @import("../util/json_depth.zig");
const Edges = @import("../ui/edges.zig").Edges;
const Tag = @import("../ui/languages.zig").Tag;
const WindowPlaces = @import("../ui/window_places.zig").WindowPlaces;
const HostInput = input_map.HostInput;

const Allocator = std.mem.Allocator;

/// The number in the file's first line: an older one is brought to it as it is
/// read, and a newer one is refused (`project/formats.zig`).
pub const version: u32 = formats.released(.replay);
/// The one that brought rows of the actions themselves (`Header.actions`).
const actions_version: u32 = 2;
/// The number of a recording with none of them, which every engine reads.
pub const keys_version: u32 = 1;

/// The longest key/action name a row can carry (the injector's limit).
pub const max_name_len = input_mod.max_name_len;

/// Largest `.replay` file `parse` accepts (a 10-minute session is far smaller).
pub const max_bytes: usize = 32 * 1024 * 1024;

/// How many screens a header may say were up at the start: as many as can be
/// (`ui/stack.zig` `max_shown`; `ops/screen_ops.zig` holds the two together).
pub const max_initial_screens = 64;

pub const Header = struct {
    /// Project name, for the human reading the file.
    project: []const u8 = "",
    /// Hash of `project.json` plus the recorded scene: "this replay was made
    /// against these bytes". A mismatch is a warning, never a refusal — a
    /// replay of an older build is still the best evidence there is.
    project_hash: u64 = 0,
    /// Project-relative scene the recording started from.
    scene: []const u8 = "",
    /// The project seed the run used (`project.json` `seed`).
    seed: u64 = 0,
    /// The fixed simulation step, in seconds.
    step: f64 = 1.0 / 60.0,
    /// Engine version that recorded it.
    engine: []const u8 = "",
    /// Physical viewport used by screen hit testing. Legacy files use 1280x720.
    viewport: [2]u32 = .{ 1280, 720 },
    /// Screens shown before the first input, in stack order; empty slots unused.
    screens: [max_initial_screens][]const u8 = @splat(""),
    /// How many people were playing at this machine as the recording began
    /// (docs/PROJECT_FORMAT.md → "Gamepads"); 0 is the project's own number,
    /// and is not written.
    local_players: u8 = 0,
    /// **The rows say what every action was** (`action_state`, `action_axis`),
    /// beside the keys behind them: what a person's own recording has. It then
    /// plays the same whatever the input map, or the player's own, says by
    /// then. Written only when it is so; an older file's keys go through the
    /// project's map, as they always did.
    actions: bool = false,
    /// **What the players had changed for themselves** as the recording began
    /// (`runtime/player_settings.zig`), as JSON on one line: a script may have
    /// read an option, and the settings page shown their keys. Empty, and not
    /// written, when they had changed nothing.
    player_settings: []const u8 = "",
    /// Where the player had put the game's windows, which says what a press in them is
    /// on; not written when none was moved.
    windows: WindowPlaces = .{},
    /// What of the player's window was not to be used, which says where a widget that
    /// keeps clear of that stands; not written when it was nothing.
    edges: Edges = .{},
    /// The language the game spoke, for a longer line moves what is pressed; null, and not
    /// written, for the game's own.
    language: ?Tag = null,
};

/// One row: an injected input, a digest checkpoint, or both.
pub const Entry = struct {
    frame: u64 = 0,
    kind: input_mod.Kind = .key,
    phase: input_mod.Phase = .press,
    name_buffer: [max_name_len]u8 = @splat(0),
    name_len: u8 = 0,
    frames: u32 = 1,
    x: f32 = 0,
    y: f32 = 0,
    value: f32 = 0,
    /// False for a digest-only row.
    has_input: bool = false,
    /// The state digest recorded at this frame, when the row carries one.
    digest: ?u64 = null,
    /// A host resize, applied before the inputs on this frame.
    viewport: ?[2]u32 = null,
    /// The same for what of the window is not to be used: a phone that was turned round.
    edges: ?Edges = null,
    /// The player slot the input is for, from 1 (docs/NETWORKING.md →
    /// "Players"). Written only when it is not 1, so a one-player recording is
    /// the file it always was, and a file from before players existed reads
    /// as player 1.
    player: u8 = 1,
    /// A controller that left was in its player's hands. Written only when it
    /// was, in a game that waits for it (`input.lost_controller`).
    in_use: bool = false,

    pub fn name(self: *const Entry) []const u8 {
        return self.name_buffer[0..self.name_len];
    }

    /// The injection this row replays (only meaningful when `has_input`).
    pub fn request(self: *const Entry) input_mod.Request {
        return .{
            .kind = self.kind,
            .name = self.name(),
            .phase = self.phase,
            .frames = self.frames,
            .x = self.x,
            .y = self.y,
            .value = self.value,
            .player = self.player,
            .in_use = self.in_use,
        };
    }

    /// A row for one injected input at `frame`.
    pub fn fromRequest(frame: u64, request_value: input_mod.Request) Entry {
        var entry = Entry{ .frame = frame, .kind = request_value.kind, .phase = request_value.phase, .frames = request_value.frames, .x = request_value.x, .y = request_value.y, .value = request_value.value, .has_input = true, .player = request_value.player, .in_use = request_value.in_use };
        const len = @min(request_value.name.len, max_name_len);
        @memcpy(entry.name_buffer[0..len], request_value.name[0..len]);
        entry.name_len = @intCast(len);
        return entry;
    }

    /// A row recording the state digest at `frame`.
    pub fn fromDigest(frame: u64, value: u64) Entry {
        return .{ .frame = frame, .digest = value };
    }
};

pub const ParseError = error{
    /// The first line is not a replay header.
    NotAReplay,
    /// The file was written by a newer engine.
    UnsupportedVersion,
    /// A row is not valid JSON, or a field has the wrong type.
    Malformed,
    OutOfMemory,
};

/// A parsed or in-progress recording. Owns its header strings and its rows.
pub const Replay = struct {
    allocator: Allocator,
    header: Header,
    /// Backing storage for the header's strings.
    header_storage: []u8 = &.{},
    entries: std.ArrayList(Entry) = .empty,
    /// Last recorded resize, cached so an idle frame never scans the recording.
    recorded_viewport: ?[2]u32 = null,
    /// The actions that are not at rest, as last written (`recordAction`).
    held: std.ArrayList(Entry) = .empty,
    /// The session put the players' settings in the header (`player_ops.noteSettings`).
    settings_noted: bool = false,
    recorded_edges: ?Edges = null,

    /// An empty recording with `header` (its strings are copied).
    pub fn init(allocator: Allocator, header: Header) error{OutOfMemory}!Replay {
        var storage: std.ArrayList(u8) = .empty;
        errdefer storage.deinit(allocator);
        const project = try appendString(allocator, &storage, header.project);
        const scene = try appendString(allocator, &storage, header.scene);
        const engine = try appendString(allocator, &storage, header.engine);
        const settings = try appendString(allocator, &storage, header.player_settings);
        var screen_spans: [max_initial_screens]Span = undefined;
        for (header.screens, 0..) |name, index| screen_spans[index] = try appendString(allocator, &storage, name);
        const owned = try storage.toOwnedSlice(allocator);
        var screens: [max_initial_screens][]const u8 = undefined;
        for (screen_spans, 0..) |span, index| screens[index] = slice(owned, span);
        return .{
            .allocator = allocator,
            .header = .{
                .project = slice(owned, project),
                .project_hash = header.project_hash,
                .scene = slice(owned, scene),
                .seed = header.seed,
                .step = header.step,
                .engine = slice(owned, engine),
                .viewport = header.viewport,
                .screens = screens,
                .local_players = header.local_players,
                .actions = header.actions,
                .player_settings = slice(owned, settings),
                .windows = header.windows,
                .edges = header.edges,
                .language = header.language,
            },
            .header_storage = owned,
        };
    }

    pub fn deinit(self: *Replay) void {
        self.entries.deinit(self.allocator);
        self.held.deinit(self.allocator);
        if (self.header_storage.len != 0) self.allocator.free(self.header_storage);
        self.* = undefined;
    }

    /// Record one injected input at `frame`. A text longer than a row holds is as
    /// many rows as it takes, in order.
    pub fn addInput(self: *Replay, frame: u64, request: input_mod.Request) error{OutOfMemory}!void {
        var row = request;
        var rest = request.name;
        while (request.kind == .text and rest.len > max_name_len) {
            row.name = wholeLetters(rest);
            try self.entries.append(self.allocator, Entry.fromRequest(frame, row));
            rest = rest[row.name.len..];
        }
        row.name = rest;
        try self.entries.append(self.allocator, Entry.fromRequest(frame, row));
    }

    /// Record the state digest at `frame` (a checkpoint a replay verifies).
    pub fn addDigest(self: *Replay, frame: u64, value: u64) error{OutOfMemory}!void {
        try self.entries.append(self.allocator, Entry.fromDigest(frame, value));
    }

    /// Record changes from either host, including pointer and controller axes.
    /// Each transition costs one row; an unchanged input costs none.
    /// `player` is the slot it went to, from 1 (`local_players.Recorded` records
    /// everybody at this machine).
    pub fn recordHostInput(self: *Replay, frame: u64, player: u8, previous: *HostInput, current: *const HostInput) error{OutOfMemory}!void {
        const before = self.entries.items.len;
        errdefer self.entries.items.len = before;
        for (0..previous.count) |index| {
            const name = previous.get(index);
            if (!current.contains(name)) try self.addInput(frame, .{ .kind = .key, .name = name, .phase = .release, .player = player });
        }
        for (0..current.count) |index| {
            const name = current.get(index);
            if (!previous.contains(name)) try self.addInput(frame, .{ .kind = .key, .name = name, .phase = .hold, .player = player });
        }
        // Missing axes return to zero. Nonzero changes are handled below,
        // so an existing axis moving between two values is never duplicated.
        for (previous.axes[0..previous.axis_count]) |*axis| {
            if (axis.value != 0 and current.axis(axis.slice()) == 0)
                try self.addInput(frame, .{ .kind = .gamepad_axis, .name = axis.slice(), .phase = .hold, .value = 0, .player = player });
        }
        for (current.axes[0..current.axis_count]) |*axis| {
            if (axis.value != 0 and previous.axis(axis.slice()) != axis.value)
                try self.addInput(frame, .{ .kind = .gamepad_axis, .name = axis.slice(), .phase = .hold, .value = axis.value, .player = player });
        }
        previous.* = current.*;
        // A turn of the wheel is one step's, however many the host's frame owed
        // (`InputSnapshot.endFrame`): the row after it says so, and the same turn
        // again is another one.
        for (previous.axes[0..previous.axis_count]) |*axis| {
            if (axis.value == 0 or !std.mem.eql(u8, axis.slice(), input_map.mouse_wheel_axis)) continue;
            try self.addInput(frame + 1, .{ .kind = .gamepad_axis, .name = input_map.mouse_wheel_axis, .phase = .hold, .value = 0, .player = player });
            axis.value = 0;
        }
    }

    /// Record what one action of a player reads at `frame`, when it is not what
    /// it was: a button's change is one row, and so is an axis's.
    pub fn recordAction(self: *Replay, frame: u64, player: u8, name: []const u8, axis: bool, value: f32) error{OutOfMemory}!void {
        const found: ?usize = for (self.held.items, 0..) |*row, index| {
            if (row.player == player and std.ascii.eqlIgnoreCase(row.name(), name)) break index;
        } else null;
        const before = if (found) |index| self.held.items[index].value else 0;
        if (before == value) return;
        const row = Entry.fromRequest(frame, .{
            .kind = if (axis) .action_axis else .action_state,
            .name = name,
            .phase = if (value == 0) .release else .hold,
            .value = value,
            .player = player,
        });
        try self.entries.append(self.allocator, row);
        errdefer self.entries.items.len -= 1;
        if (found) |index| {
            if (value == 0) _ = self.held.swapRemove(index) else self.held.items[index].value = value;
        } else try self.held.append(self.allocator, row);
    }

    /// Capture the host's initial screen stack. Names are copied, just as in init.
    pub fn setInitialScreens(self: *Replay, names: [max_initial_screens][]const u8) error{OutOfMemory}!void {
        var header = self.header;
        header.screens = names;
        try self.setHeader(header);
    }

    /// What the players have changed for themselves, as JSON on one line.
    pub fn setPlayerSettings(self: *Replay, text: []const u8) error{OutOfMemory}!void {
        var header = self.header;
        header.player_settings = text;
        try self.setHeader(header);
    }

    fn setHeader(self: *Replay, header: Header) error{OutOfMemory}!void {
        var replacement = try Replay.init(self.allocator, header);
        defer replacement.deinit();
        std.mem.swap(Header, &self.header, &replacement.header);
        std.mem.swap([]u8, &self.header_storage, &replacement.header_storage);
    }

    /// Record a resize only when it changes, including the initial physical size.
    pub fn recordViewport(self: *Replay, frame: u64, size: [2]u32) error{OutOfMemory}!void {
        if (frame == 0) {
            self.header.viewport = size;
            self.recorded_viewport = size;
            return;
        }
        const previous = self.recorded_viewport orelse self.header.viewport;
        if (std.meta.eql(previous, size)) return;
        try self.entries.append(self.allocator, .{ .frame = frame, .viewport = size });
        self.recorded_viewport = size;
    }

    /// `recordViewport` for what of the window is not to be used.
    pub fn recordEdges(self: *Replay, frame: u64, edges: Edges) error{OutOfMemory}!void {
        const previous = self.recorded_edges orelse self.header.edges;
        self.recorded_edges = edges;
        if (frame == 0) {
            self.header.edges = edges;
        } else if (!std.meta.eql(previous, edges)) {
            try self.entries.append(self.allocator, .{ .frame = frame, .edges = edges });
        }
    }

    /// Rows on exactly `frame`, in the order they were recorded.
    pub fn entriesAt(self: *const Replay, frame: u64, out: []Entry) []Entry {
        var found: usize = 0;
        for (self.entries.items) |entry| {
            if (entry.frame != frame) continue;
            if (found == out.len) break;
            out[found] = entry;
            found += 1;
        }
        return out[0..found];
    }

    /// The last frame any row mentions (how long the replay is).
    pub fn lastFrame(self: *const Replay) u64 {
        var last: u64 = 0;
        for (self.entries.items) |entry| last = @max(last, entry.frame);
        return last;
    }

    /// Write the file: the header line, then one line per row.
    pub fn writeTo(self: *const Replay, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        var out: std.json.Stringify = .{ .writer = writer };
        try out.beginObject();
        try out.objectField(formats.formatOf(.replay).member);
        try out.write(self.fileNumber());
        try out.objectField("project");
        try out.write(self.header.project);
        try out.objectField("project_hash");
        try out.print("\"{x:0>16}\"", .{self.header.project_hash});
        try out.objectField("scene");
        try out.write(self.header.scene);
        try out.objectField("seed");
        try out.write(self.header.seed);
        try out.objectField("step");
        try out.write(self.header.step);
        try out.objectField("engine");
        try out.write(self.header.engine);
        try out.objectField("viewport");
        try out.write(self.header.viewport);
        try out.objectField("screens");
        try out.beginArray();
        for (self.header.screens) |name| if (name.len != 0) try out.write(name);
        try out.endArray();
        if (self.header.local_players != 0) {
            try out.objectField("local_players");
            try out.write(self.header.local_players);
        }
        if (self.header.actions) {
            try out.objectField("actions");
            try out.write(true);
        }
        if (self.header.player_settings.len != 0) {
            try out.objectField("player_settings");
            try out.print("{s}", .{self.header.player_settings});
        }
        if (!self.header.windows.isEmpty()) {
            try out.objectField("windows");
            try self.header.windows.write(&out);
        }
        if (!self.header.edges.areNone()) {
            try out.objectField("edges");
            try self.header.edges.write(&out);
        }
        if (self.header.language) |*tag| {
            try out.objectField("language");
            try out.write(tag.get());
        }
        try out.endObject();
        try writer.writeByte('\n');

        for (self.entries.items) |entry| {
            var row: std.json.Stringify = .{ .writer = writer };
            try row.beginObject();
            try row.objectField("frame");
            try row.write(entry.frame);
            if (entry.viewport) |size| {
                try row.objectField("viewport");
                try row.write(size);
            }
            if (entry.edges) |edges| {
                try row.objectField("edges");
                try edges.write(&row);
            }
            if (entry.has_input and entry.player != 1) {
                try row.objectField("player");
                try row.write(entry.player);
            }
            if (entry.has_input) {
                try row.objectField("kind");
                try row.write(@tagName(entry.kind));
                try row.objectField("name");
                try row.write(entry.name());
            }
            // What is typed is there at once and is never let go.
            if (entry.has_input and entry.kind != .text) {
                try row.objectField("phase");
                try row.write(@tagName(entry.phase));
                if (entry.kind == .mouse_move or entry.kind == .mouse_button) {
                    try row.objectField("x");
                    try row.write(entry.x);
                    try row.objectField("y");
                    try row.write(entry.y);
                }
                if (entry.kind == .gamepad_axis or entry.kind == .action_axis or entry.kind == .controller or entry.kind == .join) {
                    try row.objectField("value");
                    try row.write(entry.value);
                    if (entry.in_use) {
                        try row.objectField("in_use");
                        try row.write(true);
                    }
                } else if (entry.phase == .press) {
                    try row.objectField("frames");
                    try row.write(entry.frames);
                }
            }
            if (entry.digest) |value| {
                try row.objectField("digest");
                try row.print("\"{x:0>16}\"", .{value});
            }
            try row.endObject();
            try writer.writeByte('\n');
        }
    }

    /// The number its file says. A recording without rows of the actions says
    /// nothing that 1.0.0 could not read, so it is a 1 until a later step
    /// changes the other rows too.
    fn fileNumber(self: *const Replay) u32 {
        const now = formats.number(.replay);
        return if (!self.header.actions and now == actions_version) keys_version else now;
    }

    /// The whole file as a string. Caller frees.
    pub fn toOwnedText(self: *const Replay, allocator: Allocator) error{OutOfMemory}![]u8 {
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        self.writeTo(&out.writer) catch return error.OutOfMemory;
        return out.toOwnedSlice();
    }
};

/// Parse a `.replay` file. Blank lines and `//` comment lines are skipped so a
/// hand-written replay can be annotated.
pub fn parse(allocator: Allocator, text: []const u8) ParseError!Replay {
    var lines = std.mem.splitScalar(u8, text, '\n');
    const header_line = nextMeaningful(&lines) orelse return error.NotAReplay;
    var written: u32 = formats.number(.replay);
    var replay = try headerFromLine(allocator, header_line, &written);
    errdefer replay.deinit();

    while (nextMeaningful(&lines)) |line| {
        var row = std.json.parseFromSlice(std.json.Value, allocator, line, .{ .allocate = .alloc_always }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.Malformed,
        };
        defer row.deinit();
        if (row.value != .object) return error.Malformed;
        try formats.runFrom(row.arena.allocator(), .replay, written, formats.number(.replay), &row.value);
        if (row.value != .object) return error.Malformed;
        const object = row.value.object;
        var entry = Entry{ .frame = @intCast(@max(0, getInteger(object, "frame") orelse 0)) };
        // What a row written by hand has too much of: rows of their own.
        var more_text: []const u8 = "";
        if (object.get("viewport")) |size| entry.viewport = try parseViewport(size);
        if (object.get("edges")) |edges| entry.edges = Edges.read(edges) orelse return error.Malformed;
        if (object.get("kind")) |kind_value| {
            if (kind_value != .string) return error.Malformed;
            entry.kind = std.meta.stringToEnum(input_mod.Kind, kind_value.string) orelse return error.Malformed;
            entry.has_input = true;
            const name_text = getString(object, "name") orelse "";
            const len = if (entry.kind == .text) wholeLetters(name_text).len else @min(name_text.len, max_name_len);
            @memcpy(entry.name_buffer[0..len], name_text[0..len]);
            entry.name_len = @intCast(len);
            if (entry.kind == .text) more_text = name_text[len..];
            if (getString(object, "phase")) |phase_text| {
                entry.phase = std.meta.stringToEnum(input_mod.Phase, phase_text) orelse return error.Malformed;
            }
            const frames = @max(1, getInteger(object, "frames") orelse 1);
            entry.frames = std.math.cast(u32, frames) orelse std.math.maxInt(u32);
            entry.x = try getFloat32(object, "x");
            entry.y = try getFloat32(object, "y");
            entry.value = try getFloat32(object, "value");
            // A player the engine has no slot for is refused, never folded
            // onto someone else's keyboard.
            if (object.get("player") != null) {
                const player = getInteger(object, "player") orelse return error.Malformed;
                // A controller may be nobody's.
                const lowest: i64 = if (entry.kind == .controller or entry.kind == .join) 0 else 1;
                if (player < lowest or player > input_mod.max_players) return error.Malformed;
                entry.player = @intCast(player);
            }
            if (object.get("in_use")) |in_use| entry.in_use = in_use == .bool and in_use.bool;
        }
        if (object.get("digest")) |digest_value| {
            entry.digest = switch (digest_value) {
                .string => |text_value| std.fmt.parseInt(u64, text_value, 16) catch return error.Malformed,
                .integer => |number| @bitCast(number),
                else => return error.Malformed,
            };
        }
        replay.entries.append(allocator, entry) catch return error.OutOfMemory;
        if (entry.viewport) |size| replay.recorded_viewport = size;
        if (entry.edges) |edges| replay.recorded_edges = edges;
        if (more_text.len != 0) try replay.addInput(entry.frame, .{ .kind = .text, .name = more_text, .player = entry.player });
    }
    return replay;
}

/// As much of the beginning of `text` as one row holds, cut between two characters.
fn wholeLetters(text: []const u8) []const u8 {
    if (text.len <= max_name_len) return text;
    var end: usize = max_name_len;
    while (end > max_name_len - 4 and text[end] & 0xC0 == 0x80) end -= 1;
    return text[0..end];
}

/// Parse only the header line — what a **list** of replay files shows. The rows
/// are not read at all, so a file with one damaged row still lists, and a long
/// recording costs one line of parsing. The result is an empty `Replay` owning
/// its header strings; free it with `deinit` like any other.
pub fn parseHeader(allocator: Allocator, text: []const u8) ParseError!Replay {
    var lines = std.mem.splitScalar(u8, text, '\n');
    const header_line = nextMeaningful(&lines) orelse return error.NotAReplay;
    var written: u32 = 0;
    return headerFromLine(allocator, header_line, &written);
}

/// **The zigame that made a recording**, by its header; "" when it does not
/// say. Reads what a newer zigame wrote too, whatever its number: it is how
/// one that cannot play the file says which one can. Lives in `arena`.
pub fn madeBy(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    const header_line = nextMeaningful(&lines) orelse return "";
    const header = std.json.parseFromSliceLeaky(std.json.Value, arena, header_line, .{ .allocate = .alloc_always }) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => "",
    };
    if (header != .object) return "";
    return getString(header.object, "engine") orelse "";
}

/// How long a recording is, without parsing its rows as JSON: the largest
/// `"frame"` any row mentions. A line the reader cannot make sense of is
/// skipped rather than refused — this answers "how long is this file", and one
/// damaged row must not hide the rest of it.
pub fn scanLastFrame(text: []const u8) u64 {
    var last: u64 = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    // The first meaningful line is the header, and it carries no frame.
    _ = nextMeaningful(&lines);
    while (nextMeaningful(&lines)) |line| {
        const key = std.mem.indexOf(u8, line, frame_key) orelse continue;
        var index = key + frame_key.len;
        while (index < line.len and (line[index] == ' ' or line[index] == ':')) index += 1;
        const start = index;
        while (index < line.len and std.ascii.isDigit(line[index])) index += 1;
        if (index == start) continue;
        const frame = std.fmt.parseInt(u64, line[start..index], 10) catch continue;
        last = @max(last, frame);
    }
    return last;
}

const frame_key = "\"frame\"";

/// One header line as an empty `Replay`. Shared by `parse` and `parseHeader`,
/// so the two can never disagree about what a header means.
/// `written` is the number the file was written at.
fn headerFromLine(allocator: Allocator, header_line: []const u8, written: *u32) ParseError!Replay {
    // A recording may come from anybody, and `player_settings` is written out
    // again below, which walks down every level of it.
    if (json_depth.exceeds(header_line, json_depth.max_depth)) return error.Malformed;
    var header_parsed = std.json.parseFromSlice(std.json.Value, allocator, header_line, .{ .allocate = .alloc_always }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.NotAReplay,
    };
    defer header_parsed.deinit();
    const header = formats.today(header_parsed.arena.allocator(), .replay, header_parsed.value) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.NoNumber => error.NotAReplay,
        error.NewerFile => error.UnsupportedVersion,
    };
    if (header != .object) return error.NotAReplay;
    written.* = formats.numberIn(.replay, header_parsed.value) catch return error.NotAReplay;
    const header_object = header.object;
    var screens: [max_initial_screens][]const u8 = @splat("");
    if (header_object.get("screens")) |names| {
        if (names != .array or names.array.items.len > screens.len) return error.Malformed;
        for (names.array.items, 0..) |name, index| {
            if (name != .string or name.string.len == 0 or name.string.len > max_name_len) return error.Malformed;
            screens[index] = name.string;
        }
    }
    const settings: []u8 = if (header_object.get("player_settings")) |value| try std.json.Stringify.valueAlloc(allocator, value, .{}) else &.{};
    defer allocator.free(settings);
    return Replay.init(allocator, .{
        .player_settings = settings,
        .project = getString(header_object, "project") orelse "",
        .project_hash = getHash(header_object, "project_hash"),
        .scene = getString(header_object, "scene") orelse "",
        .seed = @intCast(@max(0, getInteger(header_object, "seed") orelse 0)),
        .step = getFloat(header_object, "step") orelse (1.0 / 60.0),
        .engine = getString(header_object, "engine") orelse "",
        .viewport = if (header_object.get("viewport")) |size| try parseViewport(size) else .{ 1280, 720 },
        .screens = screens,
        .local_players = @intCast(std.math.clamp(getInteger(header_object, "local_players") orelse 0, 0, input_mod.max_players)),
        .actions = if (header_object.get("actions")) |flag| flag == .bool and flag.bool else false,
        .windows = if (header_object.get("windows")) |windows| .read(windows) else .{},
        .edges = if (header_object.get("edges")) |edges| Edges.read(edges) orelse return error.Malformed else .{},
        .language = if (getString(header_object, "language")) |text| Tag.of(text) orelse return error.Malformed else null,
    });
}

fn parseViewport(value: std.json.Value) ParseError![2]u32 {
    if (value != .array or value.array.items.len != 2) return error.Malformed;
    var size: [2]u32 = undefined;
    for (value.array.items, 0..) |dimension, index| {
        if (dimension != .integer or dimension.integer < 1 or dimension.integer > std.math.maxInt(u32)) return error.Malformed;
        size[index] = @intCast(dimension.integer);
    }
    return size;
}

/// A hash of the bytes a replay was recorded against: `project.json` and the
/// scene file. Missing files hash as empty, so a replay of a deleted scene
/// simply reports a mismatch instead of failing to load.
pub fn hashProject(io: std.Io, root: []const u8, scene: []const u8) u64 {
    var hasher: std.hash.Wyhash = .init(0x2160_A4E5);
    hashFile(io, &hasher, root, "project.json");
    if (scene.len != 0) hashFile(io, &hasher, root, scene);
    return hasher.final();
}

/// Feed the file at `root`/`relative` into `hasher`, a chunk at a time; a
/// file that cannot be opened adds nothing.
pub fn hashFile(io: std.Io, hasher: *std.hash.Wyhash, root: []const u8, relative: []const u8) void {
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buffer, "{s}{c}{s}", .{ root, std.fs.path.sep, relative }) catch return;
    var file = std.Io.Dir.cwd().openFile(io, path, .{}) catch return;
    defer file.close(io);
    // TWO buffers, and they must stay two. `Reader.readSliceShort` copies out of
    // the reader's own buffer with `@memcpy`, so passing that same buffer as the
    // destination is an aliased copy: illegal behaviour that a safety build
    // traps as "@memcpy arguments alias". It survives on Windows, where the
    // reader hands a full-size destination straight to the OS and never keeps
    // residue, and dies on Linux, where a short read leaves some — which is
    // exactly how it reached CI green on one runner and red on the other.
    var reader_buffer: [chunk_bytes]u8 = undefined;
    var chunk: [chunk_bytes]u8 = undefined;
    var reader = file.reader(io, &reader_buffer);
    while (true) {
        const read = reader.interface.readSliceShort(&chunk) catch return;
        if (read == 0) return;
        hasher.update(chunk[0..read]);
    }
}

/// How much of a file `hashFile` reads at a time.
const chunk_bytes = 4096;

fn nextMeaningful(lines: *std.mem.SplitIterator(u8, .scalar)) ?[]const u8 {
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0) continue;
        if (std.mem.startsWith(u8, line, "//")) continue;
        return line;
    }
    return null;
}

fn getString(object: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const value = object.get(key) orelse return null;
    return switch (value) {
        .string => |text| text,
        else => null,
    };
}

fn getInteger(object: std.json.ObjectMap, key: []const u8) ?i64 {
    const value = object.get(key) orelse return null;
    return switch (value) {
        .integer => |number| number,
        // `"frames": 1e300` is a number the file chose: saturate, never trap
        // (`@intFromFloat` of it panicked — found by the fuzz harness).
        .float => |number| std.math.lossyCast(i64, number),
        else => null,
    };
}

/// A finite number, or null. `.number_string` is how std.json hands back a
/// number too large for an `i64` — which is how it reads the
/// `9223372036854776000` std.json itself WRITES for a large `f64`, so a
/// header the engine wrote reads back as written.
fn getFloat(object: std.json.ObjectMap, key: []const u8) ?f64 {
    const value = object.get(key) orelse return null;
    const number: f64 = switch (value) {
        .float => |number| number,
        .integer => |number| @floatFromInt(number),
        .number_string => |text| std.fmt.parseFloat(f64, text) catch return null,
        else => return null,
    };
    return if (std.math.isFinite(number)) number else null;
}

/// A row's `f32` (a pointer position, an axis value): 0 when absent, and
/// `Malformed` when the number does not fit an `f32` — it would be written
/// back as `inf`, which no JSON reader takes.
fn getFloat32(object: std.json.ObjectMap, key: []const u8) ParseError!f32 {
    const number = getFloat(object, key) orelse return 0;
    const narrowed: f32 = @floatCast(number);
    if (!std.math.isFinite(narrowed)) return error.Malformed;
    return narrowed;
}

fn getHash(object: std.json.ObjectMap, key: []const u8) u64 {
    const value = object.get(key) orelse return 0;
    return switch (value) {
        .string => |text| std.fmt.parseInt(u64, text, 16) catch 0,
        .integer => |number| @bitCast(number),
        else => 0,
    };
}

const Span = struct { start: usize, len: usize };

fn appendString(allocator: Allocator, storage: *std.ArrayList(u8), text: []const u8) error{OutOfMemory}!Span {
    const start = storage.items.len;
    try storage.appendSlice(allocator, text);
    return .{ .start = start, .len = text.len };
}

fn slice(storage: []const u8, span: Span) []const u8 {
    return storage[span.start .. span.start + span.len];
}

test {
    _ = @import("replay_tests.zig");
}
