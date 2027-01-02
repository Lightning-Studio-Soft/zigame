//! **A project's file that is drawn over the whole picture**: a camera's screen shader (`screen_shader.zig`), and water
//! of a project's own (`water_shader.zig`).
//!
//! Such a file can hold everybody up twice. A loop in it may never end, and a graphics card that is held so long is lost
//! to the whole program: `shader_steps.zig` counts. And its compiler may take seconds, or never end: each pipeline is
//! made on a thread of its own, and nobody has to wait for it.
const std = @import("std");
const builtin = @import("builtin");
const wgpu = @import("wgpu");
const log = @import("../util/log.zig").scoped(.render);
const asset_path = @import("../assets/asset_path.zig");
const shader_check = @import("../project/shader_check.zig");
const blocking_io = @import("../util/blocking_io.zig");
const custom_module = @import("custom_module.zig");
const forward = @import("forward_pipeline.zig");
const gpu_errors = @import("gpu_errors.zig");
const meanwhile = @import("meanwhile.zig");
const share = @import("pipeline_share.zig");
const shader_steps = @import("shader_steps.zig");
const WorldRenderer = @import("world_renderer.zig").WorldRenderer;

const Allocator = std.mem.Allocator;

/// How long a picture that has to be whole (a screenshot, a test) waits for its shader, counted from when that was begun.
/// Then it goes on without, and so does every one after it: a file can hold a compiler for ever.
pub const whole_picture_ms = 60_000;
/// After so long in a window the log names the file, once.
const told_after_ms = 10_000;

/// Stands before the file, in the engine's part.
pub const declaration = "\n" ++ shader_steps.declaration;

/// The whole module of a project's `file`. In a program that a lost card would take along no loop in it goes on for ever.
pub fn moduleOf(arena: Allocator, engine: custom_module.Engine, file: []const u8) error{OutOfMemory}![]const u8 {
    return custom_module.composeWith(arena, engine, if (builtin.cpu.arch.isWasm()) file else try shader_steps.counted(arena, file));
}

/// How long the picture at hand waits for a file's pipeline: a window doesn't, and `whole_ms` one that has to be whole.
pub fn patienceOf(renderer: *const WorldRenderer, whole_ms: u32) u32 {
    // Neither in the frame that light which bounces comes into, which makes all else itself.
    return if (renderer.pipeline.watched or (renderer.pipeline.builder.beside and !renderer.measured)) 0 else whole_ms;
}

/// The picture at `path` for such a file to read, or a white one.
pub fn pictureAt(renderer: *WorldRenderer, path: []const u8) wgpu.WGPUTextureView {
    if (path.len != 0) if (renderer.assets.texture(path)) |texture| return texture.view;
    return renderer.pipeline.white_texture.view;
}

/// **One pipeline on a thread of its own, which nobody has to wait for.** The old compiler of Direct3D 12 takes seconds
/// for some files, and there may be one that it never ends. So this isn't a job of `pipeline_builder.zig`, whose workers
/// are few and joined at the end: whoever is last to let go of it, the thread or the renderer, frees it.
fn Making(comptime Recipe: type) type {
    return struct {
        device: wgpu.WGPUDevice,
        instance: wgpu.WGPUInstance,
        recipe: Recipe,
        /// Null when the driver refused it. Read once `done` is set.
        pipeline: wgpu.WGPURenderPipeline = null,
        /// And what it said then.
        errors: gpu_errors.Aside = .{},
        done: std.Io.Event = .unset,
        holders: std.atomic.Value(u8) = .init(2),
        began_ms: i64,
        told: bool = false,

        const Self = @This();
        /// It outlives the renderer, and so the renderer's allocator.
        const allocator = if (builtin.cpu.arch.isWasm()) std.heap.wasm_allocator else std.heap.smp_allocator;

        fn begin(renderer: *WorldRenderer, recipe: Recipe) ?*Self {
            const self = allocator.create(Self) catch return null;
            self.* = .{ .device = renderer.device, .instance = renderer.instance orelse null, .recipe = recipe, .began_ms = nowMs() };
            // The window may close, and all of it go, while the thread is at work.
            if (self.instance != null) wgpu.wgpuInstanceAddRef(self.instance);
            wgpu.wgpuDeviceAddRef(self.device);
            wgpu.wgpuShaderModuleAddRef(self.recipe.module);
            for (self.recipe.groups()) |layout| wgpu.wgpuBindGroupLayoutAddRef(layout);
            const thread = std.Thread.spawn(.{}, make, .{self}) catch {
                self.make();
                return self;
            };
            thread.detach();
            return self;
        }

        fn make(self: *Self) void {
            defer self.letGo();
            const before = share.alone;
            share.alone = true;
            defer share.alone = before;
            self.errors.begin();
            defer self.errors.end();
            // A scope of the share's may have lain open just then, on another thread, and heard it
            // in this one's place. The reason is the project's to know, so it is refused again: that
            // comes before the driver's compiler.
            for (0..64) |_| {
                const made = self.recipe.make(self.device);
                if (share.isWhole(self.device, self.instance, made)) {
                    self.pipeline = made;
                    break;
                }
                if (made == null) break;
                share.releaseRenderPipeline(made);
                if (self.errors.len > 0) break;
            }
            self.done.set(blocking_io.io());
        }

        /// Milliseconds since it was begun.
        fn age(self: *const Self) u32 {
            return std.math.lossyCast(u32, nowMs() - self.began_ms);
        }

        fn letGo(self: *Self) void {
            if (self.holders.fetchSub(1, .acq_rel) != 1) return;
            if (self.pipeline != null) share.releaseRenderPipeline(self.pipeline);
            for (self.recipe.groups()) |layout| wgpu.wgpuBindGroupLayoutRelease(layout);
            wgpu.wgpuShaderModuleRelease(self.recipe.module);
            wgpu.wgpuDeviceRelease(self.device);
            if (self.instance != null) wgpu.wgpuInstanceRelease(self.instance);
            allocator.destroy(self);
        }
    };
}

fn nowMs() i64 {
    return std.Io.Timestamp.now(blocking_io.io(), .awake).toMilliseconds();
}

/// The files of one kind, which `Of` describes: `what` one is called and the `label` of its modules, how many ways it is
/// drawn (`slots`), what may stand in it (`check`), the engine's part around it (`engineOf`), and what the pipeline of a
/// slot is made from (`Recipe` with its `module` and bind `groups`, `recipeOf`).
pub fn Files(comptime Of: type) type {
    return struct {
        known: std.StringHashMapUnmanaged(File) = .empty,

        const Self = @This();

        /// One way a file is drawn. The module is checked at once, the pipeline is made beside the frames.
        const Slot = struct {
            module: wgpu.WGPUShaderModule = null,
            /// What the compiler says of the module, and in a browser of the pipeline.
            answer: ?*forward.ShaderAnswer = null,
            making: ?*Making(Of.Recipe) = null,
            pipeline: wgpu.WGPURenderPipeline = null,
        };

        /// One that failed stays so until it changes on disk.
        const File = struct {
            text: []u8 = &.{},
            slots: [Of.slots]Slot = @splat(.{}),
            failed: bool = false,

            fn deinit(self: *File, allocator: Allocator) void {
                for (&self.slots) |*slot| {
                    if (slot.answer) |answer| answer.release();
                    if (slot.making) |making| making.letGo();
                    if (slot.pipeline != null) share.releaseRenderPipeline(slot.pipeline);
                    if (slot.module != null) share.releaseShaderModule(slot.module);
                }
                allocator.free(self.text);
            }

            fn read(self: *File, renderer: *WorldRenderer, path: []const u8) !void {
                if (asset_path.escapesProject(path) or asset_path.kindOf(path) != .shader) return error.ExpectedWgsl;
                self.text = renderer.assets.readTextQuiet(renderer.allocator, path, shader_check.max_bytes + 1) orelse return error.UnreadableShader;
                const finding = Of.check(self.text) orelse return;
                log.err("{s}:{d}: {f}", .{ path, finding.line, finding });
                self.failed = true;
            }

            fn compile(self: *File, renderer: *WorldRenderer, index: usize) !void {
                var arena: std.heap.ArenaAllocator = .init(renderer.allocator);
                defer arena.deinit();
                const source = try moduleOf(arena.allocator(), Of.engineOf(renderer, self.text, index), self.text);
                const answer = try forward.ShaderAnswer.create(renderer.allocator);
                self.slots[index].answer = answer;
                answer.push(renderer.device);
                defer answer.pop(renderer.device, renderer.instance);
                self.slots[index].module = forward.createShaderModule(renderer.device, Of.label, source);
            }

            /// Whether the compiler has answered, and takes it.
            fn isAccepted(self: *File, renderer: *WorldRenderer, path: []const u8, index: usize) bool {
                const slot = &self.slots[index];
                const answer = slot.answer orelse return true;
                if (renderer.shaders_unheard or !answer.isIn()) return false;
                defer {
                    answer.release();
                    slot.answer = null;
                }
                self.refuse(renderer, path, index, answer.problem() orelse return true);
                return false;
            }

            fn refuse(self: *File, renderer: *WorldRenderer, path: []const u8, index: usize, message: []const u8) void {
                var arena: std.heap.ArenaAllocator = .init(renderer.allocator);
                defer arena.deinit();
                const told = custom_module.tellWith(arena.allocator(), self.text, Of.engineOf(renderer, self.text, index), message) catch custom_module.Told{ .line = null, .words = Of.what ++ " did not compile" };
                log.err("{s}:{d}: {s}", .{ path, told.line orelse 1, told.words });
                self.giveUp(renderer);
            }

            fn giveUp(self: *File, renderer: *WorldRenderer) void {
                self.failed = true;
                renderer.custom_failures += 1;
            }

            fn pipelineOf(self: *File, renderer: *WorldRenderer, path: []const u8, index: usize, patience_ms: u32) wgpu.WGPURenderPipeline {
                if (self.failed) return null;
                const slot = &self.slots[index];
                if (slot.module == null) self.compile(renderer, index) catch |err| {
                    log.err("{s}:1: cannot load {s} ({s})", .{ path, Of.what, @errorName(err) });
                    self.giveUp(renderer);
                    return null;
                };
                if (!self.isAccepted(renderer, path, index)) return null;
                if (slot.pipeline != null) return slot.pipeline;
                if (comptime builtin.single_threaded) {
                    // A browser compiles beside the page and answers in a later frame.
                    const answer = forward.ShaderAnswer.create(renderer.allocator) catch return null;
                    slot.answer = answer;
                    answer.push(renderer.device);
                    defer answer.pop(renderer.device, renderer.instance);
                    slot.pipeline = Of.recipeOf(renderer, slot.module, index).make(renderer.device);
                    return null;
                }
                const making = slot.making orelse blk: {
                    slot.making = .begin(renderer, Of.recipeOf(renderer, slot.module, index));
                    break :blk slot.making orelse return null;
                };
                if (!meanwhile.waitAtMost(&making.done, patience_ms -| making.age())) {
                    if (!making.told and making.age() > told_after_ms) {
                        making.told = true;
                        log.warn("{s}: the graphics driver is still compiling it after {d} s; the picture goes without it until then", .{ path, making.age() / 1000 });
                    }
                    return null;
                }
                slot.making = null;
                defer making.letGo();
                slot.pipeline = making.pipeline;
                making.pipeline = null;
                if (slot.pipeline == null) self.refuse(renderer, path, index, if (making.errors.len > 0) making.errors.message() else "the graphics driver refused it");
                return slot.pipeline;
            }
        };

        /// Release project files, pending compiler answers and GPU resources.
        pub fn deinit(self: *Self, allocator: Allocator) void {
            var files = self.known.iterator();
            while (files.next()) |file| {
                allocator.free(file.key_ptr.*);
                file.value_ptr.deinit(allocator);
            }
            self.known.deinit(allocator);
            self.* = .{};
        }

        /// The file `key` changed on disk: it is read again when it is next drawn. Pictures are invalidated by the asset
        /// cache.
        pub fn invalidate(self: *Self, allocator: Allocator, key: []const u8) void {
            var removed = self.known.fetchRemove(key) orelse return;
            allocator.free(removed.key);
            removed.value.deinit(allocator);
        }

        /// The pipeline of the file `named` for the way `index` of drawing it, or null: it isn't there `patience_ms` after
        /// it was begun, or never will be (`gaveUp`).
        pub fn pipelineOf(self: *Self, renderer: *WorldRenderer, named: []const u8, index: usize, patience_ms: u32) wgpu.WGPURenderPipeline {
            var path_buffer: [asset_path.max_path_len]u8 = undefined;
            // Remember a refused path as well. Logging it again each frame can
            // drown out the line the project needs to fix.
            const key = asset_path.normalize(&path_buffer, named) orelse named;
            const allocator = renderer.allocator;
            const file = self.known.getOrPut(allocator, key) catch return null;
            if (!file.found_existing) {
                file.key_ptr.* = allocator.dupe(u8, key) catch {
                    _ = self.known.remove(key);
                    return null;
                };
                file.value_ptr.* = .{};
                file.value_ptr.read(renderer, key) catch |err| {
                    log.err("{s}:1: cannot load {s} ({s})", .{ key, Of.what, @errorName(err) });
                    file.value_ptr.failed = true;
                };
                if (file.value_ptr.failed) renderer.custom_failures += 1;
            }
            return file.value_ptr.pipelineOf(renderer, file.key_ptr.*, index, patience_ms);
        }

        /// The same pipeline if it is there already. Nothing is begun.
        pub fn madeOf(self: *const Self, named: []const u8, index: usize) wgpu.WGPURenderPipeline {
            const file = self.find(named) orelse return null;
            return if (file.failed) null else file.slots[index].pipeline;
        }

        /// Whether that pipeline was begun and a whole picture, which waits for it for `whole_ms`, would wait now.
        pub fn isMaking(self: *const Self, named: []const u8, index: usize, whole_ms: u32) bool {
            const file = self.find(named) orelse return false;
            const making = file.slots[index].making orelse return false;
            return !making.done.isSet() and making.age() < whole_ms;
        }

        /// Whether the file `named` will not be drawn as long as it is what it is. Of one that
        /// nobody has asked for yet nothing says so.
        pub fn gaveUp(self: *const Self, named: []const u8) bool {
            const file = self.find(named) orelse return false;
            return file.failed;
        }

        fn find(self: *const Self, named: []const u8) ?*const File {
            var path_buffer: [asset_path.max_path_len]u8 = undefined;
            return self.known.getPtr(asset_path.normalize(&path_buffer, named) orelse named);
        }
    };
}
