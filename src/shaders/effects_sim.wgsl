// One step of an effect's particles (docs/EFFECTS.md -> "How it runs"): born,
// pushed about, stopped by what they hit, gone at the end of their life.
// `effects/sim.zig` line for line, but for two things only this side has: it
// steps 64 places at once, and it collides with what the camera sees
// (`collide: screen`) by the depth the opaque pass left.
//
// A dispatch runs one generation: an emitter whose particles come from
// another's runs after it, and finds in the parents' flags what happened to
// them in this very step. `effects_common.wgsl` is in front.

struct Step {
    // Where the effect is at the end of the step; how much larger it plays.
    place: vec4<f32>,
    // Where it was at the start; the effect's time at the end.
    before: vec4<f32>,
    turned: vec4<f32>,
    // Its velocity; seconds in this step.
    velocity: vec4<f32>,
    // Where its target is; the height of its ground.
    goal: vec4<f32>,
    // First particle born, how many, 0, 0.
    birth: vec4<u32>,
    // The weather's wind there, in metres a second of its own time.
    wind: vec4<f32>,
};

struct SurfacePoint {
    position: vec3<f32>,
    // Metres to the next such place.
    apart: f32,
    normal: vec3<f32>,
    pad: f32,
};

// 64 places of one emitter: the emitter, its record for step 0 of this
// dispatch's run, which 64 of its places.
struct Block {
    emitter: u32,
    first_step: u32,
    number: u32,
    pad: u32,
};

struct View {
    view_proj: mat4x4<f32>,
    inverse: mat4x4<f32>,
    // The camera; 1 when the depth can be asked.
    eye: vec4<f32>,
    forward: vec4<f32>,
    // Width and height of the depth, in pixels.
    size: vec4<f32>,
};

// The blocks this dispatch runs, and which of their steps.
struct Run {
    first_block: u32,
    nth_step: u32,
    pad: vec2<u32>,
};

@group(0) @binding(0) var<storage, read_write> particles: array<Particle>;
@group(0) @binding(1) var<storage, read> emitters: array<Emitter>;
@group(0) @binding(2) var<storage, read> steps: array<Step>;
@group(0) @binding(3) var<storage, read> blocks: array<Block>;
@group(0) @binding(4) var<storage, read> tables: array<vec4<f32>>;
@group(0) @binding(5) var<storage, read> points: array<SurfacePoint>;
@group(0) @binding(6) var<uniform> view: View;
@group(0) @binding(7) var depth_map: texture_depth_2d;
@group(0) @binding(8) var<uniform> run: Run;

const LEAST_IMPACT: f32 = 0.6;

fn table_at(which: u32, row: u32, along: f32) -> vec4<f32> {
    let place = clamp(along, 0.0, 1.0) * 31.0;
    let low = min(u32(place), 30u);
    let start = (emitters[which].refer.x + row) * 32u + low;
    let first = tables[start];
    return first + (tables[start + 1u] - first) * (place - f32(low));
}

// ─── Birth ──────────────────────────────────────────────────────────────────

struct Start {
    place: vec3<f32>,
    away: vec3<f32>,
    tilt: f32,
    around: f32,
};

fn start_of(which: u32, serial: u32) -> Start {
    let seed = emitters[which].places.z;
    let kind = emitters[which].kinds.x;
    let shape = emitters[which].shape;
    let extent = emitters[which].extent.xyz;
    let first = roll(seed, serial, ROLL_PLACE_A);
    let second = roll(seed, serial, ROLL_PLACE_B);
    let third = roll(seed, serial, ROLL_PLACE_C);
    let radius = shape.x;
    let inner = shape.y;
    let forward = emitters[which].direction.xyz;
    let cone = roll(seed, serial, ROLL_CONE);
    let around = roll(seed, serial, ROLL_AROUND) * TAU;
    let tilt = acos(clamp(1.0 - cone * (1.0 - cos(shape.w)), -1.0, 1.0));
    let height = 1.0 - 2.0 * first;
    let flat_reach = sqrt(max(1.0 - height * height, 0.0));
    let every = vec3<f32>(flat_reach * cos(second * TAU), height, flat_reach * sin(second * TAU));
    switch (kind) {
        case 1u: { // line
            return Start(extent * first, every, tilt, around);
        }
        case 2u, 3u, 7u: { // disc, ring, cone
            let across = frame_of(forward);
            let angle = first * shape.z;
            let out = across[0] * cos(angle) + across[1] * sin(angle);
            let share = select(sqrt(inner * inner + (1.0 - inner * inner) * second), 1.0 - inner * second, kind == 3u);
            if (kind == 7u) {
                return Start(out * radius * share, out, shape.w * share, angle);
            }
            return Start(out * radius * share, out, tilt, around);
        }
        case 4u: { // sphere
            let hole = inner * inner * inner;
            return Start(every * radius * pow(hole + (1.0 - hole) * third, 1.0 / 3.0), every, tilt, around);
        }
        case 5u: { // shell
            return Start(every * radius, every, tilt, around);
        }
        case 6u: { // box
            let place = (vec3<f32>(first, second, third) - 0.5) * extent;
            let reach = length(place);
            var away = every;
            if (reach > 1e-5) {
                away = place / reach;
            }
            return Start(place, away, tilt, around);
        }
        case 8u: { // mesh
            let count = emitters[which].contact.z;
            if (count < 1.0) {
                return Start(vec3<f32>(0.0), every, tilt, around);
            }
            let point = points[emitters[which].kinds.w + min(u32(first * count), u32(count) - 1u)];
            // Anywhere on the skin between this place and the next.
            let across = frame_of(point.normal);
            let angle = second * 6.283185307;
            let off = (across[0] * cos(angle) + across[1] * sin(angle)) * (0.5 * point.apart * sqrt(third));
            // A skin that is stretched one way leans the other way.
            let thin = 1.0 / select(vec3<f32>(1e-6), extent, abs(extent) > vec3<f32>(1e-6));
            let away = point.normal * thin;
            let reach = length(away);
            return Start((point.position + off) * extent, select(point.normal, away / max(reach, 1e-12), reach > 1e-9), tilt, around);
        }
        default: {
            return Start(vec3<f32>(0.0), every, tilt, around);
        }
    }
}

fn give_birth(which: u32, now: u32, serial: u32, share: f32, is_child: bool, above: Particle) -> Particle {
    let seed = emitters[which].places.z;
    let scale = steps[now].place.w;
    let turned = steps[now].turned;
    let start = start_of(which, serial);
    let forward = emitters[which].direction.xyz;
    let across = frame_of(forward);
    let lean = across[0] * cos(start.around) + across[1] * sin(start.around);
    let aimed = forward * cos(start.tilt) + lean * sin(start.tilt);
    let outward = emitters[which].offset.w;
    var way = aimed * (1.0 - outward) + start.away * outward;
    let reach = length(way);
    way = select(forward, way / max(reach, 1e-9), reach > 1e-5);
    let speed_life = emitters[which].speed_life;
    let size_turn = emitters[which].size_turn;
    let motion = emitters[which].motion;
    let inherit = emitters[which].direction.w;
    let speed = (speed_life.x + (speed_life.y - speed_life.x) * roll(seed, serial, ROLL_SPEED)) * scale;
    var place = (emitters[which].offset.xyz + start.place) * scale;
    var velocity = way * speed;
    if ((emitters[which].places.w & FLAG_EFFECT_SPACE) == 0u) {
        velocity = turned_by(turned, velocity);
        if (is_child) {
            place = above.position + turned_by(turned, place);
            velocity = velocity + above.velocity * inherit;
        } else {
            let from_there = steps[now].before.xyz;
            place = from_there + (steps[now].place.xyz - from_there) * share + turned_by(turned, place);
            velocity = velocity + steps[now].velocity.xyz * inherit;
        }
    } else if (is_child) {
        place = place + above.position;
        velocity = velocity + above.velocity * inherit;
    }
    let since = steps[now].velocity.w * (1.0 - share);
    var fresh_one: Particle;
    fresh_one.position = place + velocity * since;
    fresh_one.age = since;
    fresh_one.velocity = velocity;
    fresh_one.life = max(speed_life.z + (speed_life.w - speed_life.z) * roll(seed, serial, ROLL_LIFE), 0.001);
    fresh_one.size = (size_turn.x + (size_turn.y - size_turn.x) * roll(seed, serial, ROLL_SIZE)) * scale;
    fresh_one.turn = size_turn.z + (size_turn.w - size_turn.z) * roll(seed, serial, ROLL_TURN);
    fresh_one.spin = motion.x + (motion.y - motion.x) * roll(seed, serial, ROLL_SPIN);
    fresh_one.own = roll(seed, serial, ROLL_OWN);
    fresh_one.emitter = which;
    fresh_one.serial = serial;
    fresh_one.flags = BORN;
    fresh_one.travelled = length(velocity) * since;
    return fresh_one;
}

// ─── Forces ─────────────────────────────────────────────────────────────────

struct Pushed {
    velocity: vec3<f32>,
    // Radians a second its way bends by: about each vortex's axis, in all.
    turning: vec3<f32>,
    taken: bool,
};

fn push(which: u32, now: u32, place: vec3<f32>, start: vec3<f32>, along: f32, seconds: f32) -> Pushed {
    let scale = steps[now].place.w;
    let turned = steps[now].turned;
    let time = steps[now].before.w;
    let effect_space = (emitters[which].places.w & FLAG_EFFECT_SPACE) != 0u;
    var velocity = start;
    var taken = false;
    var down = vec3<f32>(0.0, -emitters[which].motion.z * scale, 0.0);
    if (effect_space) {
        down = turned_back(turned, down);
    }
    velocity = velocity + down * seconds;
    // How it turns, for each metre a second along x, y and z: known for good
    // only when every force has had its say about how fast it goes.
    var turns = mat3x3<f32>(vec3<f32>(0.0), vec3<f32>(0.0), vec3<f32>(0.0));
    let count = min(emitters[which].refer.y, 6u);
    if (count > 0u) {
        let near = table_at(which, ROW_FORCES, along);
        let more_strengths = table_at(which, ROW_FORCES_MORE, along);
        for (var index = 0u; index < count; index = index + 1u) {
            let over_life = select(near[index & 3u], more_strengths[index & 3u], index >= 4u);
            let kind = emitters[which].forces[index].kind;
            let amount = emitters[which].forces[index].amount;
            let at = emitters[which].forces[index].at;
            let axis_speed = emitters[which].forces[index].axis;
            let more = emitters[which].forces[index].more;
            let strength = amount.x * over_life;
            let grip = 1.0 - exp(-amount.y * seconds);
            var middle = at.xyz * scale;
            var axis = axis_speed.xyz;
            if (!effect_space) {
                middle = steps[now].place.xyz + turned_by(turned, middle);
                axis = turned_by(turned, axis);
            }
            if (kind.z == 1u) {
                middle = steps[now].goal.xyz;
                if (effect_space) {
                    middle = turned_back(turned, middle - steps[now].place.xyz);
                }
            }
            let from_middle = place - middle;
            let reach = amount.z * scale;
            let off_by = length(from_middle);
            var fade = 1.0;
            if (reach > 0.0) {
                fade = clamp(1.0 - off_by / reach, 0.0, 1.0);
            }
            switch (kind.x) {
                case 0u: { // push
                    velocity = velocity + axis * (strength * scale * seconds * fade);
                }
                case 1u: { // wind
                    let wave = sin(time * 1.7 + place.x * 0.35 + place.z * 0.2) * sin(time * 0.63 + place.z * 0.27);
                    let blow = 1.0 - more.z * (0.5 - 0.5 * wave);
                    velocity = velocity + (axis * (strength * blow * scale) - velocity) * (grip * fade);
                }
                case 2u: { // vortex
                    let out = from_middle - axis * dot(from_middle, axis);
                    let off_axis = length(out);
                    if (off_axis > 1e-4) {
                        let outward = out / off_axis;
                        let round = cross(axis, outward);
                        let air = round * (strength * scale) - outward * (more.x * over_life * scale) + axis * (more.y * over_life * scale);
                        var turned_fade = 1.0;
                        if (reach > 0.0) {
                            turned_fade = clamp(1.0 - off_axis / reach, 0.0, 1.0);
                        }
                        velocity = velocity + (air - velocity) * (grip * turned_fade);
                        // As many radians as it goes round in metres, over
                        // the circle's radius.
                        let share = round / off_axis * turned_fade;
                        turns = turns + mat3x3<f32>(axis * share.x, axis * share.y, axis * share.z);
                    }
                }
                case 3u: { // noise
                    let width = max(at.w * scale, 1e-4);
                    let air = curl(place / width, time * axis_speed.w, emitters[which].places.z + index, kind.y);
                    velocity = velocity + air * (strength * scale * seconds);
                }
                default: { // pull
                    if (off_by > 1e-4) {
                        velocity = velocity - from_middle * (strength * scale * seconds * fade / off_by);
                    }
                    if (amount.w > 0.0 && off_by < amount.w * scale) {
                        taken = true;
                    }
                }
            }
        }
    }
    // The weather's wind takes it along till it is as fast that way.
    let drift = emitters[which].contact.w;
    let windy = length(steps[now].wind.xyz);
    if (drift > 0.0 && windy > 0.0) {
        let air = steps[now].wind.xyz / windy;
        velocity = velocity + air * (max(windy - dot(velocity, air), 0.0) * (1.0 - exp(-drift * seconds)));
    }
    velocity = velocity * exp(-emitters[which].motion.w * seconds);
    return Pushed(velocity, turns * velocity, taken);
}

struct Gone {
    way: vec3<f32>,
    velocity: vec3<f32>,
};

// The way a particle goes while its velocity turns: an arc, exact for a step
// of any length, so what goes round comes out on its own circle.
fn go_round(velocity: vec3<f32>, turning: vec3<f32>, seconds: f32) -> Gone {
    let rate = length(turning);
    let angle = rate * seconds;
    if (angle < 1e-5) {
        return Gone(velocity * seconds, velocity);
    }
    let about = turning / rate;
    let across = cross(about, velocity);
    let twice = cross(about, across);
    // Whole turns taken off: the sine of a large angle is worth little here.
    let half_angle = 0.5 * (angle - TAU * round(angle / TAU));
    let sine = 2.0 * sin(half_angle) * cos(half_angle);
    let versine = 2.0 * sin(half_angle) * sin(half_angle);
    return Gone(
        (velocity + across * (versine / angle) + twice * (1.0 - sine / angle)) * seconds,
        velocity + across * sine + twice * versine,
    );
}

// ─── What they run into ─────────────────────────────────────────────────────

struct Met {
    hit: bool,
    place: vec3<f32>,
    normal: vec3<f32>,
};

// Where in the world the screen's pixel lies.
fn seen_at(pixel: vec2<i32>) -> vec3<f32> {
    let size = view.size.xy;
    let held = clamp(pixel, vec2<i32>(0), vec2<i32>(size) - 1);
    let depth = textureLoad(depth_map, held, 0);
    let flat_place = (vec2<f32>(held) + 0.5) / size;
    let world = view.inverse * vec4<f32>(flat_place.x * 2.0 - 1.0, 1.0 - flat_place.y * 2.0, depth, 1.0);
    return world.xyz / world.w;
}

// The nearer of the slopes on the two sides of a pixel: across an edge the
// other one leads to another thing.
fn slope_of(middle: vec3<f32>, one: vec3<f32>, other: vec3<f32>) -> vec3<f32> {
    let ahead = one - middle;
    let back = middle - other;
    return select(back, ahead, abs(dot(ahead, view.forward.xyz)) < abs(dot(back, view.forward.xyz)));
}

// What the camera sees where the particle has come to. A particle further
// behind it than it can have flown in this step is on the far side of a thing,
// not in it, and is let by.
fn met_screen(before: vec3<f32>, place: vec3<f32>) -> Met {
    let none = Met(false, place, vec3<f32>(0.0));
    if (view.eye.w < 0.5) {
        return none;
    }
    let clip = view.view_proj * vec4<f32>(place, 1.0);
    if (clip.w <= 0.0) {
        return none;
    }
    let there = clip.xyz / clip.w;
    if (abs(there.x) >= 1.0 || abs(there.y) >= 1.0 || there.z <= 0.0 || there.z >= 1.0) {
        return none;
    }
    let pixel = vec2<i32>(vec2<f32>(there.x * 0.5 + 0.5, 0.5 - there.y * 0.5) * view.size.xy);
    if (textureLoad(depth_map, pixel, 0) >= 1.0) {
        return none;
    }
    let seen = seen_at(pixel);
    let behind = dot(place - seen, view.forward.xyz);
    if (behind < 0.0 || behind > 0.25 + 2.0 * length(place - before)) {
        return none;
    }
    let across = slope_of(seen, seen_at(pixel + vec2<i32>(1, 0)), seen_at(pixel - vec2<i32>(1, 0)));
    let down = slope_of(seen, seen_at(pixel + vec2<i32>(0, 1)), seen_at(pixel - vec2<i32>(0, 1)));
    var normal = cross(across, down);
    let reach = length(normal);
    if (reach < 1e-12) {
        return none;
    }
    normal = normal / reach;
    let flat = all(vec3<f32>(view.view_proj[0].w, view.view_proj[1].w, view.view_proj[2].w) == vec3<f32>(0.0));
    if (dot(normal, select(view.eye.xyz - seen, -view.forward.xyz, flat)) < 0.0) {
        normal = -normal;
    }
    return Met(true, place - normal * min(dot(place - seen, normal), 0.0), normal);
}

fn met_ground(before: vec3<f32>, place: vec3<f32>, velocity: vec3<f32>, height: f32) -> Met {
    if (place.y > height || velocity.y >= 0.0) {
        return Met(false, place, vec3<f32>(0.0));
    }
    let fall = before.y - place.y;
    var share = 0.0;
    if (fall > 1e-6) {
        share = clamp((before.y - height) / fall, 0.0, 1.0);
    }
    return Met(true, before + (place - before) * share, vec3<f32>(0.0, 1.0, 0.0));
}

// ─── A life ─────────────────────────────────────────────────────────────────

fn live(which: u32, now: u32, old: Particle) -> Particle {
    var one = old;
    let seconds = steps[now].velocity.w;
    one.age = one.age + seconds;
    if ((one.flags & STUCK) == 0u) {
        let before = one.position;
        let along = clamp(one.age / one.life, 0.0, 1.0);
        let pushed = push(which, now, before, one.velocity, along, seconds);
        if (pushed.taken) {
            one.age = one.life;
        }
        let gone = go_round(pushed.velocity, pushed.turning, seconds);
        var velocity = gone.velocity;
        var place = before + gone.way;
        one.turn = one.turn + one.spin * seconds;
        let kind = emitters[which].kinds.y;
        if (kind != 0u && (emitters[which].places.w & FLAG_EFFECT_SPACE) == 0u) {
            var met = Met(false, place, vec3<f32>(0.0));
            if (kind == 3u) {
                met = met_screen(before, place);
            }
            if (!met.hit) {
                // Where the camera sees nothing, the ground stands in for it.
                met = met_ground(before, place, velocity, steps[now].goal.w);
            }
            let into = -dot(velocity, met.normal);
            if (met.hit && into >= 0.0) {
                place = met.place + met.normal * 0.002;
                if (into > LEAST_IMPACT) {
                    let hits = (one.flags >> HITS_SHIFT) & 255u;
                    one.flags = (one.flags & ~(255u << HITS_SHIFT)) | (min(hits + 1u, 255u) << HITS_SHIFT) | HIT;
                }
                switch (emitters[which].kinds.z) {
                    case 0u: { // bounce
                        let along_it = velocity + met.normal * into;
                        var back = 0.0;
                        if (into > LEAST_IMPACT) {
                            back = emitters[which].contact.x * into;
                        }
                        velocity = along_it * emitters[which].contact.y + met.normal * max(back, 0.0);
                    }
                    case 1u: { // stick
                        velocity = vec3<f32>(0.0);
                        one.flags = one.flags | STUCK;
                    }
                    default: { // die
                        one.age = one.life;
                    }
                }
            }
        }
        one.travelled = one.travelled + length(place - before);
        one.position = place;
        one.velocity = velocity;
    }
    if (one.age >= one.life) {
        one.life = 0.0;
        one.flags = one.flags | DIED;
    }
    return one;
}

struct Due {
    born: bool,
    serial: u32,
    share: f32,
};

// Which particle of a child is born in place `index` this step.
fn child_due(which: u32, now: u32, index: u32, above: Particle) -> Due {
    let none = Due(false, 0u, 0.0);
    let each = emitters[which].parent.z;
    let own = index % each;
    switch (emitters[which].parent.w) {
        case 0u: { // birth
            if ((above.flags & BORN) == 0u) {
                return none;
            }
        }
        case 1u: { // death
            if ((above.flags & DIED) == 0u) {
                return none;
            }
        }
        case 2u: { // hit
            if ((above.flags & HIT) == 0u) {
                return none;
            }
            let hits = (above.flags >> HITS_SHIFT) & 255u;
            let share = each / 3u;
            if (share == 0u || own / share != hits % 3u) {
                return none;
            }
            return Due(true, above.serial * 65599u + hits * 1021u + own, 1.0);
        }
        default: { // alive
            let dead = (above.flags & DIED) != 0u;
            if (above.life <= 0.0 && !dead) {
                return none;
            }
            let rate = emitters[which].extent.w;
            let seconds = steps[now].velocity.w;
            let fresh = (above.flags & BORN) != 0u;
            let last_number = u32(floor(max(above.age - seconds, 0.0) * rate));
            let first = select(last_number, 0u, fresh);
            let until_number = u32(floor(above.age * rate));
            if (until_number < own) {
                return none;
            }
            let number = until_number - (until_number - own) % each;
            if (number <= first && !(first == 0u && number == 0u && fresh)) {
                return none;
            }
            var due = 0.0;
            if (rate > 0.0) {
                due = f32(number) / rate;
            }
            return Due(true, above.serial * 65599u + number, clamp(1.0 - (above.age - due) / seconds, 0.0, 1.0));
        }
    }
    return Due(true, above.serial * 65599u + own, 1.0);
}

// Whether the ring's place `index` is one of those born this step, and which.
fn ring_due(which: u32, now: u32, index: u32) -> Due {
    let places = emitters[which].places.y;
    let birth = steps[now].birth;
    let count = min(birth.y, places);
    if (count == 0u) {
        return Due(false, 0u, 0.0);
    }
    let first = birth.x + (birth.y - count);
    let offset = (index + places - first % places) % places;
    if (offset >= count) {
        return Due(false, 0u, 0.0);
    }
    return Due(true, first + offset, (f32(offset) + 0.5) / f32(count));
}

@compute @workgroup_size(64)
fn cs_step(@builtin(workgroup_id) group: vec3<u32>, @builtin(local_invocation_index) local: u32) {
    let block = blocks[run.first_block + group.x];
    let which = block.emitter;
    let now = block.first_step + run.nth_step;
    let index = block.number * 64u + local;
    if (index >= emitters[which].places.y) {
        return;
    }
    let slot = emitters[which].places.x + index;
    let old = particles[slot];
    var due = Due(false, 0u, 0.0);
    var above: Particle;
    let each = emitters[which].parent.z;
    if (each > 0u) {
        let place = index / each;
        if (place < emitters[which].parent.y) {
            above = particles[emitters[which].parent.x + place];
            due = child_due(which, now, index, above);
        }
    } else {
        due = ring_due(which, now, index);
    }
    if (due.born) {
        particles[slot] = give_birth(which, now, due.serial, due.share, each > 0u, above);
        return;
    }
    if (old.life > 0.0) {
        var held = old;
        held.flags = held.flags & ~EVENTS;
        particles[slot] = live(which, now, held);
        return;
    }
    // An empty place is written only to take back what it said last.
    if ((old.flags & EVENTS) != 0u) {
        particles[slot].flags = old.flags & ~EVENTS;
    }
}

// Every place of the blocks empty: a run that starts again.
@compute @workgroup_size(64)
fn cs_empty(@builtin(workgroup_id) group: vec3<u32>, @builtin(local_invocation_index) local: u32) {
    let block = blocks[run.first_block + group.x];
    let index = block.number * 64u + local;
    if (index >= emitters[block.emitter].places.y) {
        return;
    }
    let slot = emitters[block.emitter].places.x + index;
    particles[slot].life = 0.0;
    particles[slot].flags = 0u;
}
