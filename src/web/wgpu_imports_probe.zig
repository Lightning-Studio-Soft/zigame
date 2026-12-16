//! Every `wgpu*` function the module declares, referenced once, so the compiled wasm imports
//! them ALL with the wasm32 C ABI's own signatures. `node tools/web/check.mjs` reads that
//! import section and holds the bridge to it: each function the bridge implements must take
//! exactly as many parameters as the import passes (a by-value struct is one pointer, a
//! `uint64_t` one BigInt), and the rest are listed as not implemented. Never run.
const wgpu = @import("wgpu");

fn isFunctionName(name: []const u8) bool {
    return name.len > 4 and name[0] == 'w' and name[1] == 'g' and name[2] == 'p' and name[3] == 'u' and name[4] >= 'A' and name[4] <= 'Z';
}

/// The sum of every function's address: nothing reads it, it only makes each one an import.
export fn zigame_wgpu_every_import() usize {
    @setEvalBranchQuota(100_000);
    var sum: usize = 0;
    inline for (@typeInfo(wgpu).@"struct".decl_names) |name| {
        if (comptime isFunctionName(name)) sum +%= @intFromPtr(&@field(wgpu, name));
    }
    return sum;
}
