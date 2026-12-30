const std = @import("std");
const manifest = @import("manifest.zig");
const allocator = std.testing.allocator;

test "project rendering settings default to no global post processing and preserve authored values" {
    const empty = try manifest.parse(allocator, "{\"name\":\"Rendering\"}");
    defer empty.deinit();
    try std.testing.expect(empty.value.rendering == null);
    const parsed = try manifest.parse(allocator,
        \\{"name":"Rendering","rendering":{"post_process":{"exposure":1.5,"tonemap":"reinhard","bloom":0.4,"bloom_threshold":2,"vignette":0.3,"saturation":1.2,"contrast":0.8,"color_tint":[0.8,0.9,1],"chromatic_aberration":0.1,"film_grain":0.2,"grain_seed":7,"fxaa":true}}}
    );
    defer parsed.deinit();
    const post = parsed.value.rendering.?.post_process.?;
    try std.testing.expectEqual(@as(f32, 1.5), post.exposure);
    try std.testing.expectEqualStrings("reinhard", @tagName(post.tonemap));
    try std.testing.expectEqual([3]f32{ 0.8, 0.9, 1 }, post.color_tint);
    try std.testing.expect(post.enabled and post.fxaa);
    const encoded = try manifest.encode(allocator, parsed.value);
    defer allocator.free(encoded);
    const reopened = try manifest.parse(allocator, encoded);
    defer reopened.deinit();
    try std.testing.expectEqualDeep(parsed.value.rendering, reopened.value.rendering);
}

test "project rendering settings reject malformed and out of range shader inputs" {
    for ([_][]const u8{
        "{\"exposure\":33}",             "{\"exposure\":-33}",        "{\"exposure\":1e100}",
        "{\"tonemap\":\"unknown\"}",     "{\"bloom\":-1}",            "{\"bloom\":1.1}",
        "{\"bloom_threshold\":1000001}", "{\"vignette\":2}",          "{\"color_tint\":[1,2]}",
        "{\"color_tint\":[1,-1,1]}",     "{\"saturation\":1025}",     "{\"contrast\":-1}",
        "{\"chromatic_aberration\":2}",  "{\"film_grain\":2}",        "{\"grain_seed\":1000001}",
        "{\"fxaa\":\"yes\"}",            "{\"ssr\":1.5}",             "{\"ssr_distance\":0}",
        "{\"ssr_thickness\":11}",        "{\"ssr_max_roughness\":0}",
    }) |post| {
        const json = try std.fmt.allocPrint(allocator, "{{\"name\":\"Rendering\",\"rendering\":{{\"post_process\":{s}}}}}", .{post});
        defer allocator.free(json);
        if (manifest.parse(allocator, json)) |unexpected| {
            unexpected.deinit();
            std.debug.print("accepted invalid rendering settings: {s}\n", .{post});
            return error.InvalidSettingsAccepted;
        } else |_| {}
    }
}

test "project rendering settings say how much memory textures may take, and write nothing nobody set" {
    const settings_mod = @import("rendering_settings.zig");
    const parsed = try manifest.parse(allocator, "{\"name\":\"Rendering\",\"rendering\":{\"textures\":{\"budget_mb\":1536}}}");
    defer parsed.deinit();
    const textures = parsed.value.rendering.?.textures.?;
    try std.testing.expectEqual(@as(u32, 1536), textures.budget_mb);
    try std.testing.expect(textures.streaming);
    // What holds is shown, saved or not; the file has what was saved.
    const shown = try (settings_mod.Settings{}).resolved().json(allocator);
    defer allocator.free(shown);
    const reread = try std.json.parseFromSlice(settings_mod.Settings, allocator, shown, .{});
    defer reread.deinit();
    try std.testing.expectEqual(settings_mod.Textures{}, reread.value.textures.?);
    const plain = try manifest.parse(allocator, "{\"name\":\"Rendering\",\"rendering\":{\"post_process\":{\"bloom\":0.5}}}");
    defer plain.deinit();
    const encoded = try manifest.encode(allocator, plain.value);
    defer allocator.free(encoded);
    try std.testing.expect(std.mem.indexOf(u8, encoded, "textures") == null);

    for ([_][]const u8{ "{\"budget_mb\":0}", "{\"budget_mb\":1048577}", "{\"budget_mb\":-5}", "{\"budget_mb\":\"much\"}", "{\"streaming\":1}" }) |bad| {
        const json = try std.fmt.allocPrint(allocator, "{{\"name\":\"Rendering\",\"rendering\":{{\"textures\":{s}}}}}", .{bad});
        defer allocator.free(json);
        if (manifest.parse(allocator, json)) |unexpected| {
            unexpected.deinit();
            std.debug.print("accepted invalid texture settings: {s}\n", .{bad});
            return error.InvalidSettingsAccepted;
        } else |_| {}
    }
    const patch = try settings_mod.manifestPatch(allocator, "{\"textures\":{\"budget_mb\":null,\"streaming\":false}}");
    defer allocator.free(patch);
    try std.testing.expectEqualStrings("{\"rendering\":{\"textures\":{\"budget_mb\":null,\"streaming\":false}}}", patch);
    try std.testing.expectError(error.InvalidRenderingSettings, settings_mod.manifestPatch(allocator, "{\"textures\":{\"budget\":5}}"));
    try std.testing.expectError(error.InvalidRenderingSettings, settings_mod.manifestPatch(allocator, "{\"texture\":{}}"));
}

test "a page with no rows for textures writes its draft back and leaves what is saved of them" {
    const settings_mod = @import("rendering_settings.zig");
    const json_patch = @import("json_patch.zig");
    const nothing = try (settings_mod.Settings{}).json(allocator);
    defer allocator.free(nothing);
    try std.testing.expectEqualStrings("{\n  \"post_process\": null\n}", nothing);
    // The editor's Rendering page on Apply: its draft, merged into the file.
    for ([_]settings_mod.Settings{ .{ .post_process = .{ .exposure = 2 } }, .{} }) |draft| {
        const json = try draft.json(allocator);
        defer allocator.free(json);
        const patch = try settings_mod.manifestPatch(allocator, json);
        defer allocator.free(patch);
        const merged = try json_patch.mergeBytes(allocator, "{\"name\":\"Rendering\",\"rendering\":{\"textures\":{\"budget_mb\":1536,\"streaming\":false}}}", patch);
        defer allocator.free(merged);
        const saved = try manifest.parse(allocator, merged);
        defer saved.deinit();
        const rendering = saved.value.rendering.?;
        try std.testing.expectEqualDeep(draft.post_process, rendering.post_process);
        try std.testing.expectEqual(settings_mod.Textures{ .budget_mb = 1536, .streaming = false }, rendering.textures.?);
        // A project that never spoke of textures still does not.
        const silent = try json_patch.mergeBytes(allocator, "{\"name\":\"Rendering\"}", patch);
        defer allocator.free(silent);
        try std.testing.expect(std.mem.indexOf(u8, silent, "textures") == null);
    }
}

test "the project fallback carries the stylized stages an art style writes" {
    // docs/RENDERING.md -> "Art styles": a level whose camera has no
    // PostProcess draws the project's style from the fallback, so the
    // fallback must hold the stages a style is made of.
    const patch = try @import("rendering_settings.zig").manifestPatch(allocator,
        \\{"post_process":{"edges":1,"edge_color":[0.1,0,0],"edge_thickness":2,"pixelate":6,"posterize":10,"dither":0.35,"halftone":0.5,"halftone_size":7,"painterly":4,"crt":0.5,"crt_curvature":0.3,"god_rays":0.2,"god_rays_density":0.8}}
    );
    defer allocator.free(patch);
    const document = try std.fmt.allocPrint(allocator, "{{\"name\":\"Rendering\",{s}}}", .{patch[1 .. patch.len - 1]});
    defer allocator.free(document);
    const parsed = try manifest.parse(allocator, document);
    defer parsed.deinit();
    // Through the saved form and back: what `rendering ls` prints is what a
    // reopened project draws.
    const encoded = try parsed.value.rendering.?.json(allocator);
    defer allocator.free(encoded);
    const reread = try std.json.parseFromSlice(@import("rendering_settings.zig").Settings, allocator, encoded, .{});
    defer reread.deinit();
    const post = reread.value.post_process.?;
    try std.testing.expectEqual(@as(f32, 1), post.edges);
    try std.testing.expectEqual([3]f32{ 0.1, 0, 0 }, post.edge_color);
    try std.testing.expectEqual(@as(f32, 2), post.edge_thickness);
    try std.testing.expectEqual(@as(f32, 6), post.pixelate);
    try std.testing.expectEqual(@as(f32, 10), post.posterize);
    try std.testing.expectEqual(@as(f32, 0.35), post.dither);
    try std.testing.expectEqual(@as(f32, 0.5), post.halftone);
    try std.testing.expectEqual(@as(f32, 7), post.halftone_size);
    try std.testing.expectEqual(@as(f32, 4), post.painterly);
    try std.testing.expectEqual(@as(f32, 0.5), post.crt);
    try std.testing.expectEqual(@as(f32, 0.3), post.crt_curvature);
    try std.testing.expectEqual(@as(f32, 0.2), post.god_rays);
    try std.testing.expectEqual(@as(f32, 0.8), post.god_rays_density);
    for ([_][]const u8{
        "{\"pixelate\":65}",         "{\"posterize\":33}",     "{\"dither\":2}",        "{\"edges\":-1}",
        "{\"edge_thickness\":5}",    "{\"halftone\":1.5}",     "{\"halftone_size\":1}", "{\"painterly\":9}",
        "{\"crt\":2}",               "{\"crt_curvature\":-1}", "{\"god_rays\":2}",      "{\"god_rays_density\":0.2}",
        "{\"edge_color\":[1,-1,1]}",
    }) |invalid| {
        const json = try std.fmt.allocPrint(allocator, "{{\"name\":\"Rendering\",\"rendering\":{{\"post_process\":{s}}}}}", .{invalid});
        defer allocator.free(json);
        if (manifest.parse(allocator, json)) |unexpected| {
            unexpected.deinit();
            std.debug.print("accepted invalid rendering settings: {s}\n", .{invalid});
            return error.InvalidSettingsAccepted;
        } else |_| {}
    }
}

test "cloud_quality is saved like air_quality, and only by a name it knows" {
    const patch = try @import("rendering_settings.zig").manifestPatch(allocator, "{\"cloud_quality\":\"low\"}");
    defer allocator.free(patch);
    const document = try std.fmt.allocPrint(allocator, "{{\"name\":\"Rendering\",{s}}}", .{patch[1 .. patch.len - 1]});
    defer allocator.free(document);
    const parsed = try manifest.parse(allocator, document);
    defer parsed.deinit();
    try std.testing.expectEqual(.low, parsed.value.rendering.?.cloud_quality.?);
    try std.testing.expectEqual(null, parsed.value.rendering.?.air_quality);
    if (manifest.parse(allocator, "{\"name\":\"Rendering\",\"rendering\":{\"cloud_quality\":\"best\"}}")) |unexpected| {
        unexpected.deinit();
        return error.InvalidSettingsAccepted;
    } else |_| {}
}

test "weather_quality is saved like the others, and only by a name it knows" {
    const patch = try @import("rendering_settings.zig").manifestPatch(allocator, "{\"weather_quality\":\"medium\"}");
    defer allocator.free(patch);
    const document = try std.fmt.allocPrint(allocator, "{{\"name\":\"Rendering\",{s}}}", .{patch[1 .. patch.len - 1]});
    defer allocator.free(document);
    const parsed = try manifest.parse(allocator, document);
    defer parsed.deinit();
    try std.testing.expectEqual(.medium, parsed.value.rendering.?.weather_quality.?);
    if (manifest.parse(allocator, "{\"name\":\"Rendering\",\"rendering\":{\"weather_quality\":\"best\"}}")) |unexpected| {
        unexpected.deinit();
        return error.InvalidSettingsAccepted;
    } else |_| {}
}

test "picture quality: the choice and gate survive a save, and old files leave both alone" {
    const settings = @import("rendering_settings.zig");
    const old = settings.Resolution{};
    try std.testing.expectEqual(.project, old.quality);
    try std.testing.expectEqualStrings("", old.quality_when);
    const patch = try settings.manifestPatch(allocator,
        \\{"resolution":{"quality":"auto","frame_rate":60,"quality_when":"menu"}}
    );
    defer allocator.free(patch);
    const document = try std.fmt.allocPrint(allocator, "{{\"name\":\"Rendering\",{s}}}", .{patch[1 .. patch.len - 1]});
    defer allocator.free(document);
    const parsed = try manifest.parse(allocator, document);
    defer parsed.deinit();
    const encoded = try manifest.encode(allocator, parsed.value);
    defer allocator.free(encoded);
    const reopened = try manifest.parse(allocator, encoded);
    defer reopened.deinit();
    const resolution = reopened.value.rendering.?.resolution.?;
    try std.testing.expectEqual(.auto, resolution.quality);
    try std.testing.expectEqualStrings("menu", resolution.quality_when);
    try std.testing.expectEqual(@as(f32, 60), resolution.frame_rate);
}

test "rendering_settings: a render scale is a block of its own, in range, and null when nobody asked" {
    const settings_mod = @import("rendering_settings.zig");
    const plain = try manifest.parse(allocator, "{\"name\":\"Rendering\",\"rendering\":{\"post_process\":{}}}");
    defer plain.deinit();
    try std.testing.expect(plain.value.rendering.?.resolution == null);
    const patch = try settings_mod.manifestPatch(allocator, "{\"resolution\":{\"scale\":0.67}}");
    defer allocator.free(patch);
    const document = try std.fmt.allocPrint(allocator, "{{\"name\":\"Rendering\",{s}}}", .{patch[1 .. patch.len - 1]});
    defer allocator.free(document);
    const parsed = try manifest.parse(allocator, document);
    defer parsed.deinit();
    try std.testing.expectEqual(@as(f32, 0.67), parsed.value.rendering.?.resolution.?.scale);
    const encoded = try manifest.encode(allocator, parsed.value);
    defer allocator.free(encoded);
    const reopened = try manifest.parse(allocator, encoded);
    defer reopened.deinit();
    try std.testing.expectEqualDeep(parsed.value.rendering, reopened.value.rendering);
    for ([_][]const u8{ "0.32", "2.1", "0", "-1", "1e30", "\"half\"", "true" }) |scale| {
        const json = try std.fmt.allocPrint(allocator, "{{\"name\":\"Rendering\",\"rendering\":{{\"resolution\":{{\"scale\":{s}}}}}}}", .{scale});
        defer allocator.free(json);
        if (manifest.parse(allocator, json)) |unexpected| {
            unexpected.deinit();
            std.debug.print("accepted a render scale of {s}\n", .{scale});
            return error.InvalidSettingsAccepted;
        } else |_| {}
    }
    for ([_][]const u8{ "{\"resolution\":{\"size\":1}}", "{\"resolution\":0.5}", "{\"scale\":0.5}" }) |unknown|
        try std.testing.expectError(error.InvalidRenderingSettings, settings_mod.manifestPatch(allocator, unknown));
    const spatial = try manifest.parse(allocator, "{\"name\":\"Rendering\",\"rendering\":{\"resolution\":{\"upscaler\":\"spatial\",\"sharpness\":0}}}");
    defer spatial.deinit();
    try std.testing.expectEqual(settings_mod.Resolution.Upscaler.spatial, spatial.value.rendering.?.resolution.?.upscaler);
    for ([_][]const u8{ "\"upscaler\":\"best\"", "\"sharpness\":1.1", "\"sharpness\":-0.1", "\"quality\":\"best\"", "\"quality_when\":\"an_impossibly_long_variable_name\"" }) |field| {
        const json = try std.fmt.allocPrint(allocator, "{{\"name\":\"Rendering\",\"rendering\":{{\"resolution\":{{{s}}}}}}}", .{field});
        defer allocator.free(json);
        if (manifest.parse(allocator, json)) |unexpected| {
            unexpected.deinit();
            std.debug.print("accepted a render scale with {s}\n", .{field});
            return error.InvalidSettingsAccepted;
        } else |_| {}
    }
    // A frame rate to hold: none by default, and one a window can have.
    try std.testing.expectEqual(@as(f32, 0), (settings_mod.Resolution{}).frame_rate);
    for ([_]f32{ 0, 15, 60, 500 }) |rate| try (settings_mod.Resolution{ .frame_rate = rate }).validate();
    for ([_]f32{ -60, 1, 501, std.math.inf(f32), std.math.nan(f32) }) |rate|
        try std.testing.expectError(error.InvalidRenderingSettings, (settings_mod.Resolution{ .frame_rate = rate }).validate());
    // The limits a player's choice keeps to: the project's own scale is always
    // one of them, and the least is never over the most.
    try std.testing.expectEqual([2]f32{ 0.5, 1 }, (settings_mod.Resolution{}).limits());
    try std.testing.expectEqual([2]f32{ 0.4, 1.5 }, (settings_mod.Resolution{ .scale = 1.5, .min_scale = 0.4 }).limits());
    try std.testing.expectError(error.InvalidRenderingSettings, (settings_mod.Resolution{ .min_scale = 0.8, .max_scale = 0.6 }).validate());
}

test "air_quality is saved beside the post-processing, and only by a name it knows" {
    const patch = try @import("rendering_settings.zig").manifestPatch(allocator, "{\"air_quality\":\"medium\"}");
    defer allocator.free(patch);
    const document = try std.fmt.allocPrint(allocator, "{{\"name\":\"Rendering\",{s}}}", .{patch[1 .. patch.len - 1]});
    defer allocator.free(document);
    const parsed = try manifest.parse(allocator, document);
    defer parsed.deinit();
    try std.testing.expectEqual(.medium, parsed.value.rendering.?.air_quality.?);
    if (manifest.parse(allocator, "{\"name\":\"Rendering\",\"rendering\":{\"air_quality\":\"best\"}}")) |unexpected| {
        unexpected.deinit();
        return error.InvalidSettingsAccepted;
    } else |_| {}
}

test "picture quality: water one sees into has all of its look but at the lower levels" {
    const Quality = @import("rendering_settings.zig").Resolution.Quality;
    for ([_]Quality{ .project, .auto, .standard }) |quality| try std.testing.expectEqual(.full, quality.water());
    try std.testing.expectEqual(.less, Quality.balanced.water());
    for ([_]Quality{ .low, .minimum }) |quality| try std.testing.expectEqual(.least, quality.water());
}
