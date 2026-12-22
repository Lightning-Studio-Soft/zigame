//! Fuzz target: `subtitles.json`, what a game's sounds say in words
//! (`project/subtitles.zig`). Whatever a file has in it, a line that is shown
//! is whole letters, inside its limits and in the order of the sound; and the
//! one door that changes the file keeps what was in it: a line that is put in
//! is there when it is read again, one that is taken out is gone, and the same
//! change twice writes the same bytes.
const std = @import("std");
const fuzz = @import("../fuzz.zig");
const common = @import("common.zig");
const subtitles = @import("../../project/subtitles.zig");

const Allocator = std.mem.Allocator;
const Book = subtitles.Book;
const Target = fuzz.Target;

/// A game's `subtitles.json`.
pub const target = Target{
    .name = "subtitles",
    .format = .json,
    .run = runSubtitles,
    .dictionary = &.{
        "place", "bottom",    "top",     "speakers",              "sounds",
        "lines", "text",      "speaker", "seconds",               "at",
        "name",  "color",     "#ffd37a", "assets/voice/gate.wav", "Mira",
        "@gate", "[thunder]",
    },
};

const words = "The gate is open.";
const when: f32 = 2.4;

fn runSubtitles(allocator: Allocator, input: []const u8) anyerror!void {
    var book = try read(allocator, input);
    defer book.deinit();
    try checkBook(&book);

    // A sound of the file's own, or the first it ever has.
    const clip = if (book.sounds.len > 0) book.sounds[0].clip else "assets/voice/gate.wav";
    const said = try edited(allocator, input, .{ .say = .{ .clip = clip, .line = .{ .text = words, .speaker = "Mira" }, .at = when } });
    defer allocator.free(said);
    var with = try readAgain(allocator, said);
    defer with.deinit();
    try checkBook(&with);
    const line = lineAt(&with, clip) orelse return common.oracle("subtitles: the line that was put in is not there", clip, said);
    if (!std.mem.eql(u8, line.text, words)) return common.oracle("subtitles: the line that was put in says something else", words, line.text);

    const twice = try edited(allocator, said, .{ .say = .{ .clip = clip, .line = .{ .text = words, .speaker = "Mira" }, .at = when } });
    defer allocator.free(twice);
    if (!std.mem.eql(u8, said, twice)) return common.oracle("subtitles: the same change twice wrote different bytes", said, twice);

    const silent = try edited(allocator, said, .{ .silence = .{ .clip = clip, .at = when } });
    defer allocator.free(silent);
    var without = try readAgain(allocator, silent);
    defer without.deinit();
    try checkBook(&without);
    if (lineAt(&without, clip) != null) return common.oracle("subtitles: the line that was taken out is still there", clip, silent);
}

/// The book, with everything the file has wrong said in words.
fn read(allocator: Allocator, bytes: []const u8) subtitles.ReadError!Book {
    var problems: std.ArrayList(subtitles.Problem) = .empty;
    defer subtitles.freeProblems(allocator, &problems);
    return subtitles.read(allocator, bytes, &problems);
}

fn readAgain(allocator: Allocator, bytes: []const u8) anyerror!Book {
    return read(allocator, bytes) catch |err| {
        if (err == error.OutOfMemory) return err;
        return common.oracleRefused("subtitles: the engine does not read the file it wrote", bytes, err);
    };
}

fn edited(allocator: Allocator, bytes: []const u8, edit: subtitles.Edit) anyerror![]u8 {
    return subtitles.edited(allocator, bytes, edit) catch |err| {
        if (err == error.OutOfMemory) return err;
        return common.oracleRefused("subtitles: the engine does not change a file it reads", bytes, err);
    };
}

fn lineAt(book: *const Book, clip: []const u8) ?*const subtitles.Line {
    for (book.sounds) |*sound| {
        if (!std.mem.eql(u8, sound.clip, clip)) continue;
        for (sound.lines) |*line| if (subtitles.isAt(line, when)) return line;
    }
    return null;
}

/// What whoever shows a line counts on.
fn checkBook(book: *const Book) error{FuzzOracle}!void {
    for (book.sounds) |*sound| {
        if (book.find(sound.clip) == null) return common.oracle("subtitles: a sound of the file is not found by its own name", sound.clip, "");
        if (sound.lines.len == 0 or sound.lines.len > subtitles.max_lines) return common.oracle("subtitles: a sound has no line, or more than it may", sound.clip, "");
        var before: f32 = 0;
        for (sound.lines) |*line| {
            if (line.text.len == 0 or line.text.len > subtitles.max_text or !std.unicode.utf8ValidateSlice(line.text)) return common.oracle("subtitles: a line is empty, too long or half a letter", sound.clip, line.text);
            if (!(line.at >= before and line.at <= subtitles.max_at)) return common.oracle("subtitles: a line comes before the one before it, or never", sound.clip, line.text);
            if (!(line.seconds >= 0 and line.seconds <= subtitles.max_seconds)) return common.oracle("subtitles: a line stays for ever", sound.clip, line.text);
            for (book.colorOf(line.speaker)) |channel| {
                if (!(channel >= 0 and channel <= 1)) return common.oracle("subtitles: a speaker's colour is no colour", sound.clip, line.speaker);
            }
            before = line.at;
        }
    }
}
