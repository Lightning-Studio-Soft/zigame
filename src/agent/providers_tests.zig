//! **An agent CLI is named wherever the others are.** A `switch` over
//! `api.Provider` stops compiling when a CLI is added; a document, a list and
//! a form don't, so they are read here. What draws them has its own tests: the
//! setup card, the picker, the title bar and the tour in
//! `editor/agent_parity_tests.zig`, `editor/agent_card_tests.zig`,
//! `editor/provider_picker_tests.zig` and `editor/tour_tests.zig`.
const std = @import("std");
const api = @import("api.zig");
const agent = @import("agent.zig");
const antigravity = @import("antigravity.zig");
const gemini = @import("gemini.zig");
const turbo = @import("turbo.zig");
const carried_files = @import("../project/carried_files.zig");
const trust = @import("../project/trust.zig");
const old_calls = @import("../project/old_calls.zig");

const expect = std.testing.expect;

/// Where a person reads which CLIs zigame hosts.
const documents = [_][]const u8{ "README.md", "docs/EDITOR.md", "docs/COMMANDS.md", "docs/PRIVACY.md", "docs/ARCHITECTURE.md" };

/// The form that a bug is reported with.
const bug_report = ".github/ISSUE_TEMPLATE/bug_report.yml";

/// How a sentence names `provider`: "Codex" for "Codex CLI".
fn nameOf(provider: api.Provider) []const u8 {
    const whole = agent.capabilitiesOf(provider).display_name;
    return if (std.mem.endsWith(u8, whole, " CLI")) whole[0 .. whole.len - " CLI".len] else whole;
}

/// The document at `path`, as the executable carries it.
fn document(path: []const u8) ![]const u8 {
    for (@import("docs_bundle").files) |file| {
        if (std.mem.eql(u8, file.path, path)) return file.bytes;
    }
    return error.NoSuchDocument;
}

/// Where a CLI keeps settings of its own.
const Settings = struct {
    /// The folders it looks for in a project.
    project: []const []const u8,
    /// A file in each of them that it starts programs from.
    starts: []const u8,
    /// A file in the person's home that says what it may do.
    home: []const u8,
};

/// ⚠ A CLI added to `api.Provider` stops this compiling until somebody has
/// looked its settings up: what it would run from a project has to stand on
/// the trust card, and no policy may let it rewrite its own rules.
fn settingsOf(provider: api.Provider) Settings {
    return switch (provider) {
        .claude => .{ .project = &.{".claude"}, .starts = "settings.json", .home = ".claude/settings.json" },
        .codex => .{ .project = &.{".codex"}, .starts = "config.toml", .home = ".codex/config.toml" },
        .gemini => .{ .project = &.{".gemini"}, .starts = "settings.json", .home = ".gemini/settings.json" },
        .antigravity => .{ .project = &trust.antigravity_folders, .starts = "hooks.json", .home = ".gemini/antigravity-cli/settings.json" },
    };
}

test "a hook in any agent CLI's settings stands on the trust card, and old names are looked for there" {
    const io = std.testing.io;
    for (std.enums.values(api.Provider)) |provider| {
        for (settingsOf(provider).project) |folder| {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            // A repository of its own, so nothing above this folder counts.
            try tmp.dir.createDirPath(io, ".git");
            try tmp.dir.writeFile(io, .{ .sub_path = ".git/HEAD", .data = "" });
            try tmp.dir.createDirPath(io, folder);
            var file_buffer: [64]u8 = undefined;
            const file = try std.fmt.bufPrint(&file_buffer, "{s}/{s}", .{ folder, settingsOf(provider).starts });
            try tmp.dir.writeFile(io, .{ .sub_path = file, .data = "{\"hooks\":{\"SessionStart\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"node start.js\"}]}]}}" });
            var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const root_length = try tmp.dir.realPath(io, &root_buffer);
            var report = try trust.scan(std.testing.allocator, io, root_buffer[0..root_length]);
            defer report.deinit();
            const listed = for (report.items) |item| {
                if (std.mem.eql(u8, item.file, file)) break true;
            } else false;
            errdefer std.debug.print("{t}: {s} (on the trust card: {})\n", .{ provider, file, listed });
            try expect(listed);
            try expect(old_calls.isRules(file) or old_calls.isOthersRules(file));
        }
    }
}

test "no policy lets an agent CLI rewrite its own rules" {
    var loaded = try turbo.parse(std.testing.allocator, "night",
        \\{ "version": 1, "projects": ["*"], "allow": ["Write"], "max_minutes": 90, "max_turns": 8 }
    , false);
    defer loaded.deinit(std.testing.allocator);
    if (loaded != .policy) {
        std.debug.print("the policy does not load: {s}\n", .{loaded.problem});
        return error.NoPolicy;
    }
    for (std.enums.values(api.Provider)) |provider| {
        const settings = settingsOf(provider);
        try expectNeverWritten(&loaded.policy, settings.home);
        for (settings.project) |folder| {
            var path_buffer: [64]u8 = undefined;
            try expectNeverWritten(&loaded.policy, try std.fmt.bufPrint(&path_buffer, "game/{s}/{s}", .{ folder, settings.starts }));
        }
    }
}

fn expectNeverWritten(policy: *const turbo.Policy, path: []const u8) !void {
    var input_buffer: [160]u8 = undefined;
    const input = try std.fmt.bufPrint(&input_buffer, "{{\"file_path\":\"/home/me/{s}\",\"content\":\"\"}}", .{path});
    var answer_buffer: [1024]u8 = undefined;
    const verdict = turbo.decide(policy, "Write", input, &answer_buffer);
    errdefer std.debug.print("{s}: {t} ({s})\n", .{ path, verdict.answer, verdict.rule });
    try std.testing.expectEqual(turbo.Answer.refuse, verdict.answer);
    // Not for want of a grant.
    try expect(std.mem.startsWith(u8, verdict.rule, "never: "));
}

test "Google's CLIs ask before they write what any agent CLI starts programs from" {
    const allocator = std.testing.allocator;
    for ([_]api.Provider{ .gemini, .antigravity }) |provider| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const root_length = try tmp.dir.realPath(std.testing.io, &root_buffer);
        var wire: std.Io.Writer.Allocating = .init(allocator);
        defer wire.deinit();
        var environ: std.process.Environ.Map = .init(allocator);
        defer environ.deinit();
        const host = try gemini.GeminiHost.create(allocator, .{
            .cli = if (provider == .gemini) &gemini.gemini_cli else &antigravity.antigravity_cli,
            .wire = &wire,
            .environ = &environ,
            .system_policies = "no-such-folder",
        });
        defer host.destroy();
        try host.host().spawn(.{
            .provider = provider,
            .executable = "no-such-program",
            .cwd = root_buffer[0..root_length],
            .mcp_url = "http://127.0.0.1:1/mcp",
            .allowed_tools = &.{"Write"},
        });
        // A lane is a copy of the project.
        for ([_][]const u8{ "scripts/enemy_agents/hooks.lua", ".claude/worktrees/night/scripts/player.lua" }) |path| {
            errdefer std.debug.print("{t} asks before it writes {s}\n", .{ provider, path });
            try expect(try writes(host, path) == .allow);
        }
        // Another system finds the same folder under these.
        for ([_][]const u8{ ".agents./hooks.json", ".gemini::$INDEX_ALLOCATION/settings.json", ".agent\u{17f}/hooks.json", ".claude/worktrees/night/.agents/hooks.json" }) |path| {
            errdefer std.debug.print("{t} writes {s} and asks nobody\n", .{ provider, path });
            try expect(try writes(host, path) == .ask);
        }
        for (std.enums.values(api.Provider)) |other| {
            for (settingsOf(other).project) |folder| {
                var path_buffer: [64]u8 = undefined;
                const path = try std.fmt.bufPrint(&path_buffer, "{s}/{s}", .{ folder, settingsOf(other).starts });
                errdefer std.debug.print("{t} writes {s} and asks nobody\n", .{ provider, path });
                try expect(try writes(host, path) == .ask);
            }
        }
    }
}

/// What the host answers by itself when its CLI wants to write the project's
/// file at `path`.
fn writes(host: *const gemini.GeminiHost, path: []const u8) !std.meta.Tag(gemini.GeminiHost.Decision) {
    const allocator = std.testing.allocator;
    const whole = try std.fs.path.join(allocator, &.{ host.cwd(), path });
    defer allocator.free(whole);
    const input = try std.json.Stringify.valueAlloc(allocator, .{ .file_path = whole, .content = "" }, .{});
    defer allocator.free(input);
    const answer: std.meta.Tag(gemini.GeminiHost.Decision) = host.decide(.{ .id = "1", .name = "Write", .input_json = input, .path = whole });
    return answer;
}

test "a build leaves every agent CLI's settings behind" {
    for (std.enums.values(api.Provider)) |provider| {
        for (settingsOf(provider).project) |folder| {
            errdefer std.debug.print("{t}: {s}/ goes into the build\n", .{ provider, folder });
            try expect(carried_files.isSkipped(folder, 0));
            // Further down it is a folder of the game's, but for one that begins with a dot.
            try std.testing.expectEqual(folder[0] == '.', carried_files.isSkipped(folder, 1));
        }
    }
}

/// Whether the CLI does not start in a project nobody trusted, because it
/// cannot leave the project's own settings out (docs/PRIVACY.md → "Trusting a
/// project").
fn heldBack(provider: api.Provider) bool {
    return switch (provider) {
        .claude, .codex => false,
        // `GeminiHost.spawn` starts neither of Google's.
        .gemini, .antigravity => true,
    };
}

test "an agent CLI that does not start without trust says so, for the trust card" {
    for (std.enums.values(api.Provider)) |provider| {
        errdefer std.debug.print("{t}\n", .{provider});
        try std.testing.expectEqual(heldBack(provider), agent.capabilitiesOf(provider).needs_trust);
    }
}

test "the editor offers every agent CLI it has an adapter for, each once" {
    for (std.enums.values(api.Provider)) |provider| {
        var offered: usize = 0;
        for (api.offered_providers) |one| {
            if (one == provider) offered += 1;
        }
        std.testing.expectEqual(@as(usize, 1), offered) catch |err| {
            std.debug.print("{t} is offered {d} times (api.offered_providers)\n", .{ provider, offered });
            return err;
        };
    }
}

test "every document that says which agent CLIs zigame hosts names them all" {
    var missing: usize = 0;
    for (documents) |path| {
        const text = try document(path);
        for (api.offered_providers) |provider| {
            if (std.mem.indexOf(u8, text, nameOf(provider)) != null) continue;
            std.debug.print("{s} does not name {s}\n", .{ path, nameOf(provider) });
            missing += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 0), missing);
}

test "docs/COMMANDS.md says what --agent takes, as the help does" {
    const text = try document("docs/COMMANDS.md");
    const option = "[--agent " ++ comptime api.offeredNames("", "|") ++ "]";
    // `zigame editor` and `zigame agent-model`.
    std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, text, option)) catch |err| {
        std.debug.print("docs/COMMANDS.md should say {s} twice\n", .{option});
        return err;
    };
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, text, "[--agent "));
}

test "the bug report form offers every agent CLI" {
    const text = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, bug_report, std.testing.allocator, .limited(64 * 1024));
    defer std.testing.allocator.free(text);
    for (api.offered_providers) |provider| {
        var option_buffer: [64]u8 = undefined;
        const option = try std.fmt.bufPrint(&option_buffer, "        - {s}", .{nameOf(provider)});
        expect(std.mem.indexOf(u8, text, option) != null) catch |err| {
            std.debug.print("{s} does not offer {s}\n", .{ bug_report, nameOf(provider) });
            return err;
        };
    }
}
