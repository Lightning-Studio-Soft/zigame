//! The changelog tool's rules (`changelog.zig`), without git or a disk — plus
//! the repository's own `CHANGELOG.md` and
//! `src/version.zig`, embedded by `build.zig`, so an edit that breaks the
//! file's shape fails `tools/zig build test` rather than a release day.
const std = @import("std");
const changelog = @import("changelog.zig");

const Kind = changelog.Kind;
const Commit = changelog.Commit;

const testing = std.testing;
const expect = testing.expect;
const expectEqual = testing.expectEqual;
const expectEqualStrings = testing.expectEqualStrings;
const expectError = testing.expectError;

/// The repository's files, embedded (compile inputs: an edit re-runs this).
const repo_changelog = @embedFile("changelog_md");
const repo_version_source = @embedFile("version_source");

fn arenaAllocator() std.heap.ArenaAllocator {
    return std.heap.ArenaAllocator.init(testing.allocator);
}

// ─── Subjects and kinds ──────────────────────────────────────────────────────

test "a conventional subject parses into type, scope, breaking mark and description" {
    const full = changelog.parseSubject("feat(editor)!: the F1 sheet names the engine").?;
    try expectEqualStrings("feat", full.type_word);
    try expectEqualStrings("editor", full.scope);
    try expect(full.breaking);
    try expectEqualStrings("the F1 sheet names the engine", full.description);

    const bare = changelog.parseSubject("fix: a thing").?;
    try expectEqualStrings("", bare.scope);
    try expect(!bare.breaking);

    // Not conventional: a merge, a compound type, prose, an empty description.
    try expect(changelog.parseSubject("Merge branch 'stream/webfirefox'") == null);
    try expect(changelog.parseSubject("ci + docs(roadmap): the macOS check") == null);
    try expect(changelog.parseSubject("merge master (407305c) into stream/webfirefox: sound") == null);
    try expect(changelog.parseSubject("feat(editor): ") == null);
    try expect(changelog.parseSubject("feat(editor: unclosed") == null);
}

test "the prefix decides the kind, and housekeeping is left out" {
    const cases = [_]struct { subject: []const u8, kind: ?Kind }{
        .{ .subject = "feat: x", .kind = .added },
        .{ .subject = "fix(ui): x", .kind = .fixed },
        .{ .subject = "fix(security): x", .kind = .security },
        .{ .subject = "security: x", .kind = .security },
        .{ .subject = "perf(ecs): x", .kind = .changed },
        .{ .subject = "refactor(editor): x", .kind = .changed },
        .{ .subject = "revert: x", .kind = .removed },
        .{ .subject = "deprecate(cli): x", .kind = .deprecated },
        .{ .subject = "docs(roadmap): x", .kind = null },
        .{ .subject = "test(gate13): x", .kind = null },
        .{ .subject = "ci: x", .kind = null },
        .{ .subject = "build: x", .kind = null },
        .{ .subject = "chore: x", .kind = null },
        .{ .subject = "bench: x", .kind = null },
    };
    for (cases) |case| {
        const subject = changelog.parseSubject(case.subject).?;
        try expectEqual(case.kind, changelog.kindOf(subject));
    }
}

test "a breaking change is a bang or a BREAKING CHANGE footer" {
    const plain = changelog.parseSubject("feat(cli): x").?;
    try expect(!changelog.isBreaking(plain, "a body\nwithout one"));
    try expect(changelog.isBreaking(plain, "why\n\nBREAKING CHANGE: `zigame foo` is gone"));
    try expect(changelog.isBreaking(plain, "BREAKING-CHANGE: renamed"));
    try expect(changelog.isBreaking(changelog.parseSubject("feat(cli)!: x").?, ""));
}

// ─── Phases ──────────────────────────────────────────────────────────────────

const fixture_roadmap =
    \\# Roadmap
    \\
    \\Cites 1111111 before any phase, which belongs to none.
    \\
    \\## Phase 7 — Direct manipulation (8–10 agent-days) — started 2026-09-04
    \\
    \\- [x] **Gizmos.** Done (000ecde/186c0c6), and a word like defaced is prose.
    \\
    \\## Phase 7.5 — Looks right (3–4 agent-days)
    \\
    \\- [x] **The lint.** (6f8239b)
    \\
    \\## Phase 12 — Prefabs, scenes and settings
    \\
    \\- [x] **Prefabs.** (a21b02a)
    \\
    \\## What 1.0 means
    \\
    \\Cites 2222222 after the phases.
    \\
;

test "the roadmap's phases come with their short titles and the shas each section cites" {
    var arena = arenaAllocator();
    defer arena.deinit();
    const phases = try changelog.parsePhases(arena.allocator(), fixture_roadmap);
    try expectEqual(@as(usize, 3), phases.len);
    try expectEqualStrings("7", phases[0].number);
    try expectEqualStrings("Direct manipulation", phases[0].title);
    try expectEqual(@as(usize, 2), phases[0].cited.len);
    try expectEqualStrings("000ecde", phases[0].cited[0]);
    try expectEqualStrings("186c0c6", phases[0].cited[1]);
    try expectEqualStrings("7.5", phases[1].number);
    try expectEqualStrings("Looks right", phases[1].title);
    try expectEqualStrings("Prefabs, scenes and settings", phases[2].title);

    var buffer: [128]u8 = undefined;
    try expectEqualStrings("#### Phase 12 \u{2014} Prefabs, scenes and settings", changelog.phaseHeading(&buffer, phases[2]));
}

test "a commit's phase: named in its subject, else cited by the roadmap, else its gate files" {
    var arena = arenaAllocator();
    defer arena.deinit();
    const phases = try changelog.parsePhases(arena.allocator(), fixture_roadmap);

    const named: Commit = .{ .sha = "ffffffffffffffffffffffffffffffffffffffff", .subject = "fix(editor): a snapped row shrinks; Phase 12 gate met" };
    try expectEqual(@as(?usize, 2), changelog.phaseOf(phases, named));
    const scoped: Commit = .{ .sha = "ffffffffffffffffffffffffffffffffffffffff", .subject = "test(gate7): the gate as a test" };
    try expectEqual(@as(?usize, 0), changelog.phaseOf(phases, scoped));
    const half: Commit = .{ .sha = "ffffffffffffffffffffffffffffffffffffffff", .subject = "docs(roadmap): Phase 7.5 — the look" };
    try expectEqual(@as(?usize, 1), changelog.phaseOf(phases, half));

    // Cited: the roadmap's `(a21b02a)` inside Phase 12's section.
    const cited: Commit = .{ .sha = "a21b02a0000000000000000000000000000000000", .subject = "feat(editor): drag to reorder" };
    try expectEqual(@as(?usize, 2), changelog.phaseOf(phases, cited));

    // Gate files: the most-named phase wins.
    const gated: Commit = .{
        .sha = "eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee",
        .subject = "feat(editor): something",
        .files = &.{ "src/editor/gate12_tests.zig", "src/ops/gate12/fixture.zig", "src/editor/gate_7_tests.zig", "src/ops/delegate7.zig" },
    };
    try expectEqual(@as(?usize, 2), changelog.phaseOf(phases, gated));

    // Nothing to go on: no phase, and no guessing from "phases 7-12" or a
    // phase the roadmap does not have.
    const loose: Commit = .{ .sha = "dddddddddddddddddddddddddddddddddddddddd", .subject = "feat(ui): across phases 7-12, and Phase 99" };
    try expect(changelog.phaseOf(phases, loose) == null);
}

// ─── The log ─────────────────────────────────────────────────────────────────

test "git log output in the tool's format parses into commits with their files" {
    var arena = arenaAllocator();
    defer arena.deinit();
    const output = "\x1eaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\x1ffeat(ui): one\x1fbody line\n\nBREAKING CHANGE: x\x1f\n\nsrc/ui/a.zig\nsrc/ui/b.zig\n" ++
        "\x1ebbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb\x1fdocs: two\x1f\x1f\n\ndocs/X.md\n";
    const commits = try changelog.parseLog(arena.allocator(), output);
    try expectEqual(@as(usize, 2), commits.len);
    try expectEqualStrings("feat(ui): one", commits[0].subject);
    try expect(std.mem.indexOf(u8, commits[0].body, "BREAKING CHANGE") != null);
    try expectEqual(@as(usize, 2), commits[0].files.len);
    try expectEqualStrings("src/ui/b.zig", commits[0].files[1]);
    try expectEqualStrings("docs/X.md", commits[1].files[0]);
}

// ─── Adding entries ──────────────────────────────────────────────────────────

const empty_changelog =
    \\# Changelog
    \\
    \\Written by hand, kept by the tool.
    \\
    \\<!-- changelog: base 5c16271 -->
    \\
    \\## [Unreleased]
    \\
    \\[Unreleased]: https://github.com/Lightning-Studio-Soft/zigame/commits/master
    \\
;

fn fixtureCommits() [5]Commit {
    return .{
        .{ .sha = "0000001aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", .subject = "feat(editor): gizmos, Phase 7" },
        .{ .sha = "0000002bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb", .subject = "fix(ui): a clipped label" },
        .{ .sha = "0000003ccccccccccccccccccccccccccccccccc", .subject = "docs: nothing notable" },
        .{ .sha = "a21b02adddddddddddddddddddddddddddddddd0", .subject = "feat(editor): drag to reorder" },
        .{ .sha = "0000005eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee", .subject = "perf(ecs)!: a faster world", .body = "" },
    };
}

test "new commits land under their kind and phase, in Keep a Changelog's order, and a second run adds nothing" {
    var arena = arenaAllocator();
    defer arena.deinit();
    const allocator = arena.allocator();
    const phases = try changelog.parsePhases(allocator, fixture_roadmap);
    const commits = fixtureCommits();

    const planned = try changelog.entriesFor(allocator, empty_changelog, &commits, phases);
    try expectEqual(@as(usize, 4), planned.entries.len);
    try expectEqual(@as(usize, 1), planned.left_out);
    const once = try changelog.insert(allocator, empty_changelog, phases, planned.entries);

    const expected =
        \\# Changelog
        \\
        \\Written by hand, kept by the tool.
        \\
        \\<!-- changelog: base 5c16271 -->
        \\
        \\## [Unreleased]
        \\
        \\### Added
        \\
        \\#### Phase 7 — Direct manipulation
        \\
        \\- **editor:** Gizmos, Phase 7 ([0000001](https://github.com/Lightning-Studio-Soft/zigame/commit/0000001aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa))
        \\
        \\#### Phase 12 — Prefabs, scenes and settings
        \\
        \\- **editor:** Drag to reorder ([a21b02a](https://github.com/Lightning-Studio-Soft/zigame/commit/a21b02adddddddddddddddddddddddddddddddd0))
        \\
        \\### Changed
        \\
        \\#### Across phases
        \\
        \\- **Breaking:** **ecs:** A faster world ([0000005](https://github.com/Lightning-Studio-Soft/zigame/commit/0000005eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee))
        \\
        \\### Fixed
        \\
        \\#### Across phases
        \\
        \\- **ui:** A clipped label ([0000002](https://github.com/Lightning-Studio-Soft/zigame/commit/0000002bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb))
        \\
        \\[Unreleased]: https://github.com/Lightning-Studio-Soft/zigame/commits/master
        \\
    ;
    try expectEqualStrings(expected, once);

    // Every sha is in the file now: nothing to add, and the text is unchanged.
    const again = try changelog.entriesFor(allocator, once, &commits, phases);
    try expectEqual(@as(usize, 0), again.entries.len);
    try expectEqual(@as(usize, 4), again.recorded);
    try expectEqualStrings(once, try changelog.insert(allocator, once, phases, again.entries));

    // The result is a valid changelog.
    const report = try changelog.validate(allocator, once);
    try expectEqual(@as(usize, 0), report.problems.len);
    try expectEqual(@as(usize, 4), report.unreleased_entries);
}

test "a person's edits survive: a reworded entry keeps its sha, a skipped sha stays out, a new phase slots in order" {
    var arena = arenaAllocator();
    defer arena.deinit();
    const allocator = arena.allocator();
    const phases = try changelog.parsePhases(allocator, fixture_roadmap);
    const edited =
        \\# Changelog
        \\
        \\<!-- changelog: skip 0000002 -->
        \\
        \\## [Unreleased]
        \\
        \\A release note written by hand.
        \\
        \\### Added
        \\
        \\#### Phase 12 — Prefabs, scenes and settings
        \\
        \\- Prefabs and reordering, in my own words (a21b02a)
        \\
        \\[Unreleased]: https://github.com/Lightning-Studio-Soft/zigame/commits/master
        \\
    ;
    const commits = fixtureCommits();
    const planned = try changelog.entriesFor(allocator, edited, &commits, phases);
    // 0000001 (Added, Phase 7) and 0000005 (Changed) are new; a21b02a is the
    // reworded line and 0000002 was skipped by hand.
    try expectEqual(@as(usize, 2), planned.entries.len);
    const result = try changelog.insert(allocator, edited, phases, planned.entries);
    try expect(std.mem.indexOf(u8, result, "A release note written by hand.") != null);
    try expect(std.mem.indexOf(u8, result, "- Prefabs and reordering, in my own words (a21b02a)") != null);
    // Phase 7 goes BEFORE the existing Phase 12 group.
    const phase7 = std.mem.indexOf(u8, result, "#### Phase 7 ").?;
    const phase12 = std.mem.indexOf(u8, result, "#### Phase 12 ").?;
    try expect(phase7 < phase12);
    try expect(std.mem.indexOf(u8, result, "A clipped label") == null);
}

test "a line written for people keeps its commits in a trailing comment, and the skip comment may wrap" {
    var arena = arenaAllocator();
    defer arena.deinit();
    const allocator = arena.allocator();
    const phases = try changelog.parsePhases(allocator, fixture_roadmap);
    // A section written for people: one line per feature under an area
    // heading, its commits in a comment the page does not show.
    const edited =
        \\# Changelog
        \\
        \\<!-- changelog: skip
        \\0000003
        \\0000005
        \\-->
        \\
        \\## [Unreleased]
        \\
        \\What this release is, in a paragraph.
        \\
        \\### Added
        \\
        \\#### The editor
        \\
        \\- **Gizmos:** drag to move, drag a row to reorder. <!-- 0000001 a21b02a -->
        \\
        \\[Unreleased]: https://github.com/Lightning-Studio-Soft/zigame/commits/master
        \\
    ;
    const commits = fixtureCommits();
    const planned = try changelog.entriesFor(allocator, edited, &commits, phases);
    // Only 0000002 (Fixed) is new: the two in the comment are on their line,
    // 0000005 sits in the wrapped skip comment, and 0000003 is a docs commit.
    try expectEqual(@as(usize, 1), planned.entries.len);
    try expectEqualStrings("0000002bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb", planned.entries[0].sha);
    const report = try changelog.validate(allocator, edited);
    try expectEqual(@as(usize, 0), report.problems.len);
    try expectEqual(@as(usize, 1), report.unreleased_entries);
    // A release keeps the paragraph and the area heading as written.
    const released = try changelog.release(allocator, edited, "1.0.0", "2026-12-05");
    try expect(std.mem.indexOf(u8, released, "## [Unreleased]\n\n## [1.0.0] - 2026-12-05\n\nWhat this release is, in a paragraph.\n\n### Added\n\n#### The editor\n\n- **Gizmos:**") != null);
    try expect(std.mem.indexOf(u8, released, "[1.0.0]: https://github.com/Lightning-Studio-Soft/zigame/releases/tag/v1.0.0\n") != null);
}

test "an entry starts with a capital, unless its first word is an identifier" {
    var arena = arenaAllocator();
    defer arena.deinit();
    const allocator = arena.allocator();
    const cases = [_]struct { subject: []const u8, starts: []const u8 }{
        .{ .subject = "feat(ops): keep_play_changes is an op", .starts = "- **ops:** keep_play_changes is an op (" },
        .{ .subject = "feat(ops): get_environment / set_environment", .starts = "- **ops:** get_environment / set_environment (" },
        .{ .subject = "feat: `spawn_now` for behaviours", .starts = "- `spawn_now` for behaviours (" },
        .{ .subject = "fix(ui): the save slots, again", .starts = "- **ui:** The save slots, again (" },
        .{ .subject = "feat(web)!: zigame.wasm grows", .starts = "- **Breaking:** **web:** zigame.wasm grows (" },
    };
    for (cases) |case| {
        const commit: Commit = .{ .sha = "0123456789abcdef0123456789abcdef01234567", .subject = case.subject };
        const line = try changelog.entryLine(allocator, commit, changelog.parseSubject(case.subject).?);
        if (!std.mem.startsWith(u8, line, case.starts)) {
            std.debug.print("expected {s}\n     got {s}\n", .{ case.starts, line });
            return error.WrongEntry;
        }
        try expect(std.mem.endsWith(u8, line, "([0123456](https://github.com/Lightning-Studio-Soft/zigame/commit/0123456789abcdef0123456789abcdef01234567))"));
    }
}

// ─── Releasing ───────────────────────────────────────────────────────────────

test "a release moves Unreleased under the version, dates it, and points the links at the tags" {
    var arena = arenaAllocator();
    defer arena.deinit();
    const allocator = arena.allocator();
    const phases = try changelog.parsePhases(allocator, fixture_roadmap);
    const commits = fixtureCommits();
    const planned = try changelog.entriesFor(allocator, empty_changelog, commits[0..2], phases);
    const kept = try changelog.insert(allocator, empty_changelog, phases, planned.entries);

    const first = try changelog.release(allocator, kept, "0.1.0", "2026-10-01");
    try expect(std.mem.indexOf(u8, first, "## [Unreleased]\n\n## [0.1.0] - 2026-10-01\n\n### Added") != null);
    try expect(std.mem.indexOf(u8, first, "[Unreleased]: https://github.com/Lightning-Studio-Soft/zigame/compare/v0.1.0...HEAD\n") != null);
    try expect(std.mem.indexOf(u8, first, "[0.1.0]: https://github.com/Lightning-Studio-Soft/zigame/releases/tag/v0.1.0\n") != null);
    var report = try changelog.validate(allocator, first);
    try expectEqual(@as(usize, 0), report.problems.len);
    try expectEqual(@as(usize, 1), report.releases);
    try expectEqual(@as(usize, 0), report.unreleased_entries);
    try expectEqual(@as(usize, 2), report.released_entries);

    // Nothing new: refused. Not newer: refused. A bad date or version: refused.
    try expectError(error.NothingToRelease, changelog.release(allocator, first, "0.2.0", "2026-10-02"));
    const more = try changelog.insert(allocator, first, phases, (try changelog.entriesFor(allocator, first, commits[3..5], phases)).entries);
    try expectError(error.NotNewer, changelog.release(allocator, more, "0.1.0", "2026-10-02"));
    try expectError(error.InvalidVersion, changelog.release(allocator, more, "0.2", "2026-10-02"));
    try expectError(error.InvalidVersion, changelog.release(allocator, more, "0.2.0+build.1", "2026-10-02"));
    try expectError(error.InvalidDate, changelog.release(allocator, more, "0.2.0", "2026-13-02"));

    // The second release compares with the first.
    const second = try changelog.release(allocator, more, "0.2.0", "2026-10-15");
    try expect(std.mem.indexOf(u8, second, "[Unreleased]: https://github.com/Lightning-Studio-Soft/zigame/compare/v0.2.0...HEAD\n[0.2.0]: https://github.com/Lightning-Studio-Soft/zigame/compare/v0.1.0...v0.2.0\n[0.1.0]:") != null);
    report = try changelog.validate(allocator, second);
    try expectEqual(@as(usize, 0), report.problems.len);
    try expectEqual(@as(usize, 2), report.releases);
}

test "the release date is the UTC day, and the version comes from src/version.zig" {
    var buffer: [10]u8 = undefined;
    try expectEqualStrings("1970-01-01", changelog.isoDate(&buffer, 0));
    try expectEqualStrings("2026-09-26", changelog.isoDate(&buffer, 1790380800));
    try expectEqualStrings("0.3.1", changelog.engineVersionFromSource("//! doc\npub const engine = \"0.3.1\";\n").?);
    try expect(changelog.engineVersionFromSource("const nothing = 1;") == null);
    // The real file, in the shape `release.yml` reads with sed too.
    const engine = changelog.engineVersionFromSource(repo_version_source).?;
    _ = try std.SemanticVersion.parse(engine);
}

// ─── Checking ────────────────────────────────────────────────────────────────

test "the repository's CHANGELOG.md is a valid Keep a Changelog file with entries to release" {
    var arena = arenaAllocator();
    defer arena.deinit();
    const report = try changelog.validate(arena.allocator(), repo_changelog);
    for (report.problems) |problem| std.debug.print("CHANGELOG.md:{d}: {s}\n", .{ problem.line, problem.message });
    try expectEqual(@as(usize, 0), report.problems.len);
    try expect(report.unreleased_entries + report.released_entries > 0);
    try expect(changelog.lowerBound(repo_changelog, null) != .none);
}

test "the history starts after the newest release tag; before any release at the base; a release with no tag here reads nothing" {
    const unreleased =
        \\# Changelog
        \\
        \\<!-- changelog: base 5c16271 -->
        \\
        \\## [Unreleased]
        \\
        \\[Unreleased]: https://github.com/Lightning-Studio-Soft/zigame/commits/master
        \\
    ;
    const released =
        \\# Changelog
        \\
        \\<!-- changelog: skip -->
        \\
        \\## [Unreleased]
        \\
        \\## [1.0.0] - 2026-12-05
        \\
        \\### Added
        \\
        \\- **Two panes:** the chat and the live game.
        \\
        \\[Unreleased]: https://github.com/Lightning-Studio-Soft/zigame/compare/v1.0.0...HEAD
        \\[1.0.0]: https://github.com/Lightning-Studio-Soft/zigame/releases/tag/v1.0.0
        \\
    ;
    // Before the first release: the base, unless a tag already exists.
    try expectEqualStrings("5c16271", changelog.lowerBound(unreleased, null).base);
    try expectEqualStrings("v1.0.0", changelog.lowerBound(unreleased, "v1.0.0").tag);
    // The public repository: one commit holding the 1.0.0 tree, tagged v1.0.0,
    // so the next release lists the commits since that tag.
    try expectEqualStrings("v1.0.0", changelog.lowerBound(released, "v1.0.0").tag);
    // The private history it was cut from has no tag, and a clone may have
    // none: there is nothing after the release to read, never the whole past.
    try expectEqualStrings("1.0.0", changelog.lowerBound(released, null).untagged);
    // A base left over from before the release is not read once there is one.
    const both = "# Changelog\n\n<!-- changelog: base 5c16271 -->\n\n" ++ released[comptime std.mem.indexOf(u8, released, "## [Unreleased]").?..];
    try expectEqualStrings("1.0.0", changelog.lowerBound(both, null).untagged);
    try expectEqual(changelog.LowerBound.none, changelog.lowerBound("# Changelog\n\n## [Unreleased]\n", null));
    try expectEqualStrings("1.0.0", changelog.newestReleaseIn(released).?);
    try expect(changelog.newestReleaseIn(unreleased) == null);
}

test "the repository's 1.0.0 section names no commit, and its links are the tag on the new home" {
    // The public repository starts at 1.0.0 with one commit, so the history
    // the section was written from is not there: a sha or a commit link in it
    // would point nowhere.
    var arena = arenaAllocator();
    defer arena.deinit();
    const heading = "\n## [1.0.0] - ";
    const start = std.mem.indexOf(u8, repo_changelog, heading) orelse return error.NoOneZeroZeroSection;
    const rest = repo_changelog[start + heading.len ..];
    const end = std.mem.indexOf(u8, rest, "\n## [") orelse std.mem.indexOf(u8, rest, "\n[Unreleased]: ").?;
    const section = rest[0..end];
    const named = try changelog.recordedShas(arena.allocator(), section);
    for (named) |word| std.debug.print("CHANGELOG.md 1.0.0 names a commit: {s}\n", .{word});
    try expectEqual(@as(usize, 0), named.len);
    try expect(std.mem.indexOf(u8, section, "/commit/") == null);
    try expect(std.mem.indexOf(u8, repo_changelog, "\n[1.0.0]: https://github.com/Lightning-Studio-Soft/zigame/releases/tag/v1.0.0\n") != null);
}

test "a file in the wrong shape is refused with the line that is wrong" {
    var arena = arenaAllocator();
    defer arena.deinit();
    const allocator = arena.allocator();
    const cases = [_]struct { text: []const u8, line: usize, says: []const u8 }{
        .{ .text = "# Change log\n\n## [Unreleased]\n\n[Unreleased]: https://x.test/\n", .line = 1, .says = "# Changelog" },
        .{ .text = "# Changelog\n\n## [0.1.0] - 2026-10-01\n\n## [Unreleased]\n\n[Unreleased]: https://x.test/\n[0.1.0]: https://x.test/\n", .line = 3, .says = "Unreleased] must come first" },
        .{ .text = "# Changelog\n\n## [Unreleased]\n\n### Improved\n\n[Unreleased]: https://x.test/\n", .line = 5, .says = "Added, Changed" },
        .{ .text = "# Changelog\n\n## [Unreleased]\n\n- orphan entry\n\n[Unreleased]: https://x.test/\n", .line = 5, .says = "under a ### kind" },
        .{ .text = "# Changelog\n\n## [Unreleased]\n\n### Added\n\n- a\n\n### Added\n\n[Unreleased]: https://x.test/\n", .line = 9, .says = "twice" },
        .{ .text = "# Changelog\n\n## [Unreleased]\n\n## [0.1.0] - 2026-10-01\n\n## [0.2.0] - 2026-10-02\n\n[Unreleased]: https://x.test/\n[0.1.0]: https://x.test/\n[0.2.0]: https://x.test/\n", .line = 7, .says = "newest first" },
        .{ .text = "# Changelog\n\n## [Unreleased]\n\n## [0.1] - 2026-10-01\n\n[Unreleased]: https://x.test/\n[0.1]: https://x.test/\n", .line = 5, .says = "semantic version" },
        .{ .text = "# Changelog\n\n## [Unreleased]\n\n## [0.1.0] - October\n\n[Unreleased]: https://x.test/\n[0.1.0]: https://x.test/\n", .line = 5, .says = "YYYY-MM-DD" },
        .{ .text = "# Changelog\n\n## [Unreleased]\n\n### Added\n\n- a\n", .line = 8, .says = "no link definition for [Unreleased]" },
        .{ .text = "# Changelog\n\n## Unreleased\n\n[Unreleased]: https://x.test/\n", .line = 3, .says = "## [Unreleased] or" },
    };
    for (cases) |case| {
        const report = try changelog.validate(allocator, case.text);
        const found = for (report.problems) |problem| {
            if (problem.line == case.line and std.mem.indexOf(u8, problem.message, case.says) != null) break true;
        } else false;
        if (!found) {
            std.debug.print("expected a problem on line {d} saying \"{s}\" in:\n{s}\ngot:\n", .{ case.line, case.says, case.text });
            for (report.problems) |problem| std.debug.print("  {d}: {s}\n", .{ problem.line, problem.message });
            return error.ProblemNotReported;
        }
    }
}

test "a fix of an older line may come out after the newer line's releases above it; nothing else is dated after a release above it" {
    var arena = arenaAllocator();
    defer arena.deinit();
    const allocator = arena.allocator();
    const Release = struct { []const u8, []const u8 };
    const cases = [_]struct { releases: []const Release, wrong: ?[]const u8 }{
        // 1.0.1 and 1.0.2 came out while 1.1.0 was being made.
        .{ .releases = &.{ .{ "1.1.0", "2026-12-30" }, .{ "1.1.0-rc.1", "2026-12-21" }, .{ "1.0.2", "2026-12-29" }, .{ "1.0.1", "2026-12-22" }, .{ "1.0.0", "2026-12-15" } }, .wrong = null },
        // Among one line's releases the newest is still the latest.
        .{ .releases = &.{ .{ "1.1.0", "2026-12-30" }, .{ "1.0.2", "2026-12-22" }, .{ "1.0.1", "2026-12-29" }, .{ "1.0.0", "2026-12-15" } }, .wrong = "1.0.1" },
        .{ .releases = &.{ .{ "1.1.0-rc.2", "2026-12-21" }, .{ "1.1.0-rc.1", "2026-12-22" } }, .wrong = "1.1.0-rc.1" },
        // A line begins before the next one, whatever its fixes do.
        .{ .releases = &.{ .{ "1.1.0", "2026-12-21" }, .{ "1.0.0", "2026-12-22" } }, .wrong = "1.0.0" },
        .{ .releases = &.{ .{ "1.1.0", "2026-12-21" }, .{ "1.0.1", "2026-12-29" }, .{ "1.0.0", "2026-12-22" } }, .wrong = "1.0.0" },
    };
    for (cases, 0..) |case, index| {
        var text: std.ArrayList(u8) = .empty;
        var wrong_line: ?usize = null;
        try text.appendSlice(allocator, "# Changelog\n\n## [Unreleased]\n");
        for (case.releases, 0..) |release, n| {
            try text.print(allocator, "\n## [{s}] - {s}\n", .{ release[0], release[1] });
            if (case.wrong) |label| if (std.mem.eql(u8, label, release[0])) {
                wrong_line = 5 + 2 * n;
            };
        }
        try text.appendSlice(allocator, "\n[Unreleased]: https://x.test/\n");
        for (case.releases) |release| try text.print(allocator, "[{s}]: https://x.test/\n", .{release[0]});
        const report = try changelog.validate(allocator, text.items);
        errdefer {
            std.debug.print("case {d}:\n{s}\n", .{ index, text.items });
            for (report.problems) |problem| std.debug.print("  {d}: {s}\n", .{ problem.line, problem.message });
        }
        try expectEqual(@as(usize, if (wrong_line == null) 0 else 1), report.problems.len);
        if (wrong_line) |line| {
            try expectEqual(line, report.problems[0].line);
            try expect(std.mem.indexOf(u8, report.problems[0].message, "dated after") != null);
        }
    }
}
