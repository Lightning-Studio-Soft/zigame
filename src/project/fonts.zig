//! The fonts a project brought in, so a `Label` can name one (docs/ASSETS.md →
//! "Fonts"). `project.json`'s `fonts` map is `{ name: path }`; this reads the
//! files it names and holds the bytes for the process.
//!
//! **A process-wide registry, deliberately.** The thing that has to end up with
//! these bytes is a `dvui.Window` inside a `HudOverlay`, and an overlay is
//! handed a `World` and a render target — never a project. The editor builds
//! one inside its preview pane, `zigame run` builds another and a headless
//! screenshot a third, none of them through a path that could carry the
//! project down. A process draws one project, so the fonts live here, the host's
//! `ops.Session` fills the registry when it opens that project, and each overlay
//! registers whatever it has not seen yet at draw time (`generation` is how it
//! knows). A second session beside it (the editor's copy of a lane's world, the
//! replay runner) only adds what is missing (`Session.OpenOptions.fonts`). `project.setSideFilesDefault` is the same shape of decision, taken
//! for the same reason.
//!
//! **The bytes are never freed**, and they are held with the page allocator
//! rather than a host's. dvui keeps the byte POINTER and reads it again for
//! every new text size, so handing back memory a window may still draw from is
//! one font silently becoming another, or a crash with no message in a fast
//! build — this memory has to outlive every `Session`, every overlay and every
//! arena, which is exactly what "not the caller's allocator" means. `reset`
//! empties the list of faces and keeps the bytes; the same file is held once
//! (`kept`), so opening a project again costs nothing.
//!
//! Core layer: files and bytes, no dvui and no GPU.
const std = @import("std");
const project_mod = @import("project.zig");
const watcher_mod = @import("watcher.zig");

const log = @import("../util/log.zig").scoped(.project);

/// One face: the name a `Label.font` writes and the TTF/OTF behind it.
pub const Face = struct {
    name: []const u8,
    bytes: []const u8,
};

/// Most project fonts one process will hold. A HUD is a readout, not a
/// document (docs/HUD.md → "Limits").
pub const max_faces: usize = 16;

/// Largest font file the engine reads.
pub const max_font_bytes: usize = 32 * 1024 * 1024;

pub const AddError = error{
    /// `max_faces` are already registered.
    TooManyFonts,
    OutOfMemory,
};

/// The registry's own allocator: process-lifetime memory, deliberately not a
/// host's (see the file comment).
const store = std.heap.page_allocator;

/// Every font file's bytes registered since the process started, each once.
var kept: std.ArrayList([]const u8) = .empty;

/// `bytes` in the process-lifetime store: the copy already there, or a new one.
fn hold(bytes: []const u8) error{OutOfMemory}![]const u8 {
    for (kept.items) |known| if (std.mem.eql(u8, known, bytes)) return known;
    try kept.ensureUnusedCapacity(store, 1);
    const owned = try store.dupe(u8, bytes);
    kept.appendAssumeCapacity(owned);
    return owned;
}

var faces: [max_faces]Face = undefined;
var count: usize = 0;
var generation_counter: u32 = 0;
var reset_counter: u32 = 0;

/// Every project font registered so far. The names are valid until `reset`,
/// the bytes for the life of the process.
pub fn all() []const Face {
    return faces[0..count];
}

/// Bumped by every `add` and every `reset`, so a consumer that mirrors the set
/// into its own font database can tell whether there is anything new.
pub fn generation() u32 {
    return generation_counter;
}

/// The bytes registered under `name`, or null.
pub fn get(name: []const u8) ?[]const u8 {
    for (faces[0..count]) |face| {
        if (std.mem.eql(u8, face.name, name)) return face.bytes;
    }
    return null;
}

/// Register (or replace) a face. The bytes are copied into the registry's own
/// process-lifetime store; a replaced face's old bytes stay there.
pub fn add(name: []const u8, ttf_bytes: []const u8) AddError!void {
    if (name.len == 0) return;
    const owned_bytes = try hold(ttf_bytes);

    for (faces[0..count]) |*face| {
        if (!std.mem.eql(u8, face.name, name)) continue;
        face.bytes = owned_bytes;
        generation_counter +%= 1;
        return;
    }
    if (count == max_faces) return error.TooManyFonts;
    const owned_name = try store.dupe(u8, name);
    faces[count] = .{ .name = owned_name, .bytes = owned_bytes };
    count += 1;
    generation_counter +%= 1;
}

/// Forget every face: what opening another project does. The bytes stay
/// (`kept`): a live window may hold a dvui face built from them.
pub fn reset() void {
    for (faces[0..count]) |face| store.free(face.name);
    count = 0;
    generation_counter +%= 1;
    reset_counter +%= 1;
}

/// How many times `reset` has emptied the registry, so a test can hold a path
/// that must not (an import while the project is open, a lane's view opening)
/// to "never reset".
pub fn resetCount() u32 {
    return reset_counter;
}

/// Read every font `project.json` names into the registry, replacing whatever
/// was there. A font that cannot be read is one logged line and no entry —
/// labels naming it fall back to the UI face, which is what a missing font
/// should cost. `scratch` is used only to read the files; the registry keeps
/// its own copy.
pub fn loadProject(scratch: std.mem.Allocator, project: *const project_mod.Project) void {
    reset();
    const table = project.manifest().fonts orelse return;
    var entries = table.map.iterator();
    while (entries.next()) |entry| {
        const name = entry.key_ptr.*;
        const path = entry.value_ptr.*;
        if (project_mod.Project.isReservedFontName(name)) {
            log.warn("project.json: font \"{s}\" cannot be redefined; it is one of the engine's own faces", .{name});
            continue;
        }
        const bytes = project.readFile(scratch, path, max_font_bytes) catch |err| {
            log.warn("project.json: font \"{s}\" ({s}) not read ({s}); labels naming it use the UI face", .{ name, path, @errorName(err) });
            continue;
        };
        defer scratch.free(bytes);
        add(name, bytes) catch |err| {
            log.warn("project.json: font \"{s}\" not registered ({s})", .{ name, @errorName(err) });
            continue;
        };
        log.info("font \"{s}\": {s} ({d} bytes)", .{ name, path, bytes.len });
    }
}

/// What becomes of a name the registry already has when its file holds other
/// bytes now.
pub const Held = enum {
    /// The file's: what the host's session does, whose project the window
    /// draws. The old bytes stay in memory (`kept`), so a face built from
    /// them is good until its overlay takes the new one, on its next frame.
    replace,
    /// The registry's: a second session (`Session.OpenOptions.fonts = .add`)
    /// never changes what the window draws with.
    keep,
};

/// **Bring the registry up to what `project.json` names now, dropping
/// nothing** — what a hand edit of the `fonts` table reloaded from disk, an
/// import and a merge do while the project stays open, and what a second
/// session opened beside the host's does. A name the registry lacks is read
/// and added; `held` says what one it has does. Answers how many faces are
/// new or changed. `scratch` only reads the files.
pub fn refreshProject(scratch: std.mem.Allocator, project: *const project_mod.Project, held: Held) usize {
    return refresh(scratch, project, null, held);
}

/// `refreshProject` for the one file at `path` (project-relative): a font
/// file that arrived after `project.json` named it (a `git pull`, a merge in
/// parts), or was saved again. Nothing when no font is read from it.
pub fn refreshFile(scratch: std.mem.Allocator, project: *const project_mod.Project, path: []const u8, held: Held) usize {
    return refresh(scratch, project, path, held);
}

fn refresh(scratch: std.mem.Allocator, project: *const project_mod.Project, only: ?[]const u8, held: Held) usize {
    const table = project.manifest().fonts orelse return 0;
    var changed: usize = 0;
    var entries = table.map.iterator();
    while (entries.next()) |entry| {
        const name = entry.key_ptr.*;
        const path = entry.value_ptr.*;
        if (only) |one| {
            if (!watcher_mod.samePath(one, path)) continue;
        }
        if (project_mod.Project.isReservedFontName(name)) {
            log.warn("project.json: font \"{s}\" cannot be redefined; it is one of the engine's own faces", .{name});
            continue;
        }
        const bytes = project.readFile(scratch, path, max_font_bytes) catch |err| {
            log.warn("project.json: font \"{s}\" ({s}) not read ({s}); labels naming it use the UI face", .{ name, path, @errorName(err) });
            continue;
        };
        defer scratch.free(bytes);
        if (get(name)) |known| {
            if (std.mem.eql(u8, known, bytes)) continue;
            if (held == .keep) {
                log.info("font \"{s}\" ({s}): the window draws with another file of that name; it stays", .{ name, path });
                continue;
            }
        }
        add(name, bytes) catch |err| {
            log.warn("project.json: font \"{s}\" not registered ({s})", .{ name, @errorName(err) });
            continue;
        };
        changed += 1;
        log.info("font \"{s}\": {s} ({d} bytes)", .{ name, path, bytes.len });
    }
    return changed;
}

test {
    _ = @import("fonts_tests.zig");
}
