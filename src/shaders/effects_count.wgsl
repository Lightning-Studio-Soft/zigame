// Every pixel of an effect for one (docs/RENDERING.md -> "Views of what a
// picture costs"), behind whatever vertex stage places it: that stage's own
// file stands before this one (`effects_draw.Counting`).

@fragment
fn fs_count() -> @location(0) vec4<f32> {
    return vec4<f32>(1.0, 0.0, 0.0, 1.0);
}
