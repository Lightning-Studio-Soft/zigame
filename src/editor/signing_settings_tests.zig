//! **Settings → General → Code signing…** (D27 as a person ruled on
//! 2026-09-27; docs/PACKAGING.md → "Signing and what players see"), through
//! the real preview pane with a real synthetic mouse and keyboard:
//!
//! 1. The page drafts this computer's signing setup and writes it through
//!    `set_signing` into the person's own file — here a file in the test's
//!    sandbox (`Session.signing_config`), never `%APPDATA%\zigame\signing.json`
//!    and never the project; a broken rule is explained in place and writes
//!    nothing; a save is a notice, not a checkpoint; no field holds a
//!    password; the `.pfx` and Off methods write whole platforms.
//! 2. Test applies a changed draft, then signs a scratch program with it
//!    (the fake signtool of `signing_test_support`, which the page never
//!    names — the file does) and says what the platform's check said.
//! 3. Opening /settings reads nothing of the machine's signing: General's row
//!    is the same words on every computer.
//!
//! Written before the page existed: the first run failed at
//! `error.TagNotFound` for `settings.signing.open`.
const std = @import("std");
const builtin = @import("builtin");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const harness_mod = @import("pane_test_harness.zig");
const preview_pane_mod = @import("preview_pane.zig");
const settings_sheet = @import("settings_sheet.zig");
const page_mod = @import("signing_settings_page.zig");
const context_mod = @import("context.zig");
const ops_mod = @import("../ops/ops.zig");
const blocking_io = @import("../util/blocking_io.zig");
const support = @import("../package/signing_test_support.zig");
const fixtures = @import("input_sheet_tests.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const Harness = harness_mod.Harness;
const allocator = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const is_windows = builtin.os.tag == .windows;
const first_thumbprint = "0123456789ABCDEF0123456789ABCDEF01234567";
const second_thumbprint = "89ABCDEF0123456789ABCDEF0123456789ABCDEF";

test "Settings > General > Code signing drafts this computer's setup, explains a broken rule, saves and tests it, at 1.0 and 1.75" {
    for ([_]f32{ 1, 1.75 }) |scale| {
        var harness = try harness_mod.openShared(allocator, @intFromFloat(1280 * scale), @intFromFloat(900 * scale));
        defer harness.deinit();
        harness.scale = scale;
        harness.fixed_clock = true;
        var fixture = try Fixture.init(&harness);
        defer fixture.deinit();

        // The person's setup as `zigame signing set` left it: a certificate
        // in the store, signed by the fake signtool (a tool path is the
        // person's to set, never the page's).
        const signtool = try fixture.fakes.path(allocator, "signtool");
        defer allocator.free(signtool);
        {
            var patch: std.Io.Writer.Allocating = .init(allocator);
            defer patch.deinit();
            try std.json.Stringify.value(.{ .windows = .{ .thumbprint = first_thumbprint, .signtool = signtool } }, .{}, &patch.writer);
            try fixture.session.ops().setSigning(patch.written());
        }
        try fixture.settle(6);
        fixture.preview.openSettings();
        try fixture.settle(6);

        // General opens the page, which shows what the file says.
        try fixture.click(page_mod.open_tag);
        try expect(fixture.tagged(page_mod.apply_tag) != null);
        try expect(fixture.tagged(page_mod.thumbprint_tag) != null);
        try expectEqual(page_mod.WindowsMethod.store, fixture.page().draft.method);
        try expectEqualStrings(first_thumbprint, std.mem.sliceTo(&fixture.page().draft.thumbprint, 0));

        // A broken rule is explained in place, in the rule's own words, and
        // the file is left as it was.
        const before = try fixture.config();
        defer allocator.free(before);
        try fixture.type_(page_mod.thumbprint_tag, "12AB");
        try fixture.click(page_mod.apply_tag);
        try expectEqual(page_mod.MessageKind.problem, fixture.page().message_kind);
        try expect(std.mem.indexOf(u8, fixture.page().message(), "windows.thumbprint") != null);
        try expect(fixture.tagged(page_mod.message_tag) != null);
        const unchanged = try fixture.config();
        defer allocator.free(unchanged);
        try expectEqualStrings(before, unchanged);

        // A valid thumbprint is one Apply: the person's own file, the tool
        // path kept, nothing in the project and nothing to checkpoint.
        try fixture.type_(page_mod.thumbprint_tag, second_thumbprint);
        try fixture.click(page_mod.apply_tag);
        try expectEqual(page_mod.MessageKind.good, fixture.page().message_kind);
        const saved = try fixture.config();
        defer allocator.free(saved);
        try expect(std.mem.indexOf(u8, saved, second_thumbprint) != null);
        try expect(std.mem.indexOf(u8, saved, "fake-tools") != null);
        try expect(!fixture.session.project.exists("signing.json"));
        try expectEqual(@as(usize, 0), fixture.preview.direct_edits.count());

        // Test: the scratch program signed and verified with that setup.
        try fixture.click(page_mod.test_tag);
        try fixture.settle(2);
        if (is_windows) {
            try expectEqualStrings("passed", fixture.page().lastOutcome());
            try expectEqual(page_mod.MessageKind.good, fixture.page().message_kind);
            const calls = try fixture.fakes.calls(allocator, io);
            defer support.freeCalls(allocator, calls);
            try expect(calls.len >= 2);
            const signed = calls[calls.len - 2];
            try expectEqualStrings("sign", signed[1]);
            var named = false;
            for (signed) |arg| named = named or std.mem.eql(u8, arg, second_thumbprint);
            try expect(named);
            try expectEqualStrings("verify", calls[calls.len - 1][1]);
        } else {
            try expect(fixture.page().lastOutcome().len > 0);
        }

        // The layout, at this scale, with the message showing.
        var lint = try harness.lintUi(&fixture, allocator);
        defer lint.dump.deinit();
        defer lint.findings.deinit();
        var ours: usize = 0;
        for (lint.findings.items) |finding| {
            if (!std.mem.endsWith(u8, finding.src_file, "signing_settings_page.zig")) continue;
            std.debug.print("signing page lint @{d}: {s}:{d}: {s}: {s}\n", .{ scale, finding.src_file, finding.src_line, @tagName(finding.rule), finding.message });
            ours += 1;
        }
        try expectEqual(@as(usize, 0), ours);
        if (scale == 1.75) {
            // What Test found is this computer's (a Mac and a Linux machine
            // have no signtool), so the picture shows one stated answer.
            fixture.page().state(.note, "Test signs a scratch program with this setup on a Windows computer.");
            try fixture.settle(24);
            try fixtures.blessTagged(&harness, &fixture, "settings_signing@1.75", settings_sheet.sheet_tag, 8, &.{ "settings_sheet.zig", "signing_settings_page.zig" }, 0);
        }

        // A .pfx: the file and the NAME of its password variable — the page
        // has no password box — and the thumbprint goes.
        const pfx = try fixture.sub("certs", "studio.pfx");
        defer allocator.free(pfx);
        try fixture.click(page_mod.method_tags[@backingInt(page_mod.WindowsMethod.pfx)]);
        try expect(fixture.tagged(page_mod.pfx_tag) != null);
        try expect(fixture.tagged(page_mod.password_env_tag) != null);
        try expect(fixture.tagged(page_mod.thumbprint_tag) == null);
        try fixture.type_(page_mod.pfx_tag, pfx);
        try fixture.type_(page_mod.password_env_tag, "STUDIO_PFX_PASSWORD");
        try fixture.click(page_mod.apply_tag);
        try expectEqual(page_mod.MessageKind.good, fixture.page().message_kind);
        const with_pfx = try fixture.config();
        defer allocator.free(with_pfx);
        try expect(std.mem.indexOf(u8, with_pfx, "\"pfx_password_env\": \"STUDIO_PFX_PASSWORD\"") != null);
        try expect(std.mem.indexOf(u8, with_pfx, "studio.pfx") != null);
        try expect(std.mem.indexOf(u8, with_pfx, second_thumbprint) == null);

        // macOS joins; Off takes Windows out whole.
        try fixture.type_(page_mod.identity_tag, "Developer ID Application: Jane Doe (TEAM123456)");
        try fixture.click(page_mod.method_tags[@backingInt(page_mod.WindowsMethod.off)]);
        try fixture.click(page_mod.apply_tag);
        const mac_only = try fixture.config();
        defer allocator.free(mac_only);
        try expect(std.mem.indexOf(u8, mac_only, "\"windows\"") == null);
        try expect(std.mem.indexOf(u8, mac_only, "Jane Doe") != null);
        try expect(std.mem.indexOf(u8, mac_only, "password") == null);

        // Back returns to General.
        try fixture.click(page_mod.back_tag);
        try expect(fixture.tagged(page_mod.open_tag) != null);
        try expect(fixture.tagged(page_mod.apply_tag) == null);
    }
}

test "opening /settings reads nothing of this computer's signing: General's row says the same everywhere" {
    var harness = try harness_mod.openShared(allocator, 1280, 900);
    defer harness.deinit();
    harness.fixed_clock = true;
    var fixture = try Fixture.init(&harness);
    defer fixture.deinit();
    // A setup file that cannot be read at all: opening General must not
    // touch it (the page would say it is broken).
    try std.Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(fixture.config_path).?);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = fixture.config_path, .data = "{ not json" });
    try fixture.settle(4);
    fixture.preview.openSettings();
    try fixture.settle(6);
    try expect(fixture.tagged(page_mod.open_tag) != null);
    try expectEqual(page_mod.MessageKind.none, fixture.page().message_kind);
    try expect(!fixture.page().read_ok);
    // …the page does, when it opens, and says so.
    try fixture.click(page_mod.open_tag);
    try expectEqual(page_mod.MessageKind.problem, fixture.page().message_kind);
    try expect(std.mem.indexOf(u8, fixture.page().message(), "cannot be used") != null);
}

// ─── Fixture ─────────────────────────────────────────────────────────────────

/// The preview alone, the way the other `/settings` tests draw it, with the
/// person's signing setup in the sandbox and fake signing tools beside it.
const Fixture = struct {
    tmp: std.testing.TmpDir,
    sandbox: []u8,
    root: []u8,
    config_path: []u8,
    fakes: support.FakeTools,
    session: *Session,
    preview: preview_pane_mod.PreviewPane,
    ctx: context_mod.Context,
    harness: *Harness,

    fn init(harness: *Harness) !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(io, &buffer);
        const sandbox = try allocator.dupe(u8, buffer[0..length]);
        errdefer allocator.free(sandbox);
        const root = try std.fs.path.join(allocator, &.{ sandbox, "proj" });
        errdefer allocator.free(root);
        const config_path = try std.fs.path.join(allocator, &.{ sandbox, "config", "zigame", "signing.json" });
        errdefer allocator.free(config_path);
        var fakes = try support.FakeTools.init(allocator, io, sandbox);
        errdefer fakes.deinit(allocator);
        var project = try Project.createWithOptions(allocator, root, "sandbox3d", "Signing", .{ .git = false });
        project.deinit();
        const session = try Session.open(allocator, blocking_io.io(), root);
        errdefer session.deinit();
        // ⚠ Before anything reads signing: never the person's own file.
        session.signing_config = config_path;
        try session.loadDefaultScene();
        return .{
            .tmp = tmp,
            .sandbox = sandbox,
            .root = root,
            .config_path = config_path,
            .fakes = fakes,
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

    fn deinit(self: *Fixture) void {
        self.preview.deinit();
        self.session.deinit();
        self.fakes.deinit(allocator);
        allocator.free(self.config_path);
        allocator.free(self.root);
        allocator.free(self.sandbox);
        self.tmp.cleanup();
    }

    fn page(self: *Fixture) *page_mod.Page {
        return &self.preview.settings_sheet.signing_page;
    }

    /// `<sandbox>/<folder>/<name>`, written as an empty file (caller frees).
    fn sub(self: *Fixture, folder: []const u8, name: []const u8) ![]u8 {
        const dir = try std.fs.path.join(allocator, &.{ self.sandbox, folder });
        defer allocator.free(dir);
        try std.Io.Dir.cwd().createDirPath(io, dir);
        const path = try std.fs.path.join(allocator, &.{ dir, name });
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = "" });
        return path;
    }

    fn config(self: *Fixture) ![]u8 {
        return std.Io.Dir.cwd().readFileAlloc(io, self.config_path, allocator, .limited(1 << 16));
    }

    pub fn draw(self: *Fixture) void {
        var root = ds.windowFrame(@src()).focused(true).draw();
        self.preview.draw(&self.ctx);
        root.deinit();
        self.session.tick(Session.fixed_dt);
        self.ctx.now += Session.fixed_dt;
    }

    fn settle(self: *Fixture, count: usize) !void {
        for (0..count) |_| {
            try self.harness.open();
            self.draw();
            try self.harness.close();
        }
    }

    fn tagged(self: *Fixture, name: []const u8) ?dvui.TagData {
        return self.harness.window().tags.get(name);
    }

    /// Wheel the page's scrolled fields until `tag` is on screen (the macOS
    /// fields are under the Windows ones), up or down as it lies.
    fn reveal(self: *Fixture, tag: []const u8) !void {
        for (0..40) |_| {
            const found = self.tagged(tag) orelse return error.TagNotFound;
            if (found.visible) return;
            const viewport = self.tagged("signing.viewport") orelse return error.TagNotVisible;
            const middle = viewport.rect.center();
            try self.harness.open();
            try self.harness.moveTo(middle.x, middle.y);
            try self.harness.wheel(if (found.rect.y < viewport.rect.y) 100 else -100);
            self.draw();
            try self.harness.close();
        }
        return error.TagNotVisible;
    }

    fn click(self: *Fixture, tag: []const u8) !void {
        if (self.tagged(tag)) |found| if (!found.visible) {
            try self.reveal(tag);
            // A wheel scroll glides on for a few frames; aim once it stopped.
            try self.settle(4);
        };
        try self.harness.open();
        errdefer if (self.harness.encoder != null) self.harness.close() catch {};
        try self.harness.moveToTag(tag);
        try self.harness.press();
        self.draw();
        try self.harness.close();
        try self.harness.open();
        try self.harness.release();
        self.draw();
        try self.harness.close();
        try self.settle(4);
    }

    fn type_(self: *Fixture, tag: []const u8, value: []const u8) !void {
        try self.click(tag);
        try self.harness.open();
        errdefer if (self.harness.encoder != null) self.harness.close() catch {};
        try self.harness.selectAll();
        self.draw();
        try self.harness.close();
        try self.harness.open();
        try self.harness.typeText(value);
        self.draw();
        try self.harness.close();
        try self.settle(3);
    }
};
