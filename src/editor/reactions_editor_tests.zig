//! **The reactions row editor**, both halves: the model
//! (`editor/reactions_editor.zig`) with no GPU, and the block it draws in the
//! property grid, driven with a real mouse through the pane harness.
//!
//! Written before the block existed (2026-09-06): the first run was
//! `error.TagNotFound` on `reaction-add`, which is what a test written first
//! looks like.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const reactions_editor = @import("reactions_editor.zig");
const inspect_drawer = @import("inspect_drawer.zig");
const harness_mod = @import("pane_test_harness.zig");
const preview_pane_mod = @import("preview_pane.zig");
const context_mod = @import("context.zig");
const ops_mod = @import("../ops/ops.zig");
const components = @import("../components/mod.zig");
const world_mod = @import("../ecs/world.zig");
const registry_mod = @import("../ecs/component_registry.zig");
const field_access = @import("../ecs/field_access.zig");
const validate = @import("../project/validate.zig");
const rumble_patterns = @import("../runtime/rumble_patterns.zig");
const serialization = @import("../scene/serialization.zig");
const blocking_io = @import("../util/blocking_io.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const World = world_mod.World;
const ComponentRegistry = registry_mod.ComponentRegistry;
const Row = reactions_editor.Row;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

// ─── The model ──────────────────────────────────────────────────────────────

test "every action says what its target is and whether it carries a value" {
    // Exhaustive on purpose: a new action is a compile error here until
    // somebody decides what its target means, rather than a text field the
    // drawer offers for something that is not text.
    for (std.meta.tags(reactions_editor.Action)) |action| {
        const kind = reactions_editor.targetKind(action);
        try expect(reactions_editor.targetLabel(action).len > 0);
        try expect(reactions_editor.valueLabel(action).len > 0);
        try expect(reactions_editor.actionLabel(action).len > 0);
        try expect(reactions_editor.targetPlaceholder(action).len > 0);
        // The four kinds a picker can offer are the four the drawer draws a
        // picker for; everything else is typed.
        switch (kind) {
            .entity, .variable, .component_field, .component => {},
            .sound, .scene, .slot, .event_name, .screen, .level, .context => {},
            // `rumble` shakes player 1's pad and `pad_light` lights it, the
            // level actions act on the level being played, and `leave_game`
            // leaves the live net match: the drawer draws no field for them.
            .none => try expect(action == .rumble or action == .pad_light or action == .complete_level or action == .leave_level or action == .leave_game),
        }
    }
    // One that carries nothing at all, so no Value row is drawn under it.
    try expectEqual(reactions_editor.ValueKind.none, reactions_editor.valueKind(.destroy));
    // `load_scene` carries its mode: replace, additive, unload or swap.
    try expectEqual(reactions_editor.ValueKind.text, reactions_editor.valueKind(.load_scene));
    try expectEqualStrings("Mode", reactions_editor.valueLabel(.load_scene));
    try expectEqual(reactions_editor.ValueKind.number, reactions_editor.valueKind(.add_to_variable));
    try expectEqual(reactions_editor.ValueKind.text, reactions_editor.valueKind(.set_variable));
    // An action's label is words, not an identifier: it is what the dropdown
    // shows and what the checkpoint says.
    try expectEqualStrings("load scene", reactions_editor.actionLabel(.load_scene));
    try expectEqualStrings("add to variable", reactions_editor.actionLabel(.add_to_variable));
}

test "only custom and variable rows want an event name" {
    try expect(reactions_editor.wantsEventName(.custom));
    try expect(reactions_editor.wantsEventName(.variable));
    try expect(!reactions_editor.wantsEventName(.enter));
    try expect(!reactions_editor.wantsEventName(.collect));
}

test "the dropdown entries are the enums, in the enums' own order" {
    try expectEqual(@typeInfo(reactions_editor.Action).@"enum".field_names.len, reactions_editor.action_labels.len);
    try expectEqual(@typeInfo(reactions_editor.Kind).@"enum".field_names.len, reactions_editor.kind_labels.len);
    // The index a dropdown reports IS the enum's value, which is what lets the
    // row editor write it back without a lookup table.
    try expectEqualStrings("enter", reactions_editor.kind_labels[0]);
    try expectEqualStrings("destroy", reactions_editor.action_labels[0]);
}

test "a Component.field target is composed and split by the same rules" {
    var buffer: [reactions_editor.reactions.max_target_len + 1]u8 = undefined;
    try expectEqualStrings("Counter/Label.text", reactions_editor.composeFieldTarget(&buffer, "Counter", "Label", "text"));
    try expectEqualStrings("Label.text", reactions_editor.composeFieldTarget(&buffer, "", "Label", "text"));
    try expectEqualStrings("Label", reactions_editor.composeFieldTarget(&buffer, "", "Label", ""));

    const both = reactions_editor.splitTarget("Counter/Label.text");
    try expectEqualStrings("Counter", both.entity);
    try expectEqualStrings("Label", both.component);
    try expectEqualStrings("text", both.field);

    const here = reactions_editor.splitTarget("Label.text");
    try expectEqualStrings("", here.entity);
    try expectEqualStrings("Label", here.component);
    try expectEqualStrings("text", here.field);

    // `enable`'s target has no field at all, and must not be read as one.
    const whole = reactions_editor.splitTarget("Door/Mover");
    try expectEqualStrings("Door", whole.entity);
    try expectEqualStrings("Mover", whole.component);
    try expectEqualStrings("", whole.field);
}

test "the caption names the entity, the component, the row and what it does" {
    var row: Row = .{ .on = .enter, .do = .load_scene };
    reactions_editor.setText(&row.target, &row.target_len, "scenes/win.json");
    var buffer: [96]u8 = undefined;
    try expectEqualStrings(
        "Set Gate Trigger reaction 1 to load scene scenes/win.json",
        reactions_editor.rowCaption(&buffer, "Gate", "Trigger", 0, &row, .do),
    );
    // The `on` column is about WHEN, so its caption says when.
    try expectEqualStrings(
        "Set Gate Trigger reaction 1 to fire on enter",
        reactions_editor.rowCaption(&buffer, "Gate", "Trigger", 0, &row, .on),
    );
    row.on = .custom;
    reactions_editor.setText(&row.event, &row.event_len, "gate:reached");
    try expectEqualStrings(
        "Set Gate Trigger reaction 1 to fire on custom \"gate:reached\"",
        reactions_editor.rowCaption(&buffer, "Gate", "Trigger", 0, &row, .event),
    );

    var counting: Row = .{ .on = .collect, .do = .add_to_variable };
    reactions_editor.setText(&counting.target, &counting.target_len, "coins");
    reactions_editor.setText(&counting.value, &counting.value_len, "1");
    try expectEqualStrings(
        "Set Coin Collectible reaction 2 to add 1 to coins",
        reactions_editor.rowCaption(&buffer, "Coin", "Collectible", 1, &counting, .value),
    );

    // The three table verbs.
    try expectEqualStrings(
        "Added a reaction to Gate Trigger",
        reactions_editor.tableCaption(&buffer, "Gate", "Trigger", 0, .added),
    );
    try expectEqualStrings(
        "Removed Gate Trigger reaction 2",
        reactions_editor.tableCaption(&buffer, "Gate", "Trigger", 1, .removed),
    );
}

test "two edits of the same column are one checkpoint, of different columns are two" {
    const first = reactions_editor.editKey(7, "Trigger", 0, .do);
    try expectEqual(first, reactions_editor.editKey(7, "Trigger", 0, .do));
    try expect(first != reactions_editor.editKey(7, "Trigger", 0, .target));
    try expect(first != reactions_editor.editKey(7, "Trigger", 1, .do));
    try expect(first != reactions_editor.editKey(8, "Trigger", 0, .do));
    try expect(first != reactions_editor.editKey(7, "Collectible", 0, .do));
    // Never zero: the drawer reads 0 as "this edit has no identity".
    try expect(first != 0);
}

/// A world with the built-ins registered, a `Variables` table declaring
/// `coins`, and one named entity — everything the diagnosis needs.
const Model = struct {
    world: World,
    registry: ComponentRegistry,

    fn init() !Model {
        var self = Model{
            .world = World.init(allocator),
            .registry = ComponentRegistry.init(allocator),
        };
        try components.registerBuiltins(&self.registry);
        const game = try self.world.createNamedEntity("Game");
        var table = components.Variables{};
        _ = table.declare("coins");
        try self.world.setComponent(game, components.Variables, table);
        _ = try self.world.createNamedEntity("Counter");
        return self;
    }

    fn deinit(self: *Model) void {
        self.registry.deinit();
        self.world.deinit();
    }

    fn ctx(self: *Model) validate.RowContext {
        return .{
            .registry = &self.registry,
            .world = &self.world,
            .variables = components.variables_mod.tableConst(&self.world),
        };
    }
};

test "an unknown target is diagnosed in `check`'s own words" {
    var model = try Model.init();
    defer model.deinit();
    var buffer: [reactions_editor.problem_bytes]u8 = undefined;

    // A variable the scene declares: nothing to say.
    var good: Row = .{ .on = .collect, .do = .add_to_variable };
    reactions_editor.setText(&good.target, &good.target_len, "coins");
    try expectEqualStrings("", reactions_editor.problemText(&buffer, model.ctx(), &good));
    try expect(!reactions_editor.problemIsError(model.ctx(), &good));

    // …and one it does not.
    var bad: Row = .{ .on = .collect, .do = .add_to_variable };
    reactions_editor.setText(&bad.target, &bad.target_len, "score");
    try expectEqualStrings(
        "This reaction writes \"score\", which this scene declares no variable for",
        reactions_editor.problemText(&buffer, model.ctx(), &bad),
    );
    try expect(reactions_editor.problemIsError(model.ctx(), &bad));

    // A `set_field` that is not `Component.field`.
    var loose: Row = .{ .on = .enter, .do = .set_field };
    reactions_editor.setText(&loose.target, &loose.target_len, "Label");
    try expectEqualStrings(
        "This reaction sets \"Label\", which is not Component.field",
        reactions_editor.problemText(&buffer, model.ctx(), &loose),
    );

    // A component nothing answers to.
    var ghost: Row = .{ .on = .enter, .do = .set_field };
    reactions_editor.setText(&ghost.target, &ghost.target_len, "Lable.text");
    try expectEqualStrings(
        "This reaction names no component \"Lable\"",
        reactions_editor.problemText(&buffer, model.ctx(), &ghost),
    );

    // A field that component has not got, named with the component.
    var typo: Row = .{ .on = .enter, .do = .set_field };
    reactions_editor.setText(&typo.target, &typo.target_len, "Label.txet");
    try expectEqualStrings(
        "This reaction Label has no field \"txet\"",
        reactions_editor.problemText(&buffer, model.ctx(), &typo),
    );

    // An entity nothing is called is a WARNING: it may be spawned while the
    // game runs, so the drawer must not paint it as an error.
    var later: Row = .{ .on = .enter, .do = .destroy };
    reactions_editor.setText(&later.target, &later.target_len, "Boss");
    try expect(reactions_editor.problemText(&buffer, model.ctx(), &later).len > 0);
    try expect(!reactions_editor.problemIsError(model.ctx(), &later));
}

test "the sentence under a row is whole, however long the words of the row are" {
    var model = try Model.init();
    defer model.deinit();
    const words: [components.reactions.max_value_len]u8 = @splat('w');
    const patterns: rumble_patterns.Table = .{};
    var ctx = model.ctx();
    ctx.rumbles = &patterns;
    for ([_]struct { do: @FieldType(Row, "do"), target: []const u8 = "", value: []const u8 = "" }{
        .{ .do = .pad_light, .value = &words },
        .{ .do = .rumble, .value = &words },
        .{ .do = .play_effect, .target = "fire", .value = &words },
    }) |case| {
        var row: Row = .{ .on = .enter, .do = case.do };
        reactions_editor.setText(&row.target, &row.target_len, case.target);
        reactions_editor.setText(&row.value, &row.value_len, case.value);
        var found: [validate.max_row_problems]validate.RowProblem = undefined;
        try expect(validate.diagnoseReactionRow(ctx, &row, &found) > 0);
        var whole: [2048]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&whole);
        try writer.writeAll("This reaction ");
        try found[0].write(&writer);
        var buffer: [reactions_editor.problem_bytes]u8 = undefined;
        try expectEqualStrings(writer.buffered(), reactions_editor.problemText(&buffer, ctx, &row));
    }
}

test "a level's row is judged by what the start scene declares, as zigame check judges it" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = try std.fs.path.join(allocator, &.{ buffer[0..try tmp.dir.realPath(std.testing.io, &buffer)], "proj" });
    defer allocator.free(root);
    var project = try Project.createWithOptions(allocator, root, "platformer_game", "Levels", .{ .git = false });
    project.deinit();
    const session = try Session.open(allocator, blocking_io.io(), root);
    defer session.deinit();
    try session.ops().loadScene("scenes/level1.json");
    const drawer = try allocator.create(inspect_drawer.InspectDrawer);
    defer allocator.destroy(drawer);
    drawer.* = .{};
    const exit = try session.ops().spawn(.{ .name = "Way out", .components_json = "{\"Transform\":{},\"Trigger\":{}}" });
    var said: [reactions_editor.problem_bytes]u8 = undefined;
    // The start scene has the variable "lives" and lists three levels.
    for ([_]struct { do: @FieldType(Row, "do"), target: []const u8, wrong: bool }{
        .{ .do = .add_to_variable, .target = "lives", .wrong = false },
        .{ .do = .add_to_variable, .target = "nosuch", .wrong = true },
        .{ .do = .start_level, .target = "2", .wrong = false },
        .{ .do = .start_level, .target = "next", .wrong = false },
        .{ .do = .start_level, .target = "nosuch", .wrong = true },
    }) |case| {
        errdefer std.debug.print("{t} {s}\n", .{ case.do, case.target });
        var row: Row = .{ .on = .enter, .do = case.do };
        reactions_editor.setText(&row.target, &row.target_len, case.target);
        const context = drawer.rowContext(session, exit);
        try expectEqual(case.wrong, reactions_editor.problemIsError(context, &row));
        // ... and `check` says the same of the level as it is on disk.
        var fields: [160]u8 = undefined;
        try session.ops().setComponent(.{
            .entity = exit,
            .component = "Trigger",
            .fields_json = try std.fmt.bufPrint(&fields, "{{\"reactions\":[{{\"on\":\"enter\",\"do\":\"{t}\",\"target\":\"{s}\"}}]}}", .{ case.do, case.target }),
        });
        try session.ops().saveScene("scenes/level1.json");
        const report = try session.ops().check(allocator);
        defer Session.freeCheckResult(allocator, report);
        var checked: []const u8 = "";
        for (report.diagnostics) |finding| {
            const at = std.mem.find(u8, finding.message, "\"Way out\"") orelse continue;
            const row_at = std.mem.findPos(u8, finding.message, at, "Trigger reaction 1 ") orelse continue;
            if (checked.len == 0) checked = finding.message[row_at + "Trigger reaction 1 ".len ..];
        }
        const sentence = reactions_editor.problemText(&said, context, &row);
        try expectEqualStrings(checked, if (sentence.len > 0) sentence["This reaction ".len..] else "");
    }
    // A level the start scene gets is right as soon as its file has it.
    var row: Row = .{ .on = .enter, .do = .start_level };
    reactions_editor.setText(&row.target, &row.target_len, "nosuch");
    try session.loadDefaultScene();
    const list = session.world.getComponentMut(session.world.entitiesWith(components.Levels)[0], components.Levels).?;
    try expect(list.add("nosuch", "scenes/level1.json"));
    try session.ops().saveScene(session.project.defaultScenePath());
    try session.ops().loadScene("scenes/level1.json");
    try expectEqualStrings("", reactions_editor.problemText(&said, drawer.rowContext(session, exit), &row));
    // The start scene itself has the lists, and a name it has not is wrong there.
    try session.loadDefaultScene();
    row.do = .add_to_variable;
    try expect(reactions_editor.problemIsError(drawer.rowContext(session, 0), &row));
}

test "a row naming both a missing entity and a missing component reports both" {
    var model = try Model.init();
    defer model.deinit();
    var row: Row = .{ .on = .enter, .do = .set_field };
    reactions_editor.setText(&row.target, &row.target_len, "Boss/Lable.text");
    var found: [validate.max_row_problems]validate.RowProblem = undefined;
    const count = validate.diagnoseReactionRow(model.ctx(), &row, &found);
    try expectEqual(@as(usize, 2), count);
    try expectEqual(validate.RowProblem.Kind.unknown_entity, found[0].kind);
    try expectEqual(validate.RowProblem.Kind.no_such_component, found[1].kind);
}

// ─── The table's own arithmetic ─────────────────────────────────────────────

/// A `Trigger` on the stack, so the row helpers can be driven against real
/// component bytes without a world.
const Table = struct {
    trigger: components.Trigger = .{},

    fn bytes(self: *Table) [*]u8 {
        return @ptrCast(std.mem.asBytes(&self.trigger));
    }

    fn table(self: *Table) *const reactions_editor.RowsDescriptor {
        _ = self;
        return &components.trigger_mod.meta.rows[0];
    }
};

test "adding, removing and reordering rows keeps the bytes deterministic" {
    var fixture = Table{};
    const bytes = fixture.bytes();
    const table = fixture.table();

    try expect(reactions_editor.addRow(bytes, table));
    try expect(reactions_editor.addRow(bytes, table));
    try expectEqual(@as(usize, 2), field_access.rowCount(bytes, table));

    var first = reactions_editor.readRow(bytes, table, 0);
    first.do = .load_scene;
    reactions_editor.setText(&first.target, &first.target_len, "scenes/win.json");
    reactions_editor.writeRow(bytes, table, 0, &first);
    var second = reactions_editor.readRow(bytes, table, 1);
    second.do = .emit_event;
    reactions_editor.setText(&second.target, &second.target_len, "gate:reached");
    reactions_editor.writeRow(bytes, table, 1, &second);

    // Moving row 2 up swaps them.
    try expect(reactions_editor.moveRow(bytes, table, 1, .up));
    try expectEqual(reactions_editor.Action.emit_event, reactions_editor.readRow(bytes, table, 0).do);
    try expectEqual(reactions_editor.Action.load_scene, reactions_editor.readRow(bytes, table, 1).do);
    // …and the ends refuse rather than wrapping.
    try expect(!reactions_editor.moveRow(bytes, table, 0, .up));
    try expect(!reactions_editor.moveRow(bytes, table, 1, .down));

    // Removing row 1 slides row 2 up AND blanks the tail, so two tables that
    // hold the same rows hold the same BYTES — which is what the state digest
    // and a byte-identical scene file depend on.
    try expect(reactions_editor.removeRow(bytes, table, 0));
    try expectEqual(@as(usize, 1), field_access.rowCount(bytes, table));
    try expectEqual(reactions_editor.Action.load_scene, reactions_editor.readRow(bytes, table, 0).do);

    var fresh = Table{};
    var only = reactions_editor.readRow(fresh.bytes(), fresh.table(), 0);
    only.do = .load_scene;
    reactions_editor.setText(&only.target, &only.target_len, "scenes/win.json");
    _ = reactions_editor.addRow(fresh.bytes(), fresh.table());
    reactions_editor.writeRow(fresh.bytes(), fresh.table(), 0, &only);
    try std.testing.expectEqualSlices(
        u8,
        std.mem.asBytes(&fresh.trigger),
        std.mem.asBytes(&fixture.trigger),
    );
}

test "a full table refuses another row rather than growing" {
    var fixture = Table{};
    const bytes = fixture.bytes();
    const table = fixture.table();
    for (0..reactions_editor.reactions.capacity) |_| try expect(reactions_editor.addRow(bytes, table));
    try expect(!reactions_editor.addRow(bytes, table));
}

test "the table's JSON is what set_component parses" {
    var fixture = Table{};
    const bytes = fixture.bytes();
    const table = fixture.table();
    try expect(reactions_editor.addRow(bytes, table));
    var row = reactions_editor.readRow(bytes, table, 0);
    row.on = .enter;
    row.do = .load_scene;
    reactions_editor.setText(&row.target, &row.target_len, "scenes/win.json");
    reactions_editor.writeRow(bytes, table, 0, &row);

    var buffer: [reactions_editor.json_bytes]u8 = undefined;
    const json = reactions_editor.tableJson(&buffer, table, bytes) orelse return error.NoJson;
    try expect(std.mem.startsWith(u8, json, "{\"reactions\":"));
    try expect(std.mem.indexOf(u8, json, "\"on\":\"enter\"") != null);
    try expect(std.mem.indexOf(u8, json, "\"do\":\"load_scene\"") != null);
    try expect(std.mem.indexOf(u8, json, "\"target\":\"scenes/win.json\"") != null);

    // …and it round-trips: applying it to a fresh component reproduces the row.
    var fresh = components.Trigger{};
    var registry = ComponentRegistry.init(allocator);
    defer registry.deinit();
    try components.registerBuiltins(&registry);
    const meta = registry.getMetaByName("Trigger").?;
    var diag: serialization.Diag = .{};
    try serialization.applyComponentJsonText(
        allocator,
        meta,
        @ptrCast(std.mem.asBytes(&fresh)),
        json,
        &diag,
    );
    const applied = reactions_editor.readRow(@ptrCast(std.mem.asBytes(&fresh)), table, 0);
    try expectEqual(reactions_editor.Action.load_scene, applied.do);
    try expectEqualStrings("scenes/win.json", applied.getTarget());
}

test "a picker borrows its names and finds the one a row already holds" {
    var picker: reactions_editor.Picker = .{};
    picker.add(reactions_editor.this_entity);
    picker.add("Player");
    picker.add("Gate");
    try expectEqual(@as(usize, 3), picker.slice().len);
    try expectEqual(@as(?usize, 2), picker.indexOf("Gate"));
    try expectEqual(@as(?usize, null), picker.indexOf("Nobody"));
    picker.reset();
    try expectEqual(@as(usize, 0), picker.slice().len);
    // Past the cap it stops rather than writing off the end.
    for (0..reactions_editor.max_choices + 8) |_| picker.add("x");
    try expectEqual(reactions_editor.max_choices, picker.slice().len);
}

test "setting a text column truncates rather than refusing, and blanks the tail" {
    var row: Row = .{};
    const long: [reactions_editor.reactions.max_target_len + 40]u8 = @splat('z');
    reactions_editor.setText(&row.target, &row.target_len, &long);
    try expectEqual(reactions_editor.reactions.max_target_len, row.getTarget().len);
    // The tail is zeroed, so two rows that show the same text hold the same
    // bytes (the trap `writeFieldText` was written for).
    reactions_editor.setText(&row.target, &row.target_len, "ab");
    try expectEqualStrings("ab", row.getTarget());
    for (row.target[2..]) |byte| try expectEqual(@as(u8, 0), byte);
}

// ─── The block, in a real frame ─────────────────────────────────────────────

/// `blessTagged` lives in `input_sheet_tests.zig` (it names the `ui_paths`
/// build option, which only the full TEST module has).
const fixtures = @import("input_sheet_tests.zig");

/// A top-down project with a `Trigger` carrying one reaction row, selected —
/// the drawer then shows the Reactions block with a real row in it.
const Drawn = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,
    preview: preview_pane_mod.PreviewPane,
    ctx: context_mod.Context,
    harness: *harness_mod.Harness,

    fn init(harness: *harness_mod.Harness) !Drawn {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, "top_down_2d", "Rows", .{ .git = false });
        project.deinit();
        const session = try Session.open(allocator, blocking_io.io(), root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        return .{
            .tmp = tmp,
            .root = root,
            .session = session,
            .preview = preview_pane_mod.PreviewPane.init(
                allocator,
                harness.device.device,
                harness.device.queue,
                harness.device.instance,
                &harness.overlay.renderer,
                session,
            ),
            .ctx = .{
                .window = undefined,
                .now = 1.0,
                .dt = Session.fixed_dt,
                .settle_pass = true,
                .text_input_active = false,
                .fps = 60,
                .frame_ms = 16,
            },
            .harness = harness,
        };
    }

    fn deinit(self: *Drawn) void {
        self.preview.deinit();
        self.session.deinit();
        self.tmp.cleanup();
        allocator.free(self.root);
    }

    pub fn draw(self: *Drawn) void {
        var root = ds.windowFrame(@src()).focused(true).draw();
        self.preview.draw(&self.ctx);
        root.deinit();
        self.session.tick(Session.fixed_dt);
        self.ctx.now += Session.fixed_dt;
    }

    fn settle(self: *Drawn, count: usize) !void {
        for (0..count) |_| {
            try self.harness.open();
            self.draw();
            try self.harness.close();
        }
    }

    fn find(self: *Drawn, name: []const u8) ?u32 {
        var iterator = self.session.world.entityIterator();
        while (iterator.next()) |entity| {
            const found = self.session.world.getName(entity) orelse continue;
            if (std.mem.eql(u8, found, name)) return entity;
        }
        return null;
    }
};

test "the Reactions block draws a row with the controls the action asks for" {
    var harness = try harness_mod.openShared(allocator, 1100, 1400);
    defer harness.deinit();
    var drawn = try Drawn.init(&harness);
    defer drawn.deinit();
    try drawn.settle(6);

    const gate = try drawn.session.ops().spawn(.{
        .name = "Exit",
        .components_json = "{\"Transform\":{\"position\":[9,0.5,0]}," ++
            "\"Trigger\":{\"size\":[1,1,1]," ++
            "\"reactions\":[{\"on\":\"enter\",\"do\":\"destroy\",\"target\":\"\"}]}}",
    });
    drawn.preview.drawer.state.selectAndOpen(gate);
    drawn.preview.drawer.reveal = 1;
    try drawn.settle(10);

    // Every control the row needs, and none it does not: `destroy` carries
    // no value, so there is no Value field to fill in wrongly.
    try expect(harness.window().tags.get(reactions_editor.add_tag) != null);
    try expect(harness.window().tags.get(reactions_editor.on_tag) != null);
    try expect(harness.window().tags.get(reactions_editor.do_tag) != null);
    try expect(harness.window().tags.get(reactions_editor.target_tag) != null);
    try expect(harness.window().tags.get(reactions_editor.value_tag) == null);
    try expect(harness.window().tags.get(reactions_editor.remove_tag) != null);
    // The row is right, so nothing is flagged.
    try expect(harness.window().tags.get(reactions_editor.problem_tag) == null);

    // `load_scene` carries its mode: the Value row is its Mode.
    try drawn.session.ops().setComponent(.{
        .entity = gate,
        .component = "Trigger",
        .fields_json = "{\"reactions\":[{\"on\":\"enter\",\"do\":\"load_scene\",\"target\":\"scenes/main.json\",\"value\":\"additive\"}]}",
    });
    try drawn.settle(6);
    try expect(harness.window().tags.get(reactions_editor.value_tag) != null);
    try expect(harness.window().tags.get(reactions_editor.problem_tag) == null);
    // …and a mode that is not one of the four is said under the row.
    try drawn.session.ops().setComponent(.{
        .entity = gate,
        .component = "Trigger",
        .fields_json = "{\"reactions\":[{\"on\":\"enter\",\"do\":\"load_scene\",\"target\":\"scenes/main.json\",\"value\":\"sideways\"}]}",
    });
    try drawn.settle(6);
    try expect(harness.window().tags.get(reactions_editor.problem_tag) != null);

    // …and an action that DOES carry a value grows the field.
    try drawn.session.ops().setComponent(.{
        .entity = gate,
        .component = "Trigger",
        .fields_json = "{\"reactions\":[{\"on\":\"enter\",\"do\":\"add_to_variable\",\"target\":\"coins\",\"value\":\"3\"}]}",
    });
    try drawn.settle(6);
    try expect(harness.window().tags.get(reactions_editor.value_tag) != null);
    try expect(harness.window().tags.get(reactions_editor.problem_tag) == null);

    // A variable this scene never declares is reported under the row, and the
    // row stops being reported the moment it is right again.
    try drawn.session.ops().setComponent(.{
        .entity = gate,
        .component = "Trigger",
        .fields_json = "{\"reactions\":[{\"on\":\"enter\",\"do\":\"add_to_variable\",\"target\":\"score\",\"value\":\"3\"}]}",
    });
    try drawn.settle(6);
    try expect(harness.window().tags.get(reactions_editor.problem_tag) != null);
}

test "the Reactions block, at 175 %" {
    var harness = try harness_mod.openShared(allocator, 1100 * 7 / 4, 1400 * 7 / 4);
    defer harness.deinit();
    harness.scale = 1.75;
    harness.fixed_clock = true;
    var drawn = try Drawn.init(&harness);
    defer drawn.deinit();
    try drawn.settle(24);

    const gate = try drawn.session.ops().spawn(.{
        .name = "Exit",
        .components_json = "{\"Transform\":{\"position\":[9,0.5,0]}," ++
            "\"Trigger\":{\"size\":[1,1,1],\"filter_tag\":\"player\"," ++
            "\"reactions\":[{\"on\":\"enter\",\"do\":\"load_scene\",\"target\":\"scenes/win.json\"}," ++
            "{\"on\":\"enter\",\"do\":\"add_to_variable\",\"target\":\"coins\",\"value\":\"5\"}]}}",
    });
    drawn.preview.drawer.state.selectAndOpen(gate);
    drawn.preview.drawer.reveal = 1;
    try drawn.settle(24);
    try fixtures.blessTagged(
        &harness,
        &drawn,
        "drawer_reactions@1.75",
        inspect_drawer.glass_tag,
        0,
        &inspect_drawer.source_files,
        0,
    );
}

test "a load_scene row says its mode in words" {
    var buffer: [128]u8 = undefined;
    for ([_]struct { value: []const u8, words: []const u8 }{
        .{ .value = "", .words = "load scene scenes/level2.json" },
        .{ .value = "additive", .words = "load scenes/level2.json under this scene" },
        .{ .value = "unload", .words = "unload scenes/level2.json" },
        .{ .value = "swap", .words = "swap this scene for scenes/level2.json" },
    }) |case| {
        var row: Row = .{ .on = .enter, .do = .load_scene };
        @memcpy(row.target[0.."scenes/level2.json".len], "scenes/level2.json");
        row.target_len = "scenes/level2.json".len;
        @memcpy(row.value[0..case.value.len], case.value);
        row.value_len = @intCast(case.value.len);
        var writer: std.Io.Writer = .fixed(&buffer);
        try reactions_editor.writeAction(&writer, &row);
        try expectEqualStrings(case.words, writer.buffered());
    }
}
