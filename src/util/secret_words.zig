//! **Words nobody may read back**: the secret values of the person's own set-ups of a
//! coding agent (`agent/accounts.zig`), while one of them is in use. A program that is
//! given a key may print it, in an error or in what it says of its settings; whatever
//! comes from it goes through `hide` before it is kept, shown or logged.
//!
//! `hide` writes a star over every byte in place: no memory, and a text keeps its
//! length. A word under `least_len` is not hidden, for it stands in everyday text too;
//! `agent/account.zig` tells the person so at the field.
const std = @import("std");

const Allocator = std.mem.Allocator;

/// The shortest word that is hidden.
pub const least_len = 6;

/// Most words held at once: far more than anybody's set-ups have.
pub const max_words = 128;

const Word = struct {
    bytes: []u8,
    /// How many hold it: two set-ups may share a key.
    holders: u32,
};

/// Whole pages, so nothing else ever stands beside a value.
const memory = std.heap.page_allocator;

var lock: std.atomic.Mutex = .unlocked;
var words: [max_words]?Word = @splat(null);
/// How many there are: a text costs nothing while there is none.
var held: std.atomic.Value(u32) = .init(0);

fn acquire() void {
    while (!lock.tryLock()) std.atomic.spinLoopHint();
}

/// **Hide `value` from now on**, until as many `letGo`.
pub fn hold(value: []const u8) Allocator.Error!void {
    if (value.len < least_len) return;
    acquire();
    defer lock.unlock();
    var free: ?*?Word = null;
    for (&words) |*slot| if (slot.*) |*word| {
        if (!std.mem.eql(u8, word.bytes, value)) continue;
        word.holders += 1;
        return;
    } else if (free == null) {
        free = slot;
    };
    const slot = free orelse return error.OutOfMemory;
    slot.* = .{ .bytes = try memory.dupe(u8, value), .holders = 1 };
    _ = held.fetchAdd(1, .acq_rel);
    // A word that holds another is hidden first, or its rest would stand there.
    std.mem.sort(?Word, &words, {}, longerFirst);
}

fn longerFirst(_: void, left: ?Word, right: ?Word) bool {
    const one = left orelse return false;
    const other = right orelse return true;
    return one.bytes.len > other.bytes.len;
}

/// Whoever held `value` has no more use for it. The last one wipes it.
pub fn letGo(value: []const u8) void {
    if (value.len < least_len) return;
    acquire();
    defer lock.unlock();
    for (&words) |*slot| if (slot.*) |*word| {
        if (!std.mem.eql(u8, word.bytes, value)) continue;
        word.holders -= 1;
        if (word.holders > 0) return;
        std.crypto.secureZero(u8, word.bytes);
        memory.free(word.bytes);
        slot.* = null;
        _ = held.fetchSub(1, .acq_rel);
        return;
    };
}

/// **Stars over every held word in `text`.** Any thread.
pub fn hide(text: []u8) void {
    if (held.load(.acquire) == 0) return;
    acquire();
    defer lock.unlock();
    for (words) |slot| {
        const word = slot orelse continue;
        var from: usize = 0;
        while (std.mem.indexOfPos(u8, text, from, word.bytes)) |at| {
            @memset(text[at..][0..word.bytes.len], '*');
            from = at + word.bytes.len;
        }
    }
}

/// **`hide` for a text that was cut off**: a word it breaks off in goes too, as far as it
/// got. How many letters of that word are still to come: they stand at the start of what
/// follows, where nobody would know them (`hideRest`).
pub fn hideCut(text: []u8) usize {
    hide(text);
    if (held.load(.acquire) == 0) return 0;
    acquire();
    defer lock.unlock();
    var begun: usize = 0;
    var missing: usize = 0;
    for (words) |slot| {
        const word = slot orelse continue;
        // Fewer letters are the same for everybody's keys, and stand in everyday text.
        var len = @min(word.bytes.len - 1, text.len);
        while (len >= least_len and len > begun) : (len -= 1) {
            if (!std.mem.endsWith(u8, text, word.bytes[0..len])) continue;
            begun = len;
            missing = word.bytes.len - len;
        }
    }
    @memset(text[text.len - begun ..], '*');
    return missing;
}

/// The rest of a word that the text before broke off in, `hideCut`'s answer. What is left
/// of it where `text` is shorter.
pub fn hideRest(text: []u8, missing: usize) usize {
    const here = @min(text.len, missing);
    @memset(text[0..here], '*');
    return missing - here;
}

/// **`hide` for a text that grows**: `added` bytes came to its end, and a word may have come
/// in two pieces.
pub fn hideAdded(text: []u8, added: usize) void {
    if (held.load(.acquire) == 0) return;
    hide(text[text.len - added -| longest()..]);
}

fn longest() usize {
    acquire();
    defer lock.unlock();
    var len: usize = 0;
    for (words) |slot| if (slot) |word| {
        len = @max(len, word.bytes.len);
    };
    return len;
}

/// The length of the held word `text` begins with; 0 for none. For the writer of a crash
/// report: what crashed may hold the lock, and then nothing is waited for.
pub fn startOf(text: []const u8) usize {
    if (held.load(.acquire) == 0) return 0;
    for (0..1000) |_| {
        if (lock.tryLock()) break;
        std.atomic.spinLoopHint();
    } else return 0;
    defer lock.unlock();
    for (words) |slot| {
        const word = slot orelse continue;
        if (std.mem.startsWith(u8, text, word.bytes)) return word.bytes.len;
    }
    return 0;
}

/// How many words are held.
pub fn count() u32 {
    return held.load(.acquire);
}

test {
    _ = @import("secret_words_tests.zig");
}
