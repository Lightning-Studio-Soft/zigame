// The scene's picture, rebuilt at the size of the screen from this frame and
// the ones before it (docs/RENDERING.md -> "Render scale" -> "Over time";
// gpu/temporal_upscaler.zig). Three passes:
//
//   fs_follow       at the drawn size: where every pixel was on the last frame,
//                   whether it could be seen there, and how far what is
//                   thinner than a pixel is held
//   fs_gather       at the shown size: the picture so far, moved along with what
//                   it shows, and this frame's samples added to it
//   fs_sharpen      at the shown size: the picture that is shown
//
// Every frame the camera is moved by a part of a pixel, so in turn each shown
// pixel gets a sample of its own. A place that is dark on one frame and light on
// the next only because of that is noted by the first pass too (`unrest_of`).
//
// The published work this follows: Karis, "High Quality Temporal Supersampling"
// (2014) for the jittered samples, the filter around the pixel and the colours
// compared in YCoCg; Salvi, "An Excursion in Temporal Supersampling" (2016) for the
// past clipped to what is around; Yang and others, "Amortized Supersampling" (2009)
// for what reading the past between its pixels costs; Yang, Liu and Salvi, "A Survey
// of Temporal Antialiasing Techniques" (2020) for the count of samples and the
// confidence of each.

struct TemporalUniforms {
    // This frame's clip space to the last frame's, for a point that stood
    // still, and for the sky, which is too far away to pass by.
    reproject: mat4x4<f32>,
    reproject_sky: mat4x4<f32>,
    // .xy the drawn picture's size in pixels, .zw the shown one's.
    size: vec4<f32>,
    // .xy how far this frame's picture is moved, in its pixels (x right, y
    // down); .z what light is multiplied by before two colours are compared,
    // .w how sharp the picture is made.
    frame: vec4<f32>,
    // The four numbers of the projection that turn a depth into metres.
    depth: vec4<f32>,
    // .x 1 with a past, .y 1 with motion vectors, .z 1 with a mask of what the
    // layers changed, .w 1 when colours are light.
    flags: vec4<f32>,
    // .x how many frames without a sample on it halve a hold, .y the most
    // samples a pixel counts, .z how much darker or brighter the past may be
    // anywhere: 1, as much as it likes, on the first frames of another size.
    keep: vec4<f32>,
};

@group(0) @binding(0) var<uniform> t: TemporalUniforms;
// This frame's picture at the drawn size (fs_sharpen: the picture so far).
@group(0) @binding(1) var t_picture: texture_2d<f32>;
@group(0) @binding(2) var t_depth: texture_depth_2d;
@group(0) @binding(3) var t_velocity: texture_2d<f32>;
// The picture so far, and what is noted about each drawn pixel. fs_follow: what
// it kept on the last frame. fs_gather: what fs_follow found on this one.
@group(0) @binding(4) var t_past: texture_2d<f32>;
@group(0) @binding(5) var t_notes: texture_2d<f32>;
@group(0) @binding(6) var t_layers: texture_2d<f32>;
@group(0) @binding(7) var t_sampler: sampler;
// How bright each drawn pixel has been and how much it swings. fs_follow: up to the
// last frame. fs_gather: with this one.
@group(0) @binding(8) var t_unrest: texture_2d<f32>;

@vertex
fn vs_temporal(@builtin(vertex_index) index: u32) -> @builtin(position) vec4<f32> {
    let corner = vec2<f32>(f32((index << 1u) & 2u), f32(index & 2u));
    return vec4<f32>(corner * 2.0 - 1.0, 0.0, 1.0);
}

/// Light squeezed into 0..1, so one very bright pixel is not worth all the
/// others together; what a screen shows is there already.
fn bounded(color: vec3<f32>) -> vec3<f32> {
    // Light is multiplied by a number and squeezed, a finished colour by itself
    // and left: the same sums for both. A branch here would be one for every
    // read of a picture, and the reads would wait for one another.
    let is_light = t.flags.w;
    let seen = clamp(color, vec3<f32>(0.0), vec3<f32>(65504.0));
    let light = seen * (seen * (1.0 - is_light) + t.frame.z * is_light);
    return light / (1.0 + max(max(light.r, light.g), light.b) * is_light);
}

/// `bounded`, undone.
fn unbounded(color: vec3<f32>) -> vec3<f32> {
    if (t.flags.w < 0.5) {
        return sqrt(max(color, vec3<f32>(0.0)));
    }
    return min(color / (max(1.0 - max(max(color.r, color.g), color.b), 1.0 / 65504.0) * t.frame.z), vec3<f32>(65504.0));
}

/// How bright a `bounded` colour looks.
fn brightness(color: vec3<f32>) -> f32 {
    return sqrt(dot(color, vec3<f32>(0.2126, 0.7152, 0.0722)));
}

fn drawn_pixel(at: vec2<i32>) -> vec2<i32> {
    return clamp(at, vec2<i32>(0), vec2<i32>(t.size.xy) - 1);
}

fn drawn_at(at: vec2<i32>) -> vec3<f32> {
    return bounded(textureLoad(t_picture, drawn_pixel(at), 0).rgb);
}

/// Metres in front of the camera of a depth.
fn metres(depth: f32) -> f32 {
    return (depth * t.depth.w - t.depth.y) / (depth * t.depth.z - t.depth.x);
}

/// The depth of something so many metres in front of the camera.
fn depth_of(away: f32) -> f32 {
    return (away * t.depth.x - t.depth.y) / (away * t.depth.z - t.depth.w);
}

fn depth_at(pixel: vec2<i32>) -> f32 {
    return textureLoad(t_depth, drawn_pixel(pixel), 0);
}

/// The nearer of what was found so far and another pixel: .xy how far it is
/// from the middle one, .z its depth.
fn nearer(found: vec3<f32>, x: f32, y: f32, depth: f32) -> vec3<f32> {
    return select(found, vec3<f32>(x, y, depth), depth < found.z);
}

// --- Where the picture was --------------------------------------------------

// What the motion vectors hold where nothing moved by itself is further than
// any motion goes (`no_own_motion` in gpu/velocity_pass.zig).
const OWN_MOTION_BELOW: f32 = 8.0;

/// Where a pixel's surface was.
struct Before {
    // How far it moved since the last frame, in uv.
    motion: vec2<f32>,
    // How far away it was, in metres.
    away: f32,
    // Whether it moved by itself, not only because the camera did.
    alive: bool,
    // Whether something else was on it.
    turned: bool,
    fur: bool,
};

/// Whether a sprite shows another part of its picture here than it did (`as_kept` of
/// `velocity.wgsl`), by its motion as it was kept.
fn turned_there(stored: vec2<f32>) -> bool {
    return (pack2x16float(stored) & 1u) == 1u;
}

/// Where the surface of a drawn pixel was. `still`: where it was if it stood
/// still.
fn before_of(pixel: vec2<i32>, depth: f32, still: Before) -> Before {
    if (t.flags.y > 0.5) {
        let stored = textureLoad(t_velocity, pixel, 0).xy;
        if (stored.x < OWN_MOTION_BELOW) {
            var before: Before;
            before.fur = is_fur(stored);
            before.motion = read_motion(stored);
            before.away = metres(depth);
            // A tile that lies over something that moves says where it was too, and
            // that is where the camera took it from.
            before.alive = any(abs(before.motion - still.motion) * t.size.xy > vec2<f32>(0.25));
            before.turned = turned_there(stored);
            return before;
        }
    }
    return still;
}

/// Where on this frame's picture the middle of a drawn pixel is, in uv.
fn middle_of(pixel: vec2<i32>) -> vec2<f32> {
    return (vec2<f32>(pixel) + 0.5 - t.frame.xy) / t.size.xy;
}

/// Where a still point at `uv` of this frame was.
fn before_at(uv: vec2<f32>, depth: f32) -> Before {
    var before: Before;
    let clip = vec4<f32>(uv.x * 2.0 - 1.0, 1.0 - uv.y * 2.0, depth, 1.0);
    // Where nothing left a depth there is the sky, or a sprite in front of it. Seen
    // without perspective all of it goes past the camera, however far away it is.
    let sky = depth >= 1.0 && t.depth.z != 0.0;
    var there = t.reproject * clip;
    if (sky) {
        there = t.reproject_sky * clip;
    }
    before.motion = uv - vec2<f32>(there.x / there.w * 0.5 + 0.5, 0.5 - there.y / there.w * 0.5);
    before.away = metres(select(there.z / there.w, 1.0, sky));
    return before;
}

fn least_of(one: f32, two: f32, three: f32) -> f32 {
    return min(one, min(two, three));
}

fn most_of(one: f32, two: f32, three: f32) -> f32 {
    return max(one, max(two, three));
}

// The past may show this share of what a thin thing is held by at a place where a
// sample missed it: more than that, and it has gone.
const GONE: f32 = 0.7;

/// A thin thing the last frame held.
struct Held {
    // How far away it was, in metres: less than 0 when it is brighter than what is
    // behind it, 0 when nothing is held.
    away: f32,
    // How far it is held.
    by: f32,
    // How much brighter or darker it is than what is behind it, times `by`.
    apart: f32,
};

fn note_at(at: vec2<i32>) -> vec4<f32> {
    let note = textureLoad(t_notes, clamp(at, vec2<i32>(0), vec2<i32>(textureDimensions(t_notes)) - 1), 0);
    // Negative holds store a fur motion, never a wire's colour or depth.
    return select(note, vec4<f32>(0.0), note.a < 0.0);
}

/// What the last frame held around a place of it (`there`, in uv). Of several things
/// one counts: the one at `away`, or where that is 0 the one there is the most of.
/// The others lend it nothing. Blended with them, what is held at a wrong distance
/// would live for good off the real thing it is a copy of.
fn held_at(there: vec2<f32>, away: f32) -> Held {
    let at = there * vec2<f32>(textureDimensions(t_notes)) - 0.5;
    let corner = vec2<i32>(floor(at));
    let part = at - floor(at);
    let nw = note_at(corner);
    let ne = note_at(corner + vec2<i32>(1, 0));
    let sw = note_at(corner + vec2<i32>(0, 1));
    let se = note_at(corner + vec2<i32>(1, 1));
    let share = vec4<f32>((1.0 - part.x) * (1.0 - part.y), part.x * (1.0 - part.y), (1.0 - part.x) * part.y, part.x * part.y);
    let aways = vec4<f32>(nw.g, ne.g, sw.g, se.g);
    let by = vec4<f32>(nw.a, ne.a, sw.a, se.a) * share;
    let most = max(max(by.x, by.y), max(by.z, by.w));
    let one = select(select(select(aways.w, aways.z, by.z == most), aways.y, by.y == most), aways.x, by.x == most);
    var held: Held;
    held.away = select(select(0.0, one, most > 0.0), away, away != 0.0);
    let same = select(vec4<f32>(0.0), vec4<f32>(1.0), abs(aways - held.away) < vec4<f32>(abs(held.away) * 0.1));
    held.by = dot(same, by);
    held.apart = dot(same, vec4<f32>(nw.b, ne.b, sw.b, se.b) * share);
    return held;
}

/// Looks around a place of the last frame (`at`, in uv) for a thin thing that is here
/// now: .x how far it was held, .y how far away it is, as in `Held`; what was found so
/// far if that was held further. When the camera moves, what is nearer moves further,
/// so it is a thing that is just as much nearer as `by` takes, the pixels from `at` to
/// where what is behind it was. `behind`: 1 over the metres to that; `a_pixel`: how much
/// more of 1 over its metres a thing has that moves a pixel further.
fn held_nearer(at: vec2<f32>, by: f32, behind: f32, a_pixel: f32, found: vec2<f32>) -> vec2<f32> {
    let aways = textureGather(1, t_notes, t_sampler, at);
    let further = (1.0 / max(abs(aways), vec4<f32>(1.0e-3)) - behind) / a_pixel;
    let held = select(vec4<f32>(0.0), textureGather(3, t_notes, t_sampler, at), abs(further - by) < vec4<f32>(1.25));
    let most = max(0.0, max(max(held.x, held.y), max(held.z, held.w)));
    let one = select(select(select(aways.w, aways.z, held.z == most), aways.y, held.y == most), aways.x, held.x == most);
    return select(found, vec2<f32>(most, one), most > found.x);
}

/// How much of a swing is left after a frame without one.
const SWING_KEPT: f32 = 0.98;
/// Two frames less apart than this are alike.
const SWING_NONE: f32 = 0.002;

/// What a drawn pixel notes of how bright it is: .rgb on this frame and the two before,
/// the newest first, and .a how far it swings. `mean` is this frame's, of the nine
/// samples around, `spread` how far those are from it and `known` the last frame's note.
///
/// Stripes as fine as the drawn pixels are all dark on one frame and all light on the
/// next, for a sample falls on every one of them at the same part of it. Nothing around
/// says that the past is right there, so it is taken for a light that went out, and the
/// whole place flashes. What tells the two apart is time: only samples that come and go
/// make a place darker, lighter and darker again on frames in a row, for a light that
/// goes out does not come back on the next. The largest of the three swings is noted,
/// and only where the smallest is more than a tenth of its brightness: a fire flickers
/// by that much. A wire comes and goes with the samples too, but then the nine are less
/// alike than two frames are, and the frame counts as one where nothing changed.
///
/// Thin shadows can do the same, those of a running animal's feet, and are gone after. So
/// a place that is alike on four frames in a row swings no more: stripes hardly ever are,
/// for of every four samples some fall on the dark ones and some on the light.
fn unrest_of(mean: f32, spread: f32, known: vec4<f32>) -> vec4<f32> {
    let step = mean - known.r;
    let now = select(0.0, step, abs(step) > spread);
    let before = known.r - known.g;
    let first = known.g - known.b;
    let sizes = abs(vec3<f32>(now, before, first));
    let back_and_forth = now * before < 0.0 && before * first < 0.0;
    let enough = min(sizes.x, min(sizes.y, sizes.z)) > 0.1 * mean;
    let swings = select(0.0, max(sizes.x, max(sizes.y, sizes.z)), back_and_forth && enough);
    let rests = max(abs(step), max(sizes.y, sizes.z)) < SWING_NONE;
    return vec4<f32>(known.r + now, known.rg, select(max(swings, known.a * SWING_KEPT - 0.002), 0.0, rests));
}

struct Followed {
    // .xy how far what is here moved, in uv; .z 1 where the past does not show
    // it; .w how much brighter the past may be than what is around, for a thin
    // thing no sample fell on (less than 0: darker). A negative .z marks
    // a fur sample with its history intact. -2 where the nine depths also
    // see through the coat, -1 elsewhere.
    @location(0) follow: vec4<f32>,
    // For the next frame: .r the farthest surface around, in metres, less than 0
    // where something that moves by itself was in front of it or right beside;
    // of a thin thing that is held .g how far away it is, less than 0 when it is
    // brighter than what is behind it, .a how far it is held (1 when a sample
    // fell on it, a half when none did for `keep.x` frames), and .b how much
    // brighter or darker it is than what is behind it, times .a.
    // Fur uses .gb for motion and .a for minus its distance instead.
    @location(1) kept: vec4<f32>,
    // `unrest_of`, for this frame's gathering and the next frame.
    @location(2) unrest: vec4<f32>,
};

// If all nine samples missed, a nearby strand distinguishes a hole
// from a coat that left the picture. Only look this far after a miss.
fn still_near_fur(pixel: vec2<i32>) -> bool {
    return is_fur(textureLoad(t_velocity, drawn_pixel(pixel + vec2<i32>(-2, 0)), 0).xy)
        || is_fur(textureLoad(t_velocity, drawn_pixel(pixel + vec2<i32>(2, 0)), 0).xy)
        || is_fur(textureLoad(t_velocity, drawn_pixel(pixel + vec2<i32>(0, -2)), 0).xy)
        || is_fur(textureLoad(t_velocity, drawn_pixel(pixel + vec2<i32>(0, 2)), 0).xy);
}

/// Where each drawn pixel was, and what it needs to know of its past.
///
/// An edge moves with what is in front, so where the nine surfaces around are
/// not one, the motion is that of the nearest.
///
/// The past does not show a place that was hidden: one behind even the farthest
/// surface that was around it. Around a thing that moves by itself that is not
/// enough. A leg is thinner than the nine surfaces around, and a pixel on
/// each side of it moves along with it; so what it leaves has no past at all, and
/// right beside it the past is mostly that of what was beside it before. What
/// crosses the screen by itself also changes its light as it goes, so the faster
/// it does, the sooner its past is forgotten; what the camera follows keeps it.
///
/// A wire thinner than a pixel is in the picture only on the frames whose
/// samples fall on it, and on the others nothing around looks like what the past
/// says. So a pixel that stands out from every 2 by 2 block it is in (what a
/// morphological opening takes away, or a closing fills) is held: the past may
/// differ from what is around by what the thin thing did, and by less with every
/// frame no sample falls on it. The edge of a shadow is not thin, soft as it may
/// be: on one side of it there is a block that is no darker, on the other one
/// that is no brighter. A shadow's tip is, and a spark. But a sample that misses
/// a wire fell beside it, and the longer it is missed the thinner it must be, so
/// the past shows little of it there; where a shadow has gone the past still
/// shows it at the very place a sample fell, and it is let go at once. Nothing
/// that moves by itself is held, and what passes in front of a wire takes nothing
/// of it along. When the camera moves, a wire far in front of what is behind it was in
/// front of another place of it on the last frame: it is looked for up to seven pixels
/// away, where a thing as near as that would have been.
@fragment
fn fs_follow(@builtin(position) position: vec4<f32>) -> Followed {
    let pixel = vec2<i32>(position.xy);
    // The nine depths around, read once: the slope below needs five of them too.
    let depth = depth_at(pixel);
    let depth_n = depth_at(pixel + vec2<i32>(0, -1));
    let depth_s = depth_at(pixel + vec2<i32>(0, 1));
    let depth_w = depth_at(pixel + vec2<i32>(-1, 0));
    let depth_e = depth_at(pixel + vec2<i32>(1, 0));
    let depth_nw = depth_at(pixel + vec2<i32>(-1, -1));
    let depth_ne = depth_at(pixel + vec2<i32>(1, -1));
    let depth_sw = depth_at(pixel + vec2<i32>(-1, 1));
    let depth_se = depth_at(pixel + vec2<i32>(1, 1));
    var found = vec3<f32>(-1.0, -1.0, depth_nw);
    found = nearer(found, 0.0, -1.0, depth_n);
    found = nearer(found, 1.0, -1.0, depth_ne);
    found = nearer(found, -1.0, 0.0, depth_w);
    found = nearer(found, 0.0, 0.0, depth);
    found = nearer(found, 1.0, 0.0, depth_e);
    found = nearer(found, -1.0, 1.0, depth_sw);
    found = nearer(found, 0.0, 1.0, depth_s);
    found = nearer(found, 1.0, 1.0, depth_se);
    let nearest = drawn_pixel(pixel + vec2<i32>(found.xy));
    var nearest_depth = found.z;
    let farthest_depth = max(max(max(depth_n, depth_s), max(depth_w, depth_e)), max(max(max(depth_nw, depth_ne), max(depth_sw, depth_se)), depth));
    // What the surface's own slope takes it further from one pixel to the next:
    // on a slope the nearest of nine is the same surface, not one in front.
    let here = metres(depth);
    let slope_x = min(abs(metres(depth_e) - here), abs(metres(depth_w) - here));
    let slope_y = min(abs(metres(depth_s) - here), abs(metres(depth_n) - here));
    let slack = max(here * 0.03 + slope_x + slope_y, 1.0e-4);
    let still = before_at(middle_of(pixel), depth);
    var own = before_of(pixel, depth, still);
    var front = own;
    // Test the front of the nine before slope rejection. A hole through
    // the coat can have hair on BOTH sides, making the slope enormous.
    if (nearest.x != pixel.x || nearest.y != pixel.y) {
        front = before_of(nearest, nearest_depth, before_at(middle_of(nearest), nearest_depth));
    }
    if (here - metres(nearest_depth) < slack && (!front.fur || own.fur)) {
        front = own;
        nearest_depth = depth;
    }
    let coat = front.fur && (own.fur || (!own.alive && !own.turned));
    if (coat) {
        own = front;
    }
    // Something passes here: it is in front of what stands still, or a pixel
    // from it.
    let passes = !coat && front.alive && length((front.motion - still.motion) * t.size.xy) > 0.5;

    let c = brightness(drawn_at(pixel));
    let n = brightness(drawn_at(pixel + vec2<i32>(0, -1)));
    let s = brightness(drawn_at(pixel + vec2<i32>(0, 1)));
    let w = brightness(drawn_at(pixel + vec2<i32>(-1, 0)));
    let e = brightness(drawn_at(pixel + vec2<i32>(1, 0)));
    let nw = brightness(drawn_at(pixel + vec2<i32>(-1, -1)));
    let ne = brightness(drawn_at(pixel + vec2<i32>(1, -1)));
    let sw = brightness(drawn_at(pixel + vec2<i32>(-1, 1)));
    let se = brightness(drawn_at(pixel + vec2<i32>(1, 1)));
    let darkest = min(min(min(n, s), min(w, e)), min(min(min(nw, ne), min(sw, se)), c));
    let brightest = max(max(max(n, s), max(w, e)), max(max(max(nw, ne), max(sw, se)), c));
    let range = brightest - darkest;
    let brighter = c - max(max(least_of(n, w, nw), least_of(n, e, ne)), max(least_of(s, w, sw), least_of(s, e, se)));
    let darker = min(min(most_of(n, w, nw), most_of(n, e, ne)), min(most_of(s, w, sw), most_of(s, e, se))) - c;
    let bright = brighter > darker;
    let apart = max(brighter, darker);
    var thin = smoothstep(0.3, 0.6, apart / max(range, 1.0e-4)) * smoothstep(0.02, 0.05, range);
    if (front.alive) {
        thin = 0.0;
    }
    let nearest_away = metres(nearest_depth);
    // The nine as if they had been taken around the middle of the pixel, which is a
    // different place of each frame's picture.
    var column = exp(-0.5 * (vec3<f32>(-1.0, 0.0, 1.0) - t.frame.x) * (vec3<f32>(-1.0, 0.0, 1.0) - t.frame.x));
    var row = exp(-0.5 * (vec3<f32>(-1.0, 0.0, 1.0) - t.frame.y) * (vec3<f32>(-1.0, 0.0, 1.0) - t.frame.y));
    column /= column.x + column.y + column.z;
    row /= row.x + row.y + row.z;
    let above = vec3<f32>(nw, n, ne);
    let beside = vec3<f32>(w, c, e);
    let below = vec3<f32>(sw, s, se);
    let mean = dot(vec3<f32>(dot(above, column), dot(beside, column), dot(below, column)), row);
    let squares = dot(vec3<f32>(dot(above * above, column), dot(beside * beside, column), dot(below * below, column)), row);
    let spread = sqrt(max(squares - mean * mean, 0.0));

    var out: Followed;
    out.unrest = vec4<f32>(vec3<f32>(mean), 0.0);
    out.follow = vec4<f32>(front.motion, 1.0, 0.0);
    out.kept = vec4<f32>(metres(farthest_depth) * select(1.0, -1.0, passes), select(here, -here, bright), select(brightest - c, c - darkest, bright) * thin, thin);
    if (coat) {
        out.kept = vec4<f32>(out.kept.r, front.motion, -nearest_away);
    }
    let middle = (vec2<f32>(pixel) + 0.5) / t.size.xy;
    var there = middle - front.motion;
    if (t.flags.x < 0.5 || any(there < vec2<f32>(0.0)) || any(there > vec2<f32>(1.0))) {
        return out;
    }

    // Seen before? The surface of this very pixel, against what was there.
    let past_size = vec2<f32>(textureDimensions(t_notes));
    let past_pixel = clamp(vec2<i32>((middle - own.motion) * past_size), vec2<i32>(0), vec2<i32>(past_size) - 1);
    let previous = textureLoad(t_notes, past_pixel, 0);
    let was_farthest = previous.r;
    if (coat) {
        // Coverage varies even on a solid coat. Keep its colour unless a
        // different mover (e.g. a tool) or a closer surface covered it.
        // Fur was here, but this coat's? A tuft of other fur that falls past it was much nearer and
        // moved another way: the past is its picture, and would tear the coat black.
        let other = abs(own.away + previous.a) > own.away * 0.02 && length((previous.gb - own.motion) * t.size.xy) > 1.5;
        if ((previous.a < 0.0 && !other) || (previous.a >= 0.0 && was_farthest >= 0.0 && own.away <= was_farthest + slack)) {
            out.follow.z = select(-1.0, -2.0, metres(farthest_depth) > nearest_away * 1.10);
        }
        return out;
    }
    // A whole neighbourhood may miss a wispy edge once. Borrow its
    // last motion for just that frame. Never promote the borrowed note
    // to a fresh hit or drag it behind a fast silhouette.
    if (previous.a < 0.0 && !own.turned && !own.alive && !front.alive && t.flags.y > 0.5
        && nearest_away >= -previous.a * 0.97 && length((previous.gb - still.motion) * t.size.xy) <= 1.5
        && still_near_fur(pixel)) {
        out.follow = vec4<f32>(previous.gb, -1.0, 0.0);
        return out;
    }
    var hidden = clamp((own.away - abs(was_farthest) - slack) / slack, 0.0, 1.0);
    if (front.alive) {
        // A little of what was beside it smooths the edge.
        hidden = max(hidden, 0.7 * smoothstep(0.25, 1.0, length((front.motion - own.motion) * t.size.xy)));
    } else if (was_farthest < 0.0) {
        hidden = 1.0;
    }
    if (own.alive) {
        hidden = max(hidden, 0.3 * smoothstep(0.5, 4.0, length(own.motion * t.size.xy)));
    }
    if (own.turned) {
        hidden = 1.0;
    }

    out.unrest = mix(unrest_of(mean, spread, textureSampleLevel(t_unrest, t_sampler, there, 0.0)), out.unrest, hidden);

    // A thin thing no sample fell on this frame still moves by its own distance,
    // not by that of what is seen behind it.
    var was = held_at(there, 0.0);
    // The way nearer things go from what is behind them, here.
    let near = min(here * 0.5, 1.0);
    let way = (still.motion - before_at(middle, depth_of(near)).motion) * t.size.xy;
    let furthest = length(way);
    if (furthest > 0.75) {
        let start = middle - still.motion;
        let along = way / (furthest * t.size.xy);
        let behind = 1.0 / here;
        let a_pixel = (1.0 / near - behind) / furthest;
        var found = held_nearer(start + along * 1.5, 1.5, behind, a_pixel, vec2<f32>(0.0));
        if (furthest > 2.0) {
            found = held_nearer(start + along * 3.5, 3.5, behind, a_pixel, found);
            found = held_nearer(start + along * 5.5, 5.5, behind, a_pixel, found);
        }
        if (found.x > 0.0) {
            let other = held_at(middle - before_at(middle, depth_of(abs(found.y))).motion, found.y);
            if (other.by > was.by) {
                was = other;
            }
        }
    }
    let away = abs(was.away);
    var it_away = nearest_away;
    if (away > 0.0) {
        let it = before_at(middle, depth_of(away));
        if (away < nearest_away - min(slack, nearest_away * 0.05)) {
            out.follow = vec4<f32>(it.motion, 0.0, 0.0);
            it_away = 2.0 * away - it.away;
            there = middle - it.motion;
            was = held_at(there, was.away);
        } else if (front.alive || away > nearest_away + slack) {
            // Something is in front of it now, and the picture here moves with that:
            // when the two part it is let go, or it would be drawn beside itself.
            it_away = 2.0 * away - it.away;
            was.by *= select(1.0, 0.0, length((front.motion - it.motion) * t.size.zw) > 0.25);
        }
    }
    let lighter = was.apart / max(was.by, 1.0e-4);
    let aged = was.by * t.keep.x / (t.keep.x + was.by);
    // What the past shows at the very place this sample fell.
    let shown = brightness(bounded(textureSampleLevel(t_past, t_sampler, there + middle_of(pixel) - middle, 0.0).rgb));
    let gone = select(c - shown, shown - c, was.away < 0.0) > GONE * aged * lighter;
    let held = select(aged, 0.0, gone);
    let may = lighter * (1.0 - hidden) * held;
    out.follow = vec4<f32>(out.follow.xy, hidden, select(-may, may, was.away < 0.0));
    if (held > out.kept.a) {
        out.kept = vec4<f32>(out.kept.r, select(it_away, -it_away, was.away < 0.0), may, held);
    }
    return out;
}

// --- The picture so far -----------------------------------------------------

fn to_ycocg(c: vec3<f32>) -> vec3<f32> {
    return vec3<f32>(c.r * 0.25 + c.g * 0.5 + c.b * 0.25, c.r * 0.5 - c.b * 0.5, c.g * 0.5 - c.r * 0.25 - c.b * 0.25);
}

fn from_ycocg(c: vec3<f32>) -> vec3<f32> {
    let half_way = c.x - c.z;
    return max(vec3<f32>(half_way + c.y, c.x + c.z, half_way - c.y), vec3<f32>(0.0));
}

/// The most a `bounded` colour has of red, green or blue: 1 is endless light.
fn top_of(color: vec3<f32>) -> f32 {
    return max(color.r, max(color.g, color.b));
}

/// How bright a colour is in `to_ycocg`'s measure.
fn luma(color: vec3<f32>) -> f32 {
    return dot(color, vec3<f32>(0.25, 0.5, 0.25));
}

fn past_color(at: vec2<f32>) -> vec4<f32> {
    let color = textureSampleLevel(t_past, t_sampler, at / t.size.zw, 0.0);
    return vec4<f32>(bounded(color.rgb), color.a);
}

/// The picture so far at a point of it. Bounded.
struct Past {
    // Its alpha is how many samples are in it.
    color: vec4<f32>,
    // The share of them this read leaves.
    crisp: f32,
    // The mean of the twelve pixels around.
    around: vec3<f32>,
    // How bright the brightest of them is (`top_of`).
    top: f32,
    // How much its brightness changes from one pixel to the next, in a row and in a
    // column.
    changes: vec2<f32>,
};

/// How sharply the past is read: the steepness of Keys' cubic, 0.5 in his paper. That
/// is for a picture read once. The past is read again on every frame, and half-way
/// between two pixels stripes two pixels wide lose an eighth of their contrast each
/// time; at 0.7 they lose a twentieth.
const STEEP: f32 = 0.7;

/// Read (`at` in pixels) by Keys' cubic (1981): the 4 by 4 pixels around, as five
/// blended pairs (the corners weigh next to nothing).
fn past_at(at: vec2<f32>) -> Past {
    let corner = floor(at - 0.5) + 0.5;
    let f = at - corner;
    let w0 = -STEEP * f * (1.0 - f) * (1.0 - f);
    let w1 = 1.0 + f * f * ((2.0 - STEEP) * f - 3.0 + STEEP);
    let w3 = -STEEP * f * f * (1.0 - f);
    let w2 = 1.0 - w0 - w1 - w3;
    let w12 = w1 + w2;
    let one = corner - 1.0;
    let two = corner + w2 / w12;
    let three = corner + 2.0;
    let middle = past_color(two);
    let above = past_color(vec2<f32>(two.x, one.y)).rgb;
    let left = past_color(vec2<f32>(one.x, two.y)).rgb;
    let right = past_color(vec2<f32>(three.x, two.y)).rgb;
    let below = past_color(vec2<f32>(two.x, three.y)).rgb;
    let weights = vec4<f32>(w12.x * w0.y, w0.x * w12.y, w3.x * w12.y, w12.x * w3.y);
    let weight = w12.x * w12.y;
    let sum = middle.rgb * weight + above * weights.x + left * weights.y + right * weights.z + below * weights.w;
    // Read half-way between two pixels it is softer than it was. That is worth
    // a fifth of its samples: a picture that moves is made anew the sooner, the
    // more it moves by parts of a pixel.
    let part = 4.0 * f * (1.0 - f);
    var past: Past;
    // The moving rim marks its count negative for fs_sharpen. Between
    // opposite signs the read straddles the rim and so counts for less.
    past.color = vec4<f32>(max(sum / (weight + dot(weights, vec4<f32>(1.0))), vec3<f32>(0.0)), abs(middle.a));
    past.crisp = 1.0 - 0.2 * min(part.x + part.y, 1.0);
    past.around = middle.rgb / 3.0 + (above + left + right + below) / 6.0;
    past.top = max(max(top_of(middle.rgb), max(top_of(above), top_of(left))), max(top_of(right), top_of(below)));
    let here = luma(middle.rgb);
    past.changes = vec2<f32>(abs(luma(left) - here) + abs(luma(right) - here), abs(luma(above) - here) + abs(luma(below) - here)) * 0.5;
    return past;
}

/// The nine samples around a shown pixel, row by row.
struct Nine {
    nw: vec3<f32>,
    n: vec3<f32>,
    ne: vec3<f32>,
    w: vec3<f32>,
    c: vec3<f32>,
    e: vec3<f32>,
    sw: vec3<f32>,
    s: vec3<f32>,
    se: vec3<f32>,
};

fn nine_at(middle: vec2<i32>) -> Nine {
    var nine: Nine;
    nine.nw = drawn_at(middle + vec2<i32>(-1, -1));
    nine.n = drawn_at(middle + vec2<i32>(0, -1));
    nine.ne = drawn_at(middle + vec2<i32>(1, -1));
    nine.w = drawn_at(middle + vec2<i32>(-1, 0));
    nine.c = drawn_at(middle);
    nine.e = drawn_at(middle + vec2<i32>(1, 0));
    nine.sw = drawn_at(middle + vec2<i32>(-1, 1));
    nine.s = drawn_at(middle + vec2<i32>(0, 1));
    nine.se = drawn_at(middle + vec2<i32>(1, 1));
    return nine;
}

/// How bright the brightest of them is.
fn top_of_nine(nine: Nine) -> f32 {
    return top_of(max(max(max(max(nine.nw, nine.n), max(nine.ne, nine.w)), max(max(nine.c, nine.e), max(nine.sw, nine.s))), nine.se));
}

fn nine_in_ycocg(nine: Nine) -> Nine {
    var other: Nine;
    other.nw = to_ycocg(nine.nw);
    other.n = to_ycocg(nine.n);
    other.ne = to_ycocg(nine.ne);
    other.w = to_ycocg(nine.w);
    other.c = to_ycocg(nine.c);
    other.e = to_ycocg(nine.e);
    other.sw = to_ycocg(nine.sw);
    other.s = to_ycocg(nine.s);
    other.se = to_ycocg(nine.se);
    return other;
}

/// Their sum, each counted by its column's number and its row's.
fn sum_of(nine: Nine, column: vec3<f32>, row: vec3<f32>) -> vec3<f32> {
    return (nine.nw * column.x + nine.n * column.y + nine.ne * column.z) * row.x
        + (nine.w * column.x + nine.c * column.y + nine.e * column.z) * row.y
        + (nine.sw * column.x + nine.s * column.y + nine.se * column.z) * row.z;
}

/// The same of their squares.
fn squares_of(nine: Nine, column: vec3<f32>, row: vec3<f32>) -> vec3<f32> {
    return (nine.nw * nine.nw * column.x + nine.n * nine.n * column.y + nine.ne * nine.ne * column.z) * row.x
        + (nine.w * nine.w * column.x + nine.c * nine.c * column.y + nine.e * nine.e * column.z) * row.y
        + (nine.sw * nine.sw * column.x + nine.s * nine.s * column.y + nine.se * nine.se * column.z) * row.z;
}

/// How much their brightness changes from one to the next, in a row and in a column.
fn changes_of(nine: Nine) -> vec2<f32> {
    let row = abs(nine.nw.x - nine.n.x) + abs(nine.n.x - nine.ne.x) + abs(nine.w.x - nine.c.x) + abs(nine.c.x - nine.e.x) + abs(nine.sw.x - nine.s.x) + abs(nine.s.x - nine.se.x);
    let column = abs(nine.nw.x - nine.w.x) + abs(nine.w.x - nine.sw.x) + abs(nine.n.x - nine.c.x) + abs(nine.c.x - nine.s.x) + abs(nine.ne.x - nine.e.x) + abs(nine.e.x - nine.se.x);
    return vec2<f32>(row, column) / 6.0;
}

fn sum_of_three(three: vec3<f32>) -> f32 {
    return three.x + three.y + three.z;
}

fn max_of(three: vec3<f32>) -> f32 {
    return max(three.x, max(three.y, three.z));
}

// Fur is drawn hair by hair and by chance, so the nine around a pixel cannot say
// whether its past is another hair or the wrong colour: light that moved on, an
// ear that was there. The mean of a wider patch can, for there the chance evens
// out.
struct Coat {
    now: vec3<f32>,
    now_squares: vec3<f32>,
    was: vec3<f32>,
    was_squares: vec3<f32>,
    low: vec3<f32>,
    high: vec3<f32>,
    seen: f32,
};

/// One place of the patch, now and before.
fn coat_look(coat: ptr<function, Coat>, base: vec2<i32>, before: vec2<f32>, finer: vec2<f32>, look: vec2<i32>) {
    let at = base + look;
    // Only fur is compared with fur, or the wall behind has a say at the edge.
    if (textureLoad(t_notes, drawn_pixel(at), 0).z >= 0.0) {
        return;
    }
    let one = to_ycocg(drawn_at(at));
    (*coat).now += one;
    (*coat).now_squares += one * one;
    (*coat).low = min((*coat).low, one);
    (*coat).high = max((*coat).high, one);
    let old = to_ycocg(past_color(before + vec2<f32>(look) * finer).rgb);
    (*coat).was += old;
    (*coat).was_squares += old * old;
    (*coat).seen += 1.0;
}

/// The past of a pixel of fur, moved by what its patch was off by, and in .w how
/// much of it still counts: nothing where the patch showed something else. `before`
/// is where the sample of `base` was: half a pixel beside it, every edge between
/// light and dark is off on every frame, to the same side.
fn coat_past(color: vec3<f32>, base: vec2<i32>, before: vec2<f32>, finer: vec2<f32>, rests: f32, travel: f32) -> vec4<f32> {
    var coat: Coat;
    coat.low = vec3<f32>(1.0e9);
    coat.high = vec3<f32>(-1.0e9);
    // Sixteen places on a spiral, each turned from the last by the golden angle, so
    // that no two lie on one line. Written out: no loop is left to a driver here.
    coat_look(&coat, base, before, finer, vec2<i32>(1, 0));
    coat_look(&coat, base, before, finer, vec2<i32>(-1, 1));
    coat_look(&coat, base, before, finer, vec2<i32>(0, -2));
    coat_look(&coat, base, before, finer, vec2<i32>(1, 2));
    coat_look(&coat, base, before, finer, vec2<i32>(-3, 0));
    coat_look(&coat, base, before, finer, vec2<i32>(2, -2));
    coat_look(&coat, base, before, finer, vec2<i32>(-1, 3));
    coat_look(&coat, base, before, finer, vec2<i32>(-2, -3));
    coat_look(&coat, base, before, finer, vec2<i32>(3, 1));
    coat_look(&coat, base, before, finer, vec2<i32>(-3, 1));
    coat_look(&coat, base, before, finer, vec2<i32>(2, -4));
    coat_look(&coat, base, before, finer, vec2<i32>(1, 4));
    coat_look(&coat, base, before, finer, vec2<i32>(-4, -2));
    coat_look(&coat, base, before, finer, vec2<i32>(4, -1));
    coat_look(&coat, base, before, finer, vec2<i32>(-3, 4));
    coat_look(&coat, base, before, finer, vec2<i32>(-1, -5));
    if (coat.seen < 4.0) {
        return vec4<f32>(color, 1.0);
    }
    let now = coat.now / coat.seen;
    let was = coat.was / coat.seen;
    let wrong = was - now;
    let far = abs(wrong);
    // How far the mean of so few hairs is off by chance alone. A coat that moves gives
    // way at once.
    let now_varies = max(coat.now_squares / coat.seen - now * now, vec3<f32>(0.0)) / coat.seen;
    let at_once = max(far - 0.7 * sqrt(now_varies), vec3<f32>(0.0));
    // One that rests has time to be sure: moved by chance on every frame, its hairs
    // never came to rest. But what is far beyond chance it takes whole, or a dye would
    // take the 32 frames of its past to show. Near the edge the wall shines through once
    // in many frames. The others see an even coat, so the past has a say in how
    // uneven it is.
    let was_varies = max(coat.was_squares / coat.seen - was * was, vec3<f32>(0.0)) / coat.seen;
    let when_sure = far * smoothstep(vec3<f32>(2.5), vec3<f32>(5.0), far / (sqrt(now_varies + was_varies) + 1.0e-5));
    let beyond = mix(at_once, when_sure, rests);
    // A pixel moved by sixteen hairs is as good as a few of its own frames, not as 32:
    // believed for that long, their chance stood in the coat as dark dots.
    let taken = rests * max_of(when_sure / (far + 1.0e-5));
    // Give the locks back some contrast where the old patch, after
    // averaging, still has much of this frame's variation. Limit the
    // detail to one standard deviation and leave a resting coat alone.
    let contrast = mix(0.2, 0.38, smoothstep(0.12, 0.45, was_varies.x / (now_varies.x + 1.0e-6)));
    let spread = sqrt(was_varies * coat.seen);
    let detail = clamp(color - was, -spread, spread);
    let moved = clamp(color + travel * contrast * detail - sign(wrong) * max(beyond - 0.004, vec3<f32>(0.0)), coat.low, coat.high);
    return vec4<f32>(moved, (1.0 - smoothstep(0.08, 0.24, max_of(beyond))) * (1.0 - 0.75 * taken));
}

/// This frame's samples added to the picture so far.
///
/// The past is clipped to what this frame says can be there: no further from
/// the mean of the nine samples around than twice what they are from it (their
/// standard deviation), and what a thin thing among them or a place that swings
/// adds. The past's own mean may be off by half as much: on rough ground a shadow
/// that has gone looks like one more dark stone, but not in the mean of many. On the
/// first frames of another size nothing is clipped (`t.keep.z`).
///
/// A sample counts for as much as it is near the middle of the shown pixel (a
/// Gaussian close to a Blackman-Harris window 3.3 pixels wide), so a sharp
/// picture grows out of coarse ones. A pixel whose past is gone or was clipped
/// takes the same Gaussian as wide as the drawn pixels: a narrow one gives the
/// pixel a sample fell on ten times what its neighbours get, and until all of
/// them have had one the picture is a grid of dots. While the camera moves a pixel
/// has one or two samples at any time, and a line or an edge that comes down the
/// screen was a row of dots for the same reason. Along it every sample is the same,
/// so along it the Gaussian stays wide until there are three.
@fragment
fn fs_gather(@builtin(position) position: vec4<f32>) -> @location(0) vec4<f32> {
    let uv = position.xy / t.size.zw;
    let finer = t.size.zw / t.size.xy;
    let cell = textureLoad(t_notes, drawn_pixel(vec2<i32>(uv * t.size.xy)), 0);

    // The motion goes over from one drawn pixel to the next, but not from one
    // thing to another.
    var motion = cell.xy * t.size.zw;
    let between = textureSampleLevel(t_notes, t_sampler, uv, 0.0).xy * t.size.zw;
    if (all(abs(between - motion) < vec2<f32>(0.25))) {
        motion = between;
    }
    var past: Past;
    let before = position.xy - motion;
    if (t.flags.x > 0.5 && all(before >= vec2<f32>(0.0)) && all(before <= t.size.zw)) {
        past = past_at(before);
    }
    let holds = textureGather(3, t_notes, t_sampler, uv);
    var may = vec2<f32>(max(-min(min(holds.x, holds.y), min(holds.z, holds.w)), 0.0), max(max(max(holds.x, holds.y), max(holds.z, holds.w)), 0.0));
    let swings = textureSampleLevel(t_unrest, t_sampler, uv, 0.0).a;
    let coat = cell.z < 0.0;
    may += 2.0 * swings + t.keep.z;
    if (coat) {
        may += 0.12;
    }
    // How much a coat rests: an animal that breathes does, one that turns does not. Of
    // eight frames of hairs drawn by chance a grain is left, at the edge above all, so
    // at rest it takes four times as many, and a read between two pixels costs it
    // next to none of them.
    let rests = select(0.0, 1.0 - smoothstep(0.4, 2.0, length(motion)), coat);
    let crisp = mix(past.crisp, 1.0, 0.85 * rests);
    // What swings takes twice as many samples to come to rest.
    var count = min(past.color.a * crisp * (1.0 - max(cell.z, 0.0)), t.keep.y * (1.0 + min(4.0 * swings, 1.0)) * (1.0 + 3.0 * rests));
    var unchanged: f32 = 1.0;
    if (t.flags.z > 0.5) {
        // A little of it is the frame's own jitter.
        let changed = min(textureSampleLevel(t_layers, t_sampler, uv, 0.0).g, 1.0);
        unchanged = 1.0 - changed * changed;
        may = may * unchanged;
    }

    let at = uv * t.size.xy + t.frame.xy;
    let base = vec2<i32>(floor(at));
    let part = at - vec2<f32>(base) - 0.5;
    let samples = nine_at(base);
    let nine = nine_in_ycocg(samples);
    // Every weight below is one side's times the other's.
    let across = vec3<f32>(-1.0, 0.0, 1.0) - part.x;
    let down = vec3<f32>(-1.0, 0.0, 1.0) - part.y;

    // How far the past may be from the mean; `may` is in what brightness is
    // measured in, the root of light.
    var column = exp(-0.5 * across * across);
    var row = exp(-0.5 * down * down);
    column /= sum_of_three(column);
    row /= sum_of_three(row);
    let mean = sum_of(nine, column, row);
    var color = to_ycocg(past.color.rgb);
    let level = sqrt(max(mean.x, 0.0));
    let darker = min(may.x, level);
    let more = select(darker * (2.0 * level - darker), may.y * (2.0 * level + may.y), color.x > mean.x);
    let unlike_mean = sqrt(max(squares_of(nine, column, row) - mean * mean, vec3<f32>(0.0)));
    let travel = select(0.0, smoothstep(1.5, 6.0, length(motion)), coat);
    if (coat && count > 0.0) {
        // What moves fast is kept for less long: its past is a little blurred.
        count *= 1.0 - 0.3 * smoothstep(1.0, 6.0, length(motion));
        let right = coat_past(color, base, before - part * finer, finer, rests, travel);
        color = right.xyz;
        count *= right.w;
    }
    let off = to_ycocg(past.around) - mean;
    let off_by = max(max_of(abs(off) / (select(1.0, 2.5, coat) * unlike_mean + 0.7 * more + 1.0e-4)), 1.0);
    color = color - off * (1.0 - 1.0 / off_by);
    let out_by = max(max_of(abs(color - mean) / (select(2.0, 4.0, coat) * unlike_mean + more + 1.0e-4)), 1.0);
    count = count / (off_by * out_by);

    // The kernel is as wide as a drawn pixel where nothing is left of the past,
    // and as a shown one from a whole sample on; along a line, where the picture
    // changes far less than across it, later. `news` is what a sample gives this
    // pixel; all the pixels of the screen together get 1 from it.
    let samples_left = count * unchanged;
    let changes = changes_of(nine) + past.changes + 1.0e-4;
    let across_it = clamp((changes / changes.yx - 0.3) / 0.6, vec2<f32>(0.0), vec2<f32>(1.0));
    let sure = mix(across_it, vec2<f32>(1.0), clamp((samples_left - 1.5) / 1.5, 0.0, 1.0));
    let narrow = mix(vec2<f32>(1.0), finer * finer, clamp(samples_left, 0.0, 1.0) * sure);
    let near_across = exp(-2.29 * narrow.x * across * across);
    let near_down = exp(-2.29 * narrow.y * down * down);
    let near = sum_of_three(near_across) * sum_of_three(near_down);
    // A fast turn gives each pixel very few samples. Share the nine
    // already here, with the wider, jitter-centred weights used above.
    let rim = cell.z < -1.5 && rests < 0.5;
    let close = sum_of(nine, near_across, near_down) / near;
    let fresh = mix(close, mean, select(0.65 * travel, 1.0, rim));
    let news = near * (2.29 / 3.14159265) * sqrt(narrow.x * narrow.y) / (finer.x * finer.y);
    // Where a spark or a sprite changed, that share of what the past is worth
    // goes, however many samples are in it.
    count = count * unchanged * news / (news + count * (1.0 - unchanged) + 1.0e-12);
    if (count <= 0.0) {
        return vec4<f32>(unbounded(from_ycocg(fresh)), news);
    }
    let kept = mean + (color - mean) / out_by;
    var shown = from_ycocg(mix(kept, fresh, news / (count + news)));
    // The cubic swings past an edge, and what is `bounded` ends at 1: beside a
    // lamp that would be light without end, and its glow would fill the screen.
    // So nothing gets more light than the brightest around, and only what is held is
    // measured by the past. Not a little more either: every pixel of a small lamp has
    // an edge beside it and would take that on every frame, on top of the last one's.
    let brightest = select(top_of_nine(samples), max(top_of_nine(samples), past.top), more > 0.0);
    shown *= min(brightest / max(top_of(shown), 1.0e-6), 1.0);
    return vec4<f32>(unbounded(shown), select(count + news, -(count + news), rim));
}

// --- The end ----------------------------------------------------------------

fn shown_at(at: vec2<i32>) -> vec4<f32> {
    let pixel = textureLoad(t_picture, clamp(at, vec2<i32>(0), vec2<i32>(t.size.zw) - 1), 0);
    return vec4<f32>(bounded(pixel.rgb), pixel.a);
}

fn shown_between(at: vec2<f32>) -> vec3<f32> {
    return bounded(textureSampleLevel(t_picture, t_sampler, at / t.size.zw, 0.0).rgb);
}

/// The average of many samples is a little soft. Each pixel is moved away from
/// the mean of its four neighbours, and no further than the brightest and the
/// darkest of them: edges come back and nothing gets a halo. One that has less
/// than two samples yet is moved the less: there is nothing to give back, and a
/// grain would only stand out more.
@fragment
fn fs_sharpen(@builtin(position) position: vec4<f32>) -> @location(0) vec4<f32> {
    let pixel = vec2<i32>(position.xy);
    let here = textureLoad(t_picture, pixel, 0);
    let c = bounded(here.rgb);
    let n = shown_at(pixel + vec2<i32>(0, -1));
    let s = shown_at(pixel + vec2<i32>(0, 1));
    let w = shown_at(pixel + vec2<i32>(-1, 0));
    let e = shown_at(pixel + vec2<i32>(1, 0));
    let around = n.rgb + s.rgb + w.rgb + e.rgb;
    // One gap can put the wall on a dark hair or the hair on the wall.
    // Resolve the moving rim and its immediate neighbours only on the
    // way to the screen. The next frame still gets the unfiltered coat.
    if (min(here.a, min(min(n.a, s.a), min(w.a, e.a))) < 0.0) {
        let nw = shown_between(position.xy + vec2<f32>(-1.4, -1.4));
        let ne = shown_between(position.xy + vec2<f32>(1.4, -1.4));
        let sw = shown_between(position.xy + vec2<f32>(-1.4, 1.4));
        let se = shown_between(position.xy + vec2<f32>(1.4, 1.4));
        let rim = (nw + ne + sw + se + 0.5 * around + c) * (1.0 / 7.0);
        return vec4<f32>(unbounded(rim), 1.0);
    }
    let low = min(min(min(n.rgb, s.rgb), min(w.rgb, e.rgb)), c);
    let high = max(max(max(n.rgb, s.rgb), max(w.rgb, e.rgb)), c);
    let sharper = c + (c - around * 0.25) * t.frame.w * min(here.a * 0.5, 1.0);
    return vec4<f32>(unbounded(clamp(sharper, low, high)), 1.0);
}
