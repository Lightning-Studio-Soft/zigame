//! The MCP tools for navigation (docs/NAVIGATION.md → "Seeing it"): `nav_report`
//! and `nav_route`, each one op through `ctx.ops`, its answer as JSON and, when
//! a map was asked for, the picture. `tools.zig` re-exports the writers, which
//! `zigame nav` shares.
const std = @import("std");
const api = @import("../ops/api.zig");
const tools = @import("tools.zig");
const tool_args = @import("tool_args.zig");
const answer_budget = @import("answer_budget.zig");

const Stringify = std.json.Stringify;
const Context = tools.Context;
const CallError = tools.CallError;
const Args = tool_args.Args;

/// `nav_report`: what of the level can be walked on, and how its agents do. A
/// lean answer (`answer_budget`): agents who get where they go are counted and
/// not listed, unless `detail` asks for every one.
pub fn navReport(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const detail = (try args.optionalBool("detail")) orelse false;
    const result = ctx.ops.navReport(ctx.arena, .{
        .entity = try args.optionalEntity("entity"),
        .near = try args.optionalVec3("near"),
        .reach = try args.optionalF32("reach", 40),
        .map = try mapArgs(args),
    }) catch |err| return tool_args.writeRefusal(ctx, out, "nav_report", err);
    var document: std.Io.Writer.Allocating = .init(ctx.arena);
    var json: Stringify = .{ .writer = &document.writer };
    try writeNavReport(&json, result, .{ .detail = detail, .budget = &document });
    try writeWithMap(ctx, out, document.written(), result.map);
}

/// `nav_route`: the way from one place to another, or why there is none.
pub fn navRoute(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const result = ctx.ops.navRoute(ctx.arena, .{
        .entity = try args.optionalEntity("entity"),
        .from = try args.optionalVec3("from"),
        .to = try args.optionalVec3("to"),
        .target = try args.optionalEntity("target"),
        .radius = try args.optionalF32("radius", 0),
        .height = try args.optionalF32("height", 0),
        .jump_far = try optionalMetres(args, "jump_far"),
        .jump_up = try optionalMetres(args, "jump_up"),
        .drop = try optionalMetres(args, "drop"),
        .within = try args.optionalF32("within", 2),
        .map = try mapArgs(args),
    }) catch |err| return tool_args.writeRefusal(ctx, out, "nav_route", err);
    var document: std.Io.Writer.Allocating = .init(ctx.arena);
    var json: Stringify = .{ .writer = &document.writer };
    try writeNavRoute(&json, result, &document);
    try writeWithMap(ctx, out, document.written(), result.map);
}

fn mapArgs(args: Args) CallError!api.NavMapRequest {
    return .{ .out = try args.optionalString("out"), .floor = try optionalMetres(args, "floor") };
}

fn optionalMetres(args: Args, key: []const u8) CallError!?f32 {
    const given = args.get(key) orelse return null;
    return if (given == .null) null else try args.optionalF32(key, 0);
}

/// The answer, and the map it names as a picture.
fn writeWithMap(ctx: Context, out: *Stringify, text: []const u8, map: ?api.NavMap) CallError!void {
    const png: ?[]u8 = if (map) |drawn| tools.readProjectFile(ctx, drawn.path) catch null else null;
    try writeWithPicture(ctx, out, text, png);
}

/// A text answer and its optional PNG.
pub fn writeWithPicture(ctx: Context, out: *Stringify, text: []const u8, png: ?[]const u8) CallError!void {
    try out.beginObject();
    try out.objectField("content");
    try out.beginArray();
    try tool_args.writeTextBlock(out, text);
    if (png) |bytes| {
        const encoder = std.base64.standard.Encoder;
        const encoded = encoder.encode(try ctx.arena.alloc(u8, encoder.calcSize(bytes.len)), bytes);
        try out.beginObject();
        try out.objectField("type");
        try out.write("image");
        try out.objectField("data");
        try out.write(encoded);
        try out.objectField("mimeType");
        try out.write("image/png");
        try out.endObject();
    }
    try out.endArray();
    try out.endObject();
}

// ─── The documents ─────────────────────────────────────────────────────────

/// Which rows `writeNavReport` writes.
pub const NavReportView = struct {
    /// Every agent, also those who get where they go.
    detail: bool = false,
    /// The document being written, to stop at the budget (null: no budget).
    budget: ?*std.Io.Writer.Allocating = null,
};

/// The `nav_report` document.
pub fn writeNavReport(json: *Stringify, report: api.NavReport, view: NavReportView) Stringify.Error!void {
    try json.beginObject();
    try field(json, "playing", report.playing);
    try json.objectField("ground");
    try json.beginArray();
    // Many sizes of agent show fewer pieces of ground each.
    const most_islands = @max(api.max_nav_islands / @max(report.meshes.len, 1), 1);
    for (report.meshes) |*mesh| try writeMesh(json, mesh, most_islands);
    try json.endArray();
    if (report.cut) try field(json, "note", "the level goes on past what was looked at: near and reach name another part of it");
    try json.objectField("agents");
    try json.beginObject();
    try field(json, "total", report.agent_count);
    for (report.states, api.nav_states) |count, name| if (count > 0) try field(json, name, count);
    try json.endObject();

    // Whoever can't get there comes first in the list.
    var wanted: usize = 0;
    for (report.agents) |*row| wanted += @intFromBool(view.detail or row.trouble or report.agents.len == 1);
    if (wanted > 0) {
        try json.objectField("rows");
        try json.beginArray();
        var shown: usize = 0;
        for (report.agents[0..wanted]) |*row| {
            // Many sizes of agent fill a page with their ground: one row there always is.
            if (view.budget) |document| if (shown > 0 and document.written().len >= answer_budget.rows_chars) break;
            try writeAgent(json, row, report.meshes.len > 1);
            shown += 1;
        }
        try json.endArray();
        if (shown < wanted) try field(json, "more", wanted - shown);
        // Who can't get there, and the reason was not looked for.
        if (report.unexplained > 0) try field(json, "unexplained", report.unexplained);
        if (shown < wanted or report.unexplained > 0) try field(json, "next", "entity names one agent and answers all about it, also why it does not get there");
    }
    if (report.ticks > 1) {
        try json.objectField("ms_per_tick");
        try json.print("{d:.3}", .{report.mean_ms});
        try json.objectField("worst_ms");
        try json.print("{d:.3}", .{report.worst_ms});
    }
    if (report.map) |*map| try writeMap(json, map);
    try json.endObject();
}

fn writeMesh(json: *Stringify, mesh: *const api.NavMeshRow, most_islands: usize) Stringify.Error!void {
    const islands = mesh.islands[0..@min(mesh.islands.len, most_islands)];
    try json.beginObject();
    try number(json, "radius", mesh.radius);
    try number(json, "height", mesh.height);
    try number(json, "step_height", mesh.step_height);
    try number(json, "max_slope_deg", mesh.max_slope_deg);
    try field(json, "agents", mesh.agents);
    try field(json, "tiles", mesh.tiles);
    try field(json, "polygons", mesh.polygons);
    try number(json, "square_metres", mesh.square_metres);
    try field(json, "kilobytes", mesh.bytes / 1024);
    var links: u32 = 0;
    for (mesh.links) |count| links += count;
    if (links > 0) {
        try json.objectField("links");
        try json.beginObject();
        for (mesh.links, api.nav_link_kinds) |count, name| if (count > 0) try field(json, name, count);
        try json.endObject();
    }
    try json.objectField("islands");
    try json.beginArray();
    for (islands) |*island| {
        try json.beginObject();
        try number(json, "square_metres", island.square_metres);
        try place(json, "place", island.place);
        try place(json, "low", island.low);
        try place(json, "high", island.high);
        if (island.links > 0) try field(json, "links", island.links);
        try json.endObject();
    }
    try json.endArray();
    if (mesh.island_count > islands.len) try field(json, "smaller_islands", mesh.island_count - islands.len);
    try json.endObject();
}

fn writeAgent(json: *Stringify, row: *const api.NavAgentRow, names_ground: bool) Stringify.Error!void {
    try json.beginObject();
    try field(json, "entity", row.entity);
    if (row.name.len > 0) try field(json, "name", row.name);
    try field(json, "state", row.state);
    if (row.why.len > 0) try field(json, "why", row.why);
    try place(json, "at", row.place);
    if (row.goal) |goal| {
        try place(json, "goal", goal);
        try number(json, "left", row.left);
    }
    if (names_ground) try field(json, "ground", row.mesh);
    if (row.island > 0) try field(json, "island", row.island);
    // One place it can't reach is what `why` already says.
    if (row.places.len > 1 or (row.places.len == 1 and row.places[0].reached)) {
        try json.objectField("places");
        try json.beginArray();
        for (row.places) |*given| {
            try json.beginObject();
            try place(json, "at", given.place);
            try field(json, "reached", given.reached);
            try number(json, "metres", given.metres);
            if (given.why.len > 0) try field(json, "why", given.why);
            try json.endObject();
        }
        try json.endArray();
    }
    try json.endObject();
}

/// The `nav_route` document. `budget` is what is being written, to stop at it.
pub fn writeNavRoute(json: *Stringify, way: api.NavRoute, budget: ?*std.Io.Writer.Allocating) Stringify.Error!void {
    try json.beginObject();
    try field(json, "reached", way.reached);
    if (way.why.len > 0) try field(json, "why", way.why);
    try number(json, "metres", way.metres);
    if (way.from) |from| try place(json, "from", from);
    if (way.to) |to| try place(json, "to", to);
    if (way.corners.len > 0) {
        try json.objectField("corners");
        try json.beginArray();
        var shown: usize = 0;
        for (way.corners) |*corner| {
            if (budget) |document| if (document.written().len >= answer_budget.rows_chars) break;
            try json.beginObject();
            try place(json, "at", corner.place);
            if (!std.mem.eql(u8, corner.how, "walk")) try field(json, "how", corner.how);
            try json.endObject();
            shown += 1;
        }
        try json.endArray();
        if (shown < way.corners.len) try field(json, "more", way.corners.len - shown);
    }
    if (way.map) |*map| try writeMap(json, map);
    try json.endObject();
}

fn writeMap(json: *Stringify, map: *const api.NavMap) Stringify.Error!void {
    try json.objectField("map");
    try json.beginObject();
    try field(json, "path", map.path);
    try field(json, "width", map.width);
    try field(json, "height", map.height);
    if (map.from_the_side) try field(json, "corners", "x and y: a side view");
    try corner2(json, "upper_left", map.upper_left);
    try corner2(json, "lower_right", map.lower_right);
    try json.endObject();
}

fn field(json: *Stringify, name: []const u8, value: anytype) Stringify.Error!void {
    try json.objectField(name);
    try json.write(value);
}

/// A length to the centimetre.
fn number(json: *Stringify, name: []const u8, value: f32) Stringify.Error!void {
    try json.objectField(name);
    try json.write(rounded(value));
}

fn place(json: *Stringify, name: []const u8, value: [3]f32) Stringify.Error!void {
    try json.objectField(name);
    try json.write([3]f32{ rounded(value[0]), rounded(value[1]), rounded(value[2]) });
}

fn corner2(json: *Stringify, name: []const u8, value: [2]f32) Stringify.Error!void {
    try json.objectField(name);
    try json.write([2]f32{ rounded(value[0]), rounded(value[1]) });
}

fn rounded(value: f32) f32 {
    if (!std.math.isFinite(value)) return 0;
    // No -0 for whoever reads it.
    return @round(value * 100) / 100 + 0.0;
}
