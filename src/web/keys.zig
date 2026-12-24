//! **The browser's keys, in the engine's names** (docs/WEB.md -> "The
//! ABI"). A page reports a key by its `KeyboardEvent.code` — the PHYSICAL key,
//! whatever the layout says it types — and the engine's input map speaks SDL's
//! key names (`runtime/input_map.zig`: `"W"`, `"Space"`, `"Left"`,
//! `"Return"`, `"Left Shift"`). This table is the one place the two meet.
//!
//! The ABI passes a key as its INDEX in `table` (`zigame_web_key(code, down)`),
//! and the page builds its `code -> index` lookup from the module itself
//! (`zigame_web_key_count` / `zigame_web_key_code`), so there is exactly one
//! table and a page can never disagree with the engine about it.
//!
//! Names are SDL's for a US layout (`SDL_scancode_names` in SDL 3.4): what a
//! native build reports for the same physical key on a US keyboard. On another
//! layout the web build keeps the POSITION (WASD stays under the left hand on
//! AZERTY), where a native build follows the printed letter. What a prompt
//! shows is the print either way: the page tells it (`zigame_web_key_print`).
const std = @import("std");

/// One physical key: the browser's `KeyboardEvent.code` and the engine's name.
pub const Key = struct {
    /// `KeyboardEvent.code`, e.g. `"KeyW"`, `"ArrowLeft"`, `"ShiftLeft"`.
    code: [:0]const u8,
    /// The input map's name for it, e.g. `"W"`, `"Left"`, `"Left Shift"`.
    name: [:0]const u8,
};

/// Every key a page may report, in ABI order: an index here is the `code`
/// argument of `zigame_web_key`. Append only — a page built against an older
/// module still sends the same numbers for the keys it knew.
pub const table = [_]Key{
    // Letters and digits (the top row, not the keypad).
    .{ .code = "KeyA", .name = "A" },
    .{ .code = "KeyB", .name = "B" },
    .{ .code = "KeyC", .name = "C" },
    .{ .code = "KeyD", .name = "D" },
    .{ .code = "KeyE", .name = "E" },
    .{ .code = "KeyF", .name = "F" },
    .{ .code = "KeyG", .name = "G" },
    .{ .code = "KeyH", .name = "H" },
    .{ .code = "KeyI", .name = "I" },
    .{ .code = "KeyJ", .name = "J" },
    .{ .code = "KeyK", .name = "K" },
    .{ .code = "KeyL", .name = "L" },
    .{ .code = "KeyM", .name = "M" },
    .{ .code = "KeyN", .name = "N" },
    .{ .code = "KeyO", .name = "O" },
    .{ .code = "KeyP", .name = "P" },
    .{ .code = "KeyQ", .name = "Q" },
    .{ .code = "KeyR", .name = "R" },
    .{ .code = "KeyS", .name = "S" },
    .{ .code = "KeyT", .name = "T" },
    .{ .code = "KeyU", .name = "U" },
    .{ .code = "KeyV", .name = "V" },
    .{ .code = "KeyW", .name = "W" },
    .{ .code = "KeyX", .name = "X" },
    .{ .code = "KeyY", .name = "Y" },
    .{ .code = "KeyZ", .name = "Z" },
    .{ .code = "Digit0", .name = "0" },
    .{ .code = "Digit1", .name = "1" },
    .{ .code = "Digit2", .name = "2" },
    .{ .code = "Digit3", .name = "3" },
    .{ .code = "Digit4", .name = "4" },
    .{ .code = "Digit5", .name = "5" },
    .{ .code = "Digit6", .name = "6" },
    .{ .code = "Digit7", .name = "7" },
    .{ .code = "Digit8", .name = "8" },
    .{ .code = "Digit9", .name = "9" },
    // The keys a game binds most.
    .{ .code = "Space", .name = "Space" },
    .{ .code = "Enter", .name = "Return" },
    .{ .code = "Escape", .name = "Escape" },
    .{ .code = "Backspace", .name = "Backspace" },
    .{ .code = "Tab", .name = "Tab" },
    .{ .code = "ArrowLeft", .name = "Left" },
    .{ .code = "ArrowRight", .name = "Right" },
    .{ .code = "ArrowUp", .name = "Up" },
    .{ .code = "ArrowDown", .name = "Down" },
    // Modifiers, left and right apart (a binding says which it means).
    .{ .code = "ShiftLeft", .name = "Left Shift" },
    .{ .code = "ShiftRight", .name = "Right Shift" },
    .{ .code = "ControlLeft", .name = "Left Ctrl" },
    .{ .code = "ControlRight", .name = "Right Ctrl" },
    .{ .code = "AltLeft", .name = "Left Alt" },
    .{ .code = "AltRight", .name = "Right Alt" },
    .{ .code = "MetaLeft", .name = "Left GUI" },
    .{ .code = "MetaRight", .name = "Right GUI" },
    // Punctuation, by its US position.
    .{ .code = "Minus", .name = "-" },
    .{ .code = "Equal", .name = "=" },
    .{ .code = "BracketLeft", .name = "[" },
    .{ .code = "BracketRight", .name = "]" },
    .{ .code = "Backslash", .name = "\\" },
    .{ .code = "Semicolon", .name = ";" },
    .{ .code = "Quote", .name = "'" },
    .{ .code = "Backquote", .name = "`" },
    .{ .code = "Comma", .name = "," },
    .{ .code = "Period", .name = "." },
    .{ .code = "Slash", .name = "/" },
    .{ .code = "CapsLock", .name = "CapsLock" },
    // Function keys and the navigation block.
    .{ .code = "F1", .name = "F1" },
    .{ .code = "F2", .name = "F2" },
    .{ .code = "F3", .name = "F3" },
    .{ .code = "F4", .name = "F4" },
    .{ .code = "F5", .name = "F5" },
    .{ .code = "F6", .name = "F6" },
    .{ .code = "F7", .name = "F7" },
    .{ .code = "F8", .name = "F8" },
    .{ .code = "F9", .name = "F9" },
    .{ .code = "F10", .name = "F10" },
    .{ .code = "F11", .name = "F11" },
    .{ .code = "F12", .name = "F12" },
    .{ .code = "Insert", .name = "Insert" },
    .{ .code = "Delete", .name = "Delete" },
    .{ .code = "Home", .name = "Home" },
    .{ .code = "End", .name = "End" },
    .{ .code = "PageUp", .name = "PageUp" },
    .{ .code = "PageDown", .name = "PageDown" },
    // The key that asks for the menu of a thing, as SDL calls it.
    .{ .code = "ContextMenu", .name = "Application" },
    .{ .code = "PrintScreen", .name = "PrintScreen" },
    .{ .code = "ScrollLock", .name = "ScrollLock" },
    .{ .code = "Pause", .name = "Pause" },
    // The keypad.
    .{ .code = "NumLock", .name = "Numlock" },
    .{ .code = "Numpad0", .name = "Keypad 0" },
    .{ .code = "Numpad1", .name = "Keypad 1" },
    .{ .code = "Numpad2", .name = "Keypad 2" },
    .{ .code = "Numpad3", .name = "Keypad 3" },
    .{ .code = "Numpad4", .name = "Keypad 4" },
    .{ .code = "Numpad5", .name = "Keypad 5" },
    .{ .code = "Numpad6", .name = "Keypad 6" },
    .{ .code = "Numpad7", .name = "Keypad 7" },
    .{ .code = "Numpad8", .name = "Keypad 8" },
    .{ .code = "Numpad9", .name = "Keypad 9" },
    .{ .code = "NumpadAdd", .name = "Keypad +" },
    .{ .code = "NumpadSubtract", .name = "Keypad -" },
    .{ .code = "NumpadMultiply", .name = "Keypad *" },
    .{ .code = "NumpadDivide", .name = "Keypad /" },
    .{ .code = "NumpadDecimal", .name = "Keypad ." },
    .{ .code = "NumpadEnter", .name = "Keypad Enter" },
};

/// How many keys the table holds (`zigame_web_key_count`).
pub const count: u32 = table.len;

/// The key at `index`, or null past the end (a page newer than the module).
pub fn at(index: u32) ?Key {
    if (index >= table.len) return null;
    return table[index];
}

/// The index of the key whose `KeyboardEvent.code` is `code` (exact, as the
/// browser spells it), or null.
pub fn indexOfCode(code: []const u8) ?u32 {
    for (table, 0..) |key, index| {
        if (std.mem.eql(u8, key.code, code)) return @intCast(index);
    }
    return null;
}

/// The index of the key the input map calls `name` (case-insensitive, like
/// the input map itself; a spelling without its space also matches, as
/// `"LeftShift"` does in a script), or null.
pub fn indexOfName(name: []const u8) ?u32 {
    for (table, 0..) |key, index| {
        if (std.ascii.eqlIgnoreCase(key.name, name)) return @intCast(index);
    }
    var squeezed: [32]u8 = undefined;
    for (table, 0..) |key, index| {
        const without = withoutSpaces(&squeezed, key.name) orelse continue;
        if (std.ascii.eqlIgnoreCase(without, name)) return @intCast(index);
    }
    return null;
}

fn withoutSpaces(buffer: []u8, name: []const u8) ?[]const u8 {
    if (std.mem.indexOfScalar(u8, name, ' ') == null or name.len > buffer.len) return null;
    var len: usize = 0;
    for (name) |byte| {
        if (byte == ' ') continue;
        buffer[len] = byte;
        len += 1;
    }
    return buffer[0..len];
}

test {
    _ = @import("keys_tests.zig");
}
