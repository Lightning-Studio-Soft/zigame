// **Every pixel has asked for itself** how much of the sun comes to it, wide or hard (`sun_see`, sun_meets.wgsl), and nobody asks
// again: a lit shader of the engine's says `sun_asks.own` (gpu/sun_asks.zig) and ends with this.

// Never called. The rays and the hard edge's reads stand in a shader's text as often as it can call them: Direct3D 12's old compiler
// (FXC) puts a function in at each place that calls it, before it finds out which of them never runs, and that is most of the time it
// takes.
fn sun_meets_again(index: u32, place: vec3<f32>, normal: vec3<f32>, tent: i32) -> f32 {
    return 1.0;
}
