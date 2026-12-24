//! **The person's edit trail** (docs/HISTORY.md → "The edit trail").
//!
//! Every edit the person makes in one copy of the project — the gizmo, a
//! drawer field, the tree, a sheet, an undo, a file saved in another editor —
//! is one `Entry` here: what changed (entity, component, field, old → new; or a
//! file and how), when, and by whom. The agent's own calls are never entries:
//! the editor's edit paths are the only writers of `recordPerson`, and a file
//! the watcher sees changing while the agent was acting (one of its zigame
//! calls, or one of its own CLI tools) is the agent's (`agentBegin` /
//! `agentEnd`, `isAgentActing`). A tool that writes only the file it names
//! covers that file alone (`agentBeginFile`), and a change waits until the
//! slack has passed before it is judged (`noteFile`, `settle`), so a window
//! the editor opens a little after the file landed still covers it.
//!
//! **One trail per copy.** It lives on `ops.Session`, so the main copy's editor
//! and a lane's worker each keep their own with this same code,
//! and the agent working in that copy is the one told. **Telling it**: the next
//! MCP answer the agent gets carries `takeNote`'s short summary as one more
//! text block (`mcp/tools.call`), and `edit_trail {since}` reads the whole.
//!
//! **Bounded, and outside the game.** `capacity` entries in memory, mirrored to
//! `.zigame/edit-trail.jsonl` (git-ignored, never packaged, not watched);
//! older entries are dropped and counted in `compacted`. Repeats of one edit
//! coalesce — a slider dragged for a second is one entry with the first old
//! value and the last new one.
//!
//! **Threads.** The owner thread records; the MCP server's connections take
//! notes and open and close the agent's windows. Every method locks.
const std = @import("std");
const samePath = @import("../project/watcher.zig").samePath;

const Allocator = std.mem.Allocator;

/// Who made an entry.
pub const By = enum {
    /// An edit in the editor: the gizmo, the drawer, the tree, a sheet, a `/`
    /// command, the console, an undo.
    person,
    /// A file that changed on disk while neither zigame's tools nor the agent's
    /// own tools were writing — the person's other editor, as a rule.
    disk,
};

/// What an entry is about.
pub const Kind = enum {
    /// The scene or the project's settings, changed in the editor.
    scene,
    /// The history moved: an undo, a redo, a rollback.
    history,
    /// A project file changed on disk.
    file,
};

/// How a file changed (the watcher's `Kind`, spelled for the agent).
pub const Change = enum { created, modified, deleted };

/// Bytes kept of a string, cut on a character boundary.
fn Text(comptime size: usize) type {
    return struct {
        bytes: [size]u8 = undefined,
        len: u16 = 0,

        const Self = @This();

        pub fn set(self: *Self, text: []const u8) void {
            const kept = cut(text, size);
            @memcpy(self.bytes[0..kept.len], kept);
            self.len = @intCast(kept.len);
        }

        pub fn get(self: *const Self) []const u8 {
            return self.bytes[0..self.len];
        }
    };
}

/// The longest project-relative path kept whole: an entry cuts a longer one,
/// and a window of the agent's that names one covers every file instead.
const path_bytes: usize = 160;
const Path = Text(path_bytes);

/// `text` cut to at most `limit` bytes, never inside a UTF-8 sequence.
fn cut(text: []const u8, limit: usize) []const u8 {
    if (text.len <= limit) return text;
    var end = limit;
    while (end > 0 and (text[end] & 0xC0) == 0x80) end -= 1;
    return text[0..end];
}

/// One edit on the trail.
pub const Entry = struct {
    /// Increases by one per entry, never reused in a copy's trail.
    seq: u64 = 0,
    /// Wall-clock milliseconds since 1970 of the last edit folded into it.
    at_ms: i64 = 0,
    by: By = .person,
    kind: Kind = .scene,
    /// Made while the game was playing (the Keep card offers it back).
    playing: bool = false,
    /// Repeats of one edit share a key and fold into one entry; 0 never folds.
    key: u64 = 0,
    /// A field write waiting for the caption the editor writes for it at the
    /// end of the frame (`recordPerson` with only a caption joins it).
    awaiting_caption: bool = false,
    entity: ?u32 = null,
    /// The editor's own words for it ("Moved Crate by (1.50, 0.00, 0.00)").
    caption: Text(96) = .{},
    /// The entity's name when the edit was made.
    name: Text(48) = .{},
    component: Text(40) = .{},
    field: Text(40) = .{},
    /// The field's value before the first edit folded in, and after the last
    /// (JSON, or a vector written `(x, y, z)`).
    old: Text(80) = .{},
    new: Text(80) = .{},
    /// A file's project-relative path, and how it changed.
    path: Path = .{},
    change: Change = .modified,
    /// The history holds the file as this left it (`noteCheckpoint`, `noteKept`).
    in_checkpoint: bool = false,
};

/// A person's edit, as the editor reports it. Every field but one is optional:
/// a caption alone, or a field write with its old and new values.
pub const PersonEdit = struct {
    caption: []const u8 = "",
    key: u64 = 0,
    kind: Kind = .scene,
    entity: ?u32 = null,
    name: []const u8 = "",
    component: []const u8 = "",
    field: []const u8 = "",
    old: []const u8 = "",
    new: []const u8 = "",
    playing: bool = false,
};

pub const EditTrail = struct {
    /// Entries kept in memory and in the file.
    pub const capacity: usize = 200;
    /// Where a copy keeps its trail, project-relative.
    pub const file_name = ".zigame/edit-trail.jsonl";
    /// The longest file read back (a stranger's file is checked, rule 6).
    pub const max_file_bytes: usize = 1 << 20;
    /// The most characters a note may take: it rides on top of an answer
    /// that is itself held to `answer_budget.ceiling`.
    pub const note_max: usize = 900;
    /// The words every note starts with, which a test (or a reader of a
    /// transcript) finds it by.
    pub const marker = "zigame edit trail:";
    /// Entries a note names before it says how many more there are.
    pub const note_entries: usize = 6;
    /// Milliseconds around the agent's windows still taken as the agent's:
    /// an event reaches the editor a frame or two after the CLI printed it.
    pub const window_slack_ms: i64 = 500;
    /// Milliseconds between two writes of the file while edits keep coming.
    pub const save_every_ms: i64 = 1_000;

    mutex: std.atomic.Mutex = .unlocked,
    /// Oldest first; `ring[(head + i) % capacity]`.
    ring: [capacity]Entry = undefined,
    head: usize = 0,
    len: usize = 0,
    next_seq: u64 = 1,
    /// Every entry up to this seq has been told to the copy's agent.
    told: u64 = 0,
    /// Entries dropped from the front since the trail began.
    compacted: u64 = 0,
    /// Something changed since the file was last written.
    dirty: bool = false,
    last_saved_ms: i64 = 0,

    /// The agent's windows: calls and tools still running, and the last
    /// few that ended.
    open: [max_open]OpenWindow = undefined,
    open_len: usize = 0,
    closed: [max_closed]Window = undefined,
    closed_head: usize = 0,
    closed_len: usize = 0,
    next_window: u64 = 1,

    /// The watcher's changes not judged yet, oldest first (`noteFile`).
    waiting: [max_waiting]Waiting = undefined,
    waiting_len: usize = 0,

    const max_open: usize = 32;
    const max_closed: usize = 64;
    const max_waiting: usize = 64;
    /// A window's `file` is the one file it covers; empty, every file.
    const OpenWindow = struct { key: u64, start_ms: i64, file: Path };
    const Window = struct { start_ms: i64, end_ms: i64, file: Path };
    /// `whole`: the path was short enough to keep (a cut one is matched by
    /// time alone, as before windows named files).
    const Waiting = struct { at_ms: i64, path: Path, whole: bool, change: Change };

    /// A spin lock, not an `Io` one: the owner thread and the MCP server's
    /// connections run on different `Io`s, and every hold is a few
    /// microseconds (no file or socket is touched under it).
    fn lock(self: *EditTrail) void {
        while (!self.mutex.tryLock()) std.atomic.spinLoopHint();
    }

    fn unlock(self: *EditTrail) void {
        self.mutex.unlock();
    }

    /// The `index`-th kept entry, oldest first (`index < len`).
    pub fn at(self: *EditTrail, index: usize) *Entry {
        return &self.ring[(self.head + index) % capacity];
    }

    /// The newest entry, or null.
    pub fn newest(self: *EditTrail) ?*Entry {
        if (self.len == 0) return null;
        return self.at(self.len - 1);
    }

    /// A fresh entry numbered `seq` at the back, the oldest dropped when full.
    fn push(self: *EditTrail, seq: u64) *Entry {
        if (self.len == capacity) {
            self.head = (self.head + 1) % capacity;
            self.len -= 1;
            self.compacted += 1;
        }
        const entry = self.at(self.len);
        self.len += 1;
        entry.* = .{ .seq = seq };
        return entry;
    }

    /// The next entry's number.
    fn takeSeq(self: *EditTrail) u64 {
        const seq = self.next_seq;
        self.next_seq += 1;
        return seq;
    }

    /// **One edit the person made** (owner thread). A field write leaves its
    /// entry waiting for the caption; the caption that follows joins it.
    /// Repeats of one edit (the same non-zero `key`) the agent has not been
    /// told about yet fold into one entry: the first old value, the last new.
    pub fn recordPerson(self: *EditTrail, at_ms: i64, edit: PersonEdit) void {
        self.lock();
        defer self.unlock();
        self.dirty = true;
        const value_write = edit.new.len > 0 or edit.component.len > 0;
        if (self.newest()) |last| fold: {
            if (last.seq <= self.told or last.by != .person) break :fold;
            if (value_write) {
                if (edit.key == 0 or last.key != edit.key or last.entity != edit.entity) break :fold;
                last.new.set(edit.new);
                last.at_ms = at_ms;
                last.awaiting_caption = true;
                return;
            }
            const joins = last.awaiting_caption and last.key == edit.key;
            const repeats = edit.key != 0 and last.key == edit.key;
            if (!joins and !repeats) break :fold;
            if (edit.caption.len > 0) last.caption.set(edit.caption);
            last.awaiting_caption = false;
            last.at_ms = at_ms;
            return;
        }
        const entry = self.push(self.takeSeq());
        entry.at_ms = at_ms;
        entry.by = .person;
        entry.kind = edit.kind;
        entry.playing = edit.playing;
        entry.key = edit.key;
        entry.entity = edit.entity;
        entry.awaiting_caption = value_write and edit.caption.len == 0;
        entry.caption.set(edit.caption);
        entry.name.set(edit.name);
        entry.component.set(edit.component);
        entry.field.set(edit.field);
        entry.old.set(edit.old);
        entry.new.set(edit.new);
    }

    /// **A file the watcher saw change** (owner thread), at `at_ms` (its
    /// modification time; the time it was seen for a deletion), waiting to be
    /// judged until `window_slack_ms` after `at_ms` (`settle`): the editor
    /// opens a window of the CLI's own tools when it reads the tool's line,
    /// which can come in the same frame as the file it wrote, or just after.
    /// A full queue judges its oldest now.
    pub fn noteFile(self: *EditTrail, at_ms: i64, path: []const u8, change: Change) void {
        self.lock();
        defer self.unlock();
        if (self.waiting_len == max_waiting) {
            const oldest = self.waiting[0];
            self.dropWaiting(0);
            _ = self.recordFileLocked(oldest.at_ms, if (oldest.whole) oldest.path.get() else null, oldest.path.get(), oldest.change);
        }
        const waiting = &self.waiting[self.waiting_len];
        waiting.* = .{ .at_ms = at_ms, .path = .{}, .whole = path.len <= path_bytes, .change = change };
        waiting.path.set(path);
        self.waiting_len += 1;
    }

    /// **Judge the waiting changes written `window_slack_ms` or more before
    /// `now_ms`**, oldest first: by then every window that covers one has
    /// opened. `Session.pump` calls it as a frame begins, before the watcher's
    /// new changes, so a change waits at least for the agent's lines of the
    /// frame it was seen in. `maxInt(i64)` judges them all (closing).
    pub fn settle(self: *EditTrail, now_ms: i64) void {
        self.lock();
        defer self.unlock();
        var index: usize = 0;
        while (index < self.waiting_len) {
            const waiting = self.waiting[index];
            if (waiting.at_ms +| window_slack_ms > now_ms) {
                index += 1;
                continue;
            }
            self.dropWaiting(index);
            _ = self.recordFileLocked(waiting.at_ms, if (waiting.whole) waiting.path.get() else null, waiting.path.get(), waiting.change);
        }
    }

    /// How many of the watcher's changes wait to be judged.
    pub fn waitingCount(self: *EditTrail) usize {
        self.lock();
        defer self.unlock();
        return self.waiting_len;
    }

    fn dropWaiting(self: *EditTrail, index: usize) void {
        std.mem.copyForwards(Waiting, self.waiting[index .. self.waiting_len - 1], self.waiting[index + 1 .. self.waiting_len]);
        self.waiting_len -= 1;
    }

    /// **A file judged now** (owner thread): on the trail unless one of the
    /// agent's windows covers it (`at_ms` inside it, give or take the slack,
    /// and the file one it names, if it names one). Answers whether it was
    /// recorded. The watcher's changes go through `noteFile`.
    pub fn recordFile(self: *EditTrail, at_ms: i64, path: []const u8, change: Change) bool {
        self.lock();
        defer self.unlock();
        return self.recordFileLocked(at_ms, if (path.len <= path_bytes) path else null, path, change);
    }

    /// `named`: the path a window naming one file is matched with; null when
    /// it was too long to keep, so any window covering `at_ms` takes it.
    fn recordFileLocked(self: *EditTrail, at_ms: i64, named: ?[]const u8, path: []const u8, change: Change) bool {
        if (self.actingLocked(at_ms, named)) return false;
        self.dirty = true;
        if (self.newest()) |last| {
            if (last.seq > self.told and last.kind == .file and std.mem.eql(u8, last.path.get(), cut(path, last.path.bytes.len))) {
                // A file created and then saved again is still "created".
                if (!(last.change == .created and change == .modified)) last.change = change;
                last.at_ms = at_ms;
                last.in_checkpoint = false;
                return true;
            }
        }
        const entry = self.push(self.takeSeq());
        entry.at_ms = at_ms;
        entry.by = .disk;
        entry.kind = .file;
        entry.path.set(path);
        entry.change = change;
        return true;
    }

    /// Every file is in a checkpoint now, as it stands.
    pub fn noteCheckpoint(self: *EditTrail) void {
        self.lock();
        defer self.unlock();
        for (0..self.len) |index| self.at(index).in_checkpoint = true;
    }

    /// The history has `path` as it stands, by itself (`checkpoint_ops.keepFiles`).
    /// Who changes it after this has not changed what is kept.
    pub fn noteKept(self: *EditTrail, path: []const u8) void {
        self.lock();
        defer self.unlock();
        for (0..self.len) |index| {
            const entry = self.at(index);
            if (entry.kind == .file and samePath(entry.path.get(), cut(path, path_bytes))) entry.in_checkpoint = true;
        }
    }

    /// **Whether somebody else than the agent wrote `path` since the history has
    /// it**, as far as this copy saw: to take it away is to take the person's
    /// work, so Undo gives it back (`remove_file`). Always false where
    /// no window is open for the call that asks: such a host (`zigame mcp`) does
    /// not see the agent's own tools, so an entry may be the agent's file.
    pub fn othersWrote(self: *EditTrail, now_ms: i64, path: []const u8) bool {
        self.lock();
        defer self.unlock();
        if (!self.actingLocked(now_ms, path)) return false;
        var index = self.len;
        while (index > 0) {
            index -= 1;
            const entry = self.at(index);
            if (entry.kind != .file or !samePath(entry.path.get(), cut(path, path_bytes))) continue;
            return !entry.in_checkpoint and entry.change != .deleted;
        }
        return false;
    }

    // ─── The agent's windows ───────────────────────────────────────────────

    /// The agent started acting at `now_ms` — one of its zigame calls, or one
    /// of its CLI's own tools. `key` names it for `agentEnd`; 0 picks one.
    /// Answers the key.
    pub fn agentBegin(self: *EditTrail, key: u64, now_ms: i64) u64 {
        self.lock();
        defer self.unlock();
        return self.openLocked(key, now_ms, "");
    }

    /// The agent started one of its CLI's tools that writes only the file
    /// `path` names (project-relative): its window covers that file alone, so
    /// the person's save of another one meanwhile is still the person's. It
    /// also takes a change to that file that waits to be judged, whenever it
    /// was written: the CLI prints the call before it writes, but the editor
    /// may read the line after the watcher saw the file. A path too long to
    /// keep, or none, covers every file (`agentBegin`).
    pub fn agentBeginFile(self: *EditTrail, key: u64, now_ms: i64, path: []const u8) u64 {
        self.lock();
        defer self.unlock();
        if (path.len == 0 or path.len > path_bytes) return self.openLocked(key, now_ms, "");
        var index: usize = 0;
        while (index < self.waiting_len) {
            const waiting = &self.waiting[index];
            if (waiting.whole and samePath(waiting.path.get(), path)) self.dropWaiting(index) else index += 1;
        }
        return self.openLocked(key, now_ms, path);
    }

    fn openLocked(self: *EditTrail, key: u64, now_ms: i64, file: []const u8) u64 {
        const chosen = if (key != 0) key else blk: {
            self.next_window += 1;
            break :blk self.next_window | (1 << 63);
        };
        if (self.open_len == max_open) {
            // Too many at once (a CLI that never reported its results):
            // the oldest is taken as ended now.
            self.closeLocked(0, now_ms);
        }
        const window = &self.open[self.open_len];
        window.* = .{ .key = chosen, .start_ms = now_ms, .file = .{} };
        window.file.set(file);
        self.open_len += 1;
        return chosen;
    }

    /// The agent's act named `key` ended at `now_ms`; an unknown key is ignored.
    pub fn agentEnd(self: *EditTrail, key: u64, now_ms: i64) void {
        self.lock();
        defer self.unlock();
        for (self.open[0..self.open_len], 0..) |window, index| {
            if (window.key == key) return self.closeLocked(index, now_ms);
        }
    }

    /// Every act still open ended at `now_ms` (the turn ended).
    pub fn agentEndAll(self: *EditTrail, now_ms: i64) void {
        self.lock();
        defer self.unlock();
        while (self.open_len > 0) self.closeLocked(self.open_len - 1, now_ms);
    }

    fn closeLocked(self: *EditTrail, index: usize, now_ms: i64) void {
        const window = self.open[index];
        std.mem.copyForwards(OpenWindow, self.open[index .. self.open_len - 1], self.open[index + 1 .. self.open_len]);
        self.open_len -= 1;
        const slot = (self.closed_head + self.closed_len) % max_closed;
        self.closed[slot] = .{ .start_ms = window.start_ms, .end_ms = now_ms, .file = window.file };
        if (self.closed_len == max_closed) {
            self.closed_head = (self.closed_head + 1) % max_closed;
        } else self.closed_len += 1;
    }

    /// Whether the agent was acting at `at_ms`, give or take `window_slack_ms`,
    /// on any file.
    pub fn isAgentActing(self: *EditTrail, at_ms: i64) bool {
        self.lock();
        defer self.unlock();
        return self.actingLocked(at_ms, null);
    }

    /// Whether a window covers a change at `at_ms` to `path`; a window naming
    /// one file covers only that one, and a null `path` any.
    fn actingLocked(self: *EditTrail, at_ms: i64, path: ?[]const u8) bool {
        for (self.open[0..self.open_len]) |*window| {
            if (at_ms >= window.start_ms - window_slack_ms and covers(&window.file, path)) return true;
        }
        for (0..self.closed_len) |index| {
            const window = &self.closed[(self.closed_head + index) % max_closed];
            if (at_ms >= window.start_ms - window_slack_ms and at_ms <= window.end_ms + window_slack_ms and covers(&window.file, path)) return true;
        }
        return false;
    }

    fn covers(file: *const Path, path: ?[]const u8) bool {
        const named = path orelse return true;
        return file.len == 0 or samePath(file.get(), named);
    }

    // ─── Telling the agent ─────────────────────────────────────────────────

    /// **The note for the agent's next answer** — what the person changed
    /// since the agent was last told — or null when nothing did. Marks it all
    /// told. At most `note_max` bytes, allocated with `allocator`.
    pub fn takeNote(self: *EditTrail, allocator: Allocator) error{OutOfMemory}!?[]u8 {
        self.lock();
        defer self.unlock();
        const first = self.firstAfter(self.told) orelse return null;
        var text: std.Io.Writer.Allocating = .init(allocator);
        errdefer text.deinit();
        const writer = &text.writer;
        writer.writeAll(marker ++ " since your last call the person changed this copy: ") catch return error.OutOfMemory;
        const total = self.len - first;
        var named: usize = 0;
        for (first..self.len) |index| {
            const entry = self.at(index);
            var line_buffer: [400]u8 = undefined;
            const line = describe(&line_buffer, entry);
            // Room for the line, the "and N more" sentence and the advice.
            if (named == note_entries or text.written().len + line.len + 220 > note_max) break;
            if (named > 0) writer.writeAll("; ") catch return error.OutOfMemory;
            writer.writeAll(line) catch return error.OutOfMemory;
            named += 1;
        }
        writer.writeAll(".") catch return error.OutOfMemory;
        if (named < total) writer.print(" And {d} more (`edit_trail` with since: {d} lists them).", .{ total - named, self.told }) catch return error.OutOfMemory;
        writer.writeAll(" Work from the project as it is now: read again what you rely on before you change it.") catch return error.OutOfMemory;
        self.told = self.next_seq - 1;
        return try text.toOwnedSlice();
    }

    /// Everything up to now counts as told (the agent read the whole trail).
    pub fn markTold(self: *EditTrail) void {
        self.lock();
        defer self.unlock();
        self.told = self.next_seq - 1;
    }

    /// Whether there is anything the agent has not been told (no lock: a
    /// cheap look before `takeNote`; a race only delays the note one call).
    pub fn hasUntold(self: *const EditTrail) bool {
        return @atomicLoad(u64, &self.next_seq, .monotonic) - 1 > @atomicLoad(u64, &self.told, .monotonic);
    }

    /// Index of the first kept entry with `seq > after`, or null.
    fn firstAfter(self: *EditTrail, after: u64) ?usize {
        var index: usize = self.len;
        while (index > 0) : (index -= 1) {
            if (self.at(index - 1).seq <= after) break;
        }
        return if (index < self.len) index else null;
    }

    /// **The whole trail as JSON** — `edit_trail`'s answer: every kept entry
    /// with `seq > since`, oldest first, held to `rows_chars`; past it, `more`
    /// counts the rest and `hint` names the `since` of the next page. Caller frees.
    pub fn answerJson(self: *EditTrail, allocator: Allocator, since: u64, rows_chars: usize) error{OutOfMemory}![]u8 {
        self.lock();
        defer self.unlock();
        var out: std.Io.Writer.Allocating = .init(allocator);
        errdefer out.deinit();
        var json: std.json.Stringify = .{ .writer = &out.writer };
        const first = self.firstAfter(since) orelse self.len;
        // The oldest rows after `since` that fit; the rest is the next page.
        var end = first;
        var used: usize = 0;
        while (end < self.len) {
            var line: std.Io.Writer.Allocating = .init(allocator);
            defer line.deinit();
            var row: std.json.Stringify = .{ .writer = &line.writer };
            writeEntry(&row, self.at(end), false) catch return error.OutOfMemory;
            if (used > 0 and used + line.written().len > rows_chars) break;
            used += line.written().len;
            end += 1;
        }
        (struct {
            fn write(trail: *EditTrail, stringify: *std.json.Stringify, from: usize, to: usize) std.Io.Writer.Error!void {
                try stringify.beginObject();
                try stringify.objectField("latest");
                try stringify.write(trail.next_seq - 1);
                try stringify.objectField("told_through");
                try stringify.write(trail.told);
                try stringify.objectField("compacted");
                try stringify.write(trail.compacted);
                try stringify.objectField("entries");
                try stringify.beginArray();
                for (from..to) |index| try writeEntry(stringify, trail.at(index), false);
                try stringify.endArray();
                if (to < trail.len) {
                    const last = trail.at(to - 1).seq;
                    try stringify.objectField("more");
                    try stringify.write(trail.len - to);
                    var hint: [96]u8 = undefined;
                    try stringify.objectField("hint");
                    try stringify.write(std.fmt.bufPrint(&hint, "call edit_trail with since: {d} for the next page", .{last}) catch "call edit_trail with a larger since for the next page");
                }
                try stringify.endObject();
            }
        }).write(self, &json, first, end) catch return error.OutOfMemory;
        return try out.toOwnedSlice();
    }

    // ─── The file ──────────────────────────────────────────────────────────

    /// The file's text: a `compacted` line, then one entry per line. Clears
    /// `dirty`. Caller frees.
    pub fn serialize(self: *EditTrail, allocator: Allocator, now_ms: i64) error{OutOfMemory}![]u8 {
        self.lock();
        defer self.unlock();
        var out: std.Io.Writer.Allocating = .init(allocator);
        errdefer out.deinit();
        out.writer.print("{{\"compacted\":{d},\"next_seq\":{d}}}\n", .{ self.compacted, self.next_seq }) catch return error.OutOfMemory;
        for (0..self.len) |index| {
            var json: std.json.Stringify = .{ .writer = &out.writer };
            writeEntry(&json, self.at(index), true) catch return error.OutOfMemory;
            out.writer.writeByte('\n') catch return error.OutOfMemory;
        }
        self.dirty = false;
        self.last_saved_ms = now_ms;
        return try out.toOwnedSlice();
    }

    /// Whether the file should be written now: something changed and the
    /// last write was at least `save_every_ms` ago.
    pub fn saveDue(self: *EditTrail, now_ms: i64) bool {
        self.lock();
        defer self.unlock();
        return self.dirty and now_ms - self.last_saved_ms >= save_every_ms;
    }

    /// **Read the trail back from its file's text** (a stranger's file: every
    /// line is checked, a bad one skipped, strings cut to their fields). What
    /// was there counts as told: this session's agent hears only what
    /// happens from now on.
    pub fn load(self: *EditTrail, scratch: Allocator, bytes: []const u8) void {
        self.lock();
        defer self.unlock();
        var lines = std.mem.splitScalar(u8, bytes[0..@min(bytes.len, max_file_bytes)], '\n');
        while (lines.next()) |raw| {
            const line = std.mem.trim(u8, raw, " \t\r");
            if (line.len == 0) continue;
            const parsed = std.json.parseFromSlice(Line, scratch, line, .{ .ignore_unknown_fields = true }) catch continue;
            defer parsed.deinit();
            const value = parsed.value;
            if (value.compacted) |dropped| self.compacted = dropped;
            if (value.next_seq) |next| self.next_seq = @max(self.next_seq, next);
            const seq = value.seq orelse continue;
            // Numbers only grow (`firstAfter` relies on it): a line out of
            // order is skipped.
            if (seq == 0) continue;
            if (self.newest()) |last| if (seq <= last.seq) continue;
            const entry = self.push(seq);
            entry.at_ms = value.at_ms orelse 0;
            entry.by = std.meta.stringToEnum(By, value.by orelse "") orelse .person;
            entry.kind = std.meta.stringToEnum(Kind, value.kind orelse "") orelse .scene;
            entry.change = std.meta.stringToEnum(Change, value.change orelse "") orelse .modified;
            entry.playing = value.playing orelse false;
            entry.entity = value.entity;
            entry.caption.set(value.caption orelse "");
            entry.name.set(value.name orelse "");
            entry.component.set(value.component orelse "");
            entry.field.set(value.field orelse "");
            entry.old.set(value.old orelse "");
            entry.new.set(value.new orelse "");
            entry.path.set(value.path orelse "");
            entry.in_checkpoint = true;
            self.next_seq = @max(self.next_seq, seq + 1);
        }
        // `push` counted what it dropped while reading; the file's own count
        // is what was dropped before.
        self.told = self.next_seq - 1;
        self.dirty = false;
    }

    /// One line of the file, every field optional.
    const Line = struct {
        compacted: ?u64 = null,
        next_seq: ?u64 = null,
        seq: ?u64 = null,
        at_ms: ?i64 = null,
        by: ?[]const u8 = null,
        kind: ?[]const u8 = null,
        caption: ?[]const u8 = null,
        entity: ?u32 = null,
        name: ?[]const u8 = null,
        component: ?[]const u8 = null,
        field: ?[]const u8 = null,
        old: ?[]const u8 = null,
        new: ?[]const u8 = null,
        path: ?[]const u8 = null,
        change: ?[]const u8 = null,
        playing: ?bool = null,
    };
};

/// One entry as JSON. `raw` (the file) keeps the caption; the answer writes
/// `what`, the sentence the note uses, instead.
fn writeEntry(json: *std.json.Stringify, entry: *const Entry, raw: bool) std.Io.Writer.Error!void {
    try json.beginObject();
    try json.objectField("seq");
    try json.write(entry.seq);
    try json.objectField("at_ms");
    try json.write(entry.at_ms);
    try json.objectField("by");
    try json.write(@tagName(entry.by));
    try json.objectField("kind");
    try json.write(@tagName(entry.kind));
    if (raw) {
        try optionalField(json, "caption", entry.caption.get());
    } else {
        var buffer: [400]u8 = undefined;
        try json.objectField("what");
        try json.write(describe(&buffer, entry));
    }
    if (entry.entity) |id| {
        try json.objectField("entity");
        try json.write(id);
    }
    try optionalField(json, "name", entry.name.get());
    try optionalField(json, "component", entry.component.get());
    try optionalField(json, "field", entry.field.get());
    try optionalField(json, "old", entry.old.get());
    try optionalField(json, "new", entry.new.get());
    if (entry.kind == .file) {
        try json.objectField("path");
        try json.write(entry.path.get());
        try json.objectField("change");
        try json.write(@tagName(entry.change));
    }
    if (entry.playing) {
        try json.objectField("playing");
        try json.write(true);
    }
    try json.endObject();
}

fn optionalField(json: *std.json.Stringify, name: []const u8, value: []const u8) std.Io.Writer.Error!void {
    if (value.len == 0) return;
    try json.objectField(name);
    try json.write(value);
}

/// **One entry in a sentence**, as the note and `edit_trail` say it: "moved
/// Player to (3, 0, 1) (was (0, 0, 0))", "changed Coin.Pickup.value 5 -> 10",
/// "Deleted 3 entities", "edited scripts/coin.lua on disk".
pub fn describe(buffer: []u8, entry: *const Entry) []const u8 {
    var writer = std.Io.Writer.fixed(buffer);
    describeTo(&writer, entry) catch {};
    return writer.buffered();
}

fn describeTo(writer: *std.Io.Writer, entry: *const Entry) std.Io.Writer.Error!void {
    switch (entry.kind) {
        .file => {
            const verb = switch (entry.change) {
                .created => "created",
                .modified => "edited",
                .deleted => "deleted",
            };
            try writer.print("{s} {s} on disk", .{ verb, entry.path.get() });
            return;
        },
        .scene, .history => {},
    }
    const name = if (entry.name.len > 0) entry.name.get() else "an entity";
    if (entry.component.len > 0 and entry.new.len > 0) {
        const is_transform = std.mem.eql(u8, entry.component.get(), "Transform");
        const verb: ?[]const u8 = if (!is_transform) null else if (std.mem.eql(u8, entry.field.get(), "position")) "moved" else if (std.mem.eql(u8, entry.field.get(), "scale")) "scaled" else null;
        if (verb) |word| {
            try writer.print("{s} {s} to {s}", .{ word, name, entry.new.get() });
            if (entry.old.len > 0) try writer.print(" (was {s})", .{entry.old.get()});
        } else {
            try writer.print("changed {s} {s}", .{ name, entry.component.get() });
            if (entry.field.len > 0) try writer.print(".{s}", .{entry.field.get()});
            if (entry.old.len > 0) try writer.print(" {s} ->", .{entry.old.get()}) else try writer.writeAll(" to");
            try writer.print(" {s}", .{entry.new.get()});
        }
    } else if (entry.caption.len > 0) {
        try writer.writeAll(entry.caption.get());
    } else {
        try writer.print("changed {s}", .{name});
    }
    if (entry.playing) try writer.writeAll(" (while playing)");
}

/// `(x, y, z)` with at most two decimals and no trailing zeros: `(3, 0, 1.5)`.
pub fn formatVec3(buffer: []u8, x: f32, y: f32, z: f32) []const u8 {
    var writer = std.Io.Writer.fixed(buffer);
    writer.writeByte('(') catch return "";
    for ([_]f32{ x, y, z }, 0..) |value, index| {
        if (index > 0) writer.writeAll(", ") catch return "";
        writeNumber(&writer, value) catch return "";
    }
    writer.writeByte(')') catch return "";
    return writer.buffered();
}

fn writeNumber(writer: *std.Io.Writer, value: f32) std.Io.Writer.Error!void {
    var buffer: [32]u8 = undefined;
    // -0.00 reads as 0.
    const rounded = @round(value * 100) / 100;
    const text = std.fmt.bufPrint(&buffer, "{d:.2}", .{if (rounded == 0) 0 else rounded}) catch return writer.writeAll("?");
    var end = text.len;
    if (std.mem.indexOfScalar(u8, text, '.') != null) {
        while (end > 0 and text[end - 1] == '0') end -= 1;
        if (end > 0 and text[end - 1] == '.') end -= 1;
    }
    try writer.writeAll(text[0..end]);
}

/// The value of a one-field partial update `{"<field>": <value>}` — what the
/// drawer hands `set_component` — or the text unchanged when it is not one.
pub fn fieldValue(fields_json: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, fields_json, " \t\r\n");
    if (trimmed.len < 2 or trimmed[0] != '{' or trimmed[trimmed.len - 1] != '}') return trimmed;
    // The key is a JSON string the engine wrote: no escaped quote in a field name.
    const key_end = std.mem.indexOfScalarPos(u8, trimmed, 2, '"') orelse return trimmed;
    const colon = std.mem.indexOfScalarPos(u8, trimmed, key_end, ':') orelse return trimmed;
    return std.mem.trim(u8, trimmed[colon + 1 .. trimmed.len - 1], " \t\r\n");
}

/// A field's JSON value as the trail tells it: three numbers — a position, a
/// scale — as `(3, 0, 1.5)`; anything else unchanged.
pub fn valueText(buffer: []u8, value_json: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, value_json, " \t\r\n");
    if (trimmed.len < 2 or trimmed[0] != '[' or trimmed[trimmed.len - 1] != ']') return trimmed;
    var lanes: [3]f32 = undefined;
    var count: usize = 0;
    var parts = std.mem.splitScalar(u8, trimmed[1 .. trimmed.len - 1], ',');
    while (parts.next()) |part| {
        if (count == lanes.len) return trimmed;
        lanes[count] = std.fmt.parseFloat(f32, std.mem.trim(u8, part, " \t\r\n")) catch return trimmed;
        count += 1;
    }
    if (count != lanes.len) return trimmed;
    return formatVec3(buffer, lanes[0], lanes[1], lanes[2]);
}

/// **The answer as lines**, as `zigame trail` prints it: one "    1  person
/// moved Crate to …" per entry, a sentence when there is none, and how many
/// older entries were dropped. `json` is `edit_trail`'s answer; text that is
/// not is printed as it came.
pub fn writeText(arena: Allocator, json: []const u8, out: *std.Io.Writer) std.Io.Writer.Error!void {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, json, .{}) catch return out.print("{s}\n", .{json});
    const entries = if (parsed == .object) parsed.object.get("entries") else null;
    if (entries == null or entries.? != .array or entries.?.array.items.len == 0) {
        return out.writeAll("Nothing on the edit trail: the person has changed nothing in this copy since it was opened with zigame, or since the trail began.\n");
    }
    for (entries.?.array.items) |entry| {
        if (entry != .object) continue;
        const seq = entry.object.get("seq");
        const by = entry.object.get("by");
        const what = entry.object.get("what");
        try out.print("{d: >5}  {s: <6}  {s}\n", .{
            // Unsigned: a signed number printed with a width gains a "+".
            if (seq != null and seq.? == .integer and seq.?.integer > 0) @as(u64, @intCast(seq.?.integer)) else 0,
            if (by != null and by.? == .string) by.?.string else "",
            if (what != null and what.? == .string) what.?.string else "",
        });
    }
    if (parsed.object.get("compacted")) |dropped| {
        if (dropped == .integer and dropped.integer > 0)
            try out.print("({d} older entries were dropped: the trail keeps the newest {d}.)\n", .{ dropped.integer, EditTrail.capacity });
    }
}
