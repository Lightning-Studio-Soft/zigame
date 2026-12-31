// FurIn shares the instance stream, repurposing the normal and material
// lanes. See pushFur. Shadow and colour use exactly the same curve.
@group(1) @binding(8) var fur_shape: texture_2d<f32>;
@group(1) @binding(9) var fur_color: texture_2d<f32>;
@group(1) @binding(10) var fur_state: texture_2d<f32>;
@group(1) @binding(11) var fur_sampler: sampler;
// How high the undercoat stands over every corner of the mesh, in metres (`fur/undercoat.zig`).
@group(1) @binding(13) var<storage, read> fur_undercoat: array<f32>;
@group(2) @binding(0) var<storage, read> fur_joints: array<mat4x4<f32>>;

struct FurIn {
    @location(0) position: vec3<f32>,
    @location(1) normal: vec3<f32>,
    @location(2) uv: vec2<f32>,
    @location(3) c0: vec4<f32>,
    @location(4) c1: vec4<f32>,
    @location(5) c2: vec4<f32>,
    @location(6) c3: vec4<f32>,
    @location(7) size: vec4<f32>,
    @location(8) comb: vec4<f32>,
    @location(9) wind: vec4<f32>,
    @location(10) root: vec4<f32>,
    @location(11) controls: vec4<f32>,
    @location(12) tip: vec4<f32>,
    @location(13) taps: vec4<u32>,
    @builtin(instance_index) layer: u32,
    @builtin(vertex_index) corner: u32,
};

// How much of its fluff the hair has lost to water, or half of it to mud; all of it well before it is soaked through. Heavy hair lies on the skin,
// hangs down and heeds no breeze. It gets no longer by that. `curve` in fur/surface.zig and `heavy` in fur/maps.zig are the same for the tools.
const HEAVY_FLAT = vec2<f32>(0.55, 0.76);   // of a hair a centimetre long, and of one of four
const HEAVY_HANG: f32 = 2.2;
const HEAVY_BEND: f32 = 1.3;
fn fur_heavy(state: vec2<f32>) -> f32 { return max(smoothstep(0.0, 0.6, state.x), 0.45 * state.y); }

// The outermost shell in a shadow map stands at this share of the hair, but for a full coat, which has them all there.
const FUR_THROWS: f32 = 0.55;

struct Shell {
    @builtin(position) @invariant clip: vec4<f32>,
    @location(0) world: vec3<f32>,
    @location(1) normal: vec3<f32>,
    @location(2) uv: vec2<f32>,
    @location(3) @interpolate(flat) size: vec4<f32>,
    @location(4) @interpolate(flat) comb: vec4<f32>,
    @location(5) @interpolate(flat) controls: vec4<f32>,
    @location(6) @interpolate(flat) root: vec3<f32>,
    @location(7) @interpolate(flat) tip: vec3<f32>,
    @location(8) tangent: vec3<f32>,
    // How high off the skin this shell is, and the length the shells of this triangle are drawn for.
    @location(9) height: vec2<f32>,
    @location(10) @interpolate(flat) sample_info: vec2<f32>,
    // Where the skin is that this hair grows from, and how high off it the coat's own shadow begins, as a share of the hair's length.
    @location(11) skin: vec4<f32>,
    // How high the undercoat is there, in metres.
    @location(12) under: f32,
};

fn fur_tap(packed_uv: u32) -> f32 {
    return textureSampleLevel(fur_shape, fur_sampler, unpack2x16unorm(packed_uv), 0.0).a;
}

fn fur_unit(v: vec3<f32>) -> vec3<f32> {
    return v * inverseSqrt(max(dot(v,v), 1e-12));
}

// controls.z is the fractional layer budget, controls.w the jittered
// index. A zero budget carries the original fixed height in controls.w.
fn fur_count(budget: f32, cut: f32) -> f32 {
    return max(6.0, budget * clamp(sqrt(cut / 0.08), 0.36, 1.0));
}

// Where a shell stands, as a share of `reach`. Beside a cut both the short and the long hair hang on the
// same triangles. There the shells stand in the short hair as close as in the rest of the cut, and the others share the length above it. Spread evenly
// up to the long tips they miss the short hair, and a bare line runs along the triangles.
fn fur_height(v: FurIn, low: f32, reach: f32) -> f32 {
    if (v.controls.z == 0.0) { return v.controls.w; }
    let all = fur_count(v.controls.z, reach);
    let count = select(min(fur_count(v.controls.z, low), 0.7 * all), all, low >= reach);
    let step = all - v.controls.w;
    if (step <= count) { return max(step / count, -0.02) * low / max(reach, 1e-6); }
    return mix(low / reach, 1.0, (step - count) / (all - count));
}

fn shell_vertex(v: FurIn, m: mat4x4<f32>) -> Shell {
    let shape = textureSampleLevel(fur_shape, fur_sampler, v.uv, 0.0);
    // The expanded envelope preserves a sharp cut crossing a triangle.
    // Do not expand direction, colour or state past their own texels.
    let around = vec4<f32>(fur_tap(v.taps.x), fur_tap(v.taps.y), fur_tap(v.taps.z), fur_tap(v.taps.w));
    let reach = max(shape.a, max(max(around.x, around.y), max(around.z, around.w)));
    // The shortest hair near here, bare skin aside.
    let bare = 0.0006 / v.size.x;
    let hairs = select(around, vec4<f32>(reach), around < vec4<f32>(bare));
    let least = min(select(shape.a, reach, shape.a < bare), min(min(hairs.x, hairs.y), min(hairs.z, hairs.w)));
    // A length that only changes a little is no cut, and shells a millimetre apart miss nothing.
    let even = max(smoothstep(0.3, 0.7, least / max(reach, 1e-6)), 1.0 - smoothstep(0.0008, 0.0018, reach * v.size.x / fur_count(v.controls.z, reach * v.size.x)));
    let low = select(mix(least, reach, even), reach, even >= 1.0);
    let level = fur_level(v, low * v.size.x, reach * v.size.x);
    let height = level * v.size.x * reach;
    // A hair bends by its own length. Above its tip the shell carries on to where the long hair beside it ends.
    let own = shape.a * v.size.x;
    // Where the hair is cut to nothing a shell under the skin is no share of it: without the limit it would be flung metres away.
    let h = select(max(level, own / max(height, 1e-6)), max(height / max(own, 1e-6), -0.02), height <= own);
    let heavy = fur_heavy(textureSampleLevel(fur_state, fur_sampler, v.uv, 0.0).rg);
    let n = v.normal;
    let rgb = 2.0 * shape.rgb - 1.0;
    // Both encodings of a neutral byte (127 and 128) stand straight up.
    let lean = select(rgb, vec3<f32>(0.0), abs(rgb) < vec3<f32>(0.004));
    let flat = fur_unit(lean - n * dot(n,lean));
    let angle = min(length(lean), 1.0) * 1.5707963;
    let target_dir = n * cos(angle) + flat * sin(angle);
    let basis = mat3x3<f32>(m[0].xyz,m[1].xyz,m[2].xyz);
    let cof = mat3x3<f32>(cross(basis[1],basis[2]),cross(basis[2],basis[0]),cross(basis[0],basis[1]));
    let parity = select(-1.0, 1.0, dot(basis[0],cof[0]) >= 0.0);
    let normal = fur_unit(cof*n*parity);
    // World forces expressed in the joint's rest frame. A breeze moves
    // smoothly in time and is phase locked to the rest position.
    let breeze = v.wind.xyz * (0.78 + 0.22 * sin(2.7*v.wind.w + dot(v.position,vec3<f32>(4,2,3))));
    let force = breeze * (1.0 - 0.8 * heavy) - vec3<f32>(0.0, v.comb.z + HEAVY_HANG * heavy, 0.0);
    let bend = transpose(cof)*force*parity;
    let pull = fur_unit(bend - n*dot(bend,n))*length(force-normal*dot(normal,force));
    let wave = strand_wave(v.position, n, h, v.comb.xy);
    let turn = target_dir - n + pull + wave;
    // Quadratic deflection. Transform the offset and its derivative with
    // the position's skin matrix, preserving a metre of length after scale.
    let base = normal;
    let along = fur_unit(basis*turn) * min(length(turn), mix(8.0, HEAVY_BEND, heavy));
    let up = base * (1.0 - mix(HEAVY_FLAT.x, HEAVY_FLAT.y, smoothstep(0.010, 0.040, v.size.x * shape.a)) * heavy);
    let curve = up + along * (0.72*h);
    let tangent = fur_unit(up + along * (1.44*h));
    let skin = (m * vec4<f32>(v.position,1.0)).xyz;
    let world = skin + curve*height;
    var o: Shell;
    o.normal = normal;
    o.tangent = tangent;
    o.height = vec2<f32>(height, reach * v.size.x);
    o.world = world;
    o.under = fur_undercoat[v.corner];
    let top = select(FUR_THROWS, 1.0, v.controls.z == 0.0);
    let rise = dot(up, normal);
    let fall = 0.72 * dot(along, normal);
    // Hair that is combed flat rises, turns and comes down again: it is highest where it turns.
    o.skin = vec4<f32>(skin, select(top * (rise + fall * top), -0.25 * rise * rise / min(fall, -1e-6), 2.0 * top * fall < -rise));
    o.clip = fur_clip(world);
    o.uv = v.uv;
    o.size = v.size;
    o.comb = v.comb;
    o.controls = v.controls;
    // Reuse the layer index lane for the original sample count.
    o.controls.w = v.tip.w;
    o.root = v.root.rgb;
    o.tip = v.tip.rgb;
    o.sample_info = vec2<f32>(f32(v.layer),v.root.w);
    return o;
}

// The undercoat, for the map that has nothing else in it.
fn undercoat_vertex(v: FurIn, m: mat4x4<f32>) -> vec4<f32> {
    let cof = mat3x3<f32>(cross(m[1].xyz,m[2].xyz),cross(m[2].xyz,m[0].xyz),cross(m[0].xyz,m[1].xyz));
    let normal = fur_unit(cof*v.normal*select(-1.0, 1.0, dot(m[0].xyz,cof[0]) >= 0.0));
    return fur_clip((m * vec4<f32>(v.position,1.0)).xyz + normal * fur_undercoat[v.corner]);
}

@vertex fn vs_fur_undercoat(v: FurIn) -> @builtin(position) vec4<f32> {
    return undercoat_vertex(v, mat4x4<f32>(v.c0,v.c1,v.c2,v.c3));
}

@vertex fn vs_fur_undercoat_skin(v: FurIn, @location(14) j: vec4<u32>, @location(15) w: vec4<f32>) -> @builtin(position) vec4<f32> {
    return undercoat_vertex(v, mat4x4<f32>(v.c0,v.c1,v.c2,v.c3) * (fur_joints[j.x]*w.x + fur_joints[j.y]*w.y + fur_joints[j.z]*w.z + fur_joints[j.w]*w.w));
}

@vertex fn vs_fur(v: FurIn) -> Shell {
    return shell_vertex(v, mat4x4<f32>(v.c0,v.c1,v.c2,v.c3));
}

@vertex fn vs_fur_skin(v: FurIn, @location(14) j: vec4<u32>, @location(15) w: vec4<f32>) -> Shell {
    let skin = fur_joints[j.x]*w.x + fur_joints[j.y]*w.y + fur_joints[j.z]*w.z + fur_joints[j.w]*w.w;
    return shell_vertex(v, mat4x4<f32>(v.c0,v.c1,v.c2,v.c3) * skin);
}

// All maps are sampled at the same root. Interpolated height is in metres.
fn fur_sample(s: Shell, frame: f32) -> Strand {
    let local_length = textureSampleLevel(fur_shape,fur_sampler,s.uv,0.0).a * s.size.x;
    let state = textureSampleLevel(fur_state,fur_sampler,s.uv,0.0).rgb;
    let pixel = floor(s.clip.xy) + frame * 5.588238;
    let noise = fract(52.9829189 * fract(dot(pixel, vec2<f32>(0.06711056,0.00583715))) + s.sample_info.x * 0.618034);
    let shells = select(s.controls.w, fur_count(s.controls.z,local_length), s.controls.z > 0.0);
    let spacing = s.controls.w / shells;
    let strand = strand_at(StrandAt(s.uv, dpdx(s.uv), dpdy(s.uv), dpdx(s.world), dpdy(s.world), normalize(s.tangent),
                                   s.height.x, local_length, state, s.size.yzw, s.comb.xy, noise, spacing, local_length / shells));
    if (!strand.covered) { discard; }
    return strand;
}
