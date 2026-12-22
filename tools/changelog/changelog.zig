//! **The engine's changelog, kept from the commit history**.
//! Pure: text in, text out — `main.zig` runs git and touches
//! the disk; everything here is tested without either (`changelog_tests.zig`).
//!
//! `CHANGELOG.md` is Keep a Changelog 1.1.0: a `## [Unreleased]` section, then
//! one `## [x.y.z] - YYYY-MM-DD` per release, newest first, each holding the
//! six kinds of change as `###` headings and link definitions at the bottom.
//! The commit history is Conventional Commits, and the prefix says the kind:
//!
//! | prefix                          | goes under   |
//! | ------------------------------- | ------------ |
//! | `feat`                          | Added        |
//! | `fix`                           | Fixed        |
//! | `fix(security)`, `security`     | Security     |
//! | `perf`, `refactor`              | Changed      |
//! | `revert`                        | Removed      |
//! | `deprecate`                     | Deprecated   |
//! | `docs` `test` `ci` `build` `chore` `style` `bench`, merges, anything else | left out |
//!
//! A `!` after the type, or a `BREAKING CHANGE:` line in the body, marks the
//! entry **Breaking:**.
//!
//! **By phase.** Inside each kind, entries are grouped under the roadmap phase
//! they belong to (`#### Phase 12 — Prefabs, scenes and settings`), read,
//! in the roadmap's order; what cannot be placed goes under
//! `#### Across phases`, last. A commit belongs to a phase when, in this order:
//! its subject names it ("Phase 13", `feat(phase10)`, "gate13"); the roadmap
//! cites its sha inside that phase's section; or it touched that phase's gate
//! test files (`gate14_tests.zig`, `src/ops/gate14/`). Nothing is guessed from
//! a scope or a date.
//!
//! **Maintained, not regenerated.** `insert` only ever ADDS: a commit whose sha
//! appears anywhere in the file (an entry, a hand-merged entry naming two shas,
//! or the `<!-- changelog: skip … -->` comment a person moves one into) is
//! recorded and never added again. Reword, merge and reorder freely — keep the
//! sha and the tool leaves the line alone.
const std = @import("std");

const Allocator = std.mem.Allocator;

/// Where commit and compare links point.
pub const repo_url = "https://github.com/Lightning-Studio-Soft/zigame";

/// The file, at the repository root.
pub const file_name = "CHANGELOG.md";

/// The first line of the file.
pub const title_line = "# Changelog";

/// The one section that is not a release.
pub const unreleased_label = "Unreleased";

/// `## [Unreleased]`.
pub const unreleased_heading = "## [" ++ unreleased_label ++ "]";

/// The group a commit no phase claims goes under, last in its kind.
pub const across_phases_heading = "#### Across phases";

/// `<!-- changelog: base <sha> -->`: where the history the file is kept from
/// starts, before the file has any release. After a release, the newest
/// `v<version>` tag is the lower bound instead (`lowerBound`).
pub const base_prefix = "<!-- changelog: base ";

/// Shortest sha prefix that counts as naming a commit.
pub const min_sha_len = 7;

/// How an entry names its commit: the first `short_sha_len` hex digits.
pub const short_sha_len = 7;

// ─── Kinds ───────────────────────────────────────────────────────────────────

/// Keep a Changelog's six kinds of change, in the order a section lists them.
pub const Kind = enum {
    added,
    changed,
    deprecated,
    removed,
    fixed,
    security,

    /// The `###` heading's text: `Added`, `Changed`, …
    pub fn title(self: Kind) []const u8 {
        return switch (self) {
            .added => "Added",
            .changed => "Changed",
            .deprecated => "Deprecated",
            .removed => "Removed",
            .fixed => "Fixed",
            .security => "Security",
        };
    }

    /// The kind a heading's text names, or null.
    pub fn fromTitle(text: []const u8) ?Kind {
        for (std.enums.values(Kind)) |kind| {
            if (std.mem.eql(u8, kind.title(), text)) return kind;
        }
        return null;
    }
};

// ─── Subjects ────────────────────────────────────────────────────────────────

/// A Conventional Commits subject, `type(scope)!: description`.
pub const Subject = struct {
    /// `feat`, `fix`, … (lower-case letters only).
    type_word: []const u8,
    /// What is inside the parentheses; "" without them.
    scope: []const u8,
    /// A `!` before the colon.
    breaking: bool,
    /// Everything after `: `, trimmed.
    description: []const u8,
};

/// Parse a subject line, or null when it is not a conventional one (a merge,
/// `ci + docs(roadmap): …`, prose).
pub fn parseSubject(subject: []const u8) ?Subject {
    var index: usize = 0;
    while (index < subject.len and std.ascii.isLower(subject[index])) index += 1;
    if (index == 0) return null;
    const type_word = subject[0..index];
    var scope: []const u8 = "";
    if (index < subject.len and subject[index] == '(') {
        const close = std.mem.indexOfScalarPos(u8, subject, index, ')') orelse return null;
        scope = subject[index + 1 .. close];
        index = close + 1;
    }
    var breaking = false;
    if (index < subject.len and subject[index] == '!') {
        breaking = true;
        index += 1;
    }
    if (!std.mem.startsWith(u8, subject[index..], ": ")) return null;
    const description = std.mem.trim(u8, subject[index + 2 ..], " \t");
    if (description.len == 0) return null;
    return .{ .type_word = type_word, .scope = scope, .breaking = breaking, .description = description };
}

/// The kind of change a subject is, or null for one the changelog leaves out.
pub fn kindOf(subject: Subject) ?Kind {
    const word = subject.type_word;
    if (std.mem.eql(u8, word, "feat")) return .added;
    if (std.mem.eql(u8, word, "fix")) return if (std.mem.eql(u8, subject.scope, "security")) .security else .fixed;
    if (std.mem.eql(u8, word, "security")) return .security;
    if (std.mem.eql(u8, word, "perf") or std.mem.eql(u8, word, "refactor")) return .changed;
    if (std.mem.eql(u8, word, "revert")) return .removed;
    if (std.mem.eql(u8, word, "deprecate")) return .deprecated;
    return null;
}

/// True when the subject has `!` or the body a `BREAKING CHANGE:` footer.
pub fn isBreaking(subject: Subject, body: []const u8) bool {
    if (subject.breaking) return true;
    var lines = std.mem.splitScalar(u8, body, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trimStart(u8, line, " ");
        if (std.mem.startsWith(u8, trimmed, "BREAKING CHANGE:") or std.mem.startsWith(u8, trimmed, "BREAKING-CHANGE:")) return true;
    }
    return false;
}

// ─── Commits ─────────────────────────────────────────────────────────────────

/// One commit as `git log` reports it.
pub const Commit = struct {
    /// The full hex sha.
    sha: []const u8,
    subject: []const u8,
    body: []const u8 = "",
    /// Paths the commit touched (`--name-only`).
    files: []const []const u8 = &.{},
};

/// Field and record separators `main.zig` asks `git log` for: `%x1e` opens a
/// record, `%x1f` separates the sha, the subject, the body and the file list.
pub const log_format = "--format=%x1e%H%x1f%s%x1f%b%x1f";

/// Parse `git log --name-only` output in `log_format`. Slices point into
/// `output`; the arrays are allocated with `arena`.
pub fn parseLog(arena: Allocator, output: []const u8) ![]Commit {
    var commits: std.ArrayList(Commit) = .empty;
    var records = std.mem.splitScalar(u8, output, 0x1e);
    _ = records.next(); // whatever precedes the first separator
    while (records.next()) |record| {
        var fields = std.mem.splitScalar(u8, record, 0x1f);
        const sha = std.mem.trim(u8, fields.next() orelse continue, " \r\n");
        const subject = std.mem.trim(u8, fields.next() orelse continue, " \r\n");
        const body = std.mem.trim(u8, fields.next() orelse "", " \r\n");
        const file_text = fields.next() orelse "";
        var files: std.ArrayList([]const u8) = .empty;
        var file_lines = std.mem.tokenizeAny(u8, file_text, "\r\n");
        while (file_lines.next()) |path| try files.append(arena, path);
        if (sha.len < min_sha_len) continue;
        try commits.append(arena, .{ .sha = sha, .subject = subject, .body = body, .files = files.items });
    }
    return commits.items;
}

// ─── Phases ────────────────────────────────────────────────

/// A roadmap phase: its number, its short title and every sha its section cites.
pub const Phase = struct {
    /// `7`, `7.5`, `19`.
    number: []const u8,
    /// `Direct manipulation` — the heading up to its first ` (` or ` — `.
    title: []const u8,
    /// Every sha-like word (7–40 hex digits, at least one of them a digit) in
    /// the section.
    cited: []const []const u8,
};

const em_dash = "\u{2014}";

/// Every `## Phase <n> — <title>` section of the roadmap, in order.
pub fn parsePhases(arena: Allocator, roadmap: []const u8) ![]Phase {
    var phases: std.ArrayList(Phase) = .empty;
    var cited: std.ArrayList([]const u8) = .empty;
    var current: ?Phase = null;
    var lines = std.mem.splitScalar(u8, roadmap, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        if (std.mem.startsWith(u8, line, "## ")) {
            if (current) |*phase| {
                phase.cited = try cited.toOwnedSlice(arena);
                try phases.append(arena, phase.*);
                current = null;
            }
            cited = .empty;
            current = parsePhaseHeading(line);
            continue;
        }
        if (current == null) continue;
        var words = ShaWords{ .text = line };
        while (words.next()) |word| try cited.append(arena, word);
    }
    if (current) |*phase| {
        phase.cited = try cited.toOwnedSlice(arena);
        try phases.append(arena, phase.*);
    }
    return phases.items;
}

fn parsePhaseHeading(line: []const u8) ?Phase {
    const prefix = "## Phase ";
    if (!std.mem.startsWith(u8, line, prefix)) return null;
    const rest = line[prefix.len..];
    const number_end = std.mem.indexOfScalar(u8, rest, ' ') orelse rest.len;
    const number = rest[0..number_end];
    if (number.len == 0 or !std.ascii.isDigit(number[0])) return null;
    var title = std.mem.trimStart(u8, rest[number_end..], " ");
    if (std.mem.startsWith(u8, title, em_dash)) title = std.mem.trimStart(u8, title[em_dash.len..], " ");
    for ([_][]const u8{ " (", " " ++ em_dash }) |stop| {
        if (std.mem.indexOf(u8, title, stop)) |at| title = title[0..at];
    }
    return .{ .number = number, .title = std.mem.trim(u8, title, " "), .cited = &.{} };
}

/// The `#### Phase 7 — Direct manipulation` heading a phase's entries go under.
pub fn phaseHeading(buffer: []u8, phase: Phase) []const u8 {
    return std.fmt.bufPrint(buffer, "#### Phase {s} " ++ em_dash ++ " {s}", .{ phase.number, phase.title }) catch buffer[0..0];
}

/// Words that look like a sha: 7–40 hex digits with at least one decimal
/// digit (so `defaced` is prose), not part of a longer word.
const ShaWords = struct {
    text: []const u8,
    index: usize = 0,

    fn next(self: *ShaWords) ?[]const u8 {
        while (self.index < self.text.len) {
            const start = self.index;
            if (!isWordByte(self.text[start])) {
                self.index += 1;
                continue;
            }
            var end = start;
            while (end < self.text.len and isWordByte(self.text[end])) end += 1;
            self.index = end;
            const word = self.text[start..end];
            if (looksLikeSha(word)) return word;
        }
        return null;
    }
};

fn isWordByte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_';
}

fn looksLikeSha(word: []const u8) bool {
    if (word.len < min_sha_len or word.len > 40) return false;
    var digits: usize = 0;
    for (word) |byte| {
        switch (byte) {
            '0'...'9' => digits += 1,
            'a'...'f' => {},
            else => return false,
        }
    }
    return digits > 0;
}

/// The phase a commit belongs to (an index into `phases`), or null. See the
/// file's header for the three rules and their order.
pub fn phaseOf(phases: []const Phase, commit: Commit) ?usize {
    if (mentionedPhase(phases, commit.subject)) |index| return index;
    for (phases, 0..) |phase, index| {
        for (phase.cited) |short| {
            if (std.mem.startsWith(u8, commit.sha, short)) return index;
        }
    }
    return gateFilesPhase(phases, commit.files);
}

/// "Phase 13", "phase10", "gate13", "gate 7", "gate_7" in a subject.
fn mentionedPhase(phases: []const Phase, subject: []const u8) ?usize {
    for ([_][]const u8{ "phase", "gate" }) |word| {
        var from: usize = 0;
        while (indexOfIgnoreCase(subject, word, from)) |at| {
            from = at + word.len;
            if (at > 0 and std.ascii.isAlphabetic(subject[at - 1])) continue;
            var cursor = at + word.len;
            if (cursor < subject.len and (subject[cursor] == ' ' or subject[cursor] == '_')) cursor += 1;
            const number = numberAt(subject, cursor);
            if (number.len == 0) continue;
            if (phaseNumbered(phases, number)) |index| return index;
        }
    }
    return null;
}

/// The phase a commit's gate test files name: `gate14_tests.zig`,
/// `gate_7_tests.zig`, `src/ops/gate14/fixture.zig`. The most-named wins.
fn gateFilesPhase(phases: []const Phase, files: []const []const u8) ?usize {
    var counts: [64]u32 = @splat(0);
    for (files) |path| {
        var from: usize = 0;
        while (std.mem.indexOfPos(u8, path, from, "gate")) |at| {
            from = at + 4;
            if (at > 0 and path[at - 1] != '/' and path[at - 1] != '_') continue;
            var cursor = at + 4;
            if (cursor < path.len and path[cursor] == '_') cursor += 1;
            const number = numberAt(path, cursor);
            if (number.len == 0) continue;
            const after = cursor + number.len;
            if (after < path.len and path[after] != '_' and path[after] != '/' and path[after] != '.') continue;
            const index = phaseNumbered(phases, number) orelse continue;
            if (index < counts.len) counts[index] += 1;
        }
    }
    var best: ?usize = null;
    for (counts, 0..) |count, index| {
        if (count == 0) continue;
        if (best == null or count >= counts[best.?]) best = index;
    }
    return best;
}

/// `7`, `7.5`, `13` at `start` (a trailing `.` that no digit follows is not
/// part of it).
fn numberAt(text: []const u8, start: usize) []const u8 {
    var end = start;
    while (end < text.len and std.ascii.isDigit(text[end])) end += 1;
    if (end == start) return text[start..start];
    if (end + 1 < text.len and text[end] == '.' and std.ascii.isDigit(text[end + 1])) {
        end += 1;
        while (end < text.len and std.ascii.isDigit(text[end])) end += 1;
    }
    return text[start..end];
}

fn phaseNumbered(phases: []const Phase, number: []const u8) ?usize {
    for (phases, 0..) |phase, index| {
        if (std.mem.eql(u8, phase.number, number)) return index;
    }
    return null;
}

fn indexOfIgnoreCase(haystack: []const u8, needle: []const u8, from: usize) ?usize {
    if (needle.len == 0 or haystack.len < needle.len) return null;
    var index = from;
    while (index + needle.len <= haystack.len) : (index += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[index .. index + needle.len], needle)) return index;
    }
    return null;
}

// ─── Entries ─────────────────────────────────────────────────────────────────

/// An entry to add: its kind, its phase (an index into the phases it was
/// placed with) and the whole `- …` line.
pub const Entry = struct {
    kind: Kind,
    phase: ?usize,
    line: []const u8,
    /// The commit it came from.
    sha: []const u8,
};

/// What `entriesFor` made of a range of commits.
pub const Planned = struct {
    entries: []Entry,
    /// Commits already named in the file.
    recorded: usize = 0,
    /// Conventional commits of a kind the changelog leaves out (docs, test, …).
    left_out: usize = 0,
    /// Subjects that are not conventional (merges were never asked for).
    unconventional: usize = 0,
};

/// The entries for every commit in `commits` that the file does not name yet,
/// oldest first (the order `git log --reverse` gives).
pub fn entriesFor(arena: Allocator, existing: []const u8, commits: []const Commit, phases: []const Phase) !Planned {
    const recorded = try recordedShas(arena, existing);
    var planned: Planned = .{ .entries = &.{} };
    var entries: std.ArrayList(Entry) = .empty;
    for (commits) |commit| {
        if (isRecorded(recorded, commit.sha)) {
            planned.recorded += 1;
            continue;
        }
        const subject = parseSubject(commit.subject) orelse {
            planned.unconventional += 1;
            continue;
        };
        const kind = kindOf(subject) orelse {
            planned.left_out += 1;
            continue;
        };
        try entries.append(arena, .{
            .kind = kind,
            .phase = phaseOf(phases, commit),
            .line = try entryLine(arena, commit, subject),
            .sha = commit.sha,
        });
    }
    planned.entries = entries.items;
    return planned;
}

/// `- **editor:** A snapped row shrinks with its content ([bd84528](…/commit/bd84528…))`.
pub fn entryLine(arena: Allocator, commit: Commit, subject: Subject) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    const writer = &out.writer;
    writer.writeAll("- ") catch return error.OutOfMemory;
    if (isBreaking(subject, commit.body)) writer.writeAll("**Breaking:** ") catch return error.OutOfMemory;
    if (subject.scope.len > 0) writer.print("**{s}:** ", .{subject.scope}) catch return error.OutOfMemory;
    const description = subject.description;
    if (capitalises(description)) {
        writer.writeByte(std.ascii.toUpper(description[0])) catch return error.OutOfMemory;
        writer.writeAll(description[1..]) catch return error.OutOfMemory;
    } else writer.writeAll(description) catch return error.OutOfMemory;
    const short = commit.sha[0..@min(short_sha_len, commit.sha.len)];
    writer.print(" ([{s}]({s}/commit/{s}))", .{ short, repo_url, commit.sha }) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

/// Whether an entry's first word takes a capital: a plain lower-case word
/// ("the", "a") does, an identifier ("keep_play_changes", "zigame.save",
/// "get_environment") never.
fn capitalises(description: []const u8) bool {
    const end = std.mem.indexOfAny(u8, description, " ,:;") orelse description.len;
    if (end == 0) return false;
    for (description[0..end]) |byte| {
        if (!std.ascii.isLower(byte)) return false;
    }
    return true;
}

/// Every sha-like word in the file, wherever it is.
pub fn recordedShas(arena: Allocator, text: []const u8) ![]const []const u8 {
    var found: std.ArrayList([]const u8) = .empty;
    var words = ShaWords{ .text = text };
    while (words.next()) |word| try found.append(arena, word);
    return found.items;
}

/// True when some recorded word is a prefix of `sha`.
pub fn isRecorded(recorded: []const []const u8, sha: []const u8) bool {
    for (recorded) |word| {
        if (std.mem.startsWith(u8, sha, word)) return true;
    }
    return false;
}

/// The sha in the file's `<!-- changelog: base <sha> -->` line, or null.
pub fn baseOf(text: []const u8) ?[]const u8 {
    const at = std.mem.indexOf(u8, text, base_prefix) orelse return null;
    const rest = text[at + base_prefix.len ..];
    const end = std.mem.indexOf(u8, rest, " -->") orelse return null;
    const sha = std.mem.trim(u8, rest[0..end], " ");
    if (!looksLikeSha(sha)) return null;
    return sha;
}

/// Where `update` and `check` start reading the history.
pub const LowerBound = union(enum) {
    /// The newest `v*` release tag reachable from HEAD: the commits after it.
    tag: []const u8,
    /// The file has released this version, but no `v*` tag is reachable
    /// here: the history before the public repository began (it starts at
    /// v1.0.0, one commit), or a clone without its tags. There is no history
    /// after the release to read, so nothing is added.
    untagged: []const u8,
    /// No release yet: the file's `<!-- changelog: base <sha> -->`.
    base: []const u8,
    /// Nothing says where to start.
    none,
};

/// The lower bound for a file, given the newest release tag reachable from
/// HEAD (`git describe --tags --abbrev=0 --match 'v[0-9]*'`, or null). A tag
/// wins; once the file has a release, a base it still carries is never read.
pub fn lowerBound(text: []const u8, newest_tag: ?[]const u8) LowerBound {
    if (newest_tag) |tag| return .{ .tag = tag };
    if (newestReleaseIn(text)) |version| return .{ .untagged = version };
    if (baseOf(text)) |sha| return .{ .base = sha };
    return .none;
}

/// The version of the file's newest `## [x.y.z] - …` release, or null.
pub fn newestReleaseIn(text: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const heading = parseVersionHeading(std.mem.trimEnd(u8, raw, "\r")) orelse continue;
        return heading.label;
    }
    return null;
}

// ─── The document ────────────────────────────────────────────────────────────

/// A changelog cut into lines, with the Unreleased section located.
const Document = struct {
    lines: []const []const u8,
    /// Index of the `## [Unreleased]` line.
    unreleased: usize,
    /// One past the Unreleased section's last line: the next `## ` heading,
    /// or the link definitions at the end of the file.
    unreleased_end: usize,
    /// Index of the first link definition at the end of the file (lines.len
    /// when there are none).
    references: usize,

    fn parse(arena: Allocator, text: []const u8) !Document {
        var lines: std.ArrayList([]const u8) = .empty;
        var split = std.mem.splitScalar(u8, text, '\n');
        while (split.next()) |line| try lines.append(arena, std.mem.trimEnd(u8, line, "\r"));
        // A file ending in a newline splits into one empty last line: drop it
        // so rendering adds exactly one back.
        if (lines.items.len > 0 and lines.items[lines.items.len - 1].len == 0) _ = lines.pop();
        const all = lines.items;

        var references = all.len;
        var index = all.len;
        while (index > 0) {
            const line = all[index - 1];
            if (line.len == 0) {
                index -= 1;
                continue;
            }
            if (!isReferenceDefinition(line)) break;
            index -= 1;
            references = index;
        }
        // Blank lines before the definitions belong to the section above.
        while (references < all.len and all[references].len == 0) references += 1;

        const unreleased = for (all, 0..) |line, at| {
            if (std.mem.eql(u8, line, unreleased_heading)) break at;
        } else return error.NoUnreleasedSection;
        var end = unreleased + 1;
        while (end < references and !std.mem.startsWith(u8, all[end], "## ")) end += 1;
        return .{ .lines = all, .unreleased = unreleased, .unreleased_end = end, .references = references };
    }
};

/// `[0.1.0]: https://…` at the start of a line.
fn isReferenceDefinition(line: []const u8) bool {
    if (line.len < 4 or line[0] != '[') return false;
    const close = std.mem.indexOf(u8, line, "]: ") orelse return false;
    return close > 1;
}

/// The Unreleased section as a tree of kinds and groups, so an entry can be
/// added where it belongs while every hand-written line stays as it was.
const Section = struct {
    /// Lines between `## [Unreleased]` and its first `###`.
    preamble: std.ArrayList([]const u8) = .empty,
    kinds: std.ArrayList(KindBlock) = .empty,

    const KindBlock = struct {
        kind: Kind,
        /// Lines between the `###` and its first `####`.
        intro: std.ArrayList([]const u8) = .empty,
        groups: std.ArrayList(Group) = .empty,
    };

    const Group = struct {
        heading: []const u8,
        lines: std.ArrayList([]const u8) = .empty,
    };

    fn parse(arena: Allocator, lines: []const []const u8) !Section {
        var section: Section = .{};
        for (lines) |line| {
            if (std.mem.startsWith(u8, line, "### ")) {
                const kind = Kind.fromTitle(std.mem.trim(u8, line[4..], " ")) orelse return error.UnknownKind;
                try section.kinds.append(arena, .{ .kind = kind });
                continue;
            }
            if (section.kinds.items.len == 0) {
                try section.preamble.append(arena, line);
                continue;
            }
            const block = &section.kinds.items[section.kinds.items.len - 1];
            if (std.mem.startsWith(u8, line, "#### ")) {
                try block.groups.append(arena, .{ .heading = line });
                continue;
            }
            if (block.groups.items.len == 0) {
                try block.intro.append(arena, line);
            } else {
                try block.groups.items[block.groups.items.len - 1].lines.append(arena, line);
            }
        }
        return section;
    }

    fn blockFor(self: *Section, arena: Allocator, kind: Kind) !*KindBlock {
        for (self.kinds.items) |*block| {
            if (block.kind == kind) return block;
        }
        // In Keep a Changelog's order: before the first kind that comes later.
        var at: usize = self.kinds.items.len;
        for (self.kinds.items, 0..) |block, index| {
            if (@backingInt(block.kind) > @backingInt(kind)) {
                at = index;
                break;
            }
        }
        try self.kinds.insert(arena, at, .{ .kind = kind });
        return &self.kinds.items[at];
    }

    fn render(self: *const Section, out: *std.Io.Writer) !void {
        try writeBlockLines(out, self.preamble.items);
        for (self.kinds.items) |*block| {
            try out.print("### {s}\n\n", .{block.kind.title()});
            try writeBlockLines(out, block.intro.items);
            for (block.groups.items) |*group| {
                try out.print("{s}\n\n", .{group.heading});
                try writeBlockLines(out, group.lines.items);
            }
        }
    }
};

/// Lines with the blank lines around them normalised: none before, one after
/// (and nothing at all for a block that is only blank).
fn writeBlockLines(out: *std.Io.Writer, lines: []const []const u8) !void {
    var first: usize = 0;
    while (first < lines.len and lines[first].len == 0) first += 1;
    var last = lines.len;
    while (last > first and lines[last - 1].len == 0) last -= 1;
    if (first == last) return;
    for (lines[first..last]) |line| try out.print("{s}\n", .{line});
    try out.writeByte('\n');
}

/// Where a phase's group goes in a kind: after the groups of earlier phases,
/// before later ones, and always before `#### Across phases`.
fn groupFor(block: *Section.KindBlock, arena: Allocator, phases: []const Phase, phase: ?usize) !*Section.Group {
    var buffer: [256]u8 = undefined;
    const heading = if (phase) |index| phaseHeading(&buffer, phases[index]) else across_phases_heading;
    for (block.groups.items) |*group| {
        if (std.mem.eql(u8, group.heading, heading)) return group;
    }
    const owned = try arena.dupe(u8, heading);
    var at: usize = block.groups.items.len;
    for (block.groups.items, 0..) |group, index| {
        const rank = groupRank(phases, group.heading);
        const new_rank = if (phase) |value| value else phases.len;
        if (rank > new_rank) {
            at = index;
            break;
        }
    }
    try block.groups.insert(arena, at, .{ .heading = owned });
    return &block.groups.items[at];
}

/// A group heading's place: its phase's index, `phases.len` for Across
/// phases, and after that for a heading a person wrote.
fn groupRank(phases: []const Phase, heading: []const u8) usize {
    if (std.mem.eql(u8, heading, across_phases_heading)) return phases.len;
    var buffer: [256]u8 = undefined;
    for (phases, 0..) |phase, index| {
        if (std.mem.eql(u8, phaseHeading(&buffer, phase), heading)) return index;
    }
    return phases.len + 1;
}

/// The changelog with `entries` added to its Unreleased section. Text outside
/// that section is returned byte for byte; inside it, only blank lines around
/// headings are normalised.
pub fn insert(arena: Allocator, text: []const u8, phases: []const Phase, entries: []const Entry) ![]u8 {
    const document = try Document.parse(arena, text);
    var section = try Section.parse(arena, document.lines[document.unreleased + 1 .. document.unreleased_end]);
    for (entries) |entry| {
        const block = try section.blockFor(arena, entry.kind);
        const group = try groupFor(block, arena, phases, entry.phase);
        // Onto the end of the group's list, never after a trailing blank.
        while (group.lines.items.len > 0 and group.lines.items[group.lines.items.len - 1].len == 0) _ = group.lines.pop();
        try group.lines.append(arena, entry.line);
    }

    var out: std.Io.Writer.Allocating = .init(arena);
    const writer = &out.writer;
    for (document.lines[0 .. document.unreleased + 1]) |line| writer.print("{s}\n", .{line}) catch return error.OutOfMemory;
    writer.writeByte('\n') catch return error.OutOfMemory;
    section.render(writer) catch return error.OutOfMemory;
    for (document.lines[document.unreleased_end..]) |line| writer.print("{s}\n", .{line}) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

// ─── Releasing ───────────────────────────────────────────────────────────────

pub const ReleaseError = error{
    /// The version is not `MAJOR.MINOR.PATCH[-pre]` (or carries `+build`).
    InvalidVersion,
    /// It is not newer than the newest release the file already has.
    NotNewer,
    /// The Unreleased section has no entry: there is nothing to release.
    NothingToRelease,
    /// The date is not `YYYY-MM-DD`.
    InvalidDate,
    NoUnreleasedSection,
    OutOfMemory,
};

/// The changelog with the Unreleased section's content moved under
/// `## [<version>] - <date>`, an empty Unreleased above it, and the link
/// definitions pointed at the new tag (`v<version>`).
pub fn release(arena: Allocator, text: []const u8, version: []const u8, date: []const u8) ReleaseError![]u8 {
    const parsed = std.SemanticVersion.parse(version) catch return error.InvalidVersion;
    if (parsed.build != null) return error.InvalidVersion;
    if (!isIsoDate(date)) return error.InvalidDate;
    const document = Document.parse(arena, text) catch |err| switch (err) {
        error.NoUnreleasedSection => return error.NoUnreleasedSection,
        error.OutOfMemory => return error.OutOfMemory,
    };
    const lines = document.lines;
    const previous = newestRelease(lines);
    if (previous) |label| {
        const older = std.SemanticVersion.parse(label) catch return error.InvalidVersion;
        if (std.SemanticVersion.order(parsed, older) != .gt) return error.NotNewer;
    }
    const body = lines[document.unreleased + 1 .. document.unreleased_end];
    var entries: usize = 0;
    for (body) |line| {
        if (std.mem.startsWith(u8, line, "- ")) entries += 1;
    }
    if (entries == 0) return error.NothingToRelease;

    var out: std.Io.Writer.Allocating = .init(arena);
    const writer = &out.writer;
    releaseInto(writer, lines, document, body, version, date, previous) catch return error.OutOfMemory;
    return out.toOwnedSlice() catch return error.OutOfMemory;
}

fn releaseInto(
    writer: *std.Io.Writer,
    lines: []const []const u8,
    document: Document,
    body: []const []const u8,
    version: []const u8,
    date: []const u8,
    previous: ?[]const u8,
) !void {
    for (lines[0 .. document.unreleased + 1]) |line| try writer.print("{s}\n", .{line});
    try writer.print("\n## [{s}] - {s}\n\n", .{ version, date });
    try writeBlockLines(writer, body);
    for (lines[document.unreleased_end..document.references]) |line| try writer.print("{s}\n", .{line});

    // The link definitions: Unreleased compares the new tag with HEAD, and the
    // new version gets its own line right below it.
    var wrote_unreleased = false;
    for (lines[document.references..]) |line| {
        if (std.mem.startsWith(u8, line, "[" ++ unreleased_label ++ "]: ")) {
            try writeReferences(writer, version, previous);
            wrote_unreleased = true;
            continue;
        }
        try writer.print("{s}\n", .{line});
    }
    if (!wrote_unreleased) {
        if (document.references == lines.len and lines.len > 0 and lines[lines.len - 1].len != 0) try writer.writeByte('\n');
        try writeReferences(writer, version, previous);
    }
}

fn writeReferences(writer: *std.Io.Writer, version: []const u8, previous: ?[]const u8) !void {
    try writer.print("[{s}]: {s}/compare/v{s}...HEAD\n", .{ unreleased_label, repo_url, version });
    if (previous) |older| {
        try writer.print("[{s}]: {s}/compare/v{s}...v{s}\n", .{ version, repo_url, older, version });
    } else {
        try writer.print("[{s}]: {s}/releases/tag/v{s}\n", .{ version, repo_url, version });
    }
}

/// The label of the first `## [x.y.z] - …` heading (the newest release), or null.
fn newestRelease(lines: []const []const u8) ?[]const u8 {
    for (lines) |line| {
        const heading = parseVersionHeading(line) orelse continue;
        return heading.label;
    }
    return null;
}

const VersionHeading = struct {
    label: []const u8,
    date: []const u8,
};

/// `## [0.1.0] - 2026-10-01` (optionally ` [YANKED]`), or null.
fn parseVersionHeading(line: []const u8) ?VersionHeading {
    if (!std.mem.startsWith(u8, line, "## [")) return null;
    const close = std.mem.indexOfScalar(u8, line, ']') orelse return null;
    const label = line[4..close];
    if (std.mem.eql(u8, label, unreleased_label)) return null;
    var rest = line[close + 1 ..];
    if (!std.mem.startsWith(u8, rest, " - ")) return null;
    rest = rest[3..];
    const yanked = " [YANKED]";
    if (std.mem.endsWith(u8, rest, yanked)) rest = rest[0 .. rest.len - yanked.len];
    return .{ .label = label, .date = rest };
}

fn isIsoDate(text: []const u8) bool {
    if (text.len != 10 or text[4] != '-' or text[7] != '-') return false;
    for (text, 0..) |byte, index| {
        if (index == 4 or index == 7) continue;
        if (!std.ascii.isDigit(byte)) return false;
    }
    const month = std.fmt.parseInt(u8, text[5..7], 10) catch return false;
    const day = std.fmt.parseInt(u8, text[8..10], 10) catch return false;
    return month >= 1 and month <= 12 and day >= 1 and day <= 31;
}

/// `YYYY-MM-DD` for a Unix time (UTC).
pub fn isoDate(buffer: *[10]u8, epoch_seconds: u64) []const u8 {
    const seconds = std.time.epoch.EpochSeconds{ .secs = epoch_seconds };
    const year_day = seconds.getEpochDay().calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    return std.fmt.bufPrint(buffer, "{d:0>4}-{d:0>2}-{d:0>2}", .{ year_day.year, month_day.month.numeric(), @as(u32, month_day.day_index) + 1 }) catch buffer[0..0];
}

/// The version `src/version.zig` names (`pub const engine = "0.1.0";`), or null.
pub fn engineVersionFromSource(source: []const u8) ?[]const u8 {
    const marker = "pub const engine = \"";
    const at = std.mem.indexOf(u8, source, marker) orelse return null;
    const rest = source[at + marker.len ..];
    const end = std.mem.indexOfScalar(u8, rest, '"') orelse return null;
    return rest[0..end];
}

// ─── Checking ────────────────────────────────────────────────────────────────

/// One thing wrong with the file, and the (1-based) line it is on.
pub const Problem = struct {
    line: usize,
    message: []const u8,
};

/// What `validate` found.
pub const Report = struct {
    problems: []const Problem,
    /// Released versions (`## [x.y.z] - date`).
    releases: usize,
    /// `- ` entries in the Unreleased section.
    unreleased_entries: usize,
    /// `- ` entries in every release together.
    released_entries: usize,
};

/// Check the file is Keep a Changelog in the shape this repository keeps it:
/// the title; one `## [Unreleased]`, first; every other `##` a release with a
/// semantic version and an ISO date, newest first (a fix of an older line may
/// carry a later date than the newer line above it); `###` only the six kinds,
/// each once per section; `####` only under a kind; entries only under a
/// kind; a link definition for every section heading.
pub fn validate(arena: Allocator, text: []const u8) !Report {
    var problems: std.ArrayList(Problem) = .empty;
    var labels: std.ArrayList([]const u8) = .empty;
    var definitions: std.ArrayList([]const u8) = .empty;

    var report: Report = .{ .problems = &.{}, .releases = 0, .unreleased_entries = 0, .released_entries = 0 };
    var line_number: usize = 0;
    var saw_title = false;
    var in_section = false; // under some `##`
    var section_is_unreleased = false;
    var unreleased_count: usize = 0;
    var kinds_seen: std.EnumSet(Kind) = .empty;
    var current_kind: ?Kind = null;
    var last_version: ?std.SemanticVersion = null;
    var last_date: []const u8 = "";
    var earliest_date: []const u8 = "";
    var in_fence = false;

    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw_line| {
        line_number += 1;
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        if (std.mem.startsWith(u8, std.mem.trimStart(u8, line, " "), "```")) {
            in_fence = !in_fence;
            continue;
        }
        if (in_fence) continue;
        if (!saw_title) {
            if (line.len == 0) continue;
            if (!std.mem.eql(u8, line, title_line)) try problems.append(arena, .{ .line = line_number, .message = "the file must open with \"# Changelog\"" });
            saw_title = true;
            continue;
        }
        if (isReferenceDefinition(line)) {
            const close = std.mem.indexOf(u8, line, "]: ").?;
            try definitions.append(arena, line[1..close]);
            if (!std.mem.startsWith(u8, line[close + 3 ..], "https://")) try problems.append(arena, .{ .line = line_number, .message = "a link definition must point at an https:// URL" });
            continue;
        }
        if (std.mem.startsWith(u8, line, "## ")) {
            in_section = true;
            current_kind = null;
            kinds_seen = .empty;
            if (std.mem.eql(u8, line, unreleased_heading)) {
                unreleased_count += 1;
                section_is_unreleased = true;
                if (unreleased_count > 1) try problems.append(arena, .{ .line = line_number, .message = "there is more than one ## [Unreleased]" });
                if (report.releases > 0) try problems.append(arena, .{ .line = line_number, .message = "## [Unreleased] must come before every release" });
                try labels.append(arena, unreleased_label);
                continue;
            }
            section_is_unreleased = false;
            const heading = parseVersionHeading(line) orelse {
                try problems.append(arena, .{ .line = line_number, .message = "a ## heading must be ## [Unreleased] or ## [x.y.z] - YYYY-MM-DD" });
                continue;
            };
            try labels.append(arena, heading.label);
            report.releases += 1;
            if (unreleased_count == 0) try problems.append(arena, .{ .line = line_number, .message = "## [Unreleased] must come first" });
            const version = std.SemanticVersion.parse(heading.label) catch {
                try problems.append(arena, .{ .line = line_number, .message = "a release's label is not a semantic version" });
                continue;
            };
            if (!isIsoDate(heading.date)) try problems.append(arena, .{ .line = line_number, .message = "a release's date is not YYYY-MM-DD" });
            if (last_version) |newer| {
                if (std.SemanticVersion.order(version, newer) != .lt) try problems.append(arena, .{ .line = line_number, .message = "releases must be listed newest first" });
                const same_line = version.major == newer.major and version.minor == newer.minor;
                const latest_allowed: ?[]const u8 = if (version.patch == 0)
                    earliest_date // a line begins before every fix of it and before the next line
                else if (same_line)
                    last_date
                else
                    null; // 1.0.1 may come out while 1.1.0 has candidates already
                if (latest_allowed) |limit| if (std.mem.order(u8, heading.date, limit) == .gt) {
                    try problems.append(arena, .{ .line = line_number, .message = "a release is dated after the one above it" });
                };
            }
            if (last_version == null or std.mem.order(u8, heading.date, earliest_date) == .lt) earliest_date = heading.date;
            last_version = version;
            last_date = heading.date;
            continue;
        }
        if (std.mem.startsWith(u8, line, "### ")) {
            if (!in_section) {
                try problems.append(arena, .{ .line = line_number, .message = "a ### heading outside any ## section" });
                continue;
            }
            const kind = Kind.fromTitle(std.mem.trim(u8, line[4..], " ")) orelse {
                try problems.append(arena, .{ .line = line_number, .message = "a ### heading must be Added, Changed, Deprecated, Removed, Fixed or Security" });
                current_kind = null;
                continue;
            };
            if (kinds_seen.contains(kind)) try problems.append(arena, .{ .line = line_number, .message = "a kind of change appears twice in one section" });
            kinds_seen.insert(kind);
            current_kind = kind;
            continue;
        }
        if (std.mem.startsWith(u8, line, "#### ")) {
            if (current_kind == null) try problems.append(arena, .{ .line = line_number, .message = "a #### group must sit under a ### kind" });
            continue;
        }
        if (std.mem.startsWith(u8, line, "- ")) {
            if (!in_section or current_kind == null) {
                try problems.append(arena, .{ .line = line_number, .message = "an entry must sit under a ### kind of change" });
                continue;
            }
            if (section_is_unreleased) report.unreleased_entries += 1 else report.released_entries += 1;
            continue;
        }
    }
    if (!saw_title) try problems.append(arena, .{ .line = 1, .message = "the file is empty" });
    if (unreleased_count == 0) try problems.append(arena, .{ .line = line_number, .message = "there is no ## [Unreleased] section" });
    if (in_fence) try problems.append(arena, .{ .line = line_number, .message = "a code fence is never closed" });
    for (labels.items) |label| {
        const defined = for (definitions.items) |name| {
            if (std.mem.eql(u8, name, label)) break true;
        } else false;
        if (!defined) {
            const message = try std.fmt.allocPrint(arena, "no link definition for [{s}] at the end of the file", .{label});
            try problems.append(arena, .{ .line = line_number, .message = message });
        }
    }
    report.problems = problems.items;
    return report;
}
