//! **Morph** — set a glTF mesh's morph-target weights by hand
//! (docs/RENDERING.md → "Animation" → "Morph targets").
//!
//! A mesh's morph targets (blend shapes: a face's smile, a door's dent) are
//! driven by the file's default weights and by any `weights` channel of the
//! clip its `Animator` plays. This component ADDS its weights on top — a
//! script's blink over a talking animation — or, with `replace`, is the only
//! thing that counts. Two ways to name a target:
//!
//! - **by index**: target `n` is lane `n % 4` of `weights` (targets 0–3) or
//!   `more_weights` (4–7);
//! - **by name**, any target the primitive has (up to the loader's 64):
//!   `named` holds `name=weight` pairs (`"blink=1 happy=0.5"`), each name
//!   looked up in the file's own `extras.targetNames` for every primitive the
//!   entity draws. So one `Morph` drives a whole character whose face parts
//!   each carry their own list (an eye's `blink` is its target 6, the mouth's
//!   target 6 is `ih`): a part without the name is left alone.
//!
//! A name and an index that land on the same target both count (added, or
//! with `replace` the name wins).
const std = @import("std");
const component_meta = @import("../ecs/component_meta.zig");
const math = @import("../math/vec.zig");

pub const FieldDescriptor = component_meta.FieldDescriptor;

/// Bytes `named` holds (the longest text is one less).
pub const named_capacity = 240;

pub const Morph = struct {
    /// Weights of morph targets 0, 1, 2 and 3 (usually 0..1).
    weights: math.Vec = .{ 0, 0, 0, 0 },
    /// Weights of morph targets 4, 5, 6 and 7.
    more_weights: math.Vec = .{ 0, 0, 0, 0 },
    /// Off: added to the clip's (or the file's default) weights. On: these
    /// are the weights, whatever the clip says.
    replace: bool = false,
    /// Weights by target name: `name=weight` pairs separated by spaces,
    /// commas or semicolons; a bare `name` is weight 1.
    named: [named_capacity]u8 = @splat(0),
    named_len: u8 = 0,

    /// Target `index`'s weight from this component (0 past eight).
    pub fn weight(self: *const Morph, index: usize) f32 {
        const lanes: [4]f32 = if (index < 4) self.weights else self.more_weights;
        return if (index < 8) lanes[index % 4] else 0;
    }

    /// The `named` text as set.
    pub fn namedText(self: *const Morph) []const u8 {
        return self.named[0..@min(self.named_len, self.named.len - 1)];
    }

    /// Set the `named` text, cut to `named_capacity - 1` bytes (at the last
    /// separator that fits, so no pair is cut in half).
    pub fn setNamed(self: *Morph, text: []const u8) void {
        var length = @min(text.len, self.named.len - 1);
        if (length < text.len) {
            while (length > 0 and !isSeparator(text[length])) length -= 1;
        }
        @memcpy(self.named[0..length], text[0..length]);
        @memset(self.named[length..], 0);
        self.named_len = @intCast(length);
    }

    /// The `name=weight` pairs of `named`, in order.
    pub fn namedWeights(self: *const Morph) NamedIterator {
        return .{ .rest = self.namedText() };
    }
};

/// One `name=weight` pair of `Morph.named`.
pub const NamedWeight = struct { name: []const u8, weight: f32 };

/// Walks `Morph.named`. A pair whose weight does not read as a number is
/// skipped, so a typo moves nothing rather than everything.
pub const NamedIterator = struct {
    rest: []const u8,

    pub fn next(self: *NamedIterator) ?NamedWeight {
        while (true) {
            const start = std.mem.indexOfNone(u8, self.rest, separators) orelse return null;
            const tail = self.rest[start..];
            const end = std.mem.indexOfAny(u8, tail, separators) orelse tail.len;
            const pair = tail[0..end];
            self.rest = tail[end..];
            const equals = std.mem.indexOfScalar(u8, pair, '=') orelse return .{ .name = pair, .weight = 1 };
            const name = pair[0..equals];
            if (name.len == 0) continue;
            const value = std.fmt.parseFloat(f32, pair[equals + 1 ..]) catch continue;
            if (!std.math.isFinite(value)) continue;
            return .{ .name = name, .weight = value };
        }
    }
};

const separators = " ,;\t\r\n";

fn isSeparator(byte: u8) bool {
    return std.mem.indexOfScalar(u8, separators, byte) != null;
}

pub const fields = [_]FieldDescriptor{
    .{ .name = "weights", .display_name = "Weights", .field_type = .vec4, .speed = 0.01, .tooltip = "Weights of the mesh's morph targets 0, 1, 2 and 3 (usually 0..1)." },
    .{ .name = "more_weights", .display_name = "More Weights", .field_type = .vec4, .speed = 0.01, .tooltip = "Weights of morph targets 4, 5, 6 and 7." },
    .{ .name = "replace", .display_name = "Replace", .field_type = .bool, .tooltip = "Off: added to the clip's (or the file's) weights. On: these are the weights." },
    .{ .name = "named", .display_name = "Named", .field_type = .string, .len_field = "named_len", .tooltip = "Weights by the file's target names, any target: name=weight pairs, e.g. blink=1 happy=0.5 (a bare name is 1). A part without the name is left alone." },
};

pub const meta = component_meta.describe(Morph, .{
    .name = "Morph",
    .category = "Animation",
    .description = "Sets a glTF mesh's morph-target (blend shape) weights, by index or by the file's target names: added to its clip's, or instead of them.",
}, &fields);
