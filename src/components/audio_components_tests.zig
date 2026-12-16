//! `AudioSource` / `AudioListener` as the registry sees them. The
//! inspector, scene JSON, the JSON Schema and the Lua `self:get`/`self:set`
//! bindings are all generic over these descriptors, so what is asserted here is
//! the metadata, not any per-component code — there is none.
const std = @import("std");
const components = @import("mod.zig");
const field_access = @import("../ecs/field_access.zig");

const AudioSource = components.AudioSource;
const AudioListener = components.AudioListener;

test "AudioSource defaults are the ones docs/AUDIO.md documents" {
    const source = AudioSource{};
    try std.testing.expectEqualStrings("", source.getClip());
    try std.testing.expectEqualStrings("sfx", source.getBus());
    try std.testing.expectEqual(components.LoadMode.decode, source.load);
    try std.testing.expectEqual(@as(f32, 1), source.volume);
    try std.testing.expectEqual(@as(f32, 1), source.pitch);
    try std.testing.expectEqual(@as(f32, 0), source.pan);
    try std.testing.expect(!source.looping);
    try std.testing.expect(source.play_on_start);
    try std.testing.expect(!source.spatial);
    try std.testing.expectEqual(components.AttenuationModel.inverse, source.attenuation);
    try std.testing.expectEqual(@as(f32, 1), source.min_distance);
    try std.testing.expectEqual(@as(f32, 100), source.max_distance);
    try std.testing.expectEqual(@as(f32, 1), source.rolloff);
    try std.testing.expectEqual(@as(f32, 0), source.doppler_factor);
}

test "AudioSource clip round-trips and truncates at the buffer" {
    var source = AudioSource{};
    source.setClip("assets/coin.wav");
    try std.testing.expectEqualStrings("assets/coin.wav", source.getClip());

    // Zig master dropped `**`; the long name is a splat.
    const long: [200]u8 = @splat('a');
    source.setClip(&long);
    try std.testing.expectEqual(@as(usize, 127), source.getClip().len);
    try std.testing.expectEqual(@as(u8, 0), source.clip[127]);
}

test "AudioListener defaults to the active ears at full volume" {
    const listener = AudioListener{};
    try std.testing.expect(listener.active);
    try std.testing.expectEqual(@as(f32, 1), listener.master_volume);
}

test "the descriptors cover every field, with a tooltip each" {
    // `describe` already fails to compile on a name or type mismatch; what it
    // cannot catch is a field nobody exposed, which would be invisible to the
    // inspector, scene files and the schema alike.
    try std.testing.expectEqual(
        // `clip_len` and `bus_len` are the two strings' length fields.
        @typeInfo(AudioSource).@"struct".field_names.len - 2,
        components.audio_source_mod.fields.len,
    );
    try std.testing.expectEqual(
        @typeInfo(AudioListener).@"struct".field_names.len,
        components.audio_listener_mod.fields.len,
    );
    for (components.audio_source_mod.fields) |field| {
        try std.testing.expect(field.tooltip.len > 0);
        try std.testing.expect(field.display_name.len > 0);
    }
    for (components.audio_listener_mod.fields) |field| {
        try std.testing.expect(field.tooltip.len > 0);
    }
}

test "the enums are named for scene JSON, lowercase and in tag order" {
    const meta = components.audio_source_meta;
    // `bus` is a NAME since Phase 10, not an enum: a project declares its own
    // buses, so the set cannot be known at compile time (docs/AUDIO.md).
    try std.testing.expectEqual(components.FieldType.string, meta.field("bus").?.field_type);
    try expectEnumNames(meta.field("load").?, &.{ "decode", "stream" });
    try expectEnumNames(meta.field("attenuation").?, &.{ "none", "inverse", "linear", "exponential" });
}

fn expectEnumNames(
    descriptor: *const @import("../ecs/component_meta.zig").FieldDescriptor,
    expected: []const []const u8,
) !void {
    try std.testing.expectEqual(expected.len, descriptor.enum_names.len);
    for (expected, descriptor.enum_names) |want, got| try std.testing.expectEqualStrings(want, got);
}

test "a field write through its descriptor lands on the struct" {
    // The path the inspector, `set_component` and Lua all take.
    var source = AudioSource{};
    const bytes: [*]u8 = @ptrCast(&source);
    const volume = components.audio_source_meta.field("volume").?;
    field_access.writeFloat(bytes, volume, 0.25);
    try std.testing.expectEqual(@as(f32, 0.25), source.volume);
    try std.testing.expectEqual(@as(f64, 0.25), field_access.readFloat(bytes, volume));

    const clip = components.audio_source_meta.field("clip").?;
    try field_access.writeString(bytes, clip, "assets/hit.ogg");
    try std.testing.expectEqualStrings("assets/hit.ogg", source.getClip());
    try std.testing.expectEqualStrings("assets/hit.ogg", field_access.readString(bytes, clip));
}
