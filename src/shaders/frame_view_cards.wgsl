// The views' fragment stages for the card a crowd's far unit is drawn on
// (`frame_views.wgsl`, which stands before this one, behind the crowd's own
// stages): only the pixels its picture covers are the unit.

fn view_card_hole(in: ImpostorOut) -> bool {
    return impostor_cells(in).blended.a < 0.5;
}

@fragment
fn fs_card_number(in: ImpostorOut) -> @location(0) vec4<f32> {
    if (view_card_hole(in)) {
        discard;
    }
    return vec4<f32>(1.0, 1.0, 0.0, 1.0);
}

@fragment
fn fs_card_lights(in: ImpostorOut) -> @location(0) vec4<f32> {
    if (view_card_hole(in)) {
        discard;
    }
    return vec4<f32>(view_lights_at(in.world_position), 1.0, 0.0, 1.0);
}

@fragment
fn fs_card_solid(in: ImpostorOut) -> @location(0) vec4<f32> {
    if (view_card_hole(in)) {
        discard;
    }
    return vec4<f32>(1.0, 0.0, 0.0, 1.0);
}

@fragment
fn fs_card_holes(in: ImpostorOut) -> @location(0) vec4<f32> {
    if (!view_card_hole(in)) {
        discard;
    }
    return vec4<f32>(1.0, 0.0, 0.0, 1.0);
}
