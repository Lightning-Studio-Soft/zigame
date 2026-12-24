//! **A story's entity by the name of its file** (docs/STORY.md): `intro` is the
//! entity called that, or the one that plays `timelines/intro.timeline.json`.
//! What a script, a reaction row, a line of a conversation and the engine's own
//! doors say when they mean a time line or a conversation.
const std = @import("std");
const world_mod = @import("../ecs/world.zig");

const World = world_mod.World;
const Entity = world_mod.Entity;

/// Bytes of a path a component holds, the NUL included.
pub const path_capacity: usize = 128;

pub const Error = error{ OutOfMemory, NameTooLong };

/// The doors of one kind: `Component` holds the path (`getFile`, `setFile`),
/// `format` is its file's module (`folder`, `extension`).
pub fn ByName(comptime Component: type, comptime format: type) type {
    return struct {
        /// The file a name means: `intro` is `folder/intro.extension`, and a path
        /// is itself. Null when that is longer than the component holds.
        pub fn pathOf(buffer: *[path_capacity]u8, name: []const u8) ?[]const u8 {
            if (name.len == 0) return null;
            const whole = std.mem.endsWith(u8, name, format.extension) or std.mem.indexOfScalar(u8, name, '/') != null;
            const path = if (whole)
                std.fmt.bufPrint(buffer, "{s}", .{name}) catch return null
            else
                std.fmt.bufPrint(buffer, "{s}/{s}{s}", .{ format.folder, name, format.extension }) catch return null;
            // The last byte is the NUL the component keeps.
            return if (path.len < buffer.len) path else null;
        }

        /// The one called `name`: an entity of that name that has the component,
        /// or the one that has the file it means. The lowest id among equals.
        pub fn find(world: *const World, name: []const u8) ?Entity {
            var buffer: [path_capacity]u8 = undefined;
            const path = pathOf(&buffer, name);
            var by_name: ?Entity = null;
            var by_file: ?Entity = null;
            for (world.entitiesWith(Component)) |entity| {
                if (world.getName(entity)) |own| {
                    if (std.mem.eql(u8, own, name) and (by_name == null or entity < by_name.?)) by_name = entity;
                }
                const holder = world.getComponent(entity, Component) orelse continue;
                if (path != null and std.mem.eql(u8, holder.getFile(), path.?) and (by_file == null or entity < by_file.?)) by_file = entity;
            }
            return by_name orelse by_file;
        }

        /// `find`, or a new entity with the file, called after it.
        pub fn findOrMake(world: *World, name: []const u8) Error!Entity {
            if (find(world, name)) |entity| return entity;
            var buffer: [path_capacity]u8 = undefined;
            const path = pathOf(&buffer, name) orelse return error.NameTooLong;
            var holder: Component = .{};
            holder.setFile(path);
            const entity = world.createNamedEntity(stemOf(path)) catch return error.OutOfMemory;
            world.setComponent(entity, Component, holder) catch {
                world.destroyEntity(entity);
                return error.OutOfMemory;
            };
            return entity;
        }

        /// `intro` of `timelines/intro.timeline.json`.
        pub fn stemOf(path: []const u8) []const u8 {
            const name = std.fs.path.basenamePosix(path);
            return if (std.mem.endsWith(u8, name, format.extension)) name[0 .. name.len - format.extension.len] else name;
        }
    };
}
