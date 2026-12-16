//! **The composer's paperclip**: the system's file picker
//! (`SDL_ShowOpenFileDialog`: the desktop portal or zenity on Linux, the
//! system's own on Windows and macOS), several files at once, offering what
//! the chat can hand the agent — pictures and text. Each picked file goes
//! into the message as its path (relative to the project when it is inside
//! it), the way "Attach to chat" hands a replay to the next message; the
//! agent reads it from there. When no picker can open, the chat says so and
//! what to do instead.
//!
//! Tests never open a real dialog (AGENTS.md rule 5): the pane's `Opener` is
//! injected, and its answer comes through the same `Picked` slot the real
//! callback fills.
const std = @import("std");
const sdl3 = @import("sdl3");
const Context = @import("context.zig").Context;
const chat_pane = @import("chat_pane.zig");
const ChatPane = chat_pane.ChatPane;

const log = @import("../util/log.zig").scoped(.chat);

/// Whether the SDL binding in use exposes the file picker.
pub const has_file_dialog = @hasDecl(sdl3, "dialog") and @hasDecl(sdl3.dialog, "showOpenFile");

/// What the picker offers: pictures (the agent looks at them) and text.
pub const filters = [_]sdl3.dialog.FileFilter{
    .{ .name = "Pictures", .pattern = "png;jpg;jpeg;gif;webp" },
    .{ .name = "Text", .pattern = "txt;md;json;lua;zig;toml;yaml;yml;csv;log;wgsl;glsl" },
};

/// The most files one pick hands over, and the longest path kept.
pub const max_files = 16;
pub const max_path = 1024;

/// What the chat says when no picker could open.
pub const no_picker_note = "No file picker could open here (on Linux it needs the desktop portal, xdg-desktop-portal, or zenity). Type or paste the file's path into your message instead.";

/// **Shows the picker.** Answers false when none can be shown; the files
/// come later, through `Picked.deliver`.
pub const Opener = struct {
    ctx: ?*anyopaque = null,
    open: *const fn (ctx: ?*anyopaque, frame: *Context) bool,
};

/// SDL's picker, modal for the editor's window.
pub const system_opener: Opener = .{ .open = openSystem };

fn openSystem(_: ?*anyopaque, frame: *Context) bool {
    if (!has_file_dialog) return false;
    sdl3.dialog.showOpenFile(void, picked, null, frame.window.handle, &filters, null, true);
    return true;
}

fn picked(_: ?*void, file_list: ?[]const [*:0]const u8, _: ?usize, err: bool) void {
    if (err) {
        log.warn("no file picker: {s}", .{sdl3.errors.get() orelse "SDL gave no reason"});
        Picked.fail();
        return;
    }
    const list = file_list orelse return Picked.deliver(&.{});
    var paths: [max_files][]const u8 = undefined;
    const count = @min(list.len, max_files);
    for (list[0..count], 0..) |path, index| paths[index] = std.mem.span(path);
    Picked.deliver(paths[0..count]);
}

/// **The picker's answer**, waiting for the next frame. SDL answers on its
/// own thread, so this is a guarded slot (a spinlock, as in `welcome.zig`:
/// SDL's thread has no `std.Io`, and the work inside is a few `memcpy`s).
pub const Picked = struct {
    pub const State = enum { idle, ready, failed };

    var locked: std.atomic.Value(bool) = .init(false);
    var state: State = .idle;
    var buffers: [max_files][max_path]u8 = undefined;
    var lengths: [max_files]usize = undefined;
    var count: usize = 0;

    fn lock() void {
        while (locked.swap(true, .acquire)) std.atomic.spinLoopHint();
    }

    fn unlock() void {
        locked.store(false, .release);
    }

    /// The files picked (none: cancelled). A path too long to keep is left out.
    pub fn deliver(paths: []const []const u8) void {
        lock();
        defer unlock();
        count = 0;
        for (paths) |path| {
            if (path.len == 0 or path.len > max_path or count == max_files) continue;
            @memcpy(buffers[count][0..path.len], path);
            lengths[count] = path.len;
            count += 1;
        }
        state = .ready;
    }

    /// No picker could be shown.
    pub fn fail() void {
        lock();
        defer unlock();
        count = 0;
        state = .failed;
    }

    /// The answer, copied into `out` (paths into `storage`), once.
    pub fn take(storage: *[max_files][max_path]u8, out: *[max_files][]const u8) ?struct { state: State, paths: []const []const u8 } {
        lock();
        defer unlock();
        if (state == .idle) return null;
        const answer = state;
        state = .idle;
        for (0..count) |index| {
            @memcpy(storage[index][0..lengths[index]], buffers[index][0..lengths[index]]);
            out[index] = storage[index][0..lengths[index]];
        }
        const paths = out[0..count];
        count = 0;
        return .{ .state = answer, .paths = paths };
    }
};

/// **The paperclip was clicked**: show the picker, or say in the chat that
/// none can open.
pub fn open(self: *ChatPane, frame: *Context) void {
    if (self.attach_waiting) return;
    if (self.attach_opener.open(self.attach_opener.ctx, frame)) {
        self.attach_waiting = true;
        return;
    }
    self.convo.appendSystem(no_picker_note) catch {};
}

/// **Every frame**: put what was picked into the message.
pub fn poll(self: *ChatPane) void {
    if (!self.attach_waiting) return;
    var storage: [max_files][max_path]u8 = undefined;
    var paths: [max_files][]const u8 = undefined;
    const answer = Picked.take(&storage, &paths) orelse return;
    self.attach_waiting = false;
    switch (answer.state) {
        .idle => {},
        .failed => self.convo.appendSystem(no_picker_note) catch {},
        .ready => for (answer.paths) |path| {
            var buffer: [max_path + 2]u8 = undefined;
            self.insertIntoComposer(shownPath(&buffer, self.session.project.root, path));
        },
    }
}

/// `path` as the message shows it: relative to the project when it is
/// inside it, in double quotes when it has a space.
pub fn shownPath(buffer: []u8, root: ?[]const u8, path: []const u8) []const u8 {
    var shown = path;
    if (root) |dir| {
        if (dir.len > 0 and path.len > dir.len + 1 and std.mem.startsWith(u8, path, dir) and isSeparator(path[dir.len]))
            shown = path[dir.len + 1 ..];
    }
    if (std.mem.indexOfScalar(u8, shown, ' ') == null) return shown;
    return std.fmt.bufPrint(buffer, "\"{s}\"", .{shown}) catch shown;
}

fn isSeparator(byte: u8) bool {
    return byte == '/' or byte == '\\';
}
