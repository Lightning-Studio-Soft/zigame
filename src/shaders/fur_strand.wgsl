// The coat's look. No bindings: a compute shader can use this file as fur.wgsl does.
// strand_wave   rest-space bend added to the hair's curve
// strand_at     is there hair at this spot of this shell, and which one
// strand_normal the normal to light it with: locks are round
// strand_color  linear albedo      strand_ambient, strand_light  radiance from the sky, response to one unit light
// N, T (along the hair), V and L are world unit vectors.
struct StrandAt {
    uv: vec2<f32>,      // of the root
    du: vec2<f32>, dv: vec2<f32>,       // dpdx and dpdy of uv
    px: vec3<f32>, py: vec3<f32>,       // dpdx and dpdy of the world position
    along: vec3<f32>,   // way the hair runs here, world
    height: f32,        // of the shell along the hair, metres
    cut: f32,           // length of the hair here, metres
    state: vec3<f32>,   // wet, dirt, smooth: 0 hangs in locks .. 1 brushed out, no locks
    size: vec3<f32>,    // hairs across one UV tile, root and tip width as a share of their spacing
    comb: vec2<f32>,    // clump, curl
    dither: f32,        // 0..1, other for every pixel and layer, and every frame while smoothing over time is on
    spacing: f32,       // original samples per shell. Zero or one keeps the authored look.
    gap: f32,           // metres of hair from one shell to the next. Zero closes nothing.
};

struct Strand {
    covered: bool,
    h: f32,             // 0 root .. 1 tip of this hair
    pigment: f32,
    wet: f32,
    dirt: f32,
    big: f32,           // 0 short plush .. 1 long locks
    nap: f32,           // 1 clipped fur, a few millimetres long
    deep: f32,          // light that gets down to here
    bulge: vec3<f32>,   // away from the middle of the lock
    turn: vec3<f32>,    // this hair's own way, -0.5..0.5
    ridge: f32,         // 1 on the back of a wet lock, where the water shines
};

fn strand_wave(p: vec3<f32>, n: vec3<f32>, h: f32, comb: vec2<f32>) -> vec3<f32> {
    let lock = sin(34.0 * p.yzx + 13.0 * p.zxy + comb.y * h * 5.0);
    return (lock - n * dot(lock, n)) * (0.10 * comb.x + 0.10 * comb.y);
}

fn strand_hash(p: vec2<f32>) -> vec2<f32> {
    let key = bitcast<vec2<u32>>(vec2<i32>(p));
    let n = (key.x * 1597334677u) ^ (key.y * 3812015801u);
    let m = (n ^ (n >> 16u)) * 2246822519u;
    let bits = m ^ (m >> 13u);
    return vec2<f32>(f32(bits & 0xffffu), f32(bits >> 16u)) / 65536.0;
}

// Soft lumps, 0..1, of two kinds that know nothing of each other.
fn strand_two_lumps(p: vec2<f32>) -> vec2<f32> {
    let c = floor(p); let k = fract(p); let s = k * k * (3.0 - 2.0 * k);
    return mix(mix(strand_hash(c), strand_hash(c + vec2<f32>(1.0, 0.0)), s.x), mix(strand_hash(c + vec2<f32>(0.0, 1.0)), strand_hash(c + vec2<f32>(1.0, 1.0)), s.x), s.y);
}

fn strand_lumps(p: vec2<f32>) -> f32 { return strand_two_lumps(p).x; }

// Fine strokes along `run`, -0.5..0.5, of two kinds: lumps drawn out along the comb. Soft all round: a search for the nearest tuft would draw
// the borders between tufts, and short fur with borders is a lizard's skin.
fn strand_strokes(p: vec2<f32>, run: vec2<f32>) -> vec2<f32> {
    let sum = strand_two_lumps(p - 2.0 * run) + 2.0 * strand_two_lumps(p - run) + 2.4 * strand_two_lumps(p) + 2.0 * strand_two_lumps(p + run) + strand_two_lumps(p + 2.0 * run);
    return clamp((sum / 8.4 - 0.5) * 2.2, vec2<f32>(-0.5), vec2<f32>(0.5));
}

struct Lock { centre: vec2<f32>, id: vec2<f32>, edge: f32, beside: f32, near: f32 };

// Keep the two closest centres in squared distance. The nine calls
// below are in the original tie-breaking order, with no divergent loop.
struct Neighbours {
    best: f32, second: f32, centre: vec2<f32>, other: vec2<f32>, id: vec2<f32>,
};

fn strand_visit(pair: Neighbours, c: vec2<f32>, p: vec2<f32>, flow: vec2<f32>, long: f32) -> Neighbours {
    let at = c + 0.12 + 0.76 * strand_hash(c);
    let w = at - p;
    let along = dot(w, flow);
    let wide = dot(w, vec2<f32>(-flow.y, flow.x));
    let d = along * along * long + wide * wide * 1.35;
    let first = d < pair.best;
    let other = select(pair.other, select(at, pair.centre, first), d < pair.second);
    return Neighbours(min(pair.best, d), min(pair.second, max(pair.best, d)),
                      select(pair.centre, at, first), other, select(pair.id, c, first));
}

// The nearest lock. `long`: how much a step along `flow` counts, small for long, narrow locks. edge: 0 on the border between two locks. near: how far to its middle.
// beside: 1 where that border runs along the hair, 0 where one lock lies over the next.
fn strand_lock(p: vec2<f32>, flow: vec2<f32>, long: f32) -> Lock {
    let cell = floor(p); let cross = vec2<f32>(-flow.y, flow.x);
    var pair: Neighbours;
    pair.best = 81.0; pair.second = 81.0;
    pair = strand_visit(pair, cell + vec2<f32>(-1.0, -1.0), p, flow, long);
    pair = strand_visit(pair, cell + vec2<f32>(0.0, -1.0), p, flow, long);
    pair = strand_visit(pair, cell + vec2<f32>(1.0, -1.0), p, flow, long);
    pair = strand_visit(pair, cell + vec2<f32>(-1.0, 0.0), p, flow, long);
    pair = strand_visit(pair, cell + vec2<f32>(0.0, 0.0), p, flow, long);
    pair = strand_visit(pair, cell + vec2<f32>(1.0, 0.0), p, flow, long);
    pair = strand_visit(pair, cell + vec2<f32>(-1.0, 1.0), p, flow, long);
    pair = strand_visit(pair, cell + vec2<f32>(0.0, 1.0), p, flow, long);
    pair = strand_visit(pair, cell + vec2<f32>(1.0, 1.0), p, flow, long);
    var o: Lock;
    o.centre = pair.centre;
    o.id = pair.id;
    o.near = sqrt(pair.best);
    o.edge = sqrt(pair.second) - o.near;
    let other = pair.other;
    let b = other - o.centre; let k = dot(b, cross);
    o.beside = k * k / max(dot(b, b), 1e-6);
    return o;
}

// Where the hair at p was rooted, if its lock has drawn together sideways by `pull`, and lengthways by `both` of that.
fn strand_root(p: vec2<f32>, centre: vec2<f32>, flow: vec2<f32>, pull: f32, both: f32) -> vec2<f32> {
    let off = p - centre; let cross = vec2<f32>(-flow.y, flow.x);
    return centre + flow * (dot(off, flow) / (1.0 - both * pull)) + cross * (dot(off, cross) / (1.0 - pull));
}

// Water draws the hair into thin locks side by side, all along the comb. They are laid out in the frame of their big lock, where the comb is nearly straight.
fn strand_string(p: vec2<f32>, id: vec2<f32>, centre: vec2<f32>, flow: vec2<f32>, fine: f32) -> Lock {
    let cross = vec2<f32>(-flow.y, flow.x); let off = p - centre;
    let mine = strand_hash(id + 2300.0);
    let run = dot(off, flow); let wide = dot(off, cross);
    let across = wide * fine + mine.x + 1.9 * (sin(wide * 2.1 + mine.y * 40.0) * 0.32 + sin(run * 1.3 + mine.y * 6.0) * 0.22);
    let i = floor(across); let one = strand_hash(vec2<f32>(i, 3.0) + id * 37.0);
    let along = run * 0.22 + one.x; let j = floor(along);
    let mid = 0.5 + (one.y - 0.5) * 0.3;
    var o: Lock;
    o.centre = p + flow * ((j + 0.5 - along) / 0.22) + cross * ((i + mid - across) / fine);
    o.id = vec2<f32>(i, j) + id * 19.0;
    o.near = abs(across - i - mid) / select(1.0 - mid, mid, across - i < mid);
    o.edge = 1.0 - o.near; o.beside = 1.0;
    return o;
}

fn strand_at(a: StrandAt) -> Strand {
    var o: Strand;
    o.covered = false; o.wet = a.state.x; o.dirt = a.state.y;
    if (a.cut < 0.0006 || a.height > a.cut || a.height < 0.0) { return o; }
    let det0 = a.du.x * a.dv.y - a.du.y * a.dv.x;
    let det = select(det0, 1e-14, abs(det0) < 1e-14);
    let pu = (a.px * a.dv.y - a.py * a.du.y) / det; let pv = (a.py * a.du.x - a.px * a.dv.x) / det;
    let per_lock = 8.0 * a.size.x / 900.0;
    let broad = sqrt(length(pu) * length(pv)) * per_lock / a.size.x;            // metres of skin that a small lock grows on
    let slim = a.cut / max(broad, 1e-6);                                        // how much longer a hair is than its lock is broad
    // Water and mud glue the hairs together, however well they were brushed. Hair shorter than a lock is wide cannot lie down in locks: it stays the coat it is, only dark and flat.
    let reaches = smoothstep(0.5, 2.0, slim);
    let clump = mix(a.comb.x * (1.0 - a.state.z), 1.0, max(a.state.x, 0.6 * a.state.y) * mix(0.3, 1.0, reaches));
    let foot = sqrt(max(length(a.du) * length(a.dv), 1e-12)) * a.size.x;        // hairs a pixel spans
    let big = smoothstep(0.006, 0.042, a.cut);                                  // short fur is plush, long fur falls in locks
    // From a centimetre and a half on the small locks show, as in the coat of a teddy bear; the big ones need long hair. Shorter hair parted into locks is
    // a field of little plates.
    let damp = smoothstep(0.15, 0.65, a.state.x);                               // wet hair falls in locks when it is shorter
    let mid = max(big, smoothstep(mix(0.014, min(0.014, 0.4 * broad), damp), mix(0.034, min(0.034, 1.5 * broad), damp), a.cut));
    // A dry coat is one coat: its hairs draw together only on their way to the tips, and the gaps between the points are filled with paler underfur. Locks that part all the
    // way down to the skin are feathers. They come with a clump near 1 and with water and mud.
    let tied = smoothstep(0.80, 1.0, clump);
    let plush = smoothstep(0.002, 0.010, a.cut);                                // the shortest hair is plain velvet, without locks
    let rise = a.height / a.cut;

    // The way the hair is combed, seen in the texture.
    // Solved with both texture axes at once: on an ear's rim or a tail's end they are far from square to each other, and hair would lie across its comb.
    let uu = dot(pu, pu); let uv = dot(pu, pv); let vv = dot(pv, pv); let au = dot(a.along, pu); let av = dot(a.along, pv);
    let run = vec2<f32>(au * vv - av * uv, av * uu - au * uv) / max(uu * vv - uv * uv, 1e-12);
    let flow = select(vec2<f32>(1.0, 0.0), normalize(run), dot(run, run) > 1e-9);

    // Hairs draw together into locks as they rise: big locks first, small ones inside them. A big lock grows on a round patch of skin, 2.5 cm across, and ends in one
    // point, so the points lie over the next locks. From a long strip that only narrows sideways no point ever comes, and the coat breaks into chips.
    // One size everywhere: a size that follows the length makes the pattern slide where the length changes, and that draws rings.
    let lock_uv = a.uv * a.size.x / per_lock;
    let warp = vec2<f32>(strand_lumps(lock_uv * 0.13 + 3.0), strand_lumps(lock_uv * 0.13 + 41.0)) - 0.5;      // wide, strong bends: locks of all sizes, or they sit in rows like scales. Bends any closer together fold over and draw thumbprints
    let sway = vec2<f32>(-flow.y, flow.x) * (sin(rise * 3.6 + warp.x * 12.0) * a.comb.y * (1.0 - a.state.z) * rise * rise * 1.2 * big);
    let wide = (lock_uv + warp * 3.2) / 2.8 + sway * 0.5;
    let tuft = strand_lock(wide, flow, 0.45);
    // Clipped fur is too short for locks: evenly coloured and evenly long it is felt. Its hairs lie side by side in fine strokes along the comb,
    // and a stroke is a little longer or shorter, paler or darker than the next, and turned a little aside. A lid's down is shorter still and stays smooth.
    let nap = smoothstep(0.0010, 0.0026, a.cut) * (1.0 - mid);
    var stroke = vec2<f32>(0.0);
    // The shorter, the finer the strokes and the less of each. Two sizes that fade into each other: one that follows the length slides where that changes.
    let longer = smoothstep(0.0035, 0.0075, a.cut);
    if (nap > 0.0) {
        let place = lock_uv + warp * 0.6;
        if (longer < 1.0) { stroke = strand_strokes(place * 10.0 + 31.0, flow * 1.2) * (0.6 * (1.0 - longer)); }
        if (longer > 0.0) { stroke += strand_strokes(place * 5.5, flow * 1.2) * longer; }
        stroke *= nap;
    }
    let low = 1.0 - 0.4 * (0.5 * nap - stroke.x);                               // of the stroke, against the longest
    let span = length(pu) * per_lock / a.size.x;                                // metres across a small lock
    let glued = a.state.x > 0.18 + 0.40 * strand_hash(tuft.id + 510.0).x && mid > 0.05;      // one big lock after the other gives in to the water
    let soaked = select(0.0, smoothstep(0.0, 0.6, a.state.x), glued);
    let tug = min(clump * mix(0.75, 0.9, tied), 1.0 * a.cut / (2.8 * span)) * big;       // the hair of one round patch of skin runs together into one point; short hair cannot reach that far
    let pull = clamp(tug * rise, 0.0, 0.58);
    let lp = strand_root(wide, tuft.centre, flow, pull, 0.75) * 2.8 + sway * 0.5;
    let strung = glued && slim > mix(0.75, 1.15, strand_hash(tuft.id + 830.0).x);  // the shortest hair makes no strings but small pointed tufts
    // Thin locks beside each other in a small one. Water makes them as thin as the hair is short: broad ones of short hair are worms.
    let fine = mix(2.6, 1.4, big) * select(1.0, clamp(2.5 / slim, 1.0, 2.5), strung);
    var lock: Lock;
    if (strung) { lock = strand_string(lp, tuft.id, tuft.centre * 2.8 + sway * 0.5, flow, fine); } else {
        let small = select(1.0, 1.3, glued);
        lock = strand_lock(lp * small, flow, 0.30);
        lock.centre /= small;
    }
    let seed = strand_hash(lock.id + 700.0);
    let gather = clamp((clump * mix(0.45 * plush, 1.0, mid) + 0.55 * a.state.x * reaches) * rise * mix(1.0, sqrt(rise), big * (1.0 - tied)) * (0.6 + 0.8 * seed.x), 0.0, mix(mix(0.88, 0.80, big * (1.0 - tied)), 0.93, soaked));
    let off = lp - lock.centre;
    let root = strand_root(lp, lock.centre, flow, gather, 0.12);

    // When a shell stands for several layers, use the footprint directly.
    // Random rounding changes the whole hair on every roll. Fade from the
    // authored sampling as layers combine, keeping close cuts unchanged.
    let spacing = clamp(a.spacing, 1.0, 5.0);
    let grouped = min(spacing - 1.0, saturate((a.cut - 0.012) * 125.0));
    var step = max(1.0, foot * 1.7);
    if (grouped < 1.0) {
        let cell = exp2(floor(max(0.0, log2(foot * 1.5) + 0.35) + a.dither));
        step = mix(cell, step, grouped);
    }
    // Hair that lies down is a streak along its own path in every shell, or it looks matted: the shells are further apart than a hair is thick.
    // Its path: along the comb by the shells, and sideways into its locks.
    let up = normalize(cross(a.px, a.py) + vec3<f32>(1e-12)); let rise_n = dot(a.along, up); let lie = sqrt(max(1.0 - rise_n * rise_n, 0.0));
    let beside = vec2<f32>(-flow.y, flow.x);
    let aside = -(dot(wide - tuft.centre, beside) * 2.8 * tug / (1.0 - pull) + dot(off, beside) * gather / max(rise, 0.05) / (1.0 - gather)) / ((1.0 - pull) * (1.0 - gather));
    let way = normalize(flow * max(a.cut * lie / span, 0.2) + beside * aside);
    let rel = (root - lock.centre) * per_lock / step;
    let grid = vec2<f32>(dot(rel, way) / (1.0 + 16.0 * lie * big), dot(rel, vec2<f32>(-way.y, way.x)));
    let id = floor(grid) + lock.id * 53.0;
    // Average some of the variation within a lock once hairs are subpixel.
    let blend = 0.5 * grouped * big * saturate(foot);
    let r = mix(strand_hash(id + 300.0), vec2<f32>(0.5), blend);
    let r2 = mix(strand_hash(id + 9100.0), vec2<f32>(0.5), blend);
    let bunch = strand_lumps(root * 9.0) * 0.6 + strand_lumps(root * 3.5 + 19.0) * 0.4;      // a few hairs together: wisps finer than a lock
    let rim = tuft.edge - 1.0 * tuft.near * pull / (1.0 - pull);                // how far inside its patch this hair is rooted
    let ends = smoothstep(0.0, 0.5, lock.edge);
    let point = mix(1.0, (0.8 + 0.20 * smoothstep(0.0, 0.50, rim)) * (0.94 + 0.06 * ends), big * clump) * mix(1.0, 0.86 + 0.14 * ends, (mid - big) * clump);      // locks end in points; much shorter edges than this make terraces, and the coat looks chopped
    let own = a.cut * point * mix(1.0, 0.78 + 0.22 * seed.y - 0.4 * soaked * (1.0 - seed.y), mid) * mix(1.0 - (0.10 + 0.10 * plush) * r.x, (0.76 + 0.24 * r.x) * (0.92 + 0.16 * bunch), mix(0.2, 1.0, big)) * low * (1.0 - 0.30 * soaked * lock.near * lock.near);
    let p = a.height / own;
    if (p > 1.0) { return o; }
    let at = fract(grid) - 0.5 - (r2 - 0.5) * 0.4;
    // Include the hair that would have occupied the gap to the next
    // sample. A slightly broader footprint keeps thin edges connected.
    let thick = (0.56 + 0.04 * min(2.0, spacing - 1.0)) * mix(a.size.y, a.size.z, pow(p, 1.4));
    let soft = max(foot / step / (1.0 - gather), 0.12);
    var cover = clamp((thick - length(at)) / soft + 0.5, 0.0, 1.0);
    let parted = min(clump * 1.6, 1.0) * mix(1.0, smoothstep(0.25, 0.80, rise), big * (1.0 - tied));
    cover *= mix(1.0, smoothstep(-0.04, 0.10, lock.edge + (r.y - 0.5) * 0.24 - gather * mix(0.40, 1.0, soaked) * rise * lock.beside), smoothstep(0.10, 0.70, mid) * parted) * mix(1.0, smoothstep(-0.04, 0.08, rim + (r2.x - 0.5) * 0.45), smoothstep(0.10, 0.70, big) * parted);    // short fur and brushed fur have no parts. The hairs of a lock stop at uneven depths (0.45): one sharp outline makes it a feather
    // The undercoat hides the skin. Heavy locks part down to it, so there the lowest shell is closed, wherever it stands.
    let under = mix(9.0, a.height / max(a.gap, 1e-6) - 0.75, min(4.0 * max(a.state.x, a.state.y), 1.0));
    cover = mix(1.0, cover, smoothstep(0.0, 1.0, min(min((p - 0.02) / 0.14, (a.height - 0.0005) / 0.0012), under)));
    // The chance of missing every sample is the product of their misses.
    if (spacing > 1.0) { cover = 1.0 - pow(1.0 - cover, spacing); }
    // Dither the boundary of the strand. A trace of coverage at the tip
    // should not throw a lone opaque pixel onto the background.
    let threshold = mix(max(a.dither, 0.02), 0.40 + 0.20 * a.dither, grouped);
    if (cover <= threshold) { return o; }

    let side = normalize(pu + vec3<f32>(1e-9)); let down = normalize(pv + vec3<f32>(1e-9));
    o.covered = true;
    o.h = p;
    o.big = big;
    o.nap = nap;
    o.pigment = mix(1.0, (0.68 + 0.64 * r.x) * (0.66 + 0.68 * bunch) * (0.84 + 0.32 * seed.y) * (0.91 + 0.18 * strand_hash(tuft.id + 77.0).x), mix(0.15 + 0.30 * plush, 1.0, mid)) * (1.0 + 0.55 * stroke.x);
    o.deep = mix(mix(0.80 - 0.25 * plush, mix(0.53, 0.46, tied), mid), 1.0, pow(min(mix(p, rise, 0.65 * big) * 1.05, 1.0), mix(0.8, 0.95, big))) * mix(1.0, mix(0.78, 1.0, smoothstep(0.0, 0.25, lock.edge)), mid * lock.beside * (1.0 - 0.5 * p)) * low;
    let far = off * 0.5 * mid + (wide - tuft.centre) * 0.45 * big;
    o.bulge = (side * far.x + down * far.y) * (1.3 * (1.0 - 0.5 * soaked) * smoothstep(0.1, 0.8, rise)) + (side * beside.x + down * beside.y) * (0.9 * stroke.y);
    o.turn = (vec3<f32>(r.y, r2.x, r2.y) - 0.5) * (1.0 - 0.6 * soaked);
    let sleek = soaked * select(0.35, mix(0.4, 1.0, smoothstep(1.0, 3.5, slim)), strung);  // a long string shines along its whole back, a short one little, a small tuft hardly
    o.ridge = sleek * smoothstep(0.26, 0.0, abs(lock.near - 0.15)) * smoothstep(0.25, 0.65, strand_lumps(vec2<f32>(dot(lp, flow) * 1.3, seed.y * 90.0))) * (0.3 + 0.9 * seed.x) * rise * smoothstep(0.002, 0.012, a.cut);
    o.bulge += (side * beside.x + down * beside.y) * (sleek * dot(off, beside) * fine * mix(0.45, 1.0, big));
    return o;
}

fn strand_normal(hair: Strand, n: vec3<f32>, t: vec3<f32>) -> vec3<f32> {
    return normalize(n + hair.bulge + t * 0.30);
}

fn strand_color(hair: Strand, dye: vec3<f32>, root: vec3<f32>, tip: vec3<f32>) -> vec3<f32> {
    let clean = dye * mix(root, tip, smoothstep(0.05, 1.0, hair.h)) * hair.pigment;
    let grimy = mix(clean * vec3<f32>(0.42, 0.33, 0.24), vec3<f32>(0.027, 0.0175, 0.011) * (0.55 + 0.54 * hair.pigment), 0.94);      // mud hides the coat's own colour
    let coat = mix(clean, grimy, saturate(hair.dirt * (0.9 + 0.4 * hair.turn.y)));
    let grey = max(dot(coat, vec3<f32>(0.3, 0.5, 0.2)), 1e-4);
    return coat * mix(vec3<f32>(1.0), 0.29 * pow(max(coat / grey, vec3<f32>(0.02)), vec3<f32>(0.16)), hair.wet);      // wet hair is darker and its colour deeper, but it stays that colour
}

// Pale hair passes light on from hair to hair, so its depths stay light; dark hair swallows it, and so does wet hair.
fn strand_deep(hair: Strand, color: vec3<f32>) -> f32 {
    return pow(hair.deep, mix(mix(1.0, 0.45, smoothstep(0.08, 0.55, dot(color, vec3<f32>(0.3, 0.5, 0.2)))), 1.25, hair.wet));
}

// What shines through the hair or comes back out of it, coloured by it. Mud lets none through.
fn strand_glow(hair: Strand, color: vec3<f32>) -> vec3<f32> { return sqrt(color) * (1.0 - 0.85 * hair.dirt) * (1.0 - 0.6 * hair.wet); }

// sky: light from around, for the normal strand_normal gives. The water on a lock mirrors it.
fn strand_ambient(hair: Strand, color: vec3<f32>, sky: vec3<f32>, n: vec3<f32>, v: vec3<f32>) -> vec3<f32> {
    let edge = pow(1.0 - saturate(dot(n, v)), 2.5);
    let mirror = min(2.0, 11.0 * hair.ridge * hair.ridge * (0.10 + edge) * smoothstep(-0.2, 0.9, n.y + 0.60));      // what is above, in the water on a lock
    return sky * (vec3<f32>(mirror) + color * strand_deep(hair, color) + strand_glow(hair, color) * (0.25 * edge * hair.h));
}

fn strand_light(hair: Strand, color: vec3<f32>, n: vec3<f32>, t0: vec3<f32>, v: vec3<f32>, l: vec3<f32>, shadow: f32, shine: f32) -> vec3<f32> {
    let t = normalize(t0 + hair.turn * 0.6);
    let nl = dot(strand_normal(hair, n, t0), l);
    let tl = dot(t, l); let tv = dot(t, v);
    let sl = sqrt(max(0.0, 1.0 - tl * tl)); let sv = sqrt(max(0.0, 1.0 - tv * tv));
    let diffuse = color * saturate((nl + 0.40) / 1.40) * mix(0.55, 1.0, sl);
    let shift = hair.turn.z * 0.16;                                             // two glints: white on the surface, coloured from inside the hair
    let outer = saturate(sl * sv - (tl + 0.08 + shift) * tv);
    let inner = saturate(sl * sv - (tl - 0.14 + shift) * tv);
    let glint = (vec3<f32>(0.045) * pow(outer, mix(90.0, 220.0, hair.wet)) * (1.0 + 5.0 * hair.wet * smoothstep(0.15, 0.45, hair.turn.y)) * (1.0 - 0.8 * hair.dirt) + strand_glow(hair, color) * 0.18 * pow(inner, 20.0)) * shine * 3.0 * smoothstep(-0.1, 0.5, nl) * mix(0.25 + 0.30 * hair.nap, 1.0, hair.big);
    let between = v + l; let th = dot(t0, between) * inverseSqrt(max(dot(between, between), 1e-8));     // the water on a lock: a line of light along its back
    let water = pow(max(1.0 - th * th, 0.0), 130.0) * 1.3 * shine * hair.ridge * smoothstep(-0.05, 0.25, nl) * (1.0 - 0.8 * hair.dirt);
    let edge = pow(1.0 - saturate(dot(n, v)), 2.5);
    let through = strand_glow(hair, color) * edge * hair.h * 0.60 * pow(saturate(0.6 - 0.5 * dot(v, l)), 2.0);
    return ((diffuse + glint) * strand_deep(hair, color) + through + vec3<f32>(water)) * shadow;
}
