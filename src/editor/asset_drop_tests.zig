const std = @import("std");
const asset_drop = @import("asset_drop.zig");

const Kind = asset_drop.Kind;

fn hint(situation: asset_drop.Situation) []const u8 {
    // A static buffer: every caller here reads the answer before the next call.
    const State = struct {
        var buffer: [asset_drop.max_hint_len]u8 = @splat(0);
    };
    return asset_drop.hintFor(&State.buffer, situation);
}

test "the kind comes from the extension, and an unknown one says so" {
    try std.testing.expectEqual(Kind.texture, asset_drop.kindOf("C:/x/crate.png"));
    try std.testing.expectEqual(Kind.texture, asset_drop.kindOf("/home/x/photo.JPG"));
    try std.testing.expectEqual(Kind.model, asset_drop.kindOf("/home/x/fox.glb"));
    try std.testing.expectEqual(Kind.model, asset_drop.kindOf("/home/x/fox.gltf"));
    // Turned into a .glb by the same import (docs/ASSETS.md -> "FBX and OBJ").
    try std.testing.expectEqual(Kind.model, asset_drop.kindOf("/home/x/Fox.FBX"));
    try std.testing.expectEqual(Kind.model, asset_drop.kindOf("/home/x/fox.obj"));
    try std.testing.expectEqual(Kind.sound, asset_drop.kindOf("/home/x/coin.wav"));
    try std.testing.expectEqual(Kind.sound, asset_drop.kindOf("/home/x/song.ogg"));
    try std.testing.expectEqual(Kind.font, asset_drop.kindOf("/home/x/Pixel.ttf"));
    try std.testing.expectEqual(Kind.unknown, asset_drop.kindOf("/home/x/notes.txt"));
    try std.testing.expectEqual(Kind.unknown, asset_drop.kindOf("/home/x/nodots"));
}

test "a picture and a sound attach to an entity; a model and a font never do" {
    try std.testing.expect(Kind.texture.attaches());
    try std.testing.expect(Kind.sound.attaches());
    // Dropping a tree onto a crate means "put the tree here", not "turn the
    // crate into a tree".
    try std.testing.expect(!Kind.model.attaches());
    try std.testing.expect(!Kind.font.attaches());
    // A font is registered in project.json and spawns nothing at all.
    try std.testing.expect(!Kind.font.placed());
    try std.testing.expect(Kind.model.placed());
}

test "a hover with no names yet invites, and names what the engine reads" {
    try std.testing.expectEqualStrings("Drop a picture, model, sound, font or sky", hint(.{}));
}

test "one file says exactly what will happen to it" {
    try std.testing.expectEqualStrings(
        "Drop to add a picture here",
        hint(.{ .paths = &.{"/d/crate.png"} }),
    );
    try std.testing.expectEqualStrings(
        "Drop to add a sprite",
        hint(.{ .paths = &.{"/d/crate.png"}, .projection = .orthographic }),
    );
    try std.testing.expectEqualStrings(
        "Drop to add a model on the surface",
        hint(.{ .paths = &.{"/d/fox.glb"} }),
    );
    try std.testing.expectEqualStrings(
        "Drop to add a sound here",
        hint(.{ .paths = &.{"/d/coin.wav"} }),
    );
    try std.testing.expectEqualStrings(
        "Drop to add a font",
        hint(.{ .paths = &.{"/d/Pixel.ttf"} }),
    );
}

test "an entity under the pointer is named, for the kinds that attach to one" {
    try std.testing.expectEqualStrings(
        "Drop to texture Cube_2",
        hint(.{ .paths = &.{"/d/crate.png"}, .target_name = "Cube_2" }),
    );
    try std.testing.expectEqualStrings(
        "Drop to add a sound on Cube_2",
        hint(.{ .paths = &.{"/d/coin.wav"}, .target_name = "Cube_2" }),
    );
    // …and is NOT named for the kinds that do not: a model lands on the
    // surface whatever is under the pointer.
    try std.testing.expectEqualStrings(
        "Drop to add a model on the surface",
        hint(.{ .paths = &.{"/d/fox.glb"}, .target_name = "Cube_2" }),
    );
    try std.testing.expectEqualStrings(
        "Drop to add a font",
        hint(.{ .paths = &.{"/d/Pixel.ttf"}, .target_name = "Cube_2" }),
    );
}

test "a file the engine cannot read answers with what it can" {
    try std.testing.expectEqualStrings(
        "The engine reads .png .jpg .glb .gltf .fbx .obj .wav .ogg .ttf .otf .hdr",
        hint(.{ .paths = &.{"/d/model.blend"} }),
    );
    try std.testing.expect(!asset_drop.anyImportable(&.{ "/d/a.blend", "/d/b.txt" }));
    try std.testing.expect(asset_drop.anyImportable(&.{ "/d/a.blend", "/d/b.png" }));
}

test "several files are counted, and the ones the engine cannot read are not counted" {
    try std.testing.expectEqualStrings(
        "Drop to import 3 files",
        hint(.{ .paths = &.{ "/d/a.png", "/d/b.glb", "/d/c.wav" } }),
    );
    try std.testing.expectEqualStrings(
        "Drop to import 1 files",
        hint(.{ .paths = &.{ "/d/a.png", "/d/b.txt" } }),
    );
    try std.testing.expectEqualStrings(
        "None of these is a file the engine reads",
        hint(.{ .paths = &.{ "/d/a.txt", "/d/b.blend" } }),
    );
}

test "every sentence fits the buffer it promises" {
    var buffer: [asset_drop.max_hint_len]u8 = @splat(0);
    const long_name = "A_Very_Long_Entity_Name_That_Somebody_Typed";
    const answer = asset_drop.hintFor(&buffer, .{
        .paths = &.{"/d/coin.wav"},
        .target_name = long_name,
    });
    try std.testing.expect(answer.len <= asset_drop.max_hint_len);
    try std.testing.expect(std.mem.indexOf(u8, answer, long_name) != null);
}

test "a .hdr is a sky: it never attaches to the entity under the pointer, and the pill says so" {
    try std.testing.expectEqualStrings("hdri", @tagName(asset_drop.kindOf("/d/Dusk.HDR")));
    try std.testing.expectEqualStrings("Drop to make this the sky", hint(.{ .paths = &.{"/d/dusk.hdr"} }));
    // Over a crate it is still the scene's sky, not the crate's anything.
    try std.testing.expectEqualStrings("Drop to make this the sky", hint(.{ .paths = &.{"/d/dusk.hdr"}, .target_name = "Crate" }));
    try std.testing.expect(asset_drop.anyImportable(&.{"/d/dusk.hdr"}));
}
