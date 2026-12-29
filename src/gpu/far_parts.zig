//! **How the rays for what is far away are cut into work** (docs/RENDERING.md → "What is far
//! away"). A graphics card finishes what it was given in one go before it does anything else, and a
//! driver takes a card for hung that works at one thing for two seconds: the device is lost, and the
//! program with it. A still picture sends its rays nine times over, 64 of them one after the other
//! from every texel, and all of that was one piece of work. So every pass of rays goes out in parts,
//! each a submission of its own: first the rays of a texel are shared out among them, and where that
//! isn't enough the texels too (`probe_far_cut` in light_far_view.wgsl). It changes no pixel.
const std = @import("std");

/// In how many parts a pass goes out, a power of two in a still picture as its texels' rays are, and
/// how much one of them has at most: rays in a still picture, texels in a window's.
pub const Cut = struct { parts: u32, most: u32 };

/// The texels of a part in a window. Each has a ray where so many ask, and it ends after eight things.
pub const texels_at_once: u32 = 260_000;
/// The rays of a part in a still picture, which end after sixteen.
pub const rays_at_once: u32 = 131_072;
/// And in its first pass, before anything is known of the card.
pub const rays_at_first: u32 = 16_384;
/// The rays of a texel at most, and how many of them a part has at most in the first pass and after it: they follow each other,
/// and few texels take as long with them as many do.
pub const of_texel: u32 = 64;
pub const in_a_row_at_first: u32 = 4;
pub const in_a_row: u32 = 8;
/// How long a part may take the card in the passes after that.
pub const wanted_ns: u64 = 50 * std.time.ns_per_ms;
/// Parts of the first pass that are waited for one by one, for how long one takes.
pub const tried: u32 = 8;

/// For a window with room for `places` texels on its list.
pub fn ofWindow(places: u64) Cut {
    return .{ .parts = ofAtMost(places, texels_at_once), .most = texels_at_once };
}

/// For a still picture's first pass, of `rays` at most.
pub fn first(rays: u64) Cut {
    return into(rays, @max(ofAtMost(rays, rays_at_first), of_texel / in_a_row_at_first));
}

/// And for those after it, when a part of the first one took so long: the shortest of those that were
/// tried, for what another program has the card do comes on top.
pub fn after(rays: u64, before: Cut, took_ns: u64) Cut {
    const as_wanted = ofAtMost(@as(u64, before.parts) * @min(took_ns, wanted_ns * 1024), wanted_ns);
    return into(rays, std.math.clamp(as_wanted, @max(ofAtMost(rays, rays_at_once), of_texel / in_a_row), before.parts));
}

/// In `parts`, or the next power of two.
pub fn into(rays: u64, parts: u32) Cut {
    const cut = std.math.ceilPowerOfTwoAssert(u32, parts);
    return .{ .parts = cut, .most = ofAtMost(rays, cut) };
}

fn ofAtMost(all: u64, most: u64) u32 {
    return @intCast(@max(std.math.divCeil(u64, all, most) catch unreachable, 1));
}

test {
    _ = @import("far_parts_tests.zig");
}
