//! The text a custom material is compiled as: a project's file keeps the names
//! it has, whatever the engine's part has come to declare or to call.
//! `custom_material_render_tests.zig` puts the same through a real compiler.
const std = @import("std");
const custom_module = @import("custom_module.zig");
const shader_check = @import("../project/shader_check.zig");
const wgsl = @import("wgsl.zig");

const testing = std.testing;

const simple_surface = "fn surface(s: Surface) -> vec4f { return vec4f(s.base_color, 1.0); }\n";

test "custom module: only a mirror returning the engine's Mirror adds a reflection entry" {
    const source = simple_surface ++
        \\fn fs_custom_mirror() -> f32 { return 0.1; }
        \\fn mirror(/* pixel */ pixel: Surface,
        \\) -> Mirror { return Mirror(pixel.normal, fs_custom_mirror(), vec3f(1), vec3f(0)); }
    ;
    try testing.expect(shader_check.check(source) == null);
    for ([_]bool{ false, true }) |skinned| {
        const text = try custom_module.compose(testing.allocator, source, skinned, .both);
        defer testing.allocator.free(text);
        try testing.expectEqual(1, std.mem.count(u8, text, "struct Mirror {"));
        try testing.expectEqual(1, std.mem.count(u8, text, "fn fs_custom_mirror(drawn:"));
        try testing.expect(std.mem.indexOf(u8, text, "fn zg1_fs_custom_mirror()") != null);
        try testing.expect(std.mem.indexOf(u8, text, "let m = mirror(s);") != null);
    }
}

test "custom module: no mirror or a file's own mirror helper keeps the old module byte for byte" {
    for ([_][]const u8{
        simple_surface,
        simple_surface ++ "// fn mirror(s: Surface) -> Mirror {}",
        simple_surface ++ "fn mirror(v: vec3f) -> vec3f { return -v; }",
        simple_surface ++ "fn mirror(s: Surface) -> f32 { return s.roughness; }",
        simple_surface ++ "struct Mirror { x: f32 }; fn mirror(s: Surface) -> Mirror { return Mirror(s.time); }",
        simple_surface ++ "fn mirror(s: Surface) -> Mirror { return s.time; } alias Mirror = f32;",
    }) |source| {
        try testing.expect(shader_check.check(source) == null);
        const text = try custom_module.compose(testing.allocator, source, false, .both);
        defer testing.allocator.free(text);
        const old = try custom_module.composeWith(testing.allocator, .of(false), source);
        defer testing.allocator.free(old);
        try testing.expectEqualStrings(old, text);
    }
}

/// An engine that has gained `air_density`, `Haze` and `LIT_HAZE`, and calls
/// WGSL's `step`.
pub const engine: custom_module.Engine = .{
    .before =
    \\override LIT_HAZE: bool = true;
    \\struct Env { air_density: f32 };
    \\var<private> env: Env;
    \\// air_density: how much air there is at a height
    \\fn air_density(height: f32) -> f32 { return env.air_density * height; }
    \\struct Haze { amount: f32 };
    \\fn haze_at(height: f32) -> Haze { return Haze(air_density(height) * step(0.5, height)); }
    \\
    ,
    .after =
    \\@fragment fn fs_custom() -> @location(0) vec4<f32> { return surface(air_density(1.0)); }
    \\
    ,
};

fn expectModule(before: []const u8, file: []const u8, after: []const u8, source: []const u8) !void {
    const text = try custom_module.composeWith(testing.allocator, engine, source);
    defer testing.allocator.free(text);
    const expected = try std.mem.concat(testing.allocator, u8, &.{ before, file, "\n", after });
    defer testing.allocator.free(expected);
    try testing.expectEqualStrings(expected, text);
}

test "custom module: a file with names of its own only is compiled as it is" {
    const source = "fn glow(x: f32) -> f32 { return x; }\nfn surface(x: f32) -> vec4<f32> { return vec4<f32>(glow(haze_at(x).amount)); }";
    try expectModule(engine.before, source, engine.after, source);
}

test "custom module: a helper of the file's keeps its name, and the engine's of that name gets another" {
    const source =
        \\struct Haze { color: vec3<f32> };
        \\fn air_density() -> f32 { return haze_at(2.0).amount; }
        \\fn surface(x: f32) -> vec4<f32> { return vec4<f32>(Haze(vec3<f32>(air_density())).color, x); }
    ;
    try expectModule(
        \\override LIT_HAZE: bool = true;
        \\struct Env { air_density: f32 };
        \\var<private> env: Env;
        \\// air_density: how much air there is at a height
        \\fn zg1_air_density(height: f32) -> f32 { return env.air_density * height; }
        \\struct zg1_Haze { amount: f32 };
        \\fn haze_at(height: f32) -> zg1_Haze { return zg1_Haze(zg1_air_density(height) * step(0.5, height)); }
        \\
    , source,
        \\@fragment fn fs_custom() -> @location(0) vec4<f32> { return surface(zg1_air_density(1.0)); }
        \\
    , source);
}

test "custom module: a word of WGSL's own that the engine starts to call is still the file's to take" {
    try expectModule(engine.before,
        \\const zg1_step = 0.1; // a step
        \\fn surface(x: f32) -> vec4<f32> { return vec4<f32>(floor(x / zg1_step) * zg1_step); }
    , engine.after,
        \\const step = 0.1; // a step
        \\fn surface(x: f32) -> vec4<f32> { return vec4<f32>(floor(x / step) * step); }
    );
}

test "custom module: a byte order mark ahead of a file is left out, and the first name after it is seen" {
    try expectModule(engine.before,
        \\const zg1_step = 0.1;
        \\fn surface(x: f32) -> vec4<f32> { return vec4<f32>(floor(x / zg1_step)); }
    , engine.after, "\xef\xbb\xbf" ++
        \\const step = 0.1;
        \\fn surface(x: f32) -> vec4<f32> { return vec4<f32>(floor(x / step)); }
    );
}

/// The functions of WGSL's own that a fragment stage can call.
const wgsl_functions =
    \\all any arrayLength bitcast select
    \\abs acos acosh asin asinh atan atan2 atanh ceil clamp cos cosh cross degrees determinant distance dot
    \\exp exp2 faceForward floor fma fract frexp inverseSqrt ldexp length log log2 max min mix modf normalize pow
    \\quantizeToF16 radians reflect refract round saturate sign sin sinh smoothstep sqrt step tan tanh transpose trunc
    \\countLeadingZeros countOneBits countTrailingZeros dot4I8Packed dot4U8Packed extractBits firstLeadingBit
    \\firstTrailingBit insertBits reverseBits
    \\dpdx dpdxCoarse dpdxFine dpdy dpdyCoarse dpdyFine fwidth fwidthCoarse fwidthFine
    \\textureDimensions textureGather textureGatherCompare textureLoad textureNumLayers textureNumLevels
    \\textureNumSamples textureSample textureSampleBaseClampToEdge textureSampleBias textureSampleCompare
    \\textureSampleCompareLevel textureSampleGrad textureSampleLevel textureStore
    \\pack2x16float pack2x16snorm pack2x16unorm pack4x8snorm pack4x8unorm pack4xI8 pack4xI8Clamp pack4xU8
    \\pack4xU8Clamp unpack2x16float unpack2x16snorm unpack2x16unorm unpack4x8snorm unpack4x8unorm unpack4xI8 unpack4xU8
;

test "custom module: nothing the engine declares is called what a function of WGSL's own is, so a file that calls that one gets it" {
    for ([_]bool{ false, true }) |skinned| {
        const real: custom_module.Engine = .of(skinned);
        for ([_][]const u8{ real.before, real.after }) |text| {
            var each: wgsl.Declarations = .{ .tokens = .{ .text = text } };
            while (each.next()) |one| {
                var words = std.mem.tokenizeAny(u8, wgsl_functions, " \n");
                while (words.next()) |word| if (std.mem.eql(u8, word, one.name)) {
                    std.debug.print("`{s}` is a function of WGSL's own, and a game's shader that calls it would get this one: call it something else\n", .{word});
                    return error.NameIsWgslsOwn;
                };
            }
        }
    }
}

test "custom module: a pipeline finds an entry point and an override by their names, so the file's of that name gives way" {
    try expectModule(engine.before,
        \\const zg1_LIT_HAZE = 0.5;
        \\fn zg1_fs_custom() -> f32 { return zg1_LIT_HAZE; }
        \\fn surface(x: f32) -> vec4<f32> { return vec4<f32>(zg1_fs_custom()); }
    , engine.after,
        \\const LIT_HAZE = 0.5;
        \\fn fs_custom() -> f32 { return LIT_HAZE; }
        \\fn surface(x: f32) -> vec4<f32> { return vec4<f32>(fs_custom()); }
    );
}

test "custom module: the other name is one that nobody has" {
    // The file has the first two that come to mind, one of them in a comment.
    const text = try custom_module.composeWith(testing.allocator, engine,
        \\const zg1_air_density = 1.0;
        \\fn air_density() -> f32 { return zg1_air_density; } // not zg2_air_density
        \\fn surface(x: f32) -> vec4<f32> { return vec4<f32>(air_density()); }
    );
    defer testing.allocator.free(text);
    try testing.expect(std.mem.indexOf(u8, text, "\nfn zg3_air_density(height: f32)") != null);
    try testing.expect(std.mem.indexOf(u8, text, "\nfn air_density() -> f32 { return zg1_air_density; } // not zg2_air_density\n") != null);
}

test "custom module: a file may declare any name of the engine's that 1.0.0 did not refuse, and its lines stay its lines" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_]bool{ false, true }) |skinned| {
        const real: custom_module.Engine = .of(skinned);
        var source: std.ArrayList(u8) = .empty;
        try source.appendSlice(arena, "fn surface(in: Surface) -> vec4<f32> { return in.color; }\n");
        var count: usize = 0;
        for ([_][]const u8{ real.before, real.after }) |text| {
            var each: wgsl.Declarations = .{ .tokens = .{ .text = text } };
            while (each.next()) |one| {
                if (shader_check.isEngines(one.name)) continue;
                try source.appendSlice(arena, try std.fmt.allocPrint(arena, "const {s} = 1.0;\n", .{one.name}));
                count += 1;
            }
        }
        try testing.expect(count != 0);
        try source.appendSlice(arena, "wrong;");
        try testing.expect(shader_check.check(source.items) == null);
        const text = try custom_module.compose(arena, source.items, skinned, .both);
        var each: wgsl.Declarations = .{ .tokens = .{ .text = text } };
        var found: std.StringHashMapUnmanaged(void) = .empty;
        while (each.next()) |one| {
            const entry = try found.getOrPut(arena, one.name);
            if (!entry.found_existing) continue;
            std.debug.print("{s} is declared twice\n", .{one.name});
            return error.TestUnexpectedResult;
        }
        const wrong = wgsl.lineAt(text, std.mem.indexOf(u8, text, "\nwrong;").? + 1);
        const message = try std.fmt.allocPrint(arena, "expected global declaration, at wgsl:{d}:1", .{wrong});
        try testing.expectEqual(@as(?usize, count + 2), custom_module.errorLine(message, skinned));
        // A place in the engine's part is none of the file's.
        try testing.expectEqual(@as(?usize, null), custom_module.errorLine("wgsl:7:1", skinned));
        try testing.expectEqual(@as(?usize, null), custom_module.errorLine("no place at all", skinned));
    }
}

/// What `tell` makes of `message`, whose `{line}` is the module's for `file_line`.
fn expectTold(arena: std.mem.Allocator, file: []const u8, skinned: bool, message: []const u8, file_line: usize, line: ?usize, words: []const u8) !void {
    const module_line = std.mem.count(u8, custom_module.Engine.of(skinned).before, "\n") + file_line;
    const place = try std.fmt.allocPrint(arena, "{d}", .{module_line});
    const told = try custom_module.tell(arena, file, skinned, try std.mem.replaceOwned(u8, arena, message, "{line}", place));
    try testing.expectEqual(line, told.line);
    try testing.expectEqualStrings(words, told.words);
}

test "custom module: what a compiler says is told in the lines and the names of the file" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const file =
        \\const half = 0.5;
        \\const clamp: vec2<f32> = 1.0;
        \\fn surface(in: Surface) -> vec4<f32> { return vec4<f32>(clamp, half, 1.0); }
    ;
    for ([_]bool{ false, true }) |skinned| {
        // The engine's part calls WGSL's `clamp`, so the file's has another name in the module.
        try testing.expect(std.mem.indexOf(u8, try custom_module.compose(arena, file, skinned, .both), "\nconst zg1_clamp: vec2<f32> = 1.0;\n") != null);
        try expectTold(arena, file, skinned,
            \\Validation Error
            \\
            \\Caused by:
            \\  In wgpuDeviceCreateShaderModule, label = 'custom_material'
            \\
            \\Shader 'custom_material' parsing error: the type of `zg1_clamp` is expected to be `vec2<f32>`, but got `{AbstractFloat}`
            \\     ┌─ wgsl:{line}:7
            \\     │
            \\{line} │ const zg1_clamp: vec2<f32> = 1.0;
            \\     │       ^^^^^^^^^ definition of `zg1_clamp`
            \\
        , 2, 2, "the type of `clamp` is expected to be `vec2<f32>`, but got `{AbstractFloat}`");
        // It understood the text, and a function in it is wrong: why, it says last.
        try expectTold(arena, file, skinned,
            \\Validation Error
            \\
            \\Caused by:
            \\  In wgpuDeviceCreateShaderModule, label = 'custom_material'
            \\
            \\Shader validation error: Function [67] 'zg1_clamp' is invalid
            \\     ┌─ custom_material:{line}:1
            \\     │
            \\{line} │ ╭ fn zg1_clamp(x: f32) -> f32 {
            \\     │ ╰──────────^ naga::ir::Function [67]
            \\     │
            \\     = Call to [43] is invalid
            \\     = Requires 1 arguments, but 2 are provided
            \\
        , 3, 3, "Function [67] 'clamp' is invalid: Requires 1 arguments, but 2 are provided");
        // A browser.
        try expectTold(arena, file, skinned,
            \\Error while parsing WGSL: :{line}:30 error: cannot convert value of type 'abstract-float' to type 'vec2<f32>'
            \\const zg1_clamp: vec2<f32> = 1.0;
            \\                             ^^^
            \\
            \\
            \\ - While calling [Device "zigame"].CreateShaderModule([ShaderModuleDescriptor ""custom_material""]).
            \\
        , 2, 2, "cannot convert value of type 'abstract-float' to type 'vec2<f32>'");
        // With a warning ahead of it, which has a place of its own.
        try expectTold(arena, file, skinned,
            \\Error while parsing WGSL: :12:5 warning: code is unreachable
            \\    let later = 2.0;
            \\    ^^^^^^^^^
            \\
            \\:{line}:5 error: return statement type must match its function return type, returned 'vec3<f32>', expected 'f32'
            \\    return vec3<f32>(1.0);
            \\    ^^^^^^
            \\
            \\
            \\ - While calling [Device "zigame"].CreateShaderModule([ShaderModuleDescriptor ""custom_material""]).
            \\
        , 3, 3, "return statement type must match its function return type, returned 'vec3<f32>', expected 'f32'");
        // A `surface` that gives something else is noticed where the engine
        // calls it: that is no line of the file's.
        try expectTold(arena, file, skinned, "Shader 'custom_material' parsing error: invalid field accessor `a`\n     ┌─ wgsl:{line}:33\n", 147, null, "invalid field accessor `a`");
        try expectTold(arena, file, skinned, "Validation Error\n\nCaused by:\n  In wgpuDeviceCreateRenderPipeline\n    Too many bindings\n", 1, null, "Validation Error Caused by: In wgpuDeviceCreateRenderPipeline Too many bindings");
    }
}

test "custom module: a long refusal is told from its first error on, short enough for a line of a page's log" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const file = "fn surface(in: Surface) -> vec4<f32> { return in.color; }";
    // The graphics driver's own compiler: all its warnings first, a number behind "error".
    var message: std.ArrayList(u8) = .empty;
    try message.appendSlice(arena, "D3D compile failed with: ");
    for (1000..1024) |at| try message.print(arena, "Shader@0x0000021C5F0A2B10({d},27-45): warning X3557: loop only executes for 1 iteration(s), forcing loop to unroll\n", .{at});
    try message.appendSlice(arena, "Shader@0x0000021C5F0A2B10(1400,9-31): error X3511: unable to unroll loop, loop does not appear to terminate in a timely manner\n");
    try testing.expect(message.items.len > 2048);
    try expectTold(arena, file, false, message.items, 1, null, "error X3511: unable to unroll loop, loop does not appear to terminate in a timely manner");

    // One with no error to begin at, and one whose own line is long: cut, between two characters.
    var long: std.ArrayList(u8) = .empty;
    for (0..600) |_| try long.appendSlice(arena, "über ");
    const path = "assets/shaders/" ++ @as([240]u8, @splat('a')) ++ ".wgsl";
    for ([_][]const u8{ "", "error: " }) |begins| {
        const told = try custom_module.tell(arena, file, false, try std.mem.concat(arena, u8, &.{ begins, long.items }));
        try testing.expect(told.words.len > 500);
        try testing.expect(std.mem.startsWith(u8, long.items, told.words));
        try testing.expect(std.unicode.utf8ValidateSlice(told.words));
        // `web/host.zig` keeps a line of 2 KB, with the file's name in it.
        var line: [2048]u8 = undefined;
        _ = try std.fmt.bufPrint(&line, "[world_renderer] error: {s}:1000: {s}; drawing magenta\n", .{ path, told.words });
    }
}
