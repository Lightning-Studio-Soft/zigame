//! **Which call waits for which Blender job** (docs/ASSETS.md → "Side by
//! side"). Blender's jobs run beside the calls that come after them
//! (`blender_background.zig`), so a call may need a file one of them is still
//! writing. It then waits for that job and for no other, in one of three ways:
//!
//! - **By name**: what the call says names the job's `.blend` or its `.glb`
//!   (`render_asset`, `import_asset`). A line of Lua also by the bare word,
//!   for a path it puts together.
//! - **By the open world**: a picture, a step of the game, a place by a
//!   model's size waits for a model that is in the world now.
//! - **The whole project**: a checkpoint, a history's start, `check`, `run_tests`, a build read
//!   every file, so they wait for all of the agent's jobs.
//!
//! What only asks how things are (`blender_status`, `logs`) and Stop wait for
//! none, and so does a call that only says which model an entity wears
//! (`onlyWears`): the entity stands there at once, a plain box until its model
//! is in (`Renderer.expectAsset`). Reads the call's arguments; runs nothing.
const std = @import("std");
const mailbox_mod = @import("mailbox.zig");
const ops_mod = @import("ops.zig");
const field_access = @import("../ecs/field_access.zig");

const Session = ops_mod.Session;
const Call = mailbox_mod.Mailbox.Call;

/// What of the project a call reads beyond what it names.
pub const Reach = enum { nothing, named, world, project };

/// How far `call` reads.
pub fn reach(call: *const Call) Reach {
    return switch (call.*) {
        .blender_status => |*status| if (status.request.wait) .project else .nothing,
        .setup_blender, .logs, .get_play_state, .edit_trail, .events, .how_to, .schema => .nothing,
        // Stop is never made to wait.
        .set_play_state => |*play| if (play.state == .stopped) .nothing else .world,
        .place => if (onlyWears(call)) .named else .world,
        .screenshot, .capture, .probe_pixels, .play_look, .step, .play_from_here, .restart_from_checkpoint, .aim, .make_ragdoll, .animation_states, .animation_graph, .replay, .net_simulate => .world,
        .check, .checkpoint, .start_history, .run_tests, .bench, .list_assets, .plan_publish, .publish, .merge_lane, .lane_new, .build_native, .upgrade_project => .project,
        .rollback, .return_to_latest, .save_version, .fork, .switch_to, .make_main_line, .keep_both, .restore_aside => .project,
        else => .named,
    };
}

/// Whether `call` only writes down which model an entity draws: nothing it
/// answers comes from the model's file, so it does not wait for one that is
/// still being made. A row that stands on the ground (`standing`) is lifted by
/// the model's size, and a chunk that plays a clip looks it up in the file.
pub fn onlyWears(call: *const Call) bool {
    return switch (call.*) {
        .spawn, .set_component, .edit_entities => true,
        .place => |*place| !hasWord(place.request.entities_json, "standing"),
        .run_lua => |*lua| std.mem.indexOf(u8, lua.request.source, "zigame.animation.") == null,
        else => false,
    };
}

/// Whether what `call` says names the file `path` (project-relative): by its
/// file name, so any spelling of the folder counts. Lua also by the bare stem.
pub fn names(call: *const Call, path: []const u8) bool {
    if (path.len == 0) return false;
    const file = std.fs.path.basename(path);
    switch (call.*) {
        .run_lua => |*lua| if (hasWord(lua.request.source, stemOf(file))) return true,
        .eval => |*lua| if (hasWord(lua.request.source, stemOf(file))) return true,
        else => {},
    }
    switch (call.*) {
        inline else => |*payload| return anyNames(payload.*, file),
    }
}

fn stemOf(file: []const u8) []const u8 {
    return file[0 .. std.mem.indexOfScalar(u8, file, '.') orelse file.len];
}

/// `word` in `text`, with no letter, digit, `_` or `-` right before or after:
/// `cap.glb` is in "models/cap.glb" and not in "icecap.glb".
pub fn hasWord(text: []const u8, word: []const u8) bool {
    if (word.len == 0) return false;
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, text, from, word)) |at| {
        const end = at + word.len;
        if ((at == 0 or !inName(text[at - 1])) and (end == text.len or !inName(text[end]))) return true;
        from = at + 1;
    }
    return false;
}

fn inName(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_' or byte == '-';
}

/// Whether a string anywhere in `value` has `word`. A call's own `result` is
/// not written yet and its `allocator` is no argument: both are skipped.
fn anyNames(value: anytype, word: []const u8) bool {
    const T = @TypeOf(value);
    if (T == std.mem.Allocator or T == std.json.Value) return false;
    switch (@typeInfo(T)) {
        .@"struct" => |info| {
            inline for (info.field_names) |name| {
                if (comptime std.mem.eql(u8, name, "result")) continue;
                if (anyNames(@field(value, name), word)) return true;
            }
            return false;
        },
        .optional => return if (value) |inner| anyNames(inner, word) else false,
        .@"union" => |info| {
            if (info.tag_type == null) return false;
            switch (value) {
                inline else => |inner| return anyNames(inner, word),
            }
        },
        .pointer => |pointer| {
            if (pointer.size != .slice) return false;
            if (pointer.child == u8) return hasWord(value, word);
            for (value) |item| if (anyNames(item, word)) return true;
            return false;
        },
        .array => |array| {
            if (array.child == u8) return hasWord(&value, word);
            for (value) |item| if (anyNames(item, word)) return true;
            return false;
        },
        else => return false,
    }
}

/// Whether an entity in the open world uses the file `path`: a string field of
/// one of its components is that path, or one node of it (`x.glb#Node`).
pub fn worldUses(session: *const Session, path: []const u8) bool {
    if (path.len == 0) return false;
    var entities = session.world.entityIterator();
    while (entities.next()) |entity| {
        for (session.registry.allMetas()) |*meta| {
            const component = session.world.getComponentByMeta(entity, meta) orelse continue;
            for (meta.fields) |*descriptor| {
                if (descriptor.field_type != .string) continue;
                const value = field_access.readString(component, descriptor);
                if (std.mem.startsWith(u8, value, path) and (value.len == path.len or value[path.len] == '#')) return true;
            }
        }
    }
    return false;
}

test {
    _ = @import("blender_wait_tests.zig");
}
