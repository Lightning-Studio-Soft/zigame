//! **The console's Lua** (docs/SCRIPTING.md → "The console"):
//! one line evaluated against the live world, in
//! the same sandboxed state the game's scripts run in.
//!
//! Two environments, built once per state by a small Lua prelude and kept in
//! the registry:
//!
//! - **read-only** — what every watch expression and the agent's `eval` tool
//!   see. An unknown global is an entity by name (`Enemy.Transform.position.y`),
//!   `entity("Start Flag")` / `entity(12)` reach any other, `vars.coins` reads a
//!   game variable, `physics.*` the read-only physics questions. There is no
//!   path to a write in it: components come back as snapshots, the entity and
//!   variable proxies refuse `__newindex`, `zigame` is absent, the shared
//!   libraries are read-only proxies (a watch must not be able to redefine
//!   `string.format` for every script), and `math.random` is gone (drawing a
//!   number would shift every number the game draws after it and break replays).
//! - **write** — the person's console line. The same names, plus writes through
//!   the proxies (`Player.Transform = { position = { y = 5 } }`, `vars.coins =
//!   3`), the handle methods (`Player:set(…)`, `:add`, `:remove`), the whole
//!   `zigame` API and globals of its own that last for the session (`speed = 2`).
//!
//! A line is tried as an expression first (`return <line>`) and then as a
//! statement, the way every REPL does. It runs under the runtime's instruction
//! budget and memory cap, with no current instance (so `zigame.after` and
//! friends refuse: a console line owns no timers). Nothing it does is a script
//! failure: an error comes back as text named `console:1:` and never reaches
//! `takeErrors`.
const std = @import("std");
const zlua = @import("zlua");
const runtime_mod = @import("runtime.zig");
const bindings = @import("bindings.zig");
const errors_mod = @import("errors.zig");

const ScriptRuntime = runtime_mod.ScriptRuntime;
const Lua = zlua.Lua;

/// Longest rendered answer; a longer one ends in `…`.
pub const max_output: usize = 2048;
/// Longest line the console compiles.
pub const max_source: usize = 2048;

/// Which environment a line runs in.
pub const Mode = enum { read_only, write };

/// What a line produced: the rendered values (`""` for a statement) or the Lua
/// error, in the caller's buffer.
pub const Outcome = struct {
    ok: bool,
    text: []const u8,
};

/// The registry refs of the two environments and the renderer, built on the
/// first evaluation. Belongs to whoever owns the runtime (the Session); the
/// refs die with the Lua state, so there is nothing to free.
pub const Envs = struct {
    read_only: i32 = zlua.no_ref,
    write: i32 = zlua.no_ref,
    render: i32 = zlua.no_ref,
    /// The prelude failed once; the reason is logged and every line says so.
    broken: bool = false,
};

/// Built in Lua because it is Lua: proxies, metatables and a renderer. It is
/// called once with the shared base environment and the entity method table,
/// and answers the read-only environment, the write environment and the
/// renderer. Everything in it is a local; it defines no global anywhere.
const prelude =
    \\local base, methods = ...
    \\local zigame = base.zigame
    \\local world, vars_api, physics, crowd_api, net_api, fight_api = zigame.world, zigame.vars, zigame.physics, zigame.crowd, zigame.net, zigame.fight
    \\local camera_api, animation_api, tilemap_api, ui_api, audio_api, particles_api, time_api, nav_api = zigame.camera, zigame.animation, zigame.tilemap, zigame.ui, zigame.audio, zigame.particles, zigame.time, zigame.nav
    \\local planet_api, terrain_api, water_api, cloth_api = zigame.planet, zigame.terrain, zigame.water, zigame.cloth
    \\local setmetatable, getmetatable, rawget, rawset = base.setmetatable, base.getmetatable, base.rawget, base.rawset
    \\local type, tostring, pairs, ipairs, select, error = base.type, base.tostring, base.pairs, base.ipairs, base.select, base.error
    \\local string, table, math = base.string, base.table, base.math
    \\
    \\-- The real handle behind each proxy (weak keys: a proxy nobody holds goes).
    \\local handles = setmetatable({}, { __mode = "k" })
    \\
    \\local function readonly(library, name)
    \\  return setmetatable({}, {
    \\    __index = library,
    \\    __newindex = function() error(name .. " is read-only in the console", 2) end,
    \\    __metatable = false,
    \\  })
    \\end
    \\
    \\local function refuse(what)
    \\  error("read-only: " .. what .. " (watches and the agent's eval never change the game; type it in the console to change it)", 3)
    \\end
    \\
    \\local function entity_meta(writable)
    \\  local allowed = writable and {
    \\    get = true, has = true, set = true, add = true, remove = true,
    \\    parent = true, set_parent = true, children = true, find_child = true,
    \\    world_position = true, world_rotation = true, destroy_tree = true,
    \\    position = true, rotation = true, scale = true,
    \\    set_position = true, set_rotation = true, set_scale = true,
    \\  } or {
    \\    get = true, has = true, parent = true, children = true,
    \\    find_child = true, world_position = true, world_rotation = true,
    \\    position = true, rotation = true, scale = true,
    \\  }
    \\  return {
    \\    __index = function(proxy, key)
    \\      if key == "name" then return handles[proxy].name end
    \\      if allowed[key] then return methods[key] end
    \\      if methods[key] then refuse(tostring(key) .. " writes") end
    \\      return methods.get(proxy, key)
    \\    end,
    \\    __newindex = function(proxy, key, value)
    \\      if not writable then refuse("cannot set " .. tostring(key)) end
    \\      if methods.has(proxy, key) then methods.set(proxy, key, value) else methods.add(proxy, key, value) end
    \\    end,
    \\    __tostring = function(proxy) return tostring(handles[proxy]) end,
    \\    __eq = function(left, right) return rawget(left, "id") == rawget(right, "id") end,
    \\    __metatable = false,
    \\  }
    \\end
    \\local metas = { [false] = entity_meta(false), [true] = entity_meta(true) }
    \\
    \\local function wrap(handle, writable)
    \\  if handle == nil then return nil end
    \\  local proxy = setmetatable({ id = rawget(handle, "id") }, metas[writable])
    \\  handles[proxy] = handle
    \\  return proxy
    \\end
    \\
    \\local function finder(writable)
    \\  return function(key)
    \\    if type(key) == "number" then
    \\      for _, handle in ipairs(world.entities()) do
    \\        if rawget(handle, "id") == key then return wrap(handle, writable) end
    \\      end
    \\      return nil
    \\    end
    \\    if type(key) ~= "string" then return nil end
    \\    return wrap(world.find(key), writable)
    \\  end
    \\end
    \\
    \\local function vars_proxy(writable)
    \\  return setmetatable({}, {
    \\    __index = function(_, name) return vars_api.get(name) end,
    \\    __newindex = function(_, name, value)
    \\      if not writable then refuse("cannot set vars." .. tostring(name)) end
    \\      vars_api.set(name, value)
    \\    end,
    \\    __metatable = false,
    \\  })
    \\end
    \\
    \\local shared = { "assert", "error", "ipairs", "next", "pairs", "pcall", "rawequal", "rawget",
    \\  "rawlen", "select", "tonumber", "tostring", "type", "xpcall", "_VERSION" }
    \\
    \\local function make_env(writable)
    \\  local env = {}
    \\  for _, name in ipairs(shared) do env[name] = base[name] end
    \\  env.string = readonly(string, "string")
    \\  env.table = readonly(table, "table")
    \\  env.utf8 = readonly(base.utf8, "utf8")
    \\  local entity = finder(writable)
    \\  env.entity = entity
    \\  env.vars = vars_proxy(writable)
    \\  if writable then
    \\    env.math = readonly(math, "math")
    \\    env.zigame = zigame
    \\    env.print = base.print
    \\    env.setmetatable = setmetatable
    \\    env.getmetatable = getmetatable
    \\    env.rawset = rawset
    \\    env.coroutine = readonly(base.coroutine, "coroutine")
    \\  else
    \\    local calm = {}
    \\    for key, value in pairs(math) do
    \\      if key ~= "random" and key ~= "randomseed" then calm[key] = value end
    \\    end
    \\    env.math = readonly(calm, "math")
    \\    env.physics = readonly({
    \\      velocity = physics.velocity, get_velocity = physics.get_velocity,
    \\      angular_velocity = physics.angular_velocity, get_angular_velocity = physics.get_angular_velocity,
    \\      gravity = physics.gravity,
    \\      is_grounded = physics.is_grounded, is_crouched = physics.is_crouched, ground = physics.ground, wall = physics.wall,
    \\      raycast = physics.raycast, raycast_all = physics.raycast_all,
    \\      sphere_cast = physics.sphere_cast,
    \\      overlap_sphere = physics.overlap_sphere, overlap_box = physics.overlap_box,
    \\      overlaps = physics.overlaps, joint = physics.joint, vehicle = physics.vehicle,
    \\    }, "physics")
    \\    -- The crowd's questions (docs/SCALE.md): `crowd.count(Swarm)` as a watch.
    \\    env.crowd = readonly({
    \\      count = crowd_api.count, in_radius = crowd_api.in_radius, in_cone = crowd_api.in_cone,
    \\      count_in = crowd_api.count_in, raycast = crowd_api.raycast, unit = crowd_api.unit,
    \\      nearest = crowd_api.nearest, stats = crowd_api.stats, flow_at = crowd_api.flow_at,
    \\    }, "crowd")
    \\    -- Read-only multiplayer inspection (`net.is_networked()`, `net.rtt()`, `net.local_slot()`).
    \\    env.net = readonly({
    \\      is_networked = net_api.is_networked, is_host = net_api.is_host,
    \\      role = net_api.role, model = net_api.model, state = net_api.state, note = net_api.note,
    \\      local_slot = net_api.local_slot, peer_count = net_api.peer_count,
    \\      rtt = net_api.rtt, players = net_api.players,
    \\    }, "net")
    \\    -- Read-only fighting-game inspection (`fight.state(P1)`, `fight.stage(Stage)`).
    \\    env.fight = readonly({
    \\      state = fight_api.state, stage = fight_api.stage, projectiles = fight_api.projectiles,
    \\    }, "fight")
    \\    env.camera = readonly({
    \\      world_to_screen = camera_api.world_to_screen, screen_to_ray = camera_api.screen_to_ray,
    \\      viewport_size = camera_api.viewport_size,
    \\    }, "camera")
    \\    env.animation = readonly({
    \\      duration = animation_api.duration, clips = animation_api.clips, bones = animation_api.bones,
    \\      is_finished = animation_api.is_finished, bone_transform = animation_api.bone_transform,
    \\      layer = animation_api.layer, state = animation_api.state, param = animation_api.param,
    \\      limb = animation_api.limb,
    \\    }, "animation")
    \\    env.tilemap = readonly({
    \\      get = tilemap_api.get, world_to_cell = tilemap_api.world_to_cell,
    \\      cell_to_world = tilemap_api.cell_to_world,
    \\    }, "tilemap")
    \\    env.ui = readonly({
    \\      shown = ui_api.shown, focus = ui_api.focus, get_text = ui_api.get_text, value = ui_api.value,
    \\    }, "ui")
    \\    env.audio = readonly({
    \\      get_bus_volume = audio_api.get_bus_volume, is_bus_paused = audio_api.is_bus_paused,
    \\      is_playing = audio_api.is_playing,
    \\    }, "audio")
    \\    env.particles = readonly({
    \\      count = particles_api.count,
    \\    }, "particles")
    \\    env.world = readonly({
    \\      find = world.find, get = world.get, entities = world.entities,
    \\      find_by_tag = world.find_by_tag, find_with = world.find_with,
    \\      find_in_radius = world.find_in_radius, get_many = world.get_many,
    \\    }, "world")
    \\    env.time = readonly({
    \\      elapsed = time_api.elapsed, tick = time_api.tick, scale = time_api.scale,
    \\    }, "time")
    \\    env.nav = readonly({
    \\      find_path = nav_api.find_path, state = nav_api.state, nearest = nav_api.nearest,
    \\      route = nav_api.route, distance = nav_api.distance, can_reach = nav_api.can_reach,
    \\      best_spot = nav_api.best_spot,
    \\    }, "nav")
    \\    env.planet = readonly({
    \\      density = planet_api.density, ground = planet_api.ground, up = planet_api.up,
    \\      biome = planet_api.biome, normal = planet_api.normal,
    \\      structures = planet_api.structures, nearest_structure = planet_api.nearest_structure,
    \\    }, "planet")
    \\    env.terrain = readonly({
    \\      height = terrain_api.height, normal = terrain_api.normal,
    \\    }, "terrain")
    \\    env.water = readonly({
    \\      height = water_api.height, depth = water_api.depth, at = water_api.at,
    \\    }, "water")
    \\    env.cloth = readonly({
    \\      stats = cloth_api.stats, particle = cloth_api.particle,
    \\    }, "cloth")
    \\  end
    \\  return setmetatable(env, {
    \\    __index = function(_, key) return entity(key) end,
    \\    __newindex = function(table_, key, value)
    \\      if not writable then refuse("cannot define " .. tostring(key)) end
    \\      rawset(table_, key, value)
    \\    end,
    \\    __metatable = false,
    \\  })
    \\end
    \\
    \\local function number(value)
    \\  if value ~= value then return "nan" end
    \\  if value == math.huge then return "inf" end
    \\  if value == -math.huge then return "-inf" end
    \\  if math.type(value) == "integer" then return tostring(value) end
    \\  if value == math.floor(value) and math.abs(value) < 1e15 then return string.format("%d", value) end
    \\  local text = string.format("%.4f", value):gsub("0+$", ""):gsub("%.$", "")
    \\  if text == "-0" then text = "0" end
    \\  return text
    \\end
    \\
    \\local render
    \\local function key_order(left, right)
    \\  local lt, rt = type(left), type(right)
    \\  if lt ~= rt then return lt < rt end
    \\  if lt == "number" or lt == "string" then return left < right end
    \\  return tostring(left) < tostring(right)
    \\end
    \\local function render_table(value, depth)
    \\  if getmetatable(value) == false then return tostring(value) end
    \\  local x, y = rawget(value, "x"), rawget(value, "y")
    \\  if type(x) == "number" and type(y) == "number" then
    \\    local lanes = { number(x), number(y) }
    \\    local z, w = rawget(value, "z"), rawget(value, "w")
    \\    if type(z) == "number" then lanes[#lanes + 1] = number(z) end
    \\    if type(w) == "number" then lanes[#lanes + 1] = number(w) end
    \\    return "(" .. table.concat(lanes, ", ") .. ")"
    \\  end
    \\  if depth >= 2 then return "{…}" end
    \\  local keys = {}
    \\  for key in pairs(value) do keys[#keys + 1] = key end
    \\  table.sort(keys, key_order)
    \\  local parts = {}
    \\  for index, key in ipairs(keys) do
    \\    if index > 12 then parts[#parts + 1] = "…" break end
    \\    local label = (type(key) == "string" and key:match("^[%a_][%w_]*$")) and key or ("[" .. render(key, depth + 1) .. "]")
    \\    parts[#parts + 1] = label .. " = " .. render(value[key], depth + 1)
    \\  end
    \\  return "{" .. table.concat(parts, ", ") .. "}"
    \\end
    \\render = function(value, depth)
    \\  local kind = type(value)
    \\  if kind == "number" then return number(value) end
    \\  if kind == "string" then return string.format("%q", value) end
    \\  if kind == "table" then return render_table(value, depth) end
    \\  return tostring(value)
    \\end
    \\local function render_all(...)
    \\  local count = select("#", ...)
    \\  local out = {}
    \\  for index = 1, count do out[index] = render((select(index, ...)), 0) end
    \\  return table.concat(out, ", ")
    \\end
    \\
    \\return make_env(false), make_env(true), render_all
;

/// Evaluate `source` in `mode` and render the answer into `out`. Never fails:
/// every problem — a syntax error, a runtime error, a runaway loop, the
/// memory cap — is an `Outcome` with `ok = false` and the reason as text.
pub fn evaluate(runtime: *ScriptRuntime, envs: *Envs, source: []const u8, mode: Mode, out: []u8) Outcome {
    if (!ensure(runtime, envs)) return failure(out, "the console could not start (see the log)");
    const trimmed = std.mem.trim(u8, source, " \t\r\n");
    if (trimmed.len == 0) return .{ .ok = true, .text = out[0..0] };
    if (trimmed.len > max_source) return failure(out, "the line is too long for the console");

    const lua = runtime.lua;
    const top = lua.getTop();
    defer lua.setTop(top);
    lua.pushFunction(zlua.wrap(bindings.messageHandler));
    const handler = top + 1;

    // Expression first, statement second: `1 + 2` answers 3, `x = 1` runs.
    var expression: [max_source + 8]u8 = undefined;
    const as_return = std.fmt.bufPrint(&expression, "return {s}", .{trimmed}) catch unreachable;
    const previous_strict = runtime.limiter.strict;
    runtime.limiter.strict = true;
    defer runtime.limiter.strict = previous_strict;
    lua.loadBuffer(as_return, "=console", .text) catch {
        lua.pop(1);
        lua.loadBuffer(trimmed, "=console", .text) catch {
            const text = lua.toString(-1) catch "syntax error";
            return failure(out, text);
        };
    };
    runtime.pushRef(switch (mode) {
        .read_only => envs.read_only,
        .write => envs.write,
    });
    _ = lua.setUpvalue(handler + 1, 1) catch return failure(out, "the line has no environment to run in");

    const previous_current = runtime.current;
    runtime.current = null;
    defer runtime.current = previous_current;
    // Read-only is enforced by every binding that writes, whatever handle the
    // line reached it through (`bindings.refuseReadOnly`).
    const previous_read_only = runtime.read_only;
    runtime.read_only = mode == .read_only;
    defer runtime.read_only = previous_read_only;
    runtime.resetBudget(lua);
    lua.protectedCall(.{ .args = 0, .results = zlua.mult_return, .msg_handler = handler }) catch {
        const combined = lua.toString(-1) catch "the line failed";
        return failure(out, errors_mod.splitTraceback(combined).message);
    };

    // Everything above the handler is a result; hand them to the renderer.
    const results = lua.getTop() - handler;
    runtime.pushRef(envs.render);
    lua.insert(handler + 1);
    runtime.resetBudget(lua);
    lua.protectedCall(.{ .args = results, .results = 1, .msg_handler = handler }) catch {
        const combined = lua.toString(-1) catch "the answer could not be shown";
        return failure(out, errors_mod.splitTraceback(combined).message);
    };
    const text = lua.toString(-1) catch "";
    return .{ .ok = true, .text = copyInto(out, text) };
}

/// Run the prelude once per state. False when it failed (logged once).
fn ensure(runtime: *ScriptRuntime, envs: *Envs) bool {
    if (envs.render != zlua.no_ref) return true;
    if (envs.broken) return false;
    const lua = runtime.lua;
    const top = lua.getTop();
    defer lua.setTop(top);
    lua.pushFunction(zlua.wrap(bindings.messageHandler));
    const handler = top + 1;
    lua.loadBuffer(prelude, "=console-prelude", .text) catch {
        log.err("console prelude: {s}", .{lua.toString(-1) catch "syntax error"});
        envs.broken = true;
        return false;
    };
    runtime.pushRef(runtime.base_ref);
    runtime.pushRef(runtime.entity_methods_ref);
    runtime.resetBudget(lua);
    lua.protectedCall(.{ .args = 2, .results = 3, .msg_handler = handler }) catch {
        log.err("console prelude: {s}", .{lua.toString(-1) catch "failed"});
        envs.broken = true;
        return false;
    };
    envs.render = runtime.takeRef();
    envs.write = runtime.takeRef();
    envs.read_only = runtime.takeRef();
    return true;
}

fn failure(out: []u8, text: []const u8) Outcome {
    return .{ .ok = false, .text = copyInto(out, text) };
}

/// `text` into `out`, cut at a UTF-8 boundary with `…` when it does not fit.
fn copyInto(out: []u8, text: []const u8) []const u8 {
    if (text.len <= out.len) {
        @memcpy(out[0..text.len], text);
        return out[0..text.len];
    }
    const ellipsis = "…";
    if (out.len < ellipsis.len) return out[0..0];
    var cut = out.len - ellipsis.len;
    while (cut > 0 and (text[cut] & 0xC0) == 0x80) cut -= 1;
    @memcpy(out[0..cut], text[0..cut]);
    @memcpy(out[cut..][0..ellipsis.len], ellipsis);
    return out[0 .. cut + ellipsis.len];
}

const log = @import("../util/log.zig").scoped(.script);

test {
    _ = @import("console_tests.zig");
}
