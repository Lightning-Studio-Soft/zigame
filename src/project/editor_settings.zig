//! **The `editor` block of `project.json`** — the project's own editor
//! preferences, as opposed to the person's (`editor.json`, which never leaves
//! the machine): the gizmo's snapping steps and the saved camera views.
//! docs/PROJECT_FORMAT.md → "`editor`".
//!
//! ```json
//! "editor": {
//!   "snap": { "grid": 0.25, "angle_degrees": 45, "scale_step": 0.05 },
//!   "cameras": [
//!     { "slot": 1, "name": "Overview", "position": [4.2, 3, 5.2], "yaw": 38.94, "pitch": -25.7, "projection": "perspective" }
//!   ]
//! }
//! ```
//!
//! **Read leniently, written strictly.** `Manifest.editor` is a raw
//! `std.json.Value` rather than a typed struct, so a hand-edited block the
//! engine cannot use never stops a project opening (a typed field would fail
//! the whole manifest over one bad number): `snapOf` falls back to the default
//! FIELD BY FIELD, because a preference must never be able to turn snapping
//! into a divide by zero. Every write goes through `snapPatch`, which refuses
//! anything the lenient reader would have ignored.
//!
//! Pure data, no I/O and no allocation beyond what a caller hands in: the
//! browser-clean tier compiles it (`core_web.zig` → `manifest.zig`).
const std = @import("std");

pub const Error = error{InvalidEditorSettings};

/// Snapping steps, used while Ctrl is held during a gizmo drag. The defaults
/// are the ones every modelling tool ships with.
pub const Snap = struct {
    /// Translation grid, metres.
    grid: f32 = 0.5,
    /// Rotation step, degrees.
    angle_degrees: f32 = 15,
    /// Scale step, a multiplier (0.1 = ×1.0, ×1.1, ×1.2 …).
    scale_step: f32 = 0.1,

    /// The largest step each field accepts. A grid of a kilometre, a half
    /// turn and a tenfold scale are past anything a person drags by hand; the
    /// bounds are there so a typo (`1500` for `15.00`) is a refusal rather than
    /// a gizmo that never moves.
    pub const max_grid: f32 = 1000;
    pub const max_angle_degrees: f32 = 180;
    pub const max_scale_step: f32 = 10;

    /// Each step is a finite number above zero and at most its bound.
    pub fn validate(self: Snap) Error!void {
        try step(self.grid, max_grid);
        try step(self.angle_degrees, max_angle_degrees);
        try step(self.scale_step, max_scale_step);
    }

    /// `{"grid":0.5,"angle_degrees":15,"scale_step":0.1}` — what
    /// `get_snap_settings` answers. Caller frees.
    pub fn json(self: Snap, allocator: std.mem.Allocator) error{OutOfMemory}![]u8 {
        var writer: std.Io.Writer.Allocating = .init(allocator);
        defer writer.deinit();
        var out: std.json.Stringify = .{ .writer = &writer.writer };
        out.beginObject() catch return error.OutOfMemory;
        inline for (snap_fields) |name| {
            out.objectField(name) catch return error.OutOfMemory;
            writeNumber(&out, @field(self, name)) catch return error.OutOfMemory;
        }
        out.endObject() catch return error.OutOfMemory;
        return writer.toOwnedSlice();
    }
};

/// The three field names, in the order the file and the sheet list them.
pub const snap_fields = [_][]const u8{ "grid", "angle_degrees", "scale_step" };

/// **An f32 the way it was typed.** `Stringify` widens an f32 to f64 before
/// printing it, so a step of 0.1 reached the file and the agent as
/// 0.10000000149011612 — the same number, and not one a person wrote; `{d}` on
/// the f32 itself is the shortest spelling that reads back as that f32.
pub fn writeNumber(json: *std.json.Stringify, value: f32) std.json.Stringify.Error!void {
    try json.print("{d}", .{value});
}

fn step(value: f32, maximum: f32) Error!void {
    if (!validStep(value, maximum)) return error.InvalidEditorSettings;
}

fn validStep(value: f32, maximum: f32) bool {
    return std.math.isFinite(value) and value > 0 and value <= maximum;
}

/// A JSON number as f32, or null for anything else (a string, a bool, null).
fn number(value: std.json.Value) ?f32 {
    return switch (value) {
        .integer => |whole| @floatFromInt(whole),
        .float => |real| @floatCast(real),
        else => null,
    };
}

/// **The steps the gizmo uses**, from `Manifest.editor` (or null when the
/// project has no `editor` block). Lenient, field by field: a missing, wrongly
/// typed, zero, negative, non-finite or out-of-range step is that field's
/// default, and the other two are still read.
pub fn snapOf(editor: ?std.json.Value) Snap {
    var out: Snap = .{};
    const block = editor orelse return out;
    if (block != .object) return out;
    const snap = block.object.get("snap") orelse return out;
    if (snap != .object) return out;
    inline for (snap_fields, .{ Snap.max_grid, Snap.max_angle_degrees, Snap.max_scale_step }) |name, maximum| {
        if (snap.object.get(name)) |raw| {
            if (number(raw)) |value| {
                if (validStep(value, maximum)) @field(out, name) = value;
            }
        }
    }
    return out;
}

/// **Check a `set_snap_settings` patch and wrap it for `project.json`.**
///
/// `json` is a partial object of the three fields; a null value resets that
/// field (it is removed from the file, and the default applies). Anything else
/// — an unknown key, a string, a zero, an out-of-range step — is refused
/// before the file is touched. Answers `{"editor":{"snap":{…}}}`, the merge
/// patch `Project.manifestWithPatch` applies. Caller frees.
pub fn snapPatch(allocator: std.mem.Allocator, json: []const u8) (Error || error{OutOfMemory})![]u8 {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    const value = std.json.parseFromSliceLeaky(std.json.Value, scratch, json, .{}) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidEditorSettings,
    };
    if (value != .object) return error.InvalidEditorSettings;
    var fields = value.object.iterator();
    while (fields.next()) |field| {
        const name = field.key_ptr.*;
        const maximum: f32 = if (std.mem.eql(u8, name, "grid"))
            Snap.max_grid
        else if (std.mem.eql(u8, name, "angle_degrees"))
            Snap.max_angle_degrees
        else if (std.mem.eql(u8, name, "scale_step"))
            Snap.max_scale_step
        else
            return error.InvalidEditorSettings;
        if (field.value_ptr.* == .null) continue;
        try step(number(field.value_ptr.*) orelse return error.InvalidEditorSettings, maximum);
    }
    var snap_object: std.json.ObjectMap = .empty;
    try snap_object.put(scratch, "snap", value);
    var editor_object: std.json.ObjectMap = .empty;
    try editor_object.put(scratch, "editor", .{ .object = snap_object });
    var writer: std.Io.Writer.Allocating = .init(allocator);
    defer writer.deinit();
    std.json.Stringify.value(std.json.Value{ .object = editor_object }, .{}, &writer.writer) catch return error.OutOfMemory;
    return writer.toOwnedSlice();
}

// ─── Camera bookmarks (`editor.cameras`) ────────────────────────────────────
//
// A bookmark is the editor camera's pose, saved under a slot `Ctrl+1…9`
// recalls: where it stands, which way it looks, and whether the project's view
// is orthographic. **Project-wide, not per scene**: the editor camera itself is
// not per scene (loading another scene keeps it where it is), the projection is
// the project's, and `Ctrl+3` must not change meaning when a `Trigger` loads
// the next level. A bookmark is a place in world space; the file says which.
//
// The pose is stored the way the editor's fly camera holds it — position, yaw
// and pitch in degrees — rather than as a look-at point, because a camera that
// looks straight down (every top-down project) has no "up" a look-at point can
// carry, and yaw is exactly that missing degree of freedom.

/// Why a bookmark write was refused. `ops` maps each onto `api.Error` with the
/// reason in the log.
pub const BookmarkError = error{
    /// A field is missing, of the wrong type, out of range, or unknown.
    InvalidBookmark,
    /// No bookmark has that slot or name.
    NoSuchBookmark,
    /// Another slot already carries that name (names are how
    /// `zigame screenshot --camera <name>` finds a view, so they are unique).
    NameTaken,
    /// A new slot needs a position; only an existing one can be renamed alone.
    NeedsPosition,
};

pub const Projection = enum { perspective, orthographic };

/// `Ctrl+1` … `Ctrl+9`.
pub const min_slot: u8 = 1;
pub const max_slot: u8 = 9;
pub const max_bookmarks: usize = max_slot;
/// Longest name, in bytes.
pub const max_name_bytes: usize = 48;
/// Largest coordinate a position may hold, metres.
pub const max_coordinate: f32 = 1e6;
/// The orthographic half-height range: the editor camera's own zoom limits
/// (`FlyCamera.min_ortho_size` / `max_ortho_size`), restated here because
/// this tier cannot import the editor.
pub const min_ortho_size: f32 = 0.25;
pub const max_ortho_size: f32 = 5000;

/// One saved view. `name` borrows from whatever it was read out of (the
/// parsed manifest, a request) — copy it before that goes away.
pub const Bookmark = struct {
    /// 1 … 9: the digit of the chord that recalls it.
    slot: u8,
    name: []const u8,
    /// Where the camera stands, metres.
    position: [3]f32,
    /// Degrees about +Y, in (-180, 180]; 0 looks down -Z, 90 looks down -X.
    yaw: f32 = 0,
    /// Degrees above the horizon, -90 (straight down) … 90.
    pitch: f32 = 0,
    projection: Projection = .perspective,
    /// Half-height of the view in metres; only an orthographic view uses it.
    ortho_size: f32 = 10,

    /// Every field in range, the name usable as a `--camera` argument.
    pub fn validate(self: Bookmark) BookmarkError!void {
        if (self.slot < min_slot or self.slot > max_slot) return error.InvalidBookmark;
        if (!validName(self.name)) return error.InvalidBookmark;
        for (self.position) |coordinate| {
            if (!std.math.isFinite(coordinate) or @abs(coordinate) > max_coordinate) return error.InvalidBookmark;
        }
        if (!std.math.isFinite(self.yaw) or self.yaw <= -180 or self.yaw > 180) return error.InvalidBookmark;
        if (!std.math.isFinite(self.pitch) or self.pitch < -90 or self.pitch > 90) return error.InvalidBookmark;
        if (!std.math.isFinite(self.ortho_size) or self.ortho_size < min_ortho_size or self.ortho_size > max_ortho_size) return error.InvalidBookmark;
    }

    /// The unit view direction — `FlyCamera.forward` for this yaw and pitch.
    pub fn forward(self: Bookmark) [3]f32 {
        const yaw = std.math.degreesToRadians(self.yaw);
        const pitch = std.math.degreesToRadians(self.pitch);
        return .{ -@sin(yaw) * @cos(pitch), @sin(pitch), -@cos(yaw) * @cos(pitch) };
    }

    /// Which way is the top of the picture — `FlyCamera.up`: perpendicular to
    /// `forward` at every pitch, the poles included, which is what a top-down
    /// view needs (`lookAtRh` with the world's up is NaN there).
    pub fn up(self: Bookmark) [3]f32 {
        const yaw = std.math.degreesToRadians(self.yaw);
        const pitch = std.math.degreesToRadians(self.pitch);
        return .{ @sin(yaw) * @sin(pitch), @cos(pitch), @cos(yaw) * @sin(pitch) };
    }
};

/// A name a bookmark may carry: 1 … 48 bytes of valid UTF-8 with no control
/// characters and no space at either end — and never one `--camera` already
/// means something else by: `game`, `editor` (any case) or a bare number,
/// which is a slot.
pub fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > max_name_bytes) return false;
    if (!std.unicode.utf8ValidateSlice(name)) return false;
    for (name) |byte| {
        if (byte < 0x20 or byte == 0x7f) return false;
    }
    if (name[0] == ' ' or name[name.len - 1] == ' ') return false;
    if (std.ascii.eqlIgnoreCase(name, "game") or std.ascii.eqlIgnoreCase(name, "editor")) return false;
    if (slotOf(name) != null) return false;
    for (name) |byte| {
        if (!std.ascii.isDigit(byte)) return true;
    }
    return false;
}

/// `"3"` → 3: a key that is a slot number, or null.
pub fn slotOf(key: []const u8) ?u8 {
    const slot = std.fmt.parseInt(u8, key, 10) catch return null;
    if (slot < min_slot or slot > max_slot) return null;
    return slot;
}

/// `View 3` — what a slot is called until somebody names it.
pub fn defaultName(buffer: []u8, slot: u8) []const u8 {
    return std.fmt.bufPrint(buffer, "View {d}", .{slot}) catch "View";
}

/// A yaw in (-180, 180], whatever the fly camera wound it up to.
pub fn wrapYaw(degrees: f32) f32 {
    if (!std.math.isFinite(degrees)) return degrees;
    // In range already: untouched. `@mod(x + 180, 360) - 180` is not an
    // identity in f32 (38.94 comes back 38.940002), and a yaw somebody typed
    // should read back as they typed it.
    if (degrees > -180 and degrees <= 180) return degrees;
    var wrapped = @mod(degrees + 180, 360) - 180;
    if (wrapped <= -180) wrapped += 360;
    return wrapped;
}

/// The yaw and pitch that look from `from` at `target`, in degrees, or null
/// when the two points are the same. A target straight above or below keeps
/// yaw 0 (`FlyCamera.lookingAt`'s rule: `atan2(-0.0, -0.0)` is -180).
pub const Aim = struct { yaw: f32, pitch: f32 };

pub fn aim(from: [3]f32, target: [3]f32) ?Aim {
    const dx = target[0] - from[0];
    const dy = target[1] - from[1];
    const dz = target[2] - from[2];
    const length = @sqrt(dx * dx + dy * dy + dz * dz);
    if (!(length > 1e-6)) return null;
    const pitch = std.math.radiansToDegrees(std.math.asin(std.math.clamp(dy / length, -1.0, 1.0)));
    const horizontal = @sqrt(dx * dx + dz * dz) / length;
    const yaw: f32 = if (horizontal > 1e-4) std.math.radiansToDegrees(std.math.atan2(-dx, -dz)) else 0;
    return .{ .yaw = wrapYaw(yaw), .pitch = pitch };
}

/// Every bookmark a project has, in slot order. Fixed storage: nine at most.
pub const List = struct {
    items: [max_bookmarks]Bookmark = undefined,
    len: usize = 0,

    pub fn slice(self: *const List) []const Bookmark {
        return self.items[0..self.len];
    }

    /// The bookmark a key names: a slot number (`"3"`) or a name, compared
    /// without regard to case.
    pub fn find(self: *const List, key: []const u8) ?Bookmark {
        const trimmed = std.mem.trim(u8, key, " \t");
        if (slotOf(trimmed)) |slot| return self.atSlot(slot);
        for (self.slice()) |bookmark| {
            if (std.ascii.eqlIgnoreCase(bookmark.name, trimmed)) return bookmark;
        }
        return null;
    }

    pub fn atSlot(self: *const List, slot: u8) ?Bookmark {
        for (self.slice()) |bookmark| {
            if (bookmark.slot == slot) return bookmark;
        }
        return null;
    }

    /// The lowest slot nobody uses, or null when all nine are taken.
    pub fn freeSlot(self: *const List) ?u8 {
        var slot: u8 = min_slot;
        while (slot <= max_slot) : (slot += 1) {
            if (self.atSlot(slot) == null) return slot;
        }
        return null;
    }

    /// Put `bookmark` in its slot, replacing whatever was there, keeping the
    /// list in slot order.
    pub fn put(self: *List, bookmark: Bookmark) void {
        for (self.items[0..self.len]) |*existing| {
            if (existing.slot == bookmark.slot) {
                existing.* = bookmark;
                return;
            }
        }
        var index = self.len;
        while (index > 0 and self.items[index - 1].slot > bookmark.slot) : (index -= 1) {
            self.items[index] = self.items[index - 1];
        }
        self.items[index] = bookmark;
        self.len += 1;
    }

    /// Take the bookmark in `slot` out; false when there was none.
    pub fn remove(self: *List, slot: u8) bool {
        for (self.items[0..self.len], 0..) |existing, index| {
            if (existing.slot != slot) continue;
            std.mem.copyForwards(Bookmark, self.items[index .. self.len - 1], self.items[index + 1 .. self.len]);
            self.len -= 1;
            return true;
        }
        return false;
    }
};

/// A JSON array of three numbers, or null.
fn triple(value: std.json.Value) ?[3]f32 {
    if (value != .array or value.array.items.len != 3) return null;
    var out: [3]f32 = undefined;
    for (value.array.items, 0..) |item, index| out[index] = number(item) orelse return null;
    return out;
}

/// **The saved views**, from `Manifest.editor`. Lenient, like `snapOf`: an
/// entry the engine cannot use (a missing position, a slot of 12, a name that
/// is a number) is skipped rather than failing the list, and the first entry
/// for a slot wins. Names borrow from `editor`.
pub fn bookmarksOf(editor: ?std.json.Value) List {
    var list: List = .{};
    const block = editor orelse return list;
    if (block != .object) return list;
    const cameras = block.object.get("cameras") orelse return list;
    if (cameras != .array) return list;
    for (cameras.array.items) |item| {
        const bookmark = bookmarkFrom(item) orelse continue;
        if (list.atSlot(bookmark.slot) != null) continue;
        list.put(bookmark);
    }
    return list;
}

fn bookmarkFrom(value: std.json.Value) ?Bookmark {
    if (value != .object) return null;
    const slot_value = value.object.get("slot") orelse return null;
    if (slot_value != .integer or slot_value.integer < min_slot or slot_value.integer > max_slot) return null;
    const name = value.object.get("name") orelse return null;
    if (name != .string) return null;
    var bookmark: Bookmark = .{
        .slot = @intCast(slot_value.integer),
        .name = name.string,
        .position = triple(value.object.get("position") orelse return null) orelse return null,
    };
    if (value.object.get("yaw")) |yaw| bookmark.yaw = wrapYaw(number(yaw) orelse return null);
    if (value.object.get("pitch")) |pitch| bookmark.pitch = number(pitch) orelse return null;
    if (value.object.get("projection")) |projection| {
        if (projection != .string) return null;
        bookmark.projection = std.meta.stringToEnum(Projection, projection.string) orelse return null;
    }
    if (value.object.get("ortho_size")) |size| bookmark.ortho_size = number(size) orelse return null;
    bookmark.validate() catch return null;
    return bookmark;
}

/// **One `set_camera_bookmark` request applied to `current`.**
///
/// `json` is an object: `slot` (1 … 9, required) and any of `name`,
/// `position`, `yaw`, `pitch`, `look_at` (a point to face, instead of yaw and
/// pitch), `projection` and `ortho_size`. On an existing slot the fields given
/// replace that bookmark's, so `{"slot":2,"name":"Tower"}` is a rename; a new
/// slot needs a `position` and is called `View <slot>` until named. Yaw is
/// wrapped into (-180, 180]. Nothing is written: the caller saves the list
/// this answers. Every string in it lives in `scratch`, `json` or `current`.
pub fn setBookmark(scratch: std.mem.Allocator, current: List, json: []const u8) (BookmarkError || error{OutOfMemory})!List {
    const value = std.json.parseFromSliceLeaky(std.json.Value, scratch, json, .{}) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidBookmark,
    };
    if (value != .object) return error.InvalidBookmark;
    var fields = value.object.iterator();
    while (fields.next()) |field| {
        const known = [_][]const u8{ "slot", "name", "position", "yaw", "pitch", "look_at", "projection", "ortho_size" };
        var ok = false;
        for (known) |name| {
            if (std.mem.eql(u8, field.key_ptr.*, name)) ok = true;
        }
        if (!ok) return error.InvalidBookmark;
    }
    const slot_value = value.object.get("slot") orelse return error.InvalidBookmark;
    if (slot_value != .integer or slot_value.integer < min_slot or slot_value.integer > max_slot) return error.InvalidBookmark;
    const slot: u8 = @intCast(slot_value.integer);

    var bookmark: Bookmark = if (current.atSlot(slot)) |existing| existing else blk: {
        const position = value.object.get("position") orelse return error.NeedsPosition;
        const name_buffer = try scratch.alloc(u8, 16);
        break :blk .{
            .slot = slot,
            .name = defaultName(name_buffer, slot),
            .position = triple(position) orelse return error.InvalidBookmark,
        };
    };
    if (value.object.get("name")) |name| switch (name) {
        .null => {
            const name_buffer = try scratch.alloc(u8, 16);
            bookmark.name = defaultName(name_buffer, slot);
        },
        .string => |text| bookmark.name = text,
        else => return error.InvalidBookmark,
    };
    if (value.object.get("position")) |position| bookmark.position = triple(position) orelse return error.InvalidBookmark;
    if (value.object.get("projection")) |projection| {
        if (projection != .string) return error.InvalidBookmark;
        bookmark.projection = std.meta.stringToEnum(Projection, projection.string) orelse return error.InvalidBookmark;
    }
    if (value.object.get("ortho_size")) |size| bookmark.ortho_size = number(size) orelse return error.InvalidBookmark;
    const look_at = value.object.get("look_at");
    const turned = value.object.get("yaw") != null or value.object.get("pitch") != null;
    if (look_at != null and turned) return error.InvalidBookmark;
    if (look_at) |target| {
        const point = triple(target) orelse return error.InvalidBookmark;
        const facing = aim(bookmark.position, point) orelse return error.InvalidBookmark;
        bookmark.yaw = facing.yaw;
        bookmark.pitch = facing.pitch;
    }
    if (value.object.get("yaw")) |yaw| bookmark.yaw = wrapYaw(number(yaw) orelse return error.InvalidBookmark);
    if (value.object.get("pitch")) |pitch| bookmark.pitch = number(pitch) orelse return error.InvalidBookmark;
    try bookmark.validate();
    for (current.slice()) |other| {
        if (other.slot != slot and std.ascii.eqlIgnoreCase(other.name, bookmark.name)) return error.NameTaken;
    }
    var next = current;
    next.put(bookmark);
    return next;
}

/// `current` without the bookmark `key` names (a slot number or a name).
pub fn deleteBookmark(current: List, key: []const u8) BookmarkError!List {
    const found = current.find(key) orelse return error.NoSuchBookmark;
    var next = current;
    _ = next.remove(found.slot);
    return next;
}

/// One bookmark as the file spells it: `ortho_size` only when it is used.
fn writeBookmark(json: *std.json.Stringify, bookmark: Bookmark) std.json.Stringify.Error!void {
    try json.beginObject();
    try json.objectField("slot");
    try json.write(bookmark.slot);
    try json.objectField("name");
    try json.write(bookmark.name);
    try json.objectField("position");
    try json.beginArray();
    for (bookmark.position) |coordinate| try writeNumber(json, coordinate);
    try json.endArray();
    try json.objectField("yaw");
    try writeNumber(json, bookmark.yaw);
    try json.objectField("pitch");
    try writeNumber(json, bookmark.pitch);
    try json.objectField("projection");
    try json.write(@tagName(bookmark.projection));
    if (bookmark.projection == .orthographic) {
        try json.objectField("ortho_size");
        try writeNumber(json, bookmark.ortho_size);
    }
    try json.endObject();
}

/// **What `list_camera_bookmarks` answers**: the list as a JSON array, in
/// slot order, spelled exactly as `project.json` holds it. Caller frees.
pub fn listJson(allocator: std.mem.Allocator, list: []const Bookmark) error{OutOfMemory}![]u8 {
    var writer: std.Io.Writer.Allocating = .init(allocator);
    defer writer.deinit();
    var json: std.json.Stringify = .{ .writer = &writer.writer };
    json.beginArray() catch return error.OutOfMemory;
    for (list) |bookmark| writeBookmark(&json, bookmark) catch return error.OutOfMemory;
    json.endArray() catch return error.OutOfMemory;
    return writer.toOwnedSlice();
}

/// The merge patch that makes `project.json`'s `editor.cameras` exactly
/// `list` (an array replaces; an empty list removes the key). Caller frees.
pub fn camerasPatch(allocator: std.mem.Allocator, list: []const Bookmark) error{OutOfMemory}![]u8 {
    var writer: std.Io.Writer.Allocating = .init(allocator);
    defer writer.deinit();
    var json: std.json.Stringify = .{ .writer = &writer.writer };
    json.beginObject() catch return error.OutOfMemory;
    json.objectField("editor") catch return error.OutOfMemory;
    json.beginObject() catch return error.OutOfMemory;
    json.objectField("cameras") catch return error.OutOfMemory;
    if (list.len == 0) {
        json.write(null) catch return error.OutOfMemory;
    } else {
        json.beginArray() catch return error.OutOfMemory;
        for (list) |bookmark| writeBookmark(&json, bookmark) catch return error.OutOfMemory;
        json.endArray() catch return error.OutOfMemory;
    }
    json.endObject() catch return error.OutOfMemory;
    json.endObject() catch return error.OutOfMemory;
    return writer.toOwnedSlice();
}
