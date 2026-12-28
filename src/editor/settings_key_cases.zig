//! **What each row of Settings that is one key of `project.json` does**, and what
//! the command and the agent's tool are told for the same: `settings_keys_tests.zig`
//! does each with the mouse and the keyboard, and `settings_table_tests.zig` sees
//! that no row and no button is missing.
const Setting = @import("settings_catalog.zig").Setting;

/// One thing a person does on a row, and what the command and the agent's tool
/// are told for the same.
pub const Case = struct {
    setting: Setting,
    /// The block before it, with a key no zigame knows.
    before: []const u8 = "{\"future\":{\"kept\":[1,2]}}",
    /// The value whose button is pressed, or what is typed into the field.
    value: []const u8,
    patch: []const u8,
};

/// **Every row has its line here, and every button of a row**: a new row of
/// `settings_catalog.zig` without one fails `settings_table_tests.zig` by its name.
pub const cases = [_]Case{
    .{ .setting = .scene_size, .value = "80", .patch = "{\"resolution\":{\"scale\":0.8}}" },
    .{ .setting = .scene_size, .value = "67", .patch = "{\"resolution\":{\"scale\":0.67}}" },
    .{ .setting = .scene_size, .value = "50", .patch = "{\"resolution\":{\"scale\":0.5}}" },
    .{ .setting = .upscaler, .value = "temporal", .patch = "{\"resolution\":{\"upscaler\":\"temporal\"}}" },
    .{ .setting = .upscaler, .value = "spatial", .patch = "{\"resolution\":{\"upscaler\":\"spatial\"}}" },
    .{ .setting = .held_frame_rate, .value = "30", .patch = "{\"resolution\":{\"frame_rate\":30}}" },
    .{ .setting = .held_frame_rate, .value = "60", .patch = "{\"resolution\":{\"frame_rate\":60}}" },
    .{ .setting = .held_frame_rate, .value = "120", .patch = "{\"resolution\":{\"frame_rate\":120}}" },
    .{ .setting = .picture_quality, .value = "auto", .patch = "{\"resolution\":{\"quality\":\"auto\"}}" },
    .{ .setting = .picture_quality, .value = "standard", .patch = "{\"resolution\":{\"quality\":\"standard\"}}" },
    .{ .setting = .picture_quality, .value = "balanced", .patch = "{\"resolution\":{\"quality\":\"balanced\"}}" },
    .{ .setting = .picture_quality, .value = "low", .patch = "{\"resolution\":{\"quality\":\"low\"}}" },
    .{ .setting = .picture_quality, .value = "minimum", .patch = "{\"resolution\":{\"quality\":\"minimum\"}}" },
    .{ .setting = .picture_quality, .before = "{\"resolution\":{\"quality\":\"auto\"}}", .value = "project", .patch = "{\"resolution\":null}" },
    .{ .setting = .quality_when, .value = "menu", .patch = "{\"resolution\":{\"quality_when\":\"menu\"}}" },
    .{ .setting = .quality_when, .before = "{\"resolution\":{\"quality_when\":\"menu\",\"quality\":\"auto\"}}", .value = "", .patch = "{\"resolution\":{\"quality_when\":null}}" },
    .{ .setting = .least_scene_size, .value = "40", .patch = "{\"resolution\":{\"min_scale\":0.4}}" },
    .{ .setting = .most_scene_size, .value = "150", .patch = "{\"resolution\":{\"max_scale\":1.5}}" },
    .{ .setting = .sharpness, .value = "20", .patch = "{\"resolution\":{\"sharpness\":0.2}}" },
    .{ .setting = .air_quality, .value = "low", .patch = "{\"air_quality\":\"low\"}" },
    .{ .setting = .air_quality, .value = "medium", .patch = "{\"air_quality\":\"medium\"}" },
    .{ .setting = .air_quality, .value = "high", .patch = "{\"air_quality\":\"high\"}" },
    .{ .setting = .texture_budget, .value = " 1024 ", .patch = "{\"textures\":{\"budget_mb\":1024}}" },
    .{ .setting = .texture_streaming, .value = "false", .patch = "{\"textures\":{\"streaming\":false}}" },
    .{ .setting = .cloud_quality, .value = "low", .patch = "{\"cloud_quality\":\"low\"}" },
    .{ .setting = .cloud_quality, .value = "medium", .patch = "{\"cloud_quality\":\"medium\"}" },
    .{ .setting = .cloud_quality, .value = "high", .patch = "{\"cloud_quality\":\"high\"}" },
    .{ .setting = .weather_quality, .value = "low", .patch = "{\"weather_quality\":\"low\"}" },
    .{ .setting = .weather_quality, .value = "medium", .patch = "{\"weather_quality\":\"medium\"}" },
    .{ .setting = .weather_quality, .value = "high", .patch = "{\"weather_quality\":\"high\"}" },
    .{ .setting = .lockstep_rate, .value = "30", .patch = "{\"tick_rate\":30}" },
    .{ .setting = .lockstep_rate, .value = "20", .patch = "{\"tick_rate\":20}" },
    .{ .setting = .lockstep_rate, .value = "15", .patch = "{\"tick_rate\":15}" },
    .{ .setting = .player_traffic, .value = "12000", .patch = "{\"bytes_per_second\":12000}" },
    .{ .setting = .told_distance, .value = "60", .patch = "{\"relevance\":60}" },
    .{ .setting = .told_by_sight, .value = "true", .patch = "{\"sight\":true}" },
    .{ .setting = .fair_hits, .value = "true", .patch = "{\"fair_hits\":true}" },
    .{ .setting = .cover_time, .value = "0", .patch = "{\"cover_ms\":0}" },
    .{ .setting = .look_back, .value = "650", .patch = "{\"rewind_max_ms\":650}" },
    .{ .setting = .frame_budget, .value = "33.3", .patch = "{\"budget_ms\":33.3}" },
    .{ .setting = .memory_budget, .value = "512", .patch = "{\"memory_budget_mb\":512}" },
    .{ .setting = .effects_budget, .value = "4.5", .patch = "{\"effects_ms\":4.5}" },
    .{ .setting = .download_budget, .value = "0.5", .patch = "{\"download_budget_mb\":0.5}" },

    // What a key is when it is left out leaves it out.
    .{ .setting = .air_quality, .before = "{\"air_quality\":\"high\"}", .value = "auto", .patch = "{\"air_quality\":null}" },
    .{ .setting = .cloud_quality, .before = "{\"cloud_quality\":\"high\"}", .value = "auto", .patch = "{\"cloud_quality\":null}" },
    .{ .setting = .weather_quality, .before = "{\"weather_quality\":\"low\"}", .value = "auto", .patch = "{\"weather_quality\":null}" },
    .{ .setting = .lockstep_rate, .before = "{\"tick_rate\":30}", .value = "60", .patch = "{\"tick_rate\":null}" },
    .{ .setting = .player_traffic, .before = "{\"bytes_per_second\":12000}", .value = "30000", .patch = "{\"bytes_per_second\":null}" },
    .{ .setting = .told_distance, .before = "{\"relevance\":60}", .value = "0", .patch = "{\"relevance\":null}" },
    .{ .setting = .told_by_sight, .before = "{\"sight\":true}", .value = "false", .patch = "{\"sight\":null}" },
    .{ .setting = .fair_hits, .before = "{\"fair_hits\":true}", .value = "false", .patch = "{\"fair_hits\":null}" },
    .{ .setting = .cover_time, .before = "{\"cover_ms\":0}", .value = "200", .patch = "{\"cover_ms\":null}" },
    .{ .setting = .look_back, .before = "{\"rewind_max_ms\":650}", .value = "", .patch = "{\"rewind_max_ms\":null}" },
    .{ .setting = .frame_budget, .before = "{\"budget_ms\":33.3}", .value = "16.6", .patch = "{\"budget_ms\":null}" },
    .{ .setting = .memory_budget, .before = "{\"memory_budget_mb\":512,\"budget_ms\":8.3}", .value = "", .patch = "{\"memory_budget_mb\":null}" },
    .{ .setting = .download_budget, .before = "{\"download_budget_mb\":0.5}", .value = "", .patch = "{\"download_budget_mb\":null}" },
    .{ .setting = .texture_budget, .before = "{\"textures\":{\"budget_mb\":512,\"streaming\":false}}", .value = "2048", .patch = "{\"textures\":{\"budget_mb\":null}}" },
    .{ .setting = .texture_streaming, .before = "{\"textures\":{\"streaming\":false}}", .value = "true", .patch = "{\"textures\":null}" },

    // As large as the window, and nothing else: a block that is there draws the
    // scene over time all the same, so it goes, whatever it said of that.
    .{ .setting = .scene_size, .before = "{\"resolution\":{\"scale\":0.67}}", .value = "100", .patch = "{\"resolution\":null}" },
    .{ .setting = .scene_size, .before = "{\"resolution\":{\"scale\":0.67,\"upscaler\":\"temporal\"}}", .value = "100", .patch = "{\"resolution\":null}" },
    .{ .setting = .scene_size, .before = "{\"resolution\":{\"scale\":0.67,\"frame_rate\":0,\"sharpness\":0.5}}", .value = "100", .patch = "{\"resolution\":null}" },
    .{ .setting = .held_frame_rate, .before = "{\"resolution\":{\"frame_rate\":60}}", .value = "0", .patch = "{\"resolution\":null}" },
    // What else it says keeps it: a rate, the other way to fill the window (for
    // a player who chooses a smaller size), and what only a later zigame knows.
    .{ .setting = .scene_size, .before = "{\"resolution\":{\"scale\":0.67,\"frame_rate\":60}}", .value = "100", .patch = "{\"resolution\":{\"scale\":null}}" },
    .{ .setting = .scene_size, .before = "{\"resolution\":{\"scale\":0.67,\"upscaler\":\"spatial\"}}", .value = "100", .patch = "{\"resolution\":{\"scale\":null}}" },
    .{ .setting = .scene_size, .before = "{\"resolution\":{\"scale\":0.67,\"future\":1}}", .value = "100", .patch = "{\"resolution\":{\"scale\":null}}" },
};
