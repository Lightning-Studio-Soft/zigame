// FurIn shares the instance stream, repurposing the normal and material
// lanes. See pushFur. Shadow and colour use exactly the same curve.
@group(1) @binding(8) var fur_shape: texture_2d<f32>;
@group(1) @binding(9) var fur_color: texture_2d<f32>;
@group(1) @binding(10) var fur_state: texture_2d<f32>;
@group(1) @binding(11) var fur_sampler: sampler;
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
};

struct Shell {
    @builtin(position) clip: vec4<f32>,
    @location(0) world: vec3<f32>,
    @location(1) normal: vec3<f32>,
    @location(2) uv: vec2<f32>,
    @location(3) @interpolate(flat) size: vec4<f32>,
    @location(4) @interpolate(flat) comb: vec4<f32>,
    @location(5) @interpolate(flat) controls: vec4<f32>,
    @location(6) @interpolate(flat) root: vec3<f32>,
    @location(7) @interpolate(flat) tip: vec3<f32>,
    @location(8) tangent: vec3<f32>,
    @location(9) height: f32,
    @location(10) @interpolate(flat) sample_info: vec2<f32>,
    // Where the skin is that this hair grows from.
    @location(11) skin: vec3<f32>,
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

fn fur_height(v: FurIn, cut: f32) -> f32 {
    if (v.controls.z == 0.0) { return v.controls.w; }
    let count = fur_count(v.controls.z, cut);
    return max(1.0 - v.controls.w / count, -0.02);
}

fn shell_vertex(v: FurIn, m: mat4x4<f32>) -> Shell {
    let shape = textureSampleLevel(fur_shape, fur_sampler, v.uv, 0.0);
    // The expanded envelope preserves a sharp cut crossing a triangle.
    // Do not expand direction, colour or state past their own texels.
    var reach = shape.a;
    if (reach < 1.0) {
        reach = max(reach, max(max(fur_tap(v.taps.x), fur_tap(v.taps.y)),
                               max(fur_tap(v.taps.z), fur_tap(v.taps.w))));
    }
    let h = fur_level(v, shape.a * v.size.x);
    let height = h * v.size.x * reach;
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
    let force = breeze - vec3<f32>(0.0, v.comb.z, 0.0);
    let bend = transpose(cof)*force*parity;
    let pull = fur_unit(bend - n*dot(bend,n))*length(force-normal*dot(normal,force));
    let wave = strand_wave(v.position, n, h, v.comb.xy);
    let turn = target_dir - n + pull + wave;
    // Quadratic deflection. Transform the offset and its derivative with
    // the position's skin matrix, preserving a metre of length after scale.
    let base = normal;
    let along = fur_unit(basis*turn) * length(turn);
    let curve = base + along * (0.72*h);
    let tangent = fur_unit(base + along * (1.44*h));
    let skin = (m * vec4<f32>(v.position,1.0)).xyz;
    let world = skin + curve*height;
    var o: Shell;
    o.normal = normal;
    o.tangent = tangent;
    o.height = height;
    o.world = world;
    o.skin = skin;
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
    let spacing = select(1.0, s.controls.w / fur_count(s.controls.z,local_length), s.controls.z > 0.0);
    let strand = strand_at(StrandAt(s.uv, dpdx(s.uv), dpdy(s.uv), dpdx(s.world), dpdy(s.world), normalize(s.tangent),
                                   s.height, local_length, state, s.size.yzw, s.comb.xy, noise, spacing));
    if (!strand.covered) { discard; }
    return strand;
}
