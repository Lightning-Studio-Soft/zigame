//! **The Set up Blender card**:
//! the art pipeline's first-run card, shaped
//! like the Claude Code one (`ChatPane.drawFirstRun`). It reads
//! `blender_status` and says, in words, what this machine has — Blender and
//! where, its version, whether zigame's add-on is in it, whether a Blender
//! window is connected, how many `art/*.blend` there are — and offers:
//!
//! - **Install** (arm, then **Confirm install**): runs `zigame blender <dir>
//!   setup` in a console card — the download from blender.org, its SHA-256
//!   checked against the pin, the unpack into the per-user tools folder, the
//!   add-on written — so the person watches it happen and can Stop it. With a
//!   Blender found but no add-on it reads **Enable add-on** (the same command,
//!   which then only writes the add-on).
//! - **Check again**: reads `blender_status` once more (after an install, or a
//!   Blender put on PATH by hand).
//! - **Close**.
//!
//! It opens from `/blender`, from Settings → Art tools, and when the
//! agent calls a Blender tool while Blender is missing (the tool's refusal
//! carries `blender_ops.not_set_up_sentence`; `mentionsMissingBlender`).
//!
//! Nothing here runs Blender or reads the disk on its own: `refresh` is one
//! `ops` call, and the install is the console card's child process. A test
//! points the session's `blender_host` at a sandbox and runs the fake install
//! (`ChatPane.force_fake_install`).
const std = @import("std");
const builtin = @import("builtin");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const api = @import("../ops/api.zig");
const ops_mod = @import("../ops/ops.zig");
const blender_ops = @import("../ops/blender_ops.zig");
const layout = @import("layout.zig");

const Session = ops_mod.Session;
const Allocator = std.mem.Allocator;
const log = @import("../util/log.zig").scoped(.editor);
const shell_word = @import("../util/shell_word.zig");

/// The Install / Enable add-on button.
pub const install_tag = "blender-card-install";
/// Check again.
pub const check_again_tag = "blender-card-check-again";
/// Close.
pub const close_tag = "blender-card-close";
/// The card itself.
pub const card_tag = "blender-card";

/// How long an armed Install waits for its confirming click (the drawer's
/// arm-then-confirm window).
pub const confirm_window_seconds: f64 = 4;

/// What a click on the card asks for.
pub const Click = enum { none, install, check_again, close };

/// What Install would do, from the last status.
pub const Need = enum {
    /// Download and install Blender, then the add-on.
    install,
    /// Blender is there; only the add-on is missing.
    enable_addon,
    /// Everything is in place.
    nothing,
    /// This platform has no pin: the person installs from blender.org.
    unavailable,
};

/// Whether a tool's refusal says Blender is not set up (the sentence every
/// Blender tool answers then): what opens the card from a tool result.
pub fn mentionsMissingBlender(text: []const u8) bool {
    return std.mem.indexOf(u8, text, "Blender is not set up on this machine") != null;
}

/// One console command: `argv` to spawn and the same command on one line.
pub const Command = struct {
    argv: []const []const u8,
    display: []const u8,
};

/// Longest argv `setupCommand` returns.
pub const max_argv = 4;

/// `zigame blender <project_root> setup`, as this very executable — or, with
/// `fake`, the harmless `echo installed` the setup card's tests run. Written
/// into the caller's buffers; null when the running executable's path cannot
/// be read (then nothing can be spawned).
pub fn setupCommand(io: std.Io, fake: bool, project_root: []const u8, exe_buffer: *[std.Io.Dir.max_path_bytes]u8, argv_buffer: *[max_argv][]const u8, display_buffer: []u8) ?Command {
    if (fake) {
        if (builtin.os.tag == .windows) {
            argv_buffer[0] = "cmd.exe";
            argv_buffer[1] = "/c";
            argv_buffer[2] = "echo installed";
            return .{ .argv = argv_buffer[0..3], .display = "echo installed" };
        }
        argv_buffer[0] = "sh";
        argv_buffer[1] = "-c";
        argv_buffer[2] = "echo installed";
        return .{ .argv = argv_buffer[0..3], .display = "echo installed" };
    }
    const length = std.process.executablePath(io, exe_buffer) catch return null;
    argv_buffer[0] = exe_buffer[0..length];
    argv_buffer[1] = "blender";
    argv_buffer[2] = project_root;
    argv_buffer[3] = "setup";
    const display = std.fmt.bufPrint(display_buffer, "zigame blender {f} setup", .{shell_word.ofProject(project_root, "<dir>")}) catch "zigame blender <dir> setup";
    return .{ .argv = argv_buffer[0..4], .display = display };
}

pub const BlenderCard = struct {
    /// Drawn while true.
    open: bool = false,
    /// The last `blender_status`, owned; null until `refresh`.
    status: ?api.BlenderStatus = null,
    /// Install is armed until this time (`Context.now`).
    install_armed_until: f64 = 0,
    /// A setup console card is running: Install is not offered twice.
    installing: bool = false,
    /// How many times `refresh` read the status (a test's evidence).
    refreshes: u32 = 0,

    /// Open the card and read the status.
    pub fn show(self: *BlenderCard, session: *Session, allocator: Allocator) void {
        self.open = true;
        self.refresh(session, allocator);
    }

    /// Read `blender_status` again.
    pub fn refresh(self: *BlenderCard, session: *Session, allocator: Allocator) void {
        self.dropStatus();
        self.status = session.ops().blenderStatus(allocator) catch |err| {
            log.warn("blender_status failed: {s}", .{@errorName(err)});
            return;
        };
        self.refreshes += 1;
    }

    pub fn close(self: *BlenderCard) void {
        self.open = false;
        self.install_armed_until = 0;
    }

    pub fn deinit(self: *BlenderCard) void {
        self.dropStatus();
        self.* = undefined;
    }

    fn dropStatus(self: *BlenderCard) void {
        if (self.status) |*status| status.deinit();
        self.status = null;
    }

    /// What Install would do.
    pub fn need(self: *const BlenderCard) Need {
        const status = self.status orelse return .install;
        if (!status.found) return if (status.installable) .install else .unavailable;
        if (!status.addon_installed) return .enable_addon;
        return .nothing;
    }

    /// The Blender the card names, in a person's words: "Blender 5.1.2".
    pub fn headline(self: *const BlenderCard, buffer: []u8) []const u8 {
        const status = self.status orelse return "Blender: not checked yet";
        if (!status.found) return "Blender is not on this machine.";
        return std.fmt.bufPrint(buffer, "Blender {s}{s} — {s}", .{
            if (status.version.len > 0) status.version else "(version unknown)",
            if (status.connected) ", connected" else "",
            sourceWords(status.source),
        }) catch "Blender found";
    }

    /// Draw the card; what was clicked. `now` is the frame's clock.
    pub fn draw(self: *BlenderCard, now: f64) Click {
        if (!self.open) return .none;
        const theme = ds.tokens.current;
        var click: Click = .none;
        // A tagged box around the card: the card builder carries no tag, and
        // a test asks whether the card is on screen by it.
        var frame = dvui.box(@src(), .{ .dir = .vertical }, .{ .tag = card_tag, .expand = .horizontal });
        defer frame.deinit();
        var card = ds.card(@src()).variant(.outlined).gap(theme.space_sm).padding(theme.space_md).expand(.horizontal).draw();
        defer card.deinit();
        ds.label(@src(), "Set up Blender").style(.title).draw();
        wrapped(@src(), "The agent makes characters in Blender — a stylized model, its rig and its clips, checked at every stage. Blender runs on this machine; nothing leaves it.", ds.font(theme.font_size_md), theme.text_secondary);

        // What this machine has, line by line.
        var headline_buffer: [512]u8 = undefined;
        dvui.labelNoFmt(@src(), self.headline(&headline_buffer), .{}, .{
            .font = ds.fontMedium(theme.font_size_md),
            .color_text = .{ .color = if (self.status != null and self.status.?.found) theme.success else theme.text_primary },
            .expand = .horizontal,
        });
        if (self.status) |status| {
            if (status.found) wrapped(@src(), status.executable, ds.fontMono(theme.font_size_sm), theme.text_primary);
            var line_buffer: [640]u8 = undefined;
            const addon_line: []const u8 = if (!status.found)
                (if (status.installable)
                    std.fmt.bufPrint(&line_buffer, "Install puts Blender {s} in {s} — checked against blender.org's SHA-256, never on PATH, no administrator rights.", .{ status.pinned_version, status.install_dir }) catch "Install puts Blender in zigame's tools folder."
                else
                    "This engine pins no Blender for this platform: install it from blender.org and Check again.")
            else if (status.addon_installed)
                std.fmt.bufPrint(&line_buffer, "zigame's add-on is enabled ({s}).", .{status.addon_dir}) catch "zigame's add-on is enabled."
            else
                "zigame's add-on is not in this Blender yet: Enable add-on writes it.";
            wrapped(@src(), addon_line, ds.font(theme.font_size_md), theme.text_secondary);
            var art_buffer: [160]u8 = undefined;
            const art_line = if (status.art.len == 0)
                "art/: no .blend files yet — the agent's first stage makes one."
            else
                std.fmt.bufPrint(&art_buffer, "art/: {d} .blend file{s}; {s}.", .{ status.art.len, if (status.art.len == 1) "" else "s", if (status.connected) "a Blender window is connected" else "jobs run headless (open Blender to watch them)" }) catch "art/";
            wrapped(@src(), art_line, ds.font(theme.font_size_md), theme.text_muted);
        }

        // The buttons.
        const armed = self.install_armed_until > now;
        {
            var row = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_sm }, .{ .expand = .horizontal });
            defer row.deinit();
            const wanted = self.need();
            if (!self.installing and (wanted == .install or wanted == .enable_addon)) {
                const label: []const u8 = if (armed) "Confirm install" else if (wanted == .install) "Install" else "Enable add-on";
                if (ds.button(@src(), label).size(.sm).variant(if (armed) .filled else .outlined).tag(install_tag).draw()) {
                    if (armed) {
                        self.install_armed_until = 0;
                        click = .install;
                    } else {
                        self.install_armed_until = now + confirm_window_seconds;
                    }
                }
            }
            if (ds.button(@src(), "Check again").variant(.outlined).size(.sm).tag(check_again_tag).draw()) click = .check_again;
            ds.spacer(@src());
            if (ds.button(@src(), "Close").variant(.ghost).size(.sm).tag(close_tag).draw()) click = .close;
        }
        if (armed) {
            var confirm_buffer: [256]u8 = undefined;
            const text = std.fmt.bufPrint(&confirm_buffer, "This runs `zigame blender <project> setup` on your machine{s}.", .{if (self.need() == .install) ", which downloads Blender from blender.org" else ", which writes the add-on into your Blender's scripts"}) catch "This runs `zigame blender <project> setup` on your machine.";
            wrapped(@src(), text, ds.font(theme.font_size_md), theme.text_muted);
        }
        if (self.installing) {
            wrapped(@src(), "Setting up in the console card below; Check again when it is done.", ds.font(theme.font_size_md), theme.text_muted);
        }
        return click;
    }
};

/// A sentence that wraps at the card's width (a label is cut with "…" at its
/// edge, which the 1.75 review showed on every line of this card).
fn wrapped(src: std.builtin.SourceLocation, text: []const u8, font: dvui.Font, color: dvui.Color) void {
    var sentence = dvui.textLayout(src, .{ .break_lines = true }, .{
        .expand = .horizontal,
        .background = false,
        .padding = dvui.Rect.all(0),
        .margin = dvui.Rect.all(0),
        .font = font,
        .color_text = .{ .color = color },
    });
    sentence.addText(text, .{});
    sentence.deinit();
}

/// Where a Blender was found, in words.
pub fn sourceWords(source: api.BlenderSource) []const u8 {
    return switch (source) {
        .none => "not found",
        .explicit => "named by ZIGAME_BLENDER",
        .path => "on PATH",
        .zigame_tools => "installed by zigame",
        .program_files => "in Program Files",
        .steam => "Steam's",
        .applications => "in Applications",
        .snap => "the snap",
        .flatpak => "the Flatpak",
    };
}

test {
    _ = @import("blender_card_tests.zig");
}
