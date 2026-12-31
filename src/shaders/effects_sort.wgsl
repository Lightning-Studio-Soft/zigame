// The farthest first (docs/EFFECTS.md -> "How it runs"): numbers of 14 bits
// of nearness and 18 of place, sorted by the nearness alone. Two rounds of
// seven bits, each of which keeps the order it finds, so two particles as far
// off as each other never change places from frame to frame.
//
// A round: how many of each digit in every tile of 256 (`cs_count`), where
// each tile's share of each digit begins (`cs_sum`, `cs_sums`), and every
// number to its place (`cs_scatter`). The first round also leaves out the
// places that hold nothing.

struct Round {
    // How far the digit is up; numbers going in at most, tiles, 1 when what
    // goes in was packed by a round before.
    shift: u32,
    entries: u32,
    tiles: u32,
    packed: u32,
};

@group(0) @binding(0) var<storage, read> entries_in: array<u32>;
@group(0) @binding(1) var<storage, read_write> entries_out: array<u32>;
// digit * tiles + tile: how many, then where they begin in their stretch of 256.
@group(0) @binding(2) var<storage, read_write> counts: array<u32>;
// What the stretches of 256 before this one hold.
@group(0) @binding(3) var<storage, read_write> sums: array<u32>;
@group(0) @binding(4) var<storage, read_write> draw: DrawArguments;
@group(0) @binding(5) var<uniform> round: Round;

const DIGITS: u32 = 128u;
const TILE: u32 = 256u;

var<workgroup> in_tile: array<atomic<u32>, 128>;
var<workgroup> digits: array<u32, 256>;
var<workgroup> summed: array<u32, 256>;

fn digit_at(index: u32) -> u32 {
    if (index >= round.entries || (round.packed == 1u && index >= draw.instances)) {
        return DIGITS;
    }
    let entry = entries_in[index];
    if (entry == NOTHING) {
        return DIGITS;
    }
    return (entry >> round.shift) & (DIGITS - 1u);
}

@compute @workgroup_size(256)
fn cs_count(@builtin(workgroup_id) group: vec3<u32>, @builtin(local_invocation_index) local: u32) {
    // A workgroup's memory holds whatever was there before: nobody clears it.
    if (local < DIGITS) {
        atomicStore(&in_tile[local], 0u);
    }
    workgroupBarrier();
    let digit = digit_at(group.x * TILE + local);
    if (digit < DIGITS) {
        atomicAdd(&in_tile[digit], 1u);
    }
    workgroupBarrier();
    if (local < DIGITS) {
        counts[local * round.tiles + group.x] = atomicLoad(&in_tile[local]);
    }
}

// Each stretch of 256 counts by itself: every one becomes the sum of those
// before it, and the whole goes to `sums`.
@compute @workgroup_size(256)
fn cs_sum(@builtin(workgroup_id) group: vec3<u32>, @builtin(local_invocation_index) local: u32) {
    let index = group.x * TILE + local;
    let all = DIGITS * round.tiles;
    var own = 0u;
    if (index < all) {
        own = counts[index];
    }
    summed[local] = own;
    for (var reach = 1u; reach < TILE; reach = reach << 1u) {
        workgroupBarrier();
        var from_there = 0u;
        if (local >= reach) {
            from_there = summed[local - reach];
        }
        workgroupBarrier();
        summed[local] = summed[local] + from_there;
    }
    workgroupBarrier();
    if (index < all) {
        counts[index] = summed[local] - own;
    }
    if (local == TILE - 1u) {
        sums[group.x] = summed[local];
    }
}

// The stretches' sums: at most 512 of them, by one core each 256.
@compute @workgroup_size(1)
fn cs_sums() {
    let stretches = min((DIGITS * round.tiles + TILE - 1u) / TILE, arrayLength(&sums));
    var before = 0u;
    for (var index = 0u; index < stretches; index = index + 1u) {
        let own = sums[index];
        sums[index] = before;
        before = before + own;
    }
    draw.vertices = 4u;
    draw.instances = before;
    draw.first_vertex = 0u;
    draw.first_instance = 0u;
}

@compute @workgroup_size(256)
fn cs_scatter(@builtin(workgroup_id) group: vec3<u32>, @builtin(local_invocation_index) local: u32) {
    let index = group.x * TILE + local;
    let digit = digit_at(index);
    digits[local] = digit;
    workgroupBarrier();
    if (digit >= DIGITS) {
        return;
    }
    var before = 0u;
    for (var other = 0u; other < local; other = other + 1u) {
        before = before + select(0u, 1u, digits[other] == digit);
    }
    let bin = digit * round.tiles + group.x;
    entries_out[sums[bin / TILE] + counts[bin] + before] = entries_in[index];
}
