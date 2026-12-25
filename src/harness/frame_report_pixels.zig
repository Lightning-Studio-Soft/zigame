//! **Would fewer pixels help?** (docs/TESTING.md → "Why is it slow?"). Some of
//! what the graphics card does in a frame goes by how many pixels the scene is
//! drawn with: its surfaces, and the effects over them. The rest goes by what
//! is in it (shadows, corners) or by the size of the window (the game's
//! screens, bloom). Where the first part is a large one, a game has one more
//! step to take than to change what it draws: `rendering.resolution`, which
//! draws the scene with fewer pixels (docs/RENDERING.md → "Render scale").
const std = @import("std");
const report = @import("frame_report.zig");
const words = @import("frame_report_words.zig");

/// Less of the frame than this, and fewer pixels are no step worth taking.
const least_share = 1.0 / 3.0;

/// That step, for a game the graphics card is too slow for whose scene has
/// every pixel of the picture, or more. Null: it would not help, or the pixels
/// are not the project's to choose.
pub fn finding(arena: std.mem.Allocator, facts: *const report.Facts) error{OutOfMemory}!?report.Finding {
    const gpu_ms = facts.gpu_ms orelse return null;
    if (facts.width == 0 or gpu_ms <= facts.budget_ms) return null;
    // A flat game's pixels are its look, and a window that holds a frame rate
    // draws fewer by itself.
    if (facts.scene.flat or facts.scene.holds_rate or facts.fineness() < 1) return null;
    const share = shareOf(facts);
    if (share < least_share) return null;
    return .{
        .kind = .resolution,
        .side = .gpu,
        .ms = gpu_ms * share,
        .how = .share,
        .name = "resolution",
        .what = try words.resolutionWhat(arena, facts, gpu_ms * share),
        .next = words.resolutionNext(facts),
    };
}

/// How much of the frame goes by the pixels the scene is drawn with, 0 to 1.
fn shareOf(facts: *const report.Facts) f64 {
    // A card that counts what it shades has a number for every pass that
    // shades anything.
    const counts = for (facts.passes) |*pass| {
        if (pass.fragments != 0) break true;
    } else false;
    var all_ms: f64 = 0;
    var by_pixels_ms: f64 = 0;
    for (facts.passes) |*pass| {
        all_ms += pass.ms;
        by_pixels_ms += pass.ms * shareOfPass(facts, pass, counts);
    }
    return if (all_ms > 0) by_pixels_ms / all_ms else 0;
}

fn shareOfPass(facts: *const report.Facts, pass: *const report.Pass, counts: bool) f64 {
    const work = words.workOf(pass.name);
    if (work == .shadows or words.goesByWindow(pass.name, facts.passes)) return 0;
    if (counts) return pixelShare(pass.fragments, pass.vertices);
    return switch (work) {
        .models => drawn: {
            var pixels: u64 = 0;
            var triangles: u64 = 0;
            for (facts.drawn) |*drawn| {
                pixels +|= drawn.pixels;
                triangles +|= drawn.triangles;
            }
            break :drawn pixelShare(pixels, triangles);
        },
        // All are drawn as boxes, of a few corners each, over many pixels.
        .particles, .effect_files, .decals => 1,
        .shadows => unreachable,
        .other => if (words.isEffect(pass.name)) 1 else 0,
    };
}

/// Of so many pixels and so many corners (or triangles: a mesh has about as
/// many of each), how much is the pixels'.
fn pixelShare(pixels: u64, corners: u64) f64 {
    if (pixels == 0) return 0;
    const shaded: f64 = @floatFromInt(pixels);
    return shaded / (shaded + @as(f64, @floatFromInt(corners)) * report.triangle_in_pixels);
}

test {
    _ = @import("frame_report_pixels_tests.zig");
}
