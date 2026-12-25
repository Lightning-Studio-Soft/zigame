//! **An effect's dice** (docs/EFFECTS.md -> "The same every time"): a
//! particle's numbers follow from the effect's seed, which particle it is and
//! what the number is for, never from what was rolled before. So any
//! particle can be made on its own, on the processor or by a compute shader
//! that makes thousands at once, and a jump to any moment of an effect finds
//! the same particles.
//!
//! The hash is PCG's output step (M. Jarzynski and M. Olano, "Hash Functions
//! for GPU Rendering", 2020). `shaders/effects_common.wgsl` has the same
//! three functions; `gpu/effects_sim_tests.zig` holds the two together.
const std = @import("std");

/// Mix the bits of `value`.
pub fn hash(value: u32) u32 {
    const state = value *% 747796405 +% 2891336453;
    const word = ((state >> @intCast((state >> 28) + 4)) ^ state) *% 277803737;
    return (word >> 22) ^ word;
}

/// The bits of number `which` (a `channel`) of particle `serial`.
pub fn bits(seed: u32, serial: u32, which: u32) u32 {
    return hash(serial +% hash(seed +% which *% 0x9E3779B9));
}

/// Number `which` (a `channel`) of particle `serial`, from 0 up to but not 1.
pub fn number(seed: u32, serial: u32, which: u32) f32 {
    return share(bits(seed, serial, which));
}

/// 32 bits as a number from 0 up to but not 1 (24 of them are used: what an
/// f32 holds).
pub fn share(value: u32) f32 {
    return @as(f32, @floatFromInt(value >> 8)) * (1.0 / 16777216.0);
}

/// What each number of a particle is for. A shader names them the same.
pub const channel = struct {
    pub const life: u32 = 0;
    pub const speed: u32 = 1;
    pub const cone: u32 = 2;
    pub const around: u32 = 3;
    pub const place_a: u32 = 4;
    pub const place_b: u32 = 5;
    pub const place_c: u32 = 6;
    pub const size: u32 = 7;
    pub const turn: u32 = 8;
    pub const spin: u32 = 9;
    pub const own: u32 = 10;
};

test {
    _ = @import("random_tests.zig");
}
