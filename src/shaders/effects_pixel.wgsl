// Where in its sheet an effect's pixel reads (docs/EFFECTS.md -> "How it
// runs"). The shader this is put in front of names `small_pictures`,
// `large_pictures`, `picture_sampler` and `slanted_sampler`.

struct Cut {
    // Two frames, and how far from the one to the other.
    first: vec2<f32>,
    second: vec2<f32>,
    share: f32,
    across: vec2<f32>,
    down: vec2<f32>,
};

// How far in from the edges of its frame a sheet is read, as a share of the
// frame: nearer to them the frame beside it shines through. (`cells`: how many
// lie side by side.)
fn margin_of(picture: u32, cells: vec2<f32>, slope_x: vec2<f32>, slope_y: vec2<f32>) -> vec2<f32> {
    if (cells.x * cells.y < 1.5) {
        return vec2<f32>(0.004);
    }
    let large = ((picture >> 16u) & PICTURE_LARGE) != 0u;
    let side = f32(select(textureDimensions(small_pictures).x, textureDimensions(large_pictures).x, large));
    let copies = select(textureNumLevels(small_pictures), textureNumLevels(large_pictures), large);
    let pixels = side / cells;
    // Half a pixel; where a frame does not end with a pixel, as far as one of the
    // file's reaches into the next.
    let reach = (picture >> PICTURE_REACH_SHIFT) & 7u;
    let own = select(0.25 * f32(1u << reach) + 1.0, 0.5, reach == 0u);
    // What is drawn smaller than it is is read from a smaller copy, whose pixels
    // are wider.
    let across = slope_x * pixels;
    let down = slope_y * pixels;
    let shrunk = min(sqrt(max(dot(across, across), dot(down, down))), 0.5 * f32(1u << (copies - 1u)));
    return min(max(own, shrunk * select(2.0, 1.0, reach == 0u)) / pixels, vec2<f32>(0.5));
}

// Where in its sheet a particle reads. The slopes are taken by the caller,
// before anything branches.
fn cut_of(picture: u32, uv: vec2<f32>, frame: f32, slope_x: vec2<f32>, slope_y: vec2<f32>) -> Cut {
    let columns = ((picture >> 24u) & 15u) + 1u;
    let rows = ((picture >> 28u) & 15u) + 1u;
    let cells = vec2<f32>(f32(columns), f32(rows));
    let frames = columns * rows;
    let first = min(u32(frame), frames - 1u);
    let second = (first + 1u) % frames;
    let margin = margin_of(picture, cells, slope_x, slope_y);
    let inside = clamp(uv, margin, 1.0 - margin);
    var out: Cut;
    out.first = (vec2<f32>(f32(first % columns), f32(first / columns)) + inside) / cells;
    out.second = (vec2<f32>(f32(second % columns), f32(second / columns)) + inside) / cells;
    out.share = frame - floor(frame);
    out.across = slope_x / cells;
    out.down = slope_y / cells;
    return out;
}

fn texel(picture: u32, layer: u32, at: vec2<f32>, across: vec2<f32>, down: vec2<f32>) -> vec4<f32> {
    // (Not for all: a card may read the tiny pictures of sparks another way
    // with it, and they would be darker.)
    let slanted = (picture & PICTURE_SLANTED) != 0u;
    if (((picture >> 16u) & PICTURE_LARGE) != 0u) {
        if (slanted) {
            return textureSampleGrad(large_pictures, slanted_sampler, at, i32(layer), across, down);
        }
        return textureSampleGrad(large_pictures, picture_sampler, at, i32(layer), across, down);
    }
    var seen: vec4<f32>;
    if (slanted) {
        seen = textureSampleGrad(small_pictures, slanted_sampler, at, i32(layer), across, down);
    } else {
        seen = textureSampleGrad(small_pictures, picture_sampler, at, i32(layer), across, down);
    }
    if (((picture >> 16u) & PICTURE_FINE) != 0u) {
        return vec4<f32>(seen.rgb, seen.a * seen.a);
    }
    return seen;
}

fn cut_texel(picture: u32, layer: u32, cut: Cut) -> vec4<f32> {
    let first = texel(picture, layer, cut.first, cut.across, cut.down);
    if (cut.share <= 0.0) {
        return first;
    }
    return mix(first, texel(picture, layer, cut.second, cut.across, cut.down), cut.share);
}
