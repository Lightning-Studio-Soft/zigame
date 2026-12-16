//! **A card's sections, in a real frame**: closed while nobody set a field in
//! them, opened by a value, by the mouse at 1.0 and 1.75 and by the keyboard,
//! and saying what they hold when they are closed over something
//! (`drawer_sections.zig`). What a
//! person sees is read out of the UI dump, never out of the drawer's state.
const std = @import("std");
const dvui = @import("dvui");
const harness_mod = @import("pane_test_harness.zig");
const ui_dump = @import("ui_dump.zig");
const ui_lint = @import("ui_lint.zig");
const inspect_drawer = @import("inspect_drawer.zig");
const drawer_sections = @import("drawer_sections.zig");
const context_mod = @import("context.zig");
const ops_mod = @import("../ops/ops.zig");
const project_mod = @import("../project/project.zig");
const blocking_io = @import("../util/blocking_io.zig");
const components = @import("../components/mod.zig");
const component_meta = @import("../ecs/component_meta.zig");

const Session = ops_mod.Session;
const Entity = context_mod.Entity;
const Material = components.MaterialComponent;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const scales = [_]f32{ 1.0, 1.75 };
/// Tall enough for the whole Material card, every section open: what the panel
/// scrolled out of sight would pass for closed.
const window_width: f32 = 420;
const window_height: f32 = 3400;

/// Material's headings, in the order of the card, each with a field under it.
const sections = [_][2][]const u8{
    .{ "Highlight", "Specular Color" },
    .{ "Clear coat", "Clearcoat Roughness" },
    .{ "Sheen", "Sheen Roughness" },
    .{ "Anisotropy", "Anisotropy Rotation" },
    .{ "Iridescence", "Iridescence Thickness" },
    .{ "Glass", "Attenuation Distance" },
    .{ "Thin leaves", "Diffuse Transmission Color" },
};

/// The drawer alone in a window, on a project with two materials in it.
const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,
    harness: harness_mod.Harness,
    drawer: inspect_drawer.InspectDrawer = .{},
    ctx: context_mod.Context = .{
        .window = undefined,
        .now = 1,
        .dt = 1.0 / 60.0,
        .settle_pass = true,
        .text_input_active = false,
        .fps = 60,
        .frame_ms = 16,
    },
    first: Entity,
    second: Entity,

    fn init(scale: f32) !*Fixture {
        const self = try allocator.create(Fixture);
        errdefer allocator.destroy(self);
        var harness = try harness_mod.openShared(allocator, @intFromFloat(window_width * scale), @intFromFloat(window_height * scale));
        errdefer harness.deinit();
        harness.scale = scale;
        harness.fixed_clock = true;
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
        errdefer allocator.free(root);
        var project = try project_mod.Project.createWithOptions(allocator, root, "empty", "Sections", .{ .git = false });
        project.deinit();
        const session = try Session.open(allocator, blocking_io.io(), root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        self.* = .{ .tmp = tmp, .root = root, .session = session, .harness = harness, .first = undefined, .second = undefined };
        self.first = try session.world.createNamedEntity("First");
        try session.world.setComponent(self.first, Material, .{});
        self.second = try session.world.createNamedEntity("Second");
        try session.world.setComponent(self.second, Material, .{});
        self.drawer.state.selectAndOpen(self.first);
        self.drawer.reveal = 1;
        try self.settle();
        return self;
    }

    fn deinit(self: *Fixture) void {
        self.drawer.deinit(allocator);
        self.harness.deinit();
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
        allocator.destroy(self);
    }

    pub fn draw(self: *Fixture) void {
        var area = dvui.overlay(@src(), .{ .expand = .both });
        const viewport = dvui.windowRectScale().rectFromPhysical(area.data().contentRectScale().r);
        self.drawer.draw(&self.ctx, self.session, viewport, .{ .backdrop = null });
        area.deinit();
        _ = self.drawer.takeEdit();
    }

    fn settle(self: *Fixture) !void {
        try self.harness.settle(self, 6);
    }

    fn select(self: *Fixture, entity: Entity) !void {
        self.drawer.state.selectAndOpen(entity);
        try self.settle();
    }

    fn material(self: *Fixture, entity: Entity) *Material {
        return self.session.world.getComponentMut(entity, Material).?;
    }

    /// Where the first visible widget showing exactly `text` is, or null.
    fn find(self: *Fixture, text: []const u8) !?ui_lint.Rect {
        var dump = try ui_dump.captureUi(allocator, &self.harness, self, .{ .pane = .drawer, .scale = self.harness.scale });
        defer dump.deinit();
        for (dump.frame.widgets) |widget| {
            if (widget.visible and std.mem.eql(u8, widget.text, text)) return widget.physical;
        }
        return null;
    }

    fn shows(self: *Fixture, text: []const u8) !bool {
        return try self.find(text) != null;
    }

    /// Fails unless the fields under `sections[open]` are the only section
    /// fields on the card, and the headings are all there.
    fn expectOpen(self: *Fixture, open: []const []const u8) !void {
        for (sections) |section| {
            const wanted = for (open) |name| {
                if (std.mem.eql(u8, name, section[0])) break true;
            } else false;
            const shown = try self.shows(section[1]);
            if (shown != wanted) {
                std.debug.print("@{d}: \"{s}\" is {s}, under \"{s}\"\n", .{ self.harness.scale, section[1], if (shown) "shown" else "not shown", section[0] });
                return if (shown) error.SectionOpen else error.SectionClosed;
            }
        }
    }

    fn click(self: *Fixture, text: []const u8) !void {
        const rect = try self.find(text) orelse {
            std.debug.print("@{d}: nothing shows \"{s}\"\n", .{ self.harness.scale, text });
            return error.NotShown;
        };
        try self.harness.clickAt(self, rect.x + rect.w / 2, rect.y + rect.h / 2);
        try self.settle();
    }

    fn key(self: *Fixture, code: dvui.enums.Key) !void {
        try self.harness.open();
        try self.harness.pressKey(code);
        self.draw();
        try self.harness.close();
        try self.settle();
    }

    /// The layout findings of the whole frame, and the words it cuts.
    fn findings(self: *Fixture, what: []const u8) !usize {
        var result = try self.harness.lintUi(self, allocator);
        defer result.dump.deinit();
        defer result.findings.deinit();
        for (result.findings.items) |finding| {
            std.debug.print("{s} @{d}: {s}:{d} {t} {s}\n", .{ what, self.harness.scale, finding.src_file, finding.src_line, finding.rule, finding.message });
        }
        var cut: usize = 0;
        for (result.dump.frame.widgets) |*widget| {
            if (!widget.visible or ui_lint.wordsCut(result.dump.frame.widgets, widget) == 0) continue;
            std.debug.print("{s} @{d}: \"{s}\" is cut\n", .{ what, self.harness.scale, widget.text });
            cut += 1;
        }
        return result.findings.items.len + cut;
    }
};

test "a section is closed while nobody set a field in it, and a value opens that one alone" {
    for (scales) |scale| {
        const fixture = try Fixture.init(scale);
        defer fixture.deinit();
        try fixture.expectOpen(&.{});
        for (sections) |section| try expect(try fixture.shows(section[0]));
        // What has no section is on the card as ever.
        try expect(try fixture.shows("Keep Base"));

        fixture.material(fixture.first).clearcoat = 0.8;
        try fixture.settle();
        try fixture.expectOpen(&.{"Clear coat"});
        // Back at its default the row stays, for whoever is dragging it…
        fixture.material(fixture.first).clearcoat = 0;
        try fixture.settle();
        try fixture.expectOpen(&.{"Clear coat"});
        // …and is gone once another entity was looked at.
        try fixture.select(fixture.second);
        try fixture.expectOpen(&.{});
        try fixture.select(fixture.first);
        try fixture.expectOpen(&.{});
    }
}

test "the mouse opens and closes a section, which stays so for the next entity, and a closed one says what is set" {
    for (scales) |scale| {
        const fixture = try Fixture.init(scale);
        defer fixture.deinit();
        try fixture.click("Sheen");
        try fixture.expectOpen(&.{"Sheen"});
        try fixture.select(fixture.second);
        try fixture.expectOpen(&.{"Sheen"});
        try fixture.click("Sheen");
        try fixture.expectOpen(&.{});

        const material = fixture.material(fixture.second);
        material.clearcoat = 0.8;
        material.sheen_roughness = 0.5;
        material.ior = 1.33;
        material.specular = 0.25;
        material.specular_color = .{ 1, 0.5, 0.25, 1 };
        try fixture.settle();
        try fixture.expectOpen(&.{ "Highlight", "Clear coat" });
        // The person closed Sheen, so it stays closed; its heading says one
        // field is set, as its first field, the colour, is not.
        try expect(try fixture.shows("Sheen · 1 set"));
        try fixture.click("Clear coat");
        try expect(try fixture.shows("Clear coat · 0.8"));
        try fixture.click("Highlight");
        try expect(try fixture.shows("Highlight · 1.33 and 2 more"));
        try fixture.expectOpen(&.{});
        try expectEqual(@as(usize, 0), try fixture.findings("closed over values"));
    }
}

test "a section's heading is a tab stop: Enter and Space turn it, Right opens, Left closes, and the tree keeps still" {
    const fixture = try Fixture.init(1);
    defer fixture.deinit();
    // The last control before the first heading, by the mouse; then Tab.
    fixture.drawer.tag_field = .{ .component = "Material", .field = "keep_base" };
    try fixture.settle();
    const before = fixture.harness.window().tags.get(inspect_drawer.scalar_field_tag) orelse return error.NotTagged;
    try fixture.harness.clickAt(fixture, before.rect.x + before.rect.w / 2, before.rect.y + before.rect.h / 2);
    try fixture.key(.tab);
    try fixture.expectOpen(&.{});

    try fixture.key(.enter);
    try fixture.expectOpen(&.{"Highlight"});
    try fixture.key(.space);
    try fixture.expectOpen(&.{});
    try fixture.key(.right);
    try fixture.expectOpen(&.{"Highlight"});
    try fixture.key(.right);
    try fixture.expectOpen(&.{"Highlight"});
    try fixture.key(.left);
    try fixture.expectOpen(&.{});
    // Closed, the next stop is the next heading.
    try fixture.key(.tab);
    try fixture.key(.enter);
    try fixture.expectOpen(&.{"Clear coat"});
    try expectEqual(fixture.first, fixture.drawer.state.selected().?);
}

test "a number typed under a heading is kept when the heading is what is clicked next" {
    const fixture = try Fixture.init(1);
    defer fixture.deinit();
    try fixture.click("Thin leaves");
    fixture.drawer.tag_field = .{ .component = "Material", .field = "diffuse_transmission" };
    try fixture.settle();
    const box = fixture.harness.window().tags.get(inspect_drawer.scalar_field_tag) orelse return error.NotTagged;
    fixture.drawer.tag_field = null;
    try fixture.harness.clickAt(fixture, box.rect.x + box.rect.w / 2, box.rect.y + box.rect.h / 2);
    try fixture.harness.open();
    try fixture.harness.selectAll();
    try fixture.harness.typeText("0.6");
    fixture.draw();
    try fixture.harness.close();
    try fixture.click("Thin leaves");
    try fixture.expectOpen(&.{});
    try expectEqual(@as(f32, 0.6), fixture.material(fixture.first).diffuse_transmission);
    try expect(try fixture.shows("Thin leaves · 0.6"));
}

test "several selected: what any of them set opens the section, and a value they differ in is counted, not shown" {
    const fixture = try Fixture.init(1);
    defer fixture.deinit();
    fixture.material(fixture.second).clearcoat = 0.5;
    fixture.drawer.state.selection.addMany(&.{ fixture.first, fixture.second });
    try fixture.settle();
    try fixture.expectOpen(&.{"Clear coat"});
    try fixture.click("Clear coat");
    try expect(try fixture.shows("Clear coat · 1 set"));
    fixture.material(fixture.first).clearcoat = 0.5;
    try fixture.settle();
    try expect(try fixture.shows("Clear coat · 0.5"));
}

test "an override of the prefab opens its section, though its value is the default" {
    const fixture = try Fixture.init(1);
    defer fixture.deinit();
    const session = fixture.session;
    fixture.material(fixture.first).transmission = 0.9;
    const made = try session.ops().makePrefab(allocator, .{ .entity = fixture.first });
    defer Session.freeMadePrefab(allocator, made);
    const instance = try session.ops().instantiate(.{ .path = made.path, .name = "Copy" });
    try session.ops().setComponent(.{ .entity = instance, .component = "Material", .fields_json = "{\"transmission\":0}" });
    try fixture.select(instance);
    try fixture.expectOpen(&.{"Glass"});
    try fixture.click("Glass");
    try expect(try fixture.shows("Glass · 0"));
}

test "every section fits the drawer's floor and its full width, open and closed over values" {
    for (scales) |scale| {
        const fixture = try Fixture.init(scale);
        defer fixture.deinit();
        const material = fixture.material(fixture.first);
        var dirty: usize = 0;
        for ([_]f32{ inspect_drawer.min_width, inspect_drawer.width }) |width| {
            fixture.drawer.chosen_width = width;
            // One open at a time, by the field a harness points at.
            material.* = .{};
            fixture.drawer.sections = .{};
            for (fixture.session.registry.getMetaByName("Material").?.fields) |*descriptor| {
                if (descriptor.section.len == 0) continue;
                fixture.drawer.tag_field = .{ .component = "Material", .field = descriptor.name };
                try fixture.settle();
                dirty += try fixture.findings(descriptor.name);
            }
            fixture.drawer.tag_field = null;
            // Every field set to its longest, every heading closed.
            for (sections) |section| fixture.drawer.sections.slot("Material", section[0]).chosen = false;
            material.ior = 1.2345679;
            material.specular = 0.1;
            material.specular_color = .{ 0.1, 0.1, 0.1, 1 };
            material.clearcoat = 0.12345679;
            material.clearcoat_roughness = 0.1;
            material.sheen_color = .{ 0.1, 0.1, 0.1, 1 };
            material.sheen_roughness = 0.1;
            material.anisotropy = 0.12345679;
            material.anisotropy_rotation = 45;
            material.iridescence = 0.12345679;
            material.iridescence_ior = 1.5;
            material.iridescence_thickness = 350;
            material.transmission = 0.12345679;
            material.thickness = 0.5;
            material.attenuation_distance = 2;
            material.attenuation_color = .{ 0.1, 0.1, 0.1, 1 };
            material.diffuse_transmission = 0.12345679;
            material.diffuse_transmission_color = .{ 0.1, 0.1, 0.1, 1 };
            try fixture.settle();
            try fixture.expectOpen(&.{});
            dirty += try fixture.findings("closed over values");
        }
        try expectEqual(@as(usize, 0), dirty);
    }
}

test "fields share a heading only with neighbours of the same section" {
    const Field = component_meta.FieldDescriptor;
    const fields = [_]Field{
        .{ .name = "a", .field_type = .float },
        .{ .name = "b", .field_type = .float },
        .{ .name = "c", .field_type = .float, .section = "One" },
        .{ .name = "d", .field_type = .float, .section = "One" },
        .{ .name = "e", .field_type = .float, .section = "Two" },
    };
    try expectEqual(@as(usize, 2), drawer_sections.runEnd(&fields, 0));
    try expectEqual(@as(usize, 4), drawer_sections.runEnd(&fields, 2));
    try expectEqual(@as(usize, 5), drawer_sections.runEnd(&fields, 4));
}

test "more sections than the drawer remembers: the one met longest ago goes back to the rule" {
    var remembered: drawer_sections.Sections = .{};
    var buffer: [8]u8 = undefined;
    for (0..33) |index| {
        remembered.slot("Big", try std.fmt.bufPrint(&buffer, "s{d}", .{index})).chosen = true;
    }
    try expectEqual(@as(?bool, true), remembered.slot("Big", "s32").chosen);
    try expectEqual(@as(?bool, true), remembered.slot("Big", "s1").chosen);
    try expectEqual(@as(?bool, null), remembered.slot("Big", "s0").chosen);
}
