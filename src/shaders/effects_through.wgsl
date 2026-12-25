// What smoke that lies in the picture already leaves of a thing behind it or
// within it (docs/EFFECTS.md -> "Lit smoke"): what is drawn after the smoke
// is not hidden by the order they are drawn in. `effects_common.wgsl`,
// `effects_bell.wgsl` and a `look` are in front.

// How thick `cloud` is between `place` and the eye.
fn thick_before(cloud: Cloud, place: vec3<f32>) -> f32 {
    let perspective = look.eye.w > 0.5;
    let to_eye = look.eye.xyz - place;
    let off_by = select(1e4, length(to_eye), perspective);
    let way = select(-look.forward.xyz, to_eye / max(off_by, 1e-4), perspective);
    return thickness(cloud, place - cloud.middle.xyz, way, off_by);
}
