//! **What a dropped file will do** — the pure half of the preview's drop target
//! (docs/ASSETS.md).
//!
//! A drag over the picture has to answer one question before it is let go:
//! *what happens if I release here?* That sentence is the whole feature's
//! honesty, so it is computed here — from the file's extension, from what the
//! scene's camera is, and from the entity under the pointer — rather than
//! inside a draw call where nothing can test it.
//!
//! Nothing in this file touches the world, the project or the ops layer. The
//! impure half (the ray, the import, the checkpoint) is `PreviewPane.dropFiles`.
//!
//! ⚠ **A hovering drag does not know the file names on every platform.** SDL's
//! `DROP_POSITION` carries a point and nothing else (Windows' `IDropTarget`
//! only hands over the data object on the drop itself), so the hover pill says
//! what it can: the specific sentence when the paths are known, the invitation
//! when they are not. Both come out of `hintFor`, so the two can never drift.
const std = @import("std");
const import_mod = @import("../assets/import.zig");
const model_convert = @import("../assets/model_convert.zig");

/// What the engine will make of a file. The same four kinds `import_asset`
/// takes, plus "not one of ours".
pub const Kind = enum {
    texture,
    model,
    sound,
    font,
    /// A `.hdr` panorama: it becomes the scene's sky wherever it is dropped.
    hdri,
    /// An extension the engine has no reader for. A drop of one is refused
    /// with a sentence naming what it does read, never silently ignored.
    unknown,

    /// Whether this kind attaches to the entity under the pointer.
    ///
    /// A picture becomes that surface's texture and a sound becomes its clip,
    /// because both are things an entity HAS. A model is not: dropping a tree
    /// onto a crate means "put the tree here", not "turn the crate into a
    /// tree", so a model always lands on the surface under the point. A font
    /// belongs to the project and has no entity at all.
    pub fn attaches(self: Kind) bool {
        return switch (self) {
            .texture, .sound => true,
            .model, .font, .hdri, .unknown => false,
        };
    }

    /// Whether a drop of this kind spawns or moves something in the world (and
    /// so needs a world point at all).
    pub fn placed(self: Kind) bool {
        return switch (self) {
            // A sky needs no point, but a drop that passes one is what tells
            // the importer to WEAR it rather than only copy it.
            .texture, .model, .sound, .hdri => true,
            .font, .unknown => false,
        };
    }
};

/// The kind of one path, from its extension alone — the same table
/// `assets/import.zig` uses, so the pill can never promise something the
/// importer then refuses.
pub fn kindOf(path: []const u8) Kind {
    // An .fbx or an .obj becomes a .glb on its way in; the editor always has the reader.
    if (model_convert.formatOf(path) != null) return .model;
    const kind = import_mod.resolveKind(.auto, path) orelse return .unknown;
    return switch (kind) {
        .texture => .texture,
        .model => .model,
        .sound => .sound,
        .font => .font,
        .hdri => .hdri,
    };
}

/// What the scene is: an orthographic camera means a 2-D project, where a
/// picture is a `Sprite` at the drop point rather than a textured plane.
pub const Projection = enum { perspective, orthographic };

/// Everything the sentence depends on.
pub const Situation = struct {
    /// The dropped paths. Empty while a drag hovers on a platform that does
    /// not name them until the drop.
    paths: []const []const u8 = &.{},
    /// The name of the entity under the pointer, or "" when the point is over
    /// empty space (or over a ground plane nothing should be attached to).
    target_name: []const u8 = "",
    projection: Projection = .perspective,
};

/// Longest sentence `hintFor` writes, so a caller can size a buffer.
pub const max_hint_len: usize = 96;

/// **The sentence the pill shows.** Written into `buffer`, which must be at
/// least `max_hint_len` bytes.
///
/// The rules, in order:
///
///  1. no paths yet — the invitation, naming what the engine reads;
///  2. more than one — the count, because four sentences do not fit on a pill;
///  3. one file the engine cannot read — what it does read, so the answer is
///     actionable rather than a refusal;
///  4. one file it can — what will happen to it, including the entity it will
///     attach to when it attaches to one.
pub fn hintFor(buffer: []u8, situation: Situation) []const u8 {
    std.debug.assert(buffer.len >= max_hint_len);
    if (situation.paths.len == 0) return "Drop a picture, model, sound, font or sky";
    if (situation.paths.len > 1) {
        var known: usize = 0;
        for (situation.paths) |path| {
            if (kindOf(path) != .unknown) known += 1;
        }
        if (known == 0) return "None of these is a file the engine reads";
        return std.fmt.bufPrint(buffer, "Drop to import {d} files", .{known}) catch "Drop to import them";
    }

    const path = situation.paths[0];
    const kind = kindOf(path);
    const attaches = kind.attaches() and situation.target_name.len > 0;
    return switch (kind) {
        .unknown => "The engine reads " ++ import_mod.extensions_text,
        .texture => if (attaches)
            std.fmt.bufPrint(buffer, "Drop to texture {s}", .{situation.target_name}) catch "Drop to texture it"
        else switch (situation.projection) {
            .orthographic => "Drop to add a sprite",
            .perspective => "Drop to add a picture here",
        },
        .model => "Drop to add a model on the surface",
        .sound => if (attaches)
            std.fmt.bufPrint(buffer, "Drop to add a sound on {s}", .{situation.target_name}) catch "Drop to add a sound"
        else
            "Drop to add a sound here",
        .font => "Drop to add a font",
        .hdri => "Drop to make this the sky",
    };
}

/// Whether anything in `paths` is a file the engine can import — what decides
/// between the accent hairline and the refusal.
pub fn anyImportable(paths: []const []const u8) bool {
    for (paths) |path| {
        if (kindOf(path) != .unknown) return true;
    }
    return false;
}

test {
    _ = @import("asset_drop_tests.zig");
    // The same rule in a real frame: a `.hdr` dropped on the picture is the sky.
    _ = @import("hdri_drop_tests.zig");
}
