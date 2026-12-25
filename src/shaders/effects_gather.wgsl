// What an effect's particles look like now (docs/EFFECTS.md -> "How it
// runs"): one record a particle that can be seen, and one number that says how
// far off it is and which it is. `effects_common.wgsl` and `effects_rows.wgsl`
// are in front.
//
// A particle keeps its record at its own place, seen or not; only the numbers
// are packed and sorted. So nothing here depends on which core was first, and
// two frames of a still picture are the same frame.

struct Block {
    show: u32,
    number: u32,
};

@group(0) @binding(0) var<storage, read> particles: array<Particle>;
@group(0) @binding(1) var<storage, read> emitters: array<Emitter>;
@group(0) @binding(2) var<storage, read> tables: array<vec4<f32>>;
@group(0) @binding(3) var<storage, read> shows: array<Show>;
@group(0) @binding(4) var<storage, read> blocks: array<Block>;
@group(0) @binding(5) var<storage, read_write> drawn: array<Drawn>;
@group(0) @binding(6) var<storage, read_write> entries: array<u32>;
@group(0) @binding(7) var<uniform> look: Look;


// How far off, from 0 (as far as can be seen) to 16383: finer the nearer.
fn nearness(depth: f32) -> u32 {
    let near = look.reach.z;
    let far = look.reach.w;
    let share = log2(max(depth, near) / near) / log2(far / near);
    return min(16383u - min(u32(clamp(share, 0.0, 1.0) * 16383.0), 16383u), 16382u);
}

fn frame_at(which: u32, one: Particle, age: f32, along: f32) -> f32 {
    let sheet = emitters[which].sheet;
    let flags = emitters[which].places.w;
    if (sheet.w <= 1.0) {
        return 0.0;
    }
    if ((flags & FLAG_SHEET_RANDOM) != 0u) {
        return min(floor(one.own * sheet.w), sheet.w - 1.0);
    }
    var frame = along * (sheet.w - 1.0);
    if ((flags & FLAG_SHEET_LOOP) != 0u) {
        frame = age * sheet.z + one.own * sheet.w;
        frame = frame - floor(frame / sheet.w) * sheet.w;
    }
    if ((flags & FLAG_SHEET_BLEND) == 0u) {
        frame = floor(frame);
    }
    return frame;
}

@compute @workgroup_size(64)
fn cs_gather(@builtin(workgroup_id) group: vec3<u32>, @builtin(local_invocation_index) local: u32) {
    let entry = group.x * 64u + local;
    entries[entry] = NOTHING;
    let show = shows[blocks[group.x].show];
    let which = show.ids.x;
    let index = blocks[group.x].number * 64u + local;
    if (index >= emitters[which].places.y) {
        return;
    }
    let slot = emitters[which].places.x + index;
    let flags = emitters[which].places.w;
    let bends = (flags & FLAG_DISTORT) != 0u;
    if (bends) {
        // These are drawn by their places, whoever is alive.
        drawn[slot].color = vec4<f32>(0.0);
    }
    let one = particles[slot];
    let lag = show.more.x;
    let age = one.age - lag;
    if (one.life <= 0.0 || age < 0.0) {
        return;
    }
    var left = show.more.w;
    if (show.more.y < 1.0) {
        // Fewer of them are drawn. The next ones to go are faint already, so
        // none is gone from one picture to the next.
        let beyond = roll(emitters[which].places.z, one.serial, ROLL_KEEP) / show.more.y;
        if (beyond >= 1.0) {
            return;
        }
        left = left * min((1.0 - beyond) * 6.0, 1.0);
    }
    let along = clamp(age / one.life, 0.0, 1.0);
    let looks = looks_at(which, along, one.velocity, show.place.w);
    let scales = looks.scale;
    var color = looks.color;
    // Each of fewer stands for more of the smoke, which hides what is behind
    // it the more the thicker it is but never all; light only adds up.
    let denser = bitcast<f32>(show.ids.z);
    if ((flags & FLAG_ADDITIVE) != 0u) {
        color.a = color.a * denser;
    } else if (color.a < 1.0) {
        color.a = 1.0 - pow(1.0 - max(color.a, 0.0), denser);
    }
    color.a = color.a * left;
    let across = one.size * scales.x * show.more.z;
    if (across <= 0.0 || color.a <= 0.0) {
        return;
    }
    var place = one.position - one.velocity * lag;
    var velocity = one.velocity;
    if ((flags & FLAG_EFFECT_SPACE) != 0u) {
        place = show.place.xyz + turned_by(show.turned, place);
        velocity = turned_by(show.turned, velocity);
    }

    // ── Its two sides ───────────────────────────────────────────────────────
    let stretch = emitters[which].look.z;
    let speed = length(velocity);
    var width = across * emitters[which].look.y;
    var height = across;
    var side = look.right.xyz;
    var rise = look.up.xyz;
    var turn = one.turn - one.spin * lag;
    let to_eye = select(-look.forward.xyz, look.eye.xyz - place, look.eye.w > 0.5);
    if (stretch > 0.0 && speed > 1e-4) {
        let way = velocity / speed;
        let flat_side = cross(way, to_eye);
        let flat_reach = length(flat_side);
        side = select(look.right.xyz, flat_side / max(flat_reach, 1e-9), flat_reach > 1e-5);
        rise = way;
        let longer = speed * stretch;
        height = height + longer;
        // What it is stays at its head; the rest trails behind.
        place = place - way * (0.5 * longer);
        turn = 0.0;
    } else if ((flags & FLAG_FACE_UP) != 0u) {
        side = turned_by(show.turned, vec3<f32>(1.0, 0.0, 0.0));
        rise = turned_by(show.turned, vec3<f32>(0.0, 0.0, -1.0));
    } else if ((flags & FLAG_FACE_FRONT) != 0u) {
        side = turned_by(show.turned, vec3<f32>(1.0, 0.0, 0.0));
        rise = turned_by(show.turned, vec3<f32>(0.0, 1.0, 0.0));
    } else if ((flags & FLAG_FACE_OUT) != 0u) {
        let away = place - (show.place.xyz + turned_by(show.turned, emitters[which].offset.xyz * show.place.w));
        let reach = length(away);
        if (reach > 1e-5) {
            let frame = frame_of(away / reach);
            side = frame[0];
            rise = frame[1];
        }
    }
    if (turn != 0.0) {
        let first = side * cos(turn) + rise * sin(turn);
        rise = rise * cos(turn) - side * sin(turn);
        side = first;
    }

    // What keeps its place leans in the wind: it is slanted, whichever way its
    // picture is turned, and its foot stays where it is.
    var slant = 0.0;
    if (stretch <= 0.0 && any(show.lean.xyz != vec3<f32>(0.0))) {
        slant = length(show.lean.xyz);
        side = side + show.lean.xyz * dot(side, look.up.xyz);
        rise = rise + show.lean.xyz * dot(rise, look.up.xyz);
        place = place + show.lean.xyz * (0.5 * height);
    }

    // ── Whether it is seen ──────────────────────────────────────────────────
    let from_eye = place - look.eye.xyz;
    let depth = dot(from_eye, look.forward.xyz);
    let perspective = look.eye.w > 0.5;
    let spread = select(1.0, max(depth, 0.0), perspective);
    let radius = 0.5 * length(vec2<f32>(width, height)) * (1.0 + slant);
    let slack = radius * (1.0 + select(0.0, max(look.reach.x, look.reach.y), perspective));
    if (depth + radius < look.reach.z || depth - radius > look.reach.w
        || abs(dot(from_eye, look.right.xyz)) > spread * look.reach.x + slack
        || abs(dot(from_eye, look.up.xyz)) > spread * look.reach.y + slack) {
        return;
    }
    // Nothing is thinner than a pixel: it gets fainter instead, or a spark
    // that is far away would come and go.
    let halved = look.up.w > 0.5 && ((show.ids.y >> 16u) & PICTURE_COARSE) != 0u;
    let on_whole = u32(look.written.y) == show.ids.w + 1u && !halved;
    let pixel = max(spread, look.reach.z) * look.right.w * select(1.0, look.written.x, on_whole);
    if (width < pixel) {
        color.a = color.a * (width / pixel);
        width = pixel;
    }
    if (height < pixel) {
        color.a = color.a * (height / pixel);
        height = pixel;
    }
    if (perspective) {
        // A puff the camera flies into opens instead of filling the screen,
        // and so does a drop that falls right before it: a few of its lengths
        // away it would be a bar across the picture.
        let opens = max(0.35 * across, select(0.02, 2.5 * height, stretch > 0.0));
        color.a = color.a * smoothstep(0.0, 1.0, (depth - look.reach.z) / opens);
    }
    if (color.a < 0.002) {
        return;
    }

    // ── What the draw reads ─────────────────────────────────────────────────
    let bright = 1.0 - emitters[which].look.w * one.own;
    let glow = emitters[which].look.x * scales.y;
    let hot = (flags & FLAG_HEAT) != 0u;
    drawn[slot].middle = place;
    let soft = emitters[which].surface.y;
    drawn[slot].soft = soft * select(show.place.w, min(width, height), soft < 0.0);
    drawn[slot].right = side * (0.5 * width);
    drawn[slot].picture = show.ids.y;
    drawn[slot].up = rise * (0.5 * height);
    drawn[slot].frame = frame_at(which, one, age, along);
    drawn[slot].color = vec4<f32>(color.rgb * (bright * select(glow, 1.0, hot)), color.a);
    // Until `effects_light.wgsl` has been by: lit evenly, by nothing.
    drawn[slot].light[0] = vec4<u32>(0x3c003c00u);
    drawn[slot].light[1] = vec4<u32>(0x3c003c00u);
    drawn[slot].light[2] = vec4<u32>(
        0x3c003c00u,
        pack2x16float(vec2<f32>(select(min(glow * bright, 60000.0), emitters[which].surface.w, bends), scales.z)),
        pack2x16float(vec2<f32>(select(0.0, 1.0, (flags & FLAG_ADDITIVE) != 0u), 0.0)),
        which | (show.ids.w << LAYER_SHIFT),
    );
    if (!bends) {
        entries[entry] = (nearness(depth - emitters[which].surface.z) << PLACE_BITS) | slot;
    }
}
