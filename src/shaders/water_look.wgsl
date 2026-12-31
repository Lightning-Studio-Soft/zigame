// What is seen of a water one sees into, from over it and from in it. After
// `water_surface.wgsl`. A project's own `fn water` may begin with `water_shaded(in)`.

/// The light on a surface of this `color` and `roughness` where the eye meets the
/// water: the sky's, the sun's and every lamp's, in the shadow of what stands there.
fn water_lit(in: Water, color: vec3<f32>, normal: vec3<f32>, roughness: f32) -> Shaded {
    var pixel: VertexOut;
    pixel.clip_position = in.pixel;
    pixel.world_position = in.world_position;
    pixel.world_normal = normal;
    pixel.material = vec4<f32>(color, 1.0);
    pixel.pbr = vec4<f32>(0.0, roughness, 0.0, 0.0);
    pixel.receive_shadows = 1.0;
    pixel.color = vec4<f32>(1.0);
    var maps: Maps;
    maps.base = vec4<f32>(1.0);
    maps.surface = vec3<f32>(1.0);
    maps.occlusion = 1.0;
    maps.tangent_normal = vec3<f32>(0.0, 0.0, 1.0);
    return shade_maps(pixel, maps);
}

/// How far from the camera, or one over that: what changes evenly along a line in the picture.
/// Before an orthographic camera it is the distance itself.
fn water_even(far: f32) -> f32 {
    return select(1.0 / far, far, scene.orthographic != 0u);
}

/// By how many metres too many what the picture shows at `uv` stands before the bent ray:
/// more than 0 and the ray goes behind it, very many where it is out of the water. The ray
/// comes in at `at`, and `ray.xy` is how far from the camera it begins, as `water_even` has it,
/// and how much that changes over the whole way, of which it has gone `share`; `ray.z` is how
/// long that is.
fn water_hides(uv: vec2<f32>, share: f32, at: vec3<f32>, ray: vec3<f32>) -> f32 {
    let place = water_floor(uv).xyz;
    let before = water_even(ray.x + ray.y * share) - dot(place - scene.camera_pos, water_data.forward.xyz);
    return select(before - (0.02 + 0.05 * share * ray.z), 1000.0, place.y >= at.y + 0.01);
}

/// The middle of the pixel at `uv`: its light alone, with nothing of a neighbour's.
fn water_texel(uv: vec2<f32>) -> vec2<f32> {
    return (floor(uv * water_data.size.xy) + 0.5) * water_data.size.zw;
}

/// Whether the picture shows no floor at `uv`, but what stands in the water at `at` or
/// before it; the floor is about `down` metres deep.
fn water_no_floor(uv: vec2<f32>, at: vec3<f32>, view_dir: vec3<f32>, down: f32) -> bool {
    let place = water_floor(uv).xyz;
    return abs(at.y - place.y - 1.05 * down) > 0.25 * down || dot(place - at, view_dir) >= 0.02;
}

/// What share of the way `aside` from `begin` it is to where the picture shows floor: 1
/// where there is none at the end of it either.
fn water_floor_beside(begin: vec2<f32>, aside: vec2<f32>, at: vec3<f32>, view_dir: vec3<f32>, down: f32) -> f32 {
    var free = 1.0;
    if (!water_no_floor(begin + aside, at, view_dir, down)) {
        var hidden = 0.0;
        for (var i: u32 = 0u; i < 6u; i = i + 1u) {
            let middle = 0.5 * (free + hidden);
            if (water_no_floor(begin + aside * middle, at, view_dir, down)) {
                hidden = middle;
            } else {
                free = middle;
            }
        }
    }
    return free;
}

/// How many pixels count as right beside a place: twelve in a picture 720 rows high.
fn water_near() -> f32 {
    return 2.0 + water_data.size.y / 70.0;
}

/// The plane that `place` lies in, which the picture shows at `uv`: .xyz the way it looks, .w how
/// far along that it is. From places a few pixels off to both sides, `left` and `right`, and up,
/// so that what begins there counts with it: a rock is steeper than floor (.y under 0.8), and so
/// is what lies right beside one. What is over `at` looks nowhere.
fn water_floor_plane(uv: vec2<f32>, place: vec3<f32>, at: vec3<f32>, left: ptr<function, vec3<f32>>, right: ptr<function, vec3<f32>>) -> vec4<f32> {
    let pixels = water_near() * water_data.size.zw;
    *left = water_floor(uv - vec2<f32>(pixels.x, 0.0)).xyz;
    *right = water_floor(uv + vec2<f32>(pixels.x, 0.0)).xyz;
    let over = water_floor(uv - vec2<f32>(0.0, pixels.y)).xyz - place;
    let looks = normalize(cross(*right - *left, over));
    return vec4<f32>(looks, dot(looks, place)) * select(1.0, 0.0, place.y >= at.y + 0.01);
}

/// Whether a ray from `at` to `end` stays before the side of what the picture shows at `uv`:
/// before the plane it lies in to the left, or to the right. A round rock turns away behind
/// that: an end in the sun may lie a little behind it.
fn water_passes(uv: vec2<f32>, at: vec3<f32>, end: vec4<f32>) -> bool {
    let pixels = water_near() * water_data.size.zw;
    let place = water_floor(uv).xyz;
    var passes = false;
    for (var side = -1.0; side < 2.0; side = side + 2.0) {
        let look = uv + vec2<f32>(side * pixels.x, 0.0);
        let looks = normalize(cross(water_floor(look).xyz - place, water_floor(look - vec2<f32>(0.0, pixels.y)).xyz - place));
        let before = dot(looks, end.xyz - place) * sign(dot(looks, at - place));
        passes = passes || abs(looks.y) >= 0.8 || before >= -0.15 * max(end.w, 0.0) * distance(at, end.xyz);
    }
    return passes;
}

/// `way`, only shorter the nearer it comes to the picture's edge, which is `room` away: that is
/// never reached.
fn water_way_in(way: vec2<f32>, room: vec2<f32>) -> vec2<f32> {
    let past = way / room;
    return way / sqrt(sqrt(1.0 + past * past * past * past));
}

/// What share of the way `aside` from `begin` the picture has, but for its last few pixels.
fn water_room(begin: vec2<f32>, aside: vec2<f32>) -> f32 {
    let room = select(begin, 1.0 - begin, aside > vec2<f32>(0.0)) - (water_near() + 1.0) * water_data.size.zw;
    let shares = select(vec2<f32>(1.0), room / max(abs(aside), vec2<f32>(1e-5)), abs(aside) > vec2<f32>(1e-4));
    return clamp(min(shares.x, shares.y), 0.0, 1.0);
}

/// From over it.
fn shade_water(in: Water, chop: vec3<f32>, waded: vec4<f32>) -> vec3<f32> {
    let at = in.world_position;
    let footprint = in.footprint;
    let view_dir = -in.ray;

    // The small waves, and the rings of the rain, over the large ones.
    var slope = chop.xy;
    if (env.wet_state.z > 0.0 && footprint < 0.08) {
        // Where it rains: as high as the waves come here, or a trough lay under a roof.
        let crest = at + water_data.over.xyz * (water_data.reach.w - dot(water_data.over, vec4<f32>(at, 1.0)));
        slope = slope + env_rings(at.xz * 2.5) * (0.35 * (1.0 - smoothstep(0.02, 0.08, footprint)) * env_open_sky(crest).x);
    }
    var normal = normalize(in.normal - vec3<f32>(slope.x, 0.0, slope.y) - waded.xyz);
    // No wave shows its back.
    normal = normalize(normal + view_dir * max(0.03 - dot(normal, view_dir), 0.0));
    let rough = water_data.lens.z * water_data.lens.z;
    let roughness = clamp(pow(rough * rough + 2.0 * (chop.z + in.uneven), 0.25), 0.04, 0.6);

    // The floor where the light that comes up through this pixel left it. The
    // picture has it drawn without water, so it is looked for where it is.
    let screen = in.uv;
    let straight = vec4<f32>(in.behind_position, select(0.0, 1.0, in.sky));
    let deepest = 2.0 * water_data.color.w + 1.0;
    let down = clamp(at.y - straight.y, 0.0, deepest);
    let bent = refract(-view_dir, normal, 1.0 / WATER_INDEX);
    let steepness = max(-bent.y, 0.3);
    var reach = down / steepness;
    var place = water_place(at + bent * reach);
    var uv = screen;
    var under = straight;
    var beside = vec4<f32>(0.0);
    // The least has the floor where it would be without the water, only darker.
    if (WATER_DETAIL < 2u && place.z > 0.05) {
        // Where it ends if the floor is as deep there as straight ahead.
        let ends = place.xy;
        let near = water_even(max(dot(at - scene.camera_pos, water_data.forward.xyz), 1e-3));
        var found = water_floor(place.xy).xyz;
        // The ray may not be at the floor there yet, before the side of a rock: it goes on, a
        // little farther than that place is deep, so that the floor is on its way.
        for (var i: u32 = 0u; i < 3u; i = i + 1u) {
            let deeper = min(max(1.5 * (at.y - found.y) / steepness - 0.5 * reach, 1.6 * reach + 0.1), deepest / steepness);
            let next = water_place(at + bent * deeper);
            if (next.z <= 0.05 || dot(found - scene.camera_pos, water_data.forward.xyz) < place.z + 0.02 + 0.05 * reach) {
                break;
            }
            reach = deeper;
            place = next;
            found = water_floor(place.xy).xyz;
        }
        let ray = vec3<f32>(near, water_even(place.z) - near, reach);
        // Something may stand before the bent ray there, or so near that its light runs
        // in: then it is the last place on the way that is free of it. With the straight
        // one instead, a box behind the rim of a pool is seen twice. At its end that is asked
        // to both sides, or the edge of what stands beside it runs in.
        var shift = place.xy - screen;
        let room = max(select(screen, 1.0 - screen, shift > vec2<f32>(0.0)), vec2<f32>(1e-4));
        let inside = min(1.0 / max(max(abs(shift.x) / room.x, abs(shift.y) / room.y), 1e-4), 1.0);
        let pixels = max(length(shift / in.pixel_size) * inside, 1.0);
        let whole = inside * (1.0 + 1.5 / pixels);
        let across = vec2<f32>(-shift.y * in.pixel_size.x / in.pixel_size.y, shift.x * in.pixel_size.y / in.pixel_size.x) * (1.5 * inside / pixels);
        var free = 0.0;
        var hidden = 0.0;
        var last = dot(at - straight.xyz, water_data.forward.xyz);
        var before = last;
        for (var i: u32 = 1u; i <= 6u; i = i + 1u) {
            hidden = f32(i) / 6.0;
            let look = screen + shift * (whole * hidden);
            let apart = select(vec2<f32>(0.0), across, i == 6u);
            before = water_hides(look + apart, whole * hidden, at, ray);
            if (i == 6u) {
                before = max(before, water_hides(look - apart, whole * hidden, at, ray));
            }
            if (before > 0.0) {
                break;
            }
            free = hidden;
            last = before;
        }
        // On a floor it comes down where the rule of three says. One look a pixel farther on
        // tells whether it does and nothing else begins there; it is off by what a floor
        // comes nearer in a pixel. Everywhere else the way there is halved.
        var share = inside;
        var leaves = false;
        var alone = free < hidden;
        if (alone) {
            let guess = whole * mix(free, hidden, clamp(last / min(last - before, -1e-4), 0.0, 1.0));
            let ahead = guess + inside / pixels;
            let nearer = min(dot(straight.xyz - at, water_data.forward.xyz), 6.0 * reach) / pixels;
            let off = abs(water_hides(screen + shift * ahead, ahead, at, ray));
            // Seen flat a pixel of the floor is metres long, and a rock would pass for it: what is
            // there must also be as deep as the ray.
            let begins = water_even(ray.x);
            let gone = (water_even(ray.x + ray.y * guess) - begins) / max(place.z - begins, 1e-4) * reach;
            let higher = abs(at.y - gone * steepness - water_floor(screen + shift * guess).y);
            alone = before > 0.7 * reach + 0.02 || off > 0.01 + 0.02 * guess * reach + nearer || higher > 0.02 + 0.05 * gone;
            if (alone) {
                for (var i: u32 = 0u; i < 5u; i = i + 1u) {
                    let middle = 0.5 * (free + hidden);
                    if (water_hides(screen + shift * (whole * middle), whole * middle, at, ray) > 0.0) {
                        hidden = middle;
                    } else {
                        free = middle;
                    }
                }
            }
            share = select(guess, whole * free, alone);
        } else if (inside < 1.0) {
            // It leaves the picture: towards where the floor at the edge would end it.
            let end = water_place(at + bent * (max(at.y - found.y, 0.0) / steepness));
            if (end.z > 0.05) {
                shift = end.xy - screen;
                share = 1.0;
                leaves = true;
            }
        }
        // There is no picture past its edge: the nearer to that, the shorter the way
        // there, so it is never reached and nothing is seen twice.
        let past = shift * share / room;
        let shorter = 1.0 / sqrt(sqrt(1.0 + past * past * past * past));
        uv = screen + shift * share * shorter;
        if (alone) {
            // Beside an outline only a pixel that was looked at is sure to be free of what
            // stands there, and only its very middle has nothing of the next one in it.
            if (water_hides(uv, share * min(shorter.x, shorter.y), at, ray) > 0.0) {
                uv = screen + shift * share;
            }
            uv = water_texel(uv);
        }
        under = water_floor(uv);
        // That is what the ray comes to, or as near to it as the picture has. Two things it
        // doesn't show. What lies past its edge: the last rows stand for that, and the foot of a
        // rock may be in them.
        var missing = leaves && under.w < 1.0;
        var far = 1.0;
        var begin = uv;
        var aside = select(vec2<f32>(0.0, in.pixel_size.y), vec2<f32>(in.pixel_size.x, 0.0), abs(past.y) > abs(past.x)) * (3.0 * length(shift / in.pixel_size));
        var after = 0.0;
        var seen_to = 0.0;
        if (alone) {
            // And what is hidden: right behind a rock's edge it has only what lies behind that. Is
            // that far behind where the ray ends, it is deeper floor, or another rock.
            let reached = water_even(ray.x + ray.y * share);
            let begins = water_even(ray.x);
            seen_to = (reached - begins) / max(place.z - begins, 1e-4) * reach;
            after = dot(under.xyz - scene.camera_pos, water_data.forward.xyz) - reached;
            far = smoothstep(1.0, 1.5, after / (down / steepness + 0.5));
            missing = far > 0.0 && under.w < 1.0;
            begin = screen + water_way_in(shift, room);
            let there = (begin - screen) / in.pixel_size;
            aside = vec2<f32>(-there.y, there.x) * in.pixel_size * 3.0;
        }
        if (missing) {
            // The floor goes on there as it lies at the edge, or beside what stands before it. Of
            // both sides the deeper one: the lid of what stands there is flat too. And nowhere the
            // ray was seen to go past, nor where it is less than half as deep as the water there.
            let ways = vec3<f32>(0.0, water_room(begin, aside), -water_room(begin, -aside));
            var lies = vec4<f32>(0.0);
            var goes = select(0.0, max(seen_to, 0.5 * down / steepness), alone);
            var stands = alone;
            var left = vec3<f32>(0.0);
            var right = vec3<f32>(0.0);
            for (var i = select(0u, 1u, alone); i < 3u && (stands || lies.y < 0.8); i = i + 1u) {
                stands = i > 0u;
                let look = begin + aside * ways[i];
                let plane = water_floor_plane(look, water_floor(look).xyz, at, &left, &right);
                let to = (dot(plane.xyz, at) - plane.w) / max(-dot(plane.xyz, bent), 0.1);
                if (plane.y >= 0.8 && to >= goes) {
                    lies = plane;
                    goes = to;
                }
            }
            let steep = stands;
            // Does nothing stand near on the edge, then the last rows do.
            for (var i = 0u; i < 4u && !stands; i = i + 1u) {
                let look = begin + aside * (ways[1u + i / 2u] * select(0.16, 0.33, i % 2u == 0u));
                stands = abs(dot(lies.xyz, water_floor(look).xyz) - lies.w) > 0.05 * (at.y - under.y);
            }
            let end = at + bent * min(goes, deepest / steepness);
            let sunny = water_data.sun.w >= 0.0 && water_data.sun.y > 0.0;
            var sun = -1.0;
            // First the sun at the end, then whether the place itself will do, then nine looks to
            // each side for floor that is like it, the nearer the more. All in one loop: the old
            // Direct3D compiler puts a function in wherever it is called.
            var turn = select(4u, 0u, stands && lies.y >= 0.8);
            var looked = 0u;
            var shown = 1.0;
            var hidden = 0.0;
            var look = 1.0;
            while (turn < 4u) {
                let way = aside * ways[max(turn, 1u) - 1u];
                let place = select(begin + way * look, uv, turn == 1u);
                // As deep as the end, and as flat as floor.
                var like = turn == 0u;
                if (!like) {
                    let there = water_floor(place).xyz;
                    if (abs(there.y - end.y) <= 0.25 * (at.y - end.y)) {
                        like = water_floor_plane(place, there, at, &left, &right).y >= 0.8;
                    }
                }
                // And as much in the sun, a few pixels to both sides: a shadow's edge is softer than one
                // question tells. First on the side that what hides the floor is on.
                for (var i = select(0u, 1u, turn == 0u); i < 2u && like && sunny; i = i + 1u) {
                    let beside_it = select(left, right, (i == 0u) == (way.x < 0.0));
                    let lit = water_sun_past_things(select(beside_it, end + vec3<f32>(0.0, 0.03 * (at.y - end.y), 0.0), turn == 0u), false);
                    like = turn == 0u || abs(lit - sun) < 0.35;
                    sun = select(sun, lit, turn == 0u);
                }
                if (turn == 0u) {
                    // Before a rock's foot the ray may still come to the rock itself.
                    turn = select(select(4u, 1u, !steep || water_passes(uv, at, vec4<f32>(end, sun))), 2u, alone);
                } else if (turn == 1u) {
                    turn = select(2u, 4u, like);
                } else {
                    if (like) {
                        shown = look;
                    } else {
                        hidden = look;
                    }
                    look = 0.5 * (shown + hidden);
                    looked = looked + 1u;
                    if (hidden == 1.0 || looked == 9u) {
                        if (hidden < 1.0) {
                            // A few pixels on, out of a shadow's soft edge.
                            let long = length(way / in.pixel_size);
                            shown = min(shown + 0.7 * water_near() / max(long, 1.0), 1.0);
                            let close = 1.0 / (shown * long + 1.0);
                            beside = beside + vec4<f32>(water_picture(begin + way * shown), 1.0) * (close * close);
                        }
                        turn = turn + 1u;
                        looked = 0u;
                        shown = 1.0;
                        hidden = 0.0;
                        look = 1.0;
                    }
                }
            }
            if (beside.w > 0.0) {
                beside = beside * (far / beside.w);
                under = vec4<f32>(mix(under.xyz, end, far), under.w);
            }
        }
        if (alone && beside.w == 0.0) {
            // Or it is not so far behind. Then the floor to both sides of where the ray ends counts
            // too, the nearer the more. With the one on the way alone the shadow beside a rock
            // has a bite in it. Not behind what is dry: behind a pool's rim that is another floor.
            far = smoothstep(0.0, 0.1, after / (reach + 0.02) - 1.0 / pixels) * smoothstep(0.6, 0.8, (at.y - under.y) / max(down, 0.01));
            begin = screen + water_way_in(ends - screen, room);
            if (far > 0.0 && water_floor(begin).y < at.y) {
                let there = (begin - screen) / in.pixel_size;
                aside = vec2<f32>(-there.y, there.x) * in.pixel_size;
                // Both sides one after another, for the old compiler's sake as above.
                var close = 1.0 - min(length((uv - begin) / in.pixel_size) / max(length(there), 1.0), 1.0);
                close = close / (1.05 - close) + 0.001;
                var all = close * close;
                under = under * all;
                for (var side = 1.0; side > -2.0; side = side - 2.0) {
                    let gone = water_floor_beside(begin, aside * side, at, view_dir, down);
                    close = (1.0 - gone) / (gone + 0.05);
                    let share = close * close * far;
                    let one = water_texel(begin + aside * (side * gone));
                    beside = beside + vec4<f32>(water_picture(one), 1.0) * share;
                    under = under + water_floor(one) * share;
                    all = all + share;
                }
                beside = beside / all;
                under = under / all;
            }
        }
    }
    let depth = clamp(at.y - under.y, 0.0, deepest);
    let left = exp(-water_takes() * depth / steepness);
    var seen = water_picture(uv) * (1.0 - beside.w) + beside.rgb;

    // The sun through the small waves, where it reaches the floor.
    if (water_data.sun.w >= 0.0 && water_data.sun.y > 0.05 && water_data.look.w * max(water_data.look.z, water_data.ripples.w) > 0.0 && under.w < 1.0) {
        let fades = water_data.look.w * smoothstep(0.0, 0.1, depth) * exp(-depth / (water_data.color.w + 0.5));
        // Four times as bright at most: where that is no step of what the screen shows, the
        // water having taken the rest, nothing is asked.
        if (fades * max(left.r, max(left.g, left.b)) > 0.0003) {
            let into = refract(-water_data.sun.xyz, vec3<f32>(0.0, 1.0, 0.0), 1.0 / WATER_INDEX);
            // Where the bent ray comes down, and not where the picture had it: near the
            // picture's edge that is another place, and the pattern would be drawn out.
            let floor_at = at + bent * (depth / steepness);
            let came_in = floor_at - into * (depth / max(-into.y, 0.2));
            let bright = water_caustics(floor_at.xz, depth, into, footprint) * water_rings_light(came_in, (1.0 - 1.0 / WATER_INDEX) * min(depth, 1.5));
            seen = seen * max(1.0 + fades * water_sun_at(under.xyz, false) * (bright - 1.0), 0.3);
        }
    }

    // The surface: what the water itself scatters, and foam where there is some.
    let cover = max(water_shore(at.xz, down), min(waded.w, 1.0));
    let foam = water_foam_drawn(at.xz, cover, footprint);
    var own = water_lit(in, mix(water_data.color.rgb * (1.0 - left), WATER_FOAM_COLOR, foam), normal, mix(roughness, 0.9, foam));
    // The sky and the light around it alone at the least.
    if (WATER_DETAIL < 2u && foam < 0.9 && roughness < 0.45) {
        own.color = water_with_mirrored(in, normal, roughness, foam, own.color);
    }
    // `left` again, written another way, and not kept while the lights are gone through: with
    // three numbers more there a Radeon shades ten groups side by side, not twelve. It needs
    // 119 registers with a hard sun and bounced light and one for scalars past 104, and 120 are
    // the most that give twelve: count again after a change to this function (`RADV_DEBUG=nocache,shaderstats`).
    let through = exp2(water_takes() * (-1.442695 * (depth / steepness))) * ((1.0 - water_fresnel(max(dot(normal, view_dir), 0.0))) * (1.0 - foam));
    return water_together(own, at, seen, through);
}

/// `own` with the land and what stands in the water mirrored in it: the sky's share
/// of the reflection out, the picture's in.
fn water_with_mirrored(in: Water, normal: vec3<f32>, roughness: f32, foam: f32, own: vec3<f32>) -> vec3<f32> {
    let way = reflect(in.ray, normal);
    let mirrored = water_mirrored(in.world_position, normalize(vec3<f32>(way.x, max(way.y, 0.02), way.z)));
    let sure = mirrored.w * (1.0 - foam) * (1.0 - smoothstep(0.25, 0.45, roughness));
    if (sure <= 0.0) {
        return own;
    }
    let n_dot_v = max(dot(normal, -in.ray), 0.0);
    var share = vec3<f32>(water_fresnel(n_dot_v));
    var color = own;
    if (env_active()) {
        let brdf = env_brdf(n_dot_v, roughness);
        share = (fresnel_schlick_roughness(n_dot_v, vec3<f32>(0.04), roughness) * brdf.x + brdf.y);
        color = max(color - water_sky_mirrored(in.world_position, way, normal, n_dot_v, roughness) * sure, vec3<f32>(0.0));
    }
    return color + mirrored.rgb * share * sure;
}

/// From below: the world above through a round window straight up, the water
/// itself mirrored past its edge.
fn shade_water_under(in: Water, chop: vec3<f32>, waded: vec4<f32>) -> vec3<f32> {
    let at = in.world_position;
    let view_dir = -in.ray;
    let normal = -normalize(in.normal - vec3<f32>(chop.x, 0.0, chop.y) - waded.xyz);
    let bent = refract(-view_dir, normal, WATER_INDEX);
    var through = 0.0;
    var seen = vec3<f32>(0.0);
    if (dot(bent, bent) > 1e-6) {
        through = 1.0 - water_fresnel(dot(bent, -normal));
        // What is up there is far: only the waves move it.
        let flat_bent = refract(-view_dir, vec3<f32>(0.0, -1.0, 0.0), WATER_INDEX);
        let sway = select(vec3<f32>(0.0), bent - flat_bent, dot(flat_bent, flat_bent) > 1e-6);
        let place = water_place(at - view_dir * 2.0 + sway * 2.0);
        let uv = clamp(select(in.uv, place.xy, place.z > 0.05), vec2<f32>(0.001), vec2<f32>(0.999));
        let there = water_floor(uv);
        seen = water_picture(select(in.uv, uv, there.w >= 1.0 || there.y > at.y - 0.05));
    }
    // The light in the water comes from above, wherever one looks. Not `water_lit`:
    // for all of a surface's light once more Direct3D 12's old compiler takes minutes
    // (docs/RENDERING.md -> "Traps").
    var own: Shaded;
    own.color = water_data.color.rgb * (1.0 - through) * water_light_down(at);
    own.fog = fog_factor(at);
    return water_together(own, at, seen, vec3<f32>(through));
}

/// The engine's own look of the water: .rgb its light, .a 0 where there is none.
fn water_shaded(in: Water) -> vec4<f32> {
    if (!in.met) {
        return vec4<f32>(0.0);
    }
    let chop = water_chop(in.world_position.xz, in.footprint);
    let waded = water_rippled(in.world_position, in.footprint);
    if (in.below) {
        return vec4<f32>(shade_water_under(in, chop, waded), 1.0);
    }
    return vec4<f32>(shade_water(in, chop, waded), 1.0);
}
