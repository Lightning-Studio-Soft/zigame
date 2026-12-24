//! **Window** — a box a player arranges (docs/UI.md -> "Windows a player arranges"): moves
//! by its title, makes bigger at its edges, locks and closes. Beside a `Panel`.
//!
//! ```json
//! "Panel": { "layout": "column", "anchor": "center_right", "pivot": "center_right", "size": [520, 640] },
//! "Window": { "title": "Bag", "resizes": true, "min_size": [360, 300], "locks": true }
//! ```
//!
//! The file says where it stands at first. Where a player put it is theirs: kept with
//! their options (`save/progress.zig`), for each of the game's windows by its name.
const component_meta = @import("../ecs/component_meta.zig");
const math = @import("../math/vec.zig");
const ui_common = @import("ui_common.zig");

pub const FieldDescriptor = component_meta.FieldDescriptor;

pub const Window = struct {
    /// The words in the bar over it; empty is no bar.
    title: [ui_common.max_text_len + 1]u8 = @splat(0),
    title_len: u8 = 0,
    moves: bool = true,
    resizes: bool = false,
    /// The least and the most it is, pixels at 1080p; a most of 0 is the screen's.
    min_size: math.Vec = .{ 200, 120, 0, 0 },
    max_size: math.Vec = .{ 0, 0, 0, 0 },
    /// The bar has a lock: a locked window stays where it is.
    locks: bool = false,
    /// The bar has a cross that takes the screen down.
    closes: bool = true,
    /// The widget in it that it is moved by, by its name, beside or instead of the bar;
    /// its own name is all of it.
    handle: ui_common.SourceText = @splat(0),
    handle_len: u8 = 0,
    /// How near an edge of the screen or of another window it comes to stand at that,
    /// pixels at 1080p.
    snap: f32 = 8,
    /// It is where the player left it the next time, and the next day.
    keeps: bool = true,
    /// Its bar, its buttons and its corner in the theme: `<style>_title`,
    /// `<style>_button`, `<style>_grip`.
    style: ui_common.StyleText = component_meta.fixedString(ui_common.max_style_len + 1, "window"),
    style_len: u8 = "window".len,

    pub fn getTitle(self: *const Window) []const u8 {
        return self.title[0..self.title_len];
    }

    pub fn setTitle(self: *Window, text: []const u8) void {
        ui_common.setString(&self.title, &self.title_len, text);
    }

    pub fn getHandle(self: *const Window) []const u8 {
        return self.handle[0..self.handle_len];
    }

    pub fn setHandle(self: *Window, name: []const u8) void {
        ui_common.setString(&self.handle, &self.handle_len, name);
    }

    pub fn getStyle(self: *const Window) []const u8 {
        return self.style[0..self.style_len];
    }

    pub fn setStyle(self: *Window, name: []const u8) void {
        ui_common.setString(&self.style, &self.style_len, name);
    }
};

pub const fields = [_]FieldDescriptor{
    .{ .name = "title", .display_name = "Title", .field_type = .string, .len_field = "title_len", .tooltip = "The words in the bar over it, a @key of strings.json or a {variable}. The bar moves it and has its buttons; empty is no bar." },
    .{ .name = "moves", .display_name = "Moves", .field_type = .bool, .tooltip = "It is moved by its title; with a pad the title has the focus, accept takes it, the d-pad or the left stick moves it and accept puts it down." },
    .{ .name = "resizes", .display_name = "Resizes", .field_type = .bool, .tooltip = "It is made bigger or smaller at its edges and its lower right corner; with a pad by the right stick while it is held, with keys by Shift and the arrows." },
    .{ .name = "min_size", .display_name = "Min size", .field_type = .vec2, .speed = 1.0, .min = 0, .tooltip = "The least it can be made, width and height in pixels at 1080p." },
    .{ .name = "max_size", .display_name = "Max size", .field_type = .vec2, .speed = 1.0, .min = 0, .tooltip = "The most it can be made, in pixels at 1080p; 0 is as big as the screen." },
    .{ .name = "locks", .display_name = "Locks", .field_type = .bool, .tooltip = "A button in the title that locks it where it is, so that it is not moved by mistake." },
    .{ .name = "closes", .display_name = "Closes", .field_type = .bool, .tooltip = "A cross in the title that takes the screen down, as hide_screen does." },
    .{ .name = "handle", .display_name = "Handle", .field_type = .string, .len_field = "handle_len", .tooltip = "A widget in it that it is moved by too, by its name: a picture or words of your own instead of the bar. Its own name is all of it that is not pressed for something else." },
    .{ .name = "snap", .display_name = "Snap", .field_type = .float, .speed = 1.0, .min = 0, .max = 64, .tooltip = "How near an edge of the screen or of another window it stands at that, in pixels at 1080p; 0 never does." },
    .{ .name = "keeps", .display_name = "Keeps", .field_type = .bool, .tooltip = "Where the player left it is remembered with their options, by the names of the screen and of this widget. Off: it is where its file says each time it is shown." },
    .{ .name = "style", .display_name = "Style", .field_type = .string, .len_field = "style_len", .tooltip = "The theme's styles for its bar, buttons and corner: <style>_title, <style>_button and <style>_grip. The box itself is its Panel's." },
};

pub const meta = component_meta.describe(Window, .{
    .name = "Window",
    .category = "UI",
    .description = "Beside a Panel: a window the player arranges. Its title moves it, its edges resize it, a lock keeps it, a cross closes it; with a mouse, a finger, keys or a pad. It snaps to edges, comes to the front when it is pressed, and is where it was left the next day.",
    .also = "dialog resize popup bag",
}, &fields);

test {
    _ = @import("window_tests.zig");
}
