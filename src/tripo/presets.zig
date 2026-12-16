//! **The Tripo workflows, as data** (D44 → 2; docs/ASSETS.md → "Tripo"): a
//! prop from one picture, a character from a four-view sheet, one part of a
//! character from a sheet it shares with the others. Each is a named set of
//! Tripo options — the endpoint, the model version, quads, the face limit,
//! texture and PBR — and the credits it is expected to cost.
//!
//! **The expected credits are estimates.** Tripo's API docs (read 2026-11-12)
//! publish no per-option price table: a task's real cost is its
//! `credits_consumed`, which `job.json` records, and the next plan of the same
//! preset in the project uses the last one recorded instead
//! (`job.expectedCredits`). The numbers below are deliberately high, so a
//! budget refuses early rather than late.
//!
//! The options follow Tripo's v3 docs: the model is required; `quad` is P2's
//! (the only P model with quads) and the H models' from v3.0; P2 takes a face
//! limit of 48 to 25,000 with quads. CharLab's experiment 056 measured a Tripo
//! head at 91.8 % quads with closed loops round the eyes and the mouth: the
//! character presets ask for quads for that reason.
const std = @import("std");

/// What a preset is sent.
pub const Input = enum {
    /// One picture of the subject (`image-to-model`).
    image,
    /// Views of one subject at one scale and in one pose: front, left, back,
    /// right (`multiview-to-model`). Front and at least one more.
    views,
};

/// The four views, in the order Tripo reads them.
pub const View = enum {
    front,
    left,
    back,
    right,
};

/// The Tripo options a task is created with.
pub const Options = struct {
    /// Tripo's model version (its `model` field; required).
    model: []const u8,
    quad: bool = false,
    /// Null lets Tripo choose.
    face_limit: ?u32 = null,
    texture: bool = true,
    pbr: bool = true,
    /// fast, standard, detailed or extreme.
    texture_quality: []const u8 = "standard",
    /// Real-world size in metres (H models from v3.0).
    auto_size: bool = false,
};

pub const Preset = struct {
    name: []const u8,
    /// What it is for, one line.
    purpose: []const u8,
    input: Input,
    options: Options,
    /// An estimate (see the file's comment): what a plan quotes until this
    /// project has recorded what the preset really costs.
    expected_credits: u32,
};

/// The image-to-model endpoint, under the API's base URL.
pub const image_endpoint = "/generation/image-to-model";
/// The multiview-to-model endpoint, under the API's base URL.
pub const views_endpoint = "/generation/multiview-to-model";

pub fn endpoint(input: Input) []const u8 {
    return switch (input) {
        .image => image_endpoint,
        .views => views_endpoint,
    };
}

/// The model versions Tripo's v3 docs name (2026-11-12). An option naming
/// another is refused before anything is sent.
pub const models = [_][]const u8{
    "v3.1-20260211", // H series, Tripo's recommended
    "v3.0-20250812",
    "v2.5-20250123",
    "P1-20260311", // low poly
    "P2-20260801", // low poly with quads
};

pub fn knownModel(model: []const u8) bool {
    for (models) |known| {
        if (std.mem.eql(u8, known, model)) return true;
    }
    return false;
}

pub const texture_qualities = [_][]const u8{ "fast", "standard", "detailed", "extreme" };

pub fn knownTextureQuality(quality: []const u8) bool {
    for (texture_qualities) |known| {
        if (std.mem.eql(u8, known, quality)) return true;
    }
    return false;
}

/// Face limits Tripo accepts at all (its own per-model limits are checked by
/// Tripo, which refuses a task outside them before charging for it).
pub const min_face_limit: u32 = 48;
pub const max_face_limit: u32 = 1_500_000;

pub const all = [_]Preset{
    .{
        .name = "prop",
        .purpose = "a prop from one picture: textured, game-sized, to scale",
        .input = .image,
        .options = .{ .model = "v3.1-20260211", .face_limit = 10_000, .texture = true, .pbr = true, .texture_quality = "standard", .auto_size = true },
        .expected_credits = 60,
    },
    .{
        .name = "character",
        .purpose = "a whole character from a four-view sheet (front, left, back, right; one pose, one scale, flat light)",
        .input = .views,
        .options = .{ .model = "P2-20260801", .quad = true, .face_limit = 20_000, .texture = true, .pbr = true, .texture_quality = "detailed" },
        .expected_credits = 300,
    },
    .{
        .name = "character_part",
        .purpose = "one part of a character (a head, a coat, the shoes) from the views of a sheet it shares with the other parts, to assemble later",
        .input = .views,
        .options = .{ .model = "P2-20260801", .quad = true, .face_limit = 8_000, .texture = true, .pbr = true, .texture_quality = "standard" },
        .expected_credits = 250,
    },
};

pub fn find(name: []const u8) ?*const Preset {
    for (&all) |*preset| {
        if (std.mem.eql(u8, preset.name, name)) return preset;
    }
    return null;
}

/// "prop, character, character_part": for a refusal naming the choices.
pub const names_list = blk: {
    var text: []const u8 = "";
    for (all, 0..) |preset, index| {
        text = text ++ (if (index == 0) "" else ", ") ++ preset.name;
    }
    break :blk text;
};

/// Changes a caller asks for over a preset's options; null keeps the preset's.
pub const Overrides = struct {
    model: ?[]const u8 = null,
    quad: ?bool = null,
    face_limit: ?u32 = null,
    texture: ?bool = null,
    pbr: ?bool = null,
    texture_quality: ?[]const u8 = null,
};

/// `preset`'s options with `overrides` over them, or the sentence saying why
/// one cannot be sent.
pub fn resolve(preset: *const Preset, overrides: Overrides, why: *[]const u8) ?Options {
    var options = preset.options;
    if (overrides.model) |model| {
        if (!knownModel(model)) {
            why.* = "model must be one Tripo names: v3.1-20260211, v3.0-20250812, v2.5-20250123, P1-20260311 or P2-20260801";
            return null;
        }
        options.model = model;
    }
    if (overrides.quad) |quad| options.quad = quad;
    if (overrides.face_limit) |limit| {
        if (limit < min_face_limit or limit > max_face_limit) {
            why.* = "face_limit must be between 48 and 1500000";
            return null;
        }
        options.face_limit = limit;
    }
    if (overrides.texture) |texture| options.texture = texture;
    if (overrides.pbr) |pbr| options.pbr = pbr;
    if (overrides.texture_quality) |quality| {
        if (!knownTextureQuality(quality)) {
            why.* = "texture_quality must be fast, standard, detailed or extreme";
            return null;
        }
        options.texture_quality = quality;
    }
    // Tripo: PBR needs a texture, and turns it on.
    if (options.pbr) options.texture = true;
    if (options.quad and std.mem.startsWith(u8, options.model, "P1")) {
        why.* = "quad is not available on P1-20260311: use P2-20260801 (low poly with quads) or an H model from v3.0";
        return null;
    }
    return options;
}

/// The options in a few words for a card: "P2-20260801 quad 20000 faces texture PBR".
pub fn describe(buffer: []u8, options: Options) []const u8 {
    var writer: std.Io.Writer = .fixed(buffer);
    writer.writeAll(options.model) catch {};
    if (options.quad) writer.writeAll(" quad") catch {};
    if (options.face_limit) |limit| writer.print(" {d} faces", .{limit}) catch {};
    if (options.texture) writer.print(" {s} texture", .{options.texture_quality}) catch {};
    if (options.pbr) writer.writeAll(" PBR") catch {};
    if (options.auto_size) writer.writeAll(" to scale") catch {};
    return writer.buffered();
}
