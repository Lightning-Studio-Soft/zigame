//! Settings → Project details: the game's identity, drafted, over what the
//! game keeps from an older zigame.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const rows = @import("settings_rows.zig");
const model = @import("../project/metadata_settings.zig");
const Session = @import("../ops/ops.zig").Session;
const Kept = @import("kept_settings_group.zig").Group;

pub const Outcome = union(enum) {
    none,
    saved,
    /// A switch of `kept_settings_group.zig` was turned, in its words.
    turned: []const u8,
};
pub const Page = struct {
    version: [model.max_version_bytes + 1]u8 = @splat(0),
    author: [model.max_author_bytes + 1]u8 = @splat(0),
    icon: [model.max_icon_bytes + 1]u8 = @splat(0),
    problem: []const u8 = "",
    read_ok: bool = false,
    scroll: dvui.ScrollInfo = .{},

    pub fn show(self: *Page, session: *Session, allocator: std.mem.Allocator) void {
        self.read_ok = false;
        const json = session.ops().getMetadataSettings(allocator) catch {
            self.problem = "Project details could not be read.";
            return;
        };
        defer allocator.free(json);
        const parsed = std.json.parseFromSlice(model.Settings, allocator, json, .{}) catch {
            self.problem = "Project details could not be read.";
            return;
        };
        defer parsed.deinit();
        self.read(parsed.value);
        self.read_ok = true;
    }

    fn read(self: *Page, value: model.Settings) void {
        copy(&self.version, value.version);
        copy(&self.author, value.author);
        copy(&self.icon, value.icon);
        self.problem = "";
        self.scroll = .{};
    }

    fn apply(self: *Page, session: *Session, allocator: std.mem.Allocator) bool {
        self.problem = "";
        const value: model.Settings = .{
            .version = std.mem.sliceTo(&self.version, 0),
            .author = std.mem.sliceTo(&self.author, 0),
            .icon = std.mem.sliceTo(&self.icon, 0),
        };
        if (!model.validVersion(value.version)) {
            self.problem = "Version: use dotted numbers, for example 1.2.0.";
            return false;
        }
        if (!model.validIconPath(value.icon)) {
            self.problem = "Icon: use a PNG path under assets/, or leave blank.";
            return false;
        }
        value.validate() catch {
            self.problem = "Author: use up to 255 bytes of plain text.";
            return false;
        };
        const json = value.json(allocator) catch {
            self.problem = "Project details could not be prepared.";
            return false;
        };
        defer allocator.free(json);
        session.ops().setMetadataSettings(json) catch |err| {
            self.problem = if (err == error.InvalidField) "Icon: use a readable square PNG (16 to 4096 px)." else "Project details could not be saved.";
            return false;
        };
        return true;
    }

    pub fn draw(self: *Page, kept: *Kept, session: *Session, allocator: std.mem.Allocator, height: f32) Outcome {
        var outcome: Outcome = .none;
        {
            const body = rows.body(@src(), &self.scroll, height - rows.footerHeight(), "metadata.viewport");
            defer body.end();
            {
                var card = rows.card(@src(), 0, null);
                defer card.end();
                card.field(@src(), .version, "metadata.version", &self.version, "0.0.0", rows.text_width);
                card.field(@src(), .author, "metadata.author", &self.author, "Your name or studio", rows.text_width);
                card.field(@src(), .icon, "metadata.icon", &self.icon, "assets/icon.png", rows.text_width);
            }
            if (kept.draw(session, allocator)) |turned| outcome = .{ .turned = turned };
        }
        const footer = rows.footer(@src(), if (self.problem.len > 0) self.problem else kept.problem, "metadata.problem");
        defer footer.end();
        if (ds.button(@src(), "Reset").tag("metadata.reset").variant(.ghost).size(.sm).draw()) self.read(.{});
        if (rows.applyButton(@src(), "Apply", "metadata.apply", self.read_ok) and self.apply(session, allocator)) return .saved;
        return outcome;
    }
};

fn copy(buffer: []u8, text: []const u8) void {
    @memset(buffer, 0);
    const length = @min(buffer.len - 1, text.len);
    @memcpy(buffer[0..length], text[0..length]);
}
