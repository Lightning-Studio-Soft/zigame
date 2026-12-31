// How a unit's outline lies in each cell of its atlas (docs/SCALE.md ->
// "Impostors"), measured once, after the bake: a crowd past `cut_shadow_cap`
// throws this rectangle instead of the outline (`vs_card_shadow`). One
// invocation a cell; the dispatch is as wide and tall as the atlas in cells.
//
// The rectangle has the outline's middle and lies as it does, long side along
// long side, both from the spread of the texels (a rectangle's own spread is a
// twelfth of its side squared); then both sides are scaled alike until its area
// is the outline's. So a crowd's ground gets as much shadow as its figures throw.

// As crowd_shadow.wgsl has it.
struct CardOutline {
    middle: vec2<f32>,
    along: vec2<f32>,
    across: vec2<f32>,
};

@group(0) @binding(0) var atlas: texture_2d<f32>;
@group(0) @binding(1) var<storage, read_write> outlines: array<CardOutline>;

@compute @workgroup_size(1)
fn cs_outline(@builtin(global_invocation_id) id: vec3<u32>, @builtin(num_workgroups) cells: vec3<u32>) {
    let texels = textureDimensions(atlas) / cells.xy;
    var count = 0.0;
    var sum = vec2<f32>(0.0);
    var squares = vec2<f32>(0.0);
    var both = 0.0;
    for (var y = 0u; y < texels.y; y++) {
        for (var x = 0u; x < texels.x; x++) {
            if (textureLoad(atlas, id.xy * texels + vec2<u32>(x, y), 0).a < 0.5) {
                continue;
            }
            // From the cell's middle, in cells.
            let at = (vec2<f32>(vec2<u32>(x, y)) + 0.5) / vec2<f32>(texels) - 0.5;
            count += 1.0;
            sum += at;
            squares += at * at;
            both += at.x * at.y;
        }
    }
    var outline: CardOutline;
    if (count > 0.0) {
        let middle = sum / count;
        // A texel has a width, so a single line of them has a spread too.
        let spread = max(squares / count - middle * middle, vec2<f32>(0.0)) + 1.0 / (12.0 * vec2<f32>(texels) * vec2<f32>(texels));
        let slant = both / count - middle.x * middle.y;
        let mean = (spread.x + spread.y) * 0.5;
        let lean = length(vec2<f32>((spread.x - spread.y) * 0.5, slant));
        var way = vec2<f32>(1.0, 0.0);
        if (lean > 1e-7) {
            let angle = 0.5 * atan2(2.0 * slant, spread.x - spread.y);
            way = vec2<f32>(cos(angle), sin(angle));
        }
        // Half of each side.
        let sides = sqrt(3.0 * max(vec2<f32>(mean + lean, mean - lean), vec2<f32>(1e-7)));
        let area = count / f32(texels.x * texels.y);
        let fitted = sides * sqrt(area / (4.0 * sides.x * sides.y));
        outline.middle = middle;
        outline.along = way * fitted.x;
        outline.across = vec2<f32>(-way.y, way.x) * fitted.y;
    }
    outlines[id.y * cells.x + id.x] = outline;
}
