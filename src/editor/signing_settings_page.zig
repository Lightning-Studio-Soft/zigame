//! **Settings → General → Code signing…** — this computer's code-signing
//! setup, and a Test that proves it (DECISIONS as ruled on
//! 2026-09-27; docs/PACKAGING.md → "Signing and what players see").
//!
//! The same setup `zigame signing set` and the agent's `set_signing` write —
//! the person's own `signing.json` in the per-user config directory, never a
//! project — drafted here and written through the one `set_signing` op:
//!
//!   * **Windows** — Off, a certificate in the person's store (its
//!     thumbprint; the page says how to find one), or a `.pfx` file plus the
//!     NAME of the environment variable holding its password; the timestamp
//!     server.
//!   * **macOS** — the Developer ID identity and the notarytool keychain
//!     profile.
//!
//! **No field holds a secret**: there is no password box at all, so there is
//! nothing to store by accident. **Test** applies the draft when it changed,
//! then runs the `test_signing` op — a scratch program signed exactly as a
//! build signs and checked the way the platform checks (`signtool verify /pa`,
//! `codesign --verify`) — and says what it found. The Test runs on the frame
//! AFTER the click, so "Signing a scratch program…" is on screen while
//! signtool works (a hardware token may show its PIN prompt then).
//!
//! A sub-page like Snapping…: it keeps the sheet at six tabs, drafts
//! independently of the file, explains a broken rule in place (the words of
//! `signing.check`) and writes nothing, and Back returns to General. Saving
//! is not a checkpoint: nothing in the project changed.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const layout = @import("layout.zig");
const chrome = @import("theme_dvui.zig");
const drawer = @import("inspect_drawer.zig");
const signing = @import("../package/signing.zig");
const Session = @import("../ops/ops.zig").Session;

const Allocator = std.mem.Allocator;

pub const Outcome = enum { none, back, saved };

/// The tags a test clicks, types into and looks for.
pub const open_tag = "settings.signing.open";
pub const apply_tag = "signing.apply";
pub const test_tag = "signing.test";
pub const back_tag = "signing.back";
pub const message_tag = "signing.message";
pub const method_tags = [_][]const u8{ "signing.windows.off", "signing.windows.store", "signing.windows.pfx" };
pub const thumbprint_tag = "signing.thumbprint";
pub const pfx_tag = "signing.pfx";
pub const password_env_tag = "signing.pfx_password_env";
pub const timestamp_tag = "signing.timestamp_url";
pub const identity_tag = "signing.identity";
pub const notary_tag = "signing.notary_profile";

/// How Windows builds are signed.
pub const WindowsMethod = enum {
    off,
    /// A certificate in the person's store, by thumbprint.
    store,
    /// A `.pfx` file; its password stays in an environment variable.
    pfx,

    pub fn label(self: WindowsMethod) []const u8 {
        return switch (self) {
            .off => "Off",
            .store => "Certificate store",
            .pfx => ".pfx file",
        };
    }
};

/// What the line at the top of the page is saying.
pub const MessageKind = enum {
    none,
    /// A rule the draft breaks, or a write that failed.
    problem,
    /// Saved; or the Test passed.
    good,
    /// The Test signed, but the platform does not trust the certificate.
    warning,
    /// Anything else worth a sentence (not set up here, testing now).
    note,
};

/// The draft and its fields. Fixed buffers: the page is a field of the sheet,
/// and a frame must not allocate to draw it.
const Draft = struct {
    method: WindowsMethod = .off,
    thumbprint: [96]u8 = @splat(0),
    pfx: [512]u8 = @splat(0),
    password_env: [96]u8 = @splat(0),
    timestamp_url: [256]u8 = @splat(0),
    identity: [256]u8 = @splat(0),
    notary_profile: [96]u8 = @splat(0),
};

pub const Page = struct {
    draft: Draft = .{},
    /// What was read from the file, to tell whether the draft changed.
    saved: Draft = .{},
    read_ok: bool = false,
    /// The file is there and broken (its sentence is the message).
    file_broken: bool = false,
    message_kind: MessageKind = .none,
    message_buffer: [640]u8 = @splat(0),
    message_len: usize = 0,
    /// The last Test's outcome word (`signing_check.Outcome`), "" before one.
    outcome_buffer: [16]u8 = @splat(0),
    outcome_len: usize = 0,
    /// Set by the Test click; the Test runs on the next frame.
    test_pending: bool = false,
    scroll: dvui.ScrollInfo = .{},

    /// Read the saved setup into an independent draft: when the page opens,
    /// never before (General must not read the machine's signing file).
    pub fn show(self: *Page, session: *Session, allocator: Allocator) void {
        self.test_pending = false;
        self.setMessage(.none, "", .{});
        self.outcome_len = 0;
        self.read(session, allocator);
    }

    fn read(self: *Page, session: *Session, allocator: Allocator) void {
        self.read_ok = false;
        self.file_broken = false;
        const json = session.ops().getSigning(allocator) catch {
            self.setMessage(.problem, "The signing setup could not be read.", .{});
            return;
        };
        defer allocator.free(json);
        var parsed = std.json.parseFromSlice(std.json.Value, allocator, json, .{}) catch {
            self.setMessage(.problem, "The signing setup could not be read.", .{});
            return;
        };
        defer parsed.deinit();
        const status = parsed.value.object;
        var draft: Draft = .{};
        copy(&draft.timestamp_url, signing.default_timestamp_url);
        if (std.mem.eql(u8, text(status, "file"), "invalid")) {
            self.file_broken = true;
            self.setMessage(.problem, "The signing file on this computer cannot be used: {s} ({s})", .{ text(status, "problem"), text(status, "config_path") });
        }
        if (status.get("windows")) |value| if (value == .object and flag(value.object, "configured")) {
            const windows = value.object;
            copy(&draft.timestamp_url, text(windows, "timestamp_url"));
            if (std.mem.eql(u8, text(windows, "method"), "pfx file")) {
                draft.method = .pfx;
                copy(&draft.pfx, text(windows, "certificate"));
                copy(&draft.password_env, text(windows, "password_env"));
            } else {
                draft.method = .store;
                copy(&draft.thumbprint, text(windows, "certificate"));
            }
        };
        if (status.get("macos")) |value| if (value == .object and flag(value.object, "configured")) {
            copy(&draft.identity, text(value.object, "certificate"));
            copy(&draft.notary_profile, text(value.object, "notary_profile"));
        };
        self.draft = draft;
        self.saved = draft;
        self.read_ok = true;
    }

    /// The sentence at the top of the page.
    pub fn message(self: *const Page) []const u8 {
        return self.message_buffer[0..self.message_len];
    }

    /// The last Test's outcome (`passed`, `untrusted`, `failed`, `not_set_up`,
    /// `not_here`), or "" before the first.
    pub fn lastOutcome(self: *const Page) []const u8 {
        return self.outcome_buffer[0..self.outcome_len];
    }

    fn setMessage(self: *Page, kind: MessageKind, comptime format: []const u8, args: anytype) void {
        self.message_kind = kind;
        const written = std.fmt.bufPrint(&self.message_buffer, format, args) catch blk: {
            // Too long for the line: keep what fits, on a UTF-8 boundary.
            var end: usize = self.message_buffer.len;
            while (end > 0 and (self.message_buffer[end - 1] & 0xC0) == 0x80) end -= 1;
            break :blk self.message_buffer[0..end];
        };
        self.message_len = written.len;
        // A new message is read at the top of the page.
        self.scroll = .{};
    }

    /// Show `words` at the top of the page, for a picture that must not say
    /// what this computer's own Test found.
    pub fn state(self: *Page, kind: MessageKind, words_shown: []const u8) void {
        self.setMessage(kind, "{s}", .{words_shown});
    }

    /// Whether the draft says something the file does not: field by field,
    /// up to each buffer's terminator (an edited buffer keeps old bytes past
    /// it).
    fn dirty(self: *const Page) bool {
        if (self.draft.method != self.saved.method) return true;
        inline for (.{ "thumbprint", "pfx", "password_env", "timestamp_url", "identity", "notary_profile" }) |name| {
            if (!std.mem.eql(u8, field(&@field(self.draft, name)), field(&@field(self.saved, name)))) return true;
        }
        return false;
    }

    /// **The draft as a `set_signing` patch**, or null with the broken rule
    /// as the message. Each platform is written whole — the method's own
    /// fields set, the other method's put back to their defaults — so the
    /// merged file names exactly one certificate. The timestamp server is
    /// written as null when it is the default, so a later default is followed.
    fn patch(self: *Page, allocator: Allocator) ?[]u8 {
        const draft = &self.draft;
        const timestamp = std.mem.trim(u8, field(&draft.timestamp_url), " ");
        const identity = std.mem.trim(u8, field(&draft.identity), " ");
        var config: signing.Config = .{ .zigame_signing = signing.format_version };
        if (draft.method != .off) config.windows = .{
            .thumbprint = if (draft.method == .store) std.mem.trim(u8, field(&draft.thumbprint), " ") else "",
            .pfx = if (draft.method == .pfx) std.mem.trim(u8, field(&draft.pfx), " \"") else "",
            .pfx_password_env = if (draft.method == .pfx) std.mem.trim(u8, field(&draft.password_env), " $%") else "",
            .timestamp_url = timestamp,
        };
        if (identity.len > 0) config.macos = .{ .identity = identity, .notary_profile = std.mem.trim(u8, field(&draft.notary_profile), " ") };
        // The rule's own words, from the one place the rules are written.
        if (signing.check(&config)) |problem| {
            self.setMessage(.problem, "{s}: {s}.", .{ problem.field, problem.message });
            return null;
        }

        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        var json: std.json.Stringify = .{ .writer = &out.writer };
        writePatch(&json, config) catch return null;
        return out.toOwnedSlice() catch null;
    }

    fn apply(self: *Page, session: *Session, allocator: Allocator) bool {
        const body = self.patch(allocator) orelse return false;
        defer allocator.free(body);
        session.ops().setSigning(body) catch |err| {
            self.setMessage(.problem, "{s}", .{switch (err) {
                error.InvalidField => "The setup breaks a signing rule; the log names which.",
                error.InvalidJson => "The signing file on this computer is not one zigame can merge into; fix or delete it and try again.",
                error.NotSupported => "This computer names no config directory, so there is nowhere to keep a signing setup.",
                else => "The signing setup could not be saved.",
            }});
            return false;
        };
        self.read(session, allocator);
        self.setMessage(.good, "Saved on this computer, for every project (never in one). Test signs a scratch program with it.", .{});
        return true;
    }

    /// Run the `test_signing` op and say what it found.
    fn runTest(self: *Page, session: *Session, allocator: Allocator) void {
        const json = session.ops().testSigning(allocator) catch {
            self.setMessage(.problem, "The test could not run; the log says why.", .{});
            return;
        };
        defer allocator.free(json);
        var parsed = std.json.parseFromSlice(std.json.Value, allocator, json, .{}) catch {
            self.setMessage(.problem, "The test's answer could not be read.", .{});
            return;
        };
        defer parsed.deinit();
        const result = parsed.value.object;
        const outcome = text(result, "outcome");
        const taken = @min(outcome.len, self.outcome_buffer.len);
        @memcpy(self.outcome_buffer[0..taken], outcome[0..taken]);
        self.outcome_len = taken;
        const kind: MessageKind = if (std.mem.eql(u8, outcome, "passed"))
            .good
        else if (std.mem.eql(u8, outcome, "untrusted"))
            .warning
        else if (std.mem.eql(u8, outcome, "failed"))
            .problem
        else
            .note;
        const detail = text(result, "detail");
        if (kind == .problem and detail.len > 0) {
            self.setMessage(kind, "{s} {s}", .{ text(result, "summary"), detail });
        } else {
            self.setMessage(kind, "{s}", .{text(result, "summary")});
        }
    }

    pub fn draw(self: *Page, session: *Session, allocator: Allocator, rect: dvui.Rect) Outcome {
        const theme = ds.tokens.current;
        var outcome: Outcome = .none;
        // The Test clicked last frame runs now, with "Signing…" on screen.
        if (self.test_pending) {
            self.test_pending = false;
            self.runTest(session, allocator);
        }
        {
            // No status row under the fields: the message is words that wrap,
            // so it leads the scrolled content (and a new one scrolls there).
            const height = layout.snapDown(@max(40, rect.h - 2 * layout.snap(theme.space_lg) - 2 * layout.snap(layout.control_height) - layout.snap(40)));
            var viewport = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .horizontal, .min_size_content = .{ .h = height }, .max_size_content = .{ .w = dvui.max_float_safe, .h = height }, .tag = "signing.viewport" });
            defer viewport.deinit();
            var scroll = dvui.scrollArea(@src(), .{ .scroll_info = &self.scroll, .frame_viewport = .{ .x = 0, .y = layout.snapDown(self.scroll.viewport.y) }, .vertical_bar = .auto_overlay }, .{ .expand = .both, .background = false, .color_text = .{ .color = chrome.onGlass(.weak) } });
            defer scroll.deinit();
            var fields = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .horizontal, .padding = .{ .w = layout.snap(theme.space_lg) } });
            defer fields.deinit();

            if (self.message_len > 0) words(@src(), 0, self.message(), switch (self.message_kind) {
                .problem => theme.destructive,
                .good => theme.accent,
                .warning, .note, .none => chrome.onGlass(.primary),
            }, message_tag);
            words(@src(), 1, "This computer's code signing, for every project. No password is ever stored: a .pfx's password stays in an environment variable you name.", chrome.onGlass(.weak), null);

            heading(@src(), 0, "Windows");
            {
                // A property row like the fields under it — a label, then the
                // choices as ONE value — so the value column is shared
                // (`ui_lint` → column).
                var choices = row(@src(), 0, 40);
                defer choices.deinit();
                fieldLabel("Sign with");
                var buttons = dvui.box(@src(), .{ .dir = .horizontal, .gap = layout.snap(theme.space_sm) }, .{ .expand = .horizontal, .gravity_y = 0.5 });
                defer buttons.deinit();
                for (std.enums.values(WindowsMethod), 0..) |method, index| {
                    if (ds.button(@src(), method.label()).tag(method_tags[index]).idExtra(index).size(.sm).variant(if (self.draft.method == method) .outlined else .ghost).draw()) self.draft.method = method;
                }
            }
            switch (self.draft.method) {
                .off => words(@src(), 2, "Windows builds are not signed: SmartScreen warns players about an unknown publisher.", chrome.onGlass(.weak), null),
                .store => {
                    textField(@src(), 0, "Thumbprint", thumbprint_tag, &self.draft.thumbprint, "40 hex digits", .code);
                    words(@src(), 3, "Find it with certutil -user -store My, or in PowerShell: Get-ChildItem Cert:\\CurrentUser\\My -CodeSigningCert. A hardware token or cloud signing service puts its certificate there.", chrome.onGlass(.weak), null);
                },
                .pfx => {
                    textField(@src(), 1, ".pfx file", pfx_tag, &self.draft.pfx, "C:\\certs\\studio.pfx", .text);
                    textField(@src(), 2, "Password in", password_env_tag, &self.draft.password_env, "STUDIO_PFX_PASSWORD", .text);
                    words(@src(), 4, "The NAME of an environment variable holding the password, set before zigame starts. Keep the file outside every project.", chrome.onGlass(.weak), null);
                },
            }
            if (self.draft.method != .off) textField(@src(), 3, "Timestamp", timestamp_tag, &self.draft.timestamp_url, "empty: no timestamp", .text);

            heading(@src(), 1, "macOS");
            textField(@src(), 4, "Identity", identity_tag, &self.draft.identity, "Developer ID Application: Name (TEAMID)", .text);
            textField(@src(), 5, "Notary profile", notary_tag, &self.draft.notary_profile, "zigame-notary", .text);
            words(@src(), 5, "Empty identity: macOS builds are not signed. The profile is the one xcrun notarytool store-credentials saved.", chrome.onGlass(.weak), null);
        }
        var footer = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .horizontal });
        defer footer.deinit();
        var buttons = row(@src(), 1, layout.control_height);
        defer buttons.deinit();
        if (ds.button(@src(), "Apply signing").tag(apply_tag).disabled(!self.read_ok).variant(.filled).size(.sm).draw()) {
            if (self.apply(session, allocator)) outcome = .saved;
        }
        if (ds.button(@src(), if (self.test_pending) "Testing…" else "Test").tag(test_tag).disabled(self.test_pending).size(.sm).draw()) {
            // A changed draft is what the person means to test: save it first.
            var ready = true;
            if (self.dirty()) {
                ready = self.apply(session, allocator);
                if (ready) outcome = .saved;
            }
            if (ready) {
                self.test_pending = true;
                self.setMessage(.note, "Signing a scratch program with this setup…", .{});
                dvui.refresh(null, @src(), null);
            }
        }
        ds.spacer(@src());
        if (ds.button(@src(), "Back").tag(back_tag).size(.sm).draw()) return .back;
        return outcome;
    }
};

/// The patch for `config`: `windows` / `macos` each written whole, or null.
fn writePatch(json: *std.json.Stringify, config: signing.Config) !void {
    try json.beginObject();
    try json.objectField("windows");
    if (config.windows) |windows| {
        try json.beginObject();
        try nullableField(json, "thumbprint", windows.thumbprint);
        try nullableField(json, "pfx", windows.pfx);
        try nullableField(json, "pfx_password_env", windows.pfx_password_env);
        try json.objectField("timestamp_url");
        if (std.mem.eql(u8, windows.timestamp_url, signing.default_timestamp_url)) try json.write(null) else try json.write(windows.timestamp_url);
        try json.endObject();
    } else try json.write(null);
    try json.objectField("macos");
    if (config.macos) |macos| {
        try json.beginObject();
        try json.objectField("identity");
        try json.write(macos.identity);
        try nullableField(json, "notary_profile", macos.notary_profile);
        try json.endObject();
    } else try json.write(null);
    try json.endObject();
}

/// `"name": value`, or `"name": null` (back to its default) when empty.
fn nullableField(json: *std.json.Stringify, name: []const u8, value: []const u8) !void {
    try json.objectField(name);
    if (value.len == 0) try json.write(null) else try json.write(value);
}

fn text(object: std.json.ObjectMap, name: []const u8) []const u8 {
    const value = object.get(name) orelse return "";
    return if (value == .string) value.string else "";
}

fn flag(object: std.json.ObjectMap, name: []const u8) bool {
    const value = object.get(name) orelse return false;
    return value == .bool and value.bool;
}

fn copy(buffer: []u8, value: []const u8) void {
    @memset(buffer, 0);
    const length = @min(buffer.len - 1, value.len);
    @memcpy(buffer[0..length], value[0..length]);
}

fn field(buffer: []const u8) []const u8 {
    return std.mem.sliceTo(buffer, 0);
}

fn row(src: std.builtin.SourceLocation, id_extra: usize, height: f32) *dvui.BoxWidget {
    return dvui.box(src, .{ .dir = .horizontal, .gap = layout.snap(ds.tokens.current.space_sm) }, .{ .id_extra = id_extra, .expand = .horizontal, .min_size_content = .{ .h = layout.snap(height) }, .max_size_content = .{ .w = dvui.max_float_safe, .h = layout.snap(height) } });
}

/// A platform's heading, in the accent like the General tab's sections, on a
/// row of whole-pixel height so the fields under it stay on the grid.
fn heading(src: std.builtin.SourceLocation, id_extra: usize, title: []const u8) void {
    const theme = ds.tokens.current;
    var line = row(src, 100 + id_extra, 28);
    defer line.deinit();
    dvui.labelNoFmt(@src(), title, .{}, .{ .gravity_y = 0.5, .font = ds.fontMedium(theme.font_size_md), .color_text = .{ .color = theme.accent } });
}

/// How a field's value reads: words and paths in the body face, or a code
/// (the thumbprint) in the mono face, whose 12 px fits 40 digits beside the
/// label column at 1.0 where the body's 13 px needs 325 of the 304 px there.
const Spelling = enum { text, code };

/// A labelled text field on a 40-pixel row (the Project details page's shape).
fn textField(src: std.builtin.SourceLocation, id_extra: usize, title: []const u8, tag: []const u8, buffer: []u8, placeholder: []const u8, spelling: Spelling) void {
    var line = row(src, 200 + id_extra, 40);
    defer line.deinit();
    fieldLabel(title);
    var cell = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .both, .tag = tag });
    defer cell.deinit();
    const font: ?dvui.Font = switch (spelling) {
        .text => null,
        .code => ds.fontMono(ds.tokens.current.font_size_sm),
    };
    _ = drawer.textFieldEx(@src(), 0x3100 + id_extra, buffer, .{ .fill_cell = true, .placeholder = placeholder, .font = font });
}

/// A field's label: one fixed column, so every value starts on one edge.
fn fieldLabel(title: []const u8) void {
    const theme = ds.tokens.current;
    dvui.labelNoFmt(@src(), title, .{}, .{ .id_extra = std.hash.Wyhash.hash(0, title), .gravity_y = 0.5, .min_size_content = .{ .w = layout.snap(label_width) }, .max_size_content = .{ .w = layout.snap(label_width), .h = dvui.max_float_safe }, .font = ds.font(theme.font_size_md), .color_text = .{ .color = chrome.onGlass(.primary) } });
}

/// The label column: room for "Notary profile" in the body face, and a
/// 40-digit thumbprint (in the mono face, `Spelling.code`) still fits the
/// field beside it at 1.0.
const label_width: f32 = 96;

/// Words that wrap to the page's width, packed in the vertical list (dvui's
/// label padding, so they start on the sheet's text column).
fn words(src: std.builtin.SourceLocation, id_extra: usize, value: []const u8, color: dvui.Color, tag: ?[]const u8) void {
    var layout_words = dvui.textLayout(src, .{ .break_lines = true }, .{
        .id_extra = id_extra,
        .expand = .horizontal,
        .background = false,
        .margin = dvui.Rect.all(0),
        .font = ds.font(ds.tokens.current.font_size_md),
        .color_text = .{ .color = color },
        .tag = tag,
    });
    defer layout_words.deinit();
    layout_words.addText(value, .{});
}

test {
    _ = @import("signing_settings_tests.zig");
}
