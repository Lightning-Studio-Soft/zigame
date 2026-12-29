//! **A `/` command for every ops door**: `/spawn Cube`,
//! `/set 12 Transform {"position":[0,2,0]}`, `/select @enemy`, `/theme pixel`,
//! `/vars set score 0` — typed in the chat composer, run straight against the
//! session, no agent turn and no cost.
//!
//! Three things are shared with the other doors rather than rewritten:
//!
//!  - **The table.** Every row names the `api.tools` capability it runs; the
//!    popup's one-line description is that tool's own first sentence, and the
//!    table test (`slash_commands_tests.zig`) fails when a tool has neither a
//!    row, a built-in command of the same name, nor a reasoned entry in
//!    `excluded` — a new tool cannot be forgotten. The person-only ops
//!    (`api.forbidden_tool_names`) are held to the same rule.
//!  - **The argument parser.** A slash command's words go through
//!    `args.parseWords`, the command line's own parser: the same `--at 1,0,2`,
//!    `--parent 3`, `--space local`, refused for the same bad values. Only what
//!    a shell does for the CLI — splitting one line into words — is done here
//!    (`splitWords`), and positional words take the type the tool's JSON Schema
//!    gives them.
//!  - **The implementation.** The arguments become the tool's JSON arguments
//!    and run through `mcp/tools.call`, the handler the agent's call reaches, so
//!    the validation and the answer are word for word what the agent gets.
//!
//! What is the person's own is kept theirs: a tool the table marks
//! `requires_user_interaction` (a download, a script, signing, …) and every
//! delete the person types (`/destroy`, `/delete_scene`, … — `.confirm`; the
//! agent's own project edits run without a card since D48) answers first,
//! which the chat pane shows as the same approval card the agent's call
//! would pass through; rollback, a fork switch and restoring kept-aside files
//! go to the history's own confirmation card. A command that wrote files
//! while the scene is stopped makes one `edit:` checkpoint captioned with what
//! was typed, so Undo takes it back.
const std = @import("std");
const api = @import("../ops/api.zig");
const args = @import("../cli/args.zig");
const effect_args = @import("../cli/effect_args.zig");
const mcp_tools = @import("../mcp/tools.zig");
const history_cards = @import("history_cards.zig");
const checkpoint_ops = @import("../ops/checkpoint_ops.zig");
const edit_trail_ops = @import("../ops/edit_trail_ops.zig");
const ops_mod = @import("../ops/ops.zig");
const permissions = @import("../project/permissions.zig");
const permission_ops = @import("../ops/permission_ops.zig");
const agent_mod = @import("../agent/agent.zig");
const model_names = @import("../agent/model_names.zig");

const Allocator = std.mem.Allocator;
const Session = ops_mod.Session;
const Invocation = args.Invocation;
const Value = std.json.Value;
const ObjectMap = std.json.ObjectMap;

// ─── The flags ─────────────────────────────────────────────────────────────

/// **A command-line flag**, named by the `args.Invocation` field the CLI's
/// parser fills for it. A row maps the flags it takes onto its tool's
/// arguments (`OptionMap`); any other flag is refused with its name rather
/// than silently ignored.
pub const Option = enum {
    at_position,
    at,
    parent,
    name,
    standing,
    index,
    local,
    absolute,
    flat,
    sheet,
    group,
    clear,
    space,
    kind,
    onto,
    out,
    component,
    field,
    keys,
    negative_keys,
    mouse_buttons,
    pad_buttons,
    negative_pad_buttons,
    pad_axes,
    dead_zone,
    invert,
    scale,
    from,
    limit,
    low,
    high,
    pad,
    seconds,
    in_seconds,
    volume,
    pitch,
    bus,
    size,
    scene,
    frames,
    frame,
    memory,
    compare,
    write_baseline,
    baseline,
    runs,
    reason,
    chrome_trace,
    targets,
    bump,
    max,
    until,
    since,
    entity,
    camera,
    filter,
    force,
    sign,
    stage,
    params,
    spawn,
    file,
    views,
    to,
    object,
    background,
    radius,
    turn,
    peers,
    players,
    net_model,
    latency,
    jitter,
    loss,
    seed,
    move,
    clips,
    clip,
    fps,
    strength,
    balance,
    limp,
    recover,
    release,
    only,
    instead,
    limb,
    ease,
    save_as,
    bones,
    turns,
    stride,
    feet,
    hands,
    detail,
    into,
    kinds,
    within,
    fit_height,
    mass,
    with_body,
    license,
    author,
    source,
    title,
    attribution,
    remove,
    music_key,
    tempo,
    bars,
    intro_bars,
    instruments,
    lead,
    preview,
    merge_plan,
    merge_take,
    merge_files,
    merge_entities,
    components,
    // Those of an effect (`cli/effect_args.zig`).
    like,
    set,
    light,
    motion,
    lift,
    fluid,
    cells,
    side,
    start,
    replace,
    no_strip,
    simple,

    /// The flag as a person types it.
    pub fn flag(self: Option) []const u8 {
        return switch (self) {
            .at_position, .at => "--at",
            .parent => "--parent",
            .name => "--name",
            .standing => "--standing",
            .index => "--index",
            .local => "--local",
            .absolute => "--absolute",
            .flat => "--flat",
            .sheet => "--sheet",
            .group => "--group",
            .clear => "--clear",
            .space => "--space",
            .kind => "--kind",
            .onto => "--onto",
            .out => "--out",
            .component => "--component",
            .field => "--field",
            .keys => "--keys",
            .negative_keys => "--negative-keys",
            .mouse_buttons => "--mouse",
            .pad_buttons => "--buttons",
            .negative_pad_buttons => "--negative-buttons",
            .pad_axes => "--axes",
            .dead_zone => "--dead-zone",
            .invert => "--invert",
            .scale => "--scale",
            .from => "--from",
            .limit => "--limit",
            .low => "--low",
            .high => "--high",
            .pad => "--pad",
            .seconds => "--seconds",
            .in_seconds => "--in",
            .volume => "--volume",
            .pitch => "--pitch",
            .bus => "--bus",
            .size => "--size",
            .scene => "--scene",
            .frames => "--frames",
            .frame => "--frame",
            .memory => "--memory",
            .compare => "--compare",
            .write_baseline => "--write-baseline",
            .baseline => "--baseline",
            .runs => "--runs",
            .reason => "--reason",
            .chrome_trace => "--chrome-trace",
            .targets => "--targets",
            .bump => "--bump",
            .max => "--max",
            .until => "--until",
            .since => "--since",
            .entity => "--entity",
            .camera => "--camera",
            .filter => "--filter",
            .force => "--force",
            .sign => "--sign",
            .stage => "--stage",
            .params => "--params",
            .spawn => "--spawn",
            .file => "--file",
            .views => "--views",
            .to => "--to",
            .object => "--object",
            .background => "--background",
            .radius => "--radius",
            .turn => "--turn",
            .peers => "--peers",
            .players => "--players",
            .net_model => "--model",
            .latency => "--latency",
            .jitter => "--jitter",
            .loss => "--loss",
            .seed => "--seed",
            .move => "--move",
            .clips => "--clips",
            .clip => "--clip",
            .fps => "--fps",
            .strength => "--strength",
            .balance => "--balance",
            .limp => "--limp",
            .recover => "--recover",
            .release => "--release",
            .only => "--only",
            .instead => "--instead",
            .limb => "--limb",
            .ease => "--ease",
            .save_as => "--save-as",
            .bones => "--bones",
            .turns => "--turns",
            .stride => "--stride",
            .feet => "--feet",
            .hands => "--hands",
            .detail => "--detail",
            .into => "--into",
            .kinds => "--kinds",
            .within => "--within",
            .fit_height => "--fit-height",
            .mass => "--mass",
            .with_body => "--body",
            .license => "--license",
            .author => "--author",
            .source => "--source",
            .title => "--title",
            .attribution => "--attribution",
            .remove => "--remove",
            .music_key => "--key",
            .tempo => "--tempo",
            .bars => "--bars",
            .intro_bars => "--intro",
            .instruments => "--instruments",
            .lead => "--lead",
            .preview => "--preview",
            .merge_plan => "--plan",
            .merge_take => "--take",
            .merge_files => "--files",
            .merge_entities => "--entities",
            .components => "--components",
            .cells => "--sheet",
            .no_strip => "--no-strip",
            inline .like, .set, .light, .motion, .lift, .fluid, .side, .start, .replace, .simple => |own| "--" ++ @tagName(own),
        };
    }

    /// Whether the parsed words named this flag.
    pub fn given(self: Option, invocation: *const Invocation) bool {
        return switch (self) {
            .at_position => invocation.at_position != null,
            .at => invocation.at != null,
            .parent => invocation.parent != null,
            .name => invocation.name != null,
            .standing => invocation.standing,
            .index => invocation.index != null,
            .local => invocation.local,
            .absolute => invocation.absolute,
            .flat => invocation.flat,
            .sheet => invocation.sheet,
            .group => invocation.group != null,
            .clear => invocation.clear,
            .space => invocation.space != .world,
            .kind => invocation.kind != null,
            .onto => invocation.onto != null,
            .out => invocation.out != null,
            .component => invocation.component != null,
            .field => invocation.field != null,
            .keys => invocation.keys != null,
            .negative_keys => invocation.negative_keys != null,
            .mouse_buttons => invocation.mouse_buttons != null,
            .pad_buttons => invocation.pad_buttons != null,
            .negative_pad_buttons => invocation.negative_pad_buttons != null,
            .pad_axes => invocation.pad_axes != null,
            .dead_zone => invocation.dead_zone != null,
            .invert => invocation.invert,
            .scale => invocation.scale_given,
            .from => invocation.from != null,
            .limit => invocation.limit != null,
            .low => invocation.low != null,
            .high => invocation.high != null,
            .pad => invocation.pad != null,
            .seconds => invocation.seconds != null,
            .in_seconds => invocation.in_seconds != null,
            .volume => invocation.volume != null,
            .pitch => invocation.pitch != null,
            .bus => invocation.bus != null,
            .size => invocation.width != null,
            .scene => invocation.scene != null,
            .frames => invocation.frames != null,
            .frame => invocation.frame != null,
            .memory => invocation.memory,
            .compare => invocation.compare,
            .write_baseline => invocation.write_baseline,
            .baseline => invocation.baseline != null,
            .runs => invocation.runs != null,
            .reason => invocation.reason != null,
            .chrome_trace => invocation.chrome_trace != null,
            .targets => invocation.targets != null,
            .bump => invocation.bump != .none or invocation.release_version != null,
            .max => invocation.max != null,
            .until => invocation.until != null,
            .since => invocation.since != null,
            .entity => invocation.entity != null,
            .camera => invocation.camera != .game or invocation.camera_bookmark != null,
            .filter => invocation.filter != null,
            .force => invocation.force,
            .sign => invocation.sign,
            .stage => invocation.stage != null,
            .params => invocation.params != null,
            .spawn => invocation.spawn != null,
            .file => invocation.file != null,
            .views => invocation.views != null,
            .to => invocation.to != null,
            .object => invocation.object != null,
            .background => invocation.background,
            .radius => invocation.radius != null,
            .turn => invocation.turn_degrees != null,
            .peers => invocation.peers != null,
            .players => invocation.players != null,
            .net_model => invocation.net_model != null,
            .latency => invocation.latency_ms != null,
            .jitter => invocation.jitter_ms != null,
            .loss => invocation.loss_percent != null,
            .seed => invocation.seed != null,
            .move => invocation.move != null,
            .clips => invocation.clips != null,
            .clip => invocation.clip != null,
            .fps => invocation.fps != null,
            .strength => invocation.strength != null,
            .balance => invocation.balance != null,
            .limp => invocation.limp,
            .recover => invocation.recover,
            .release => invocation.release,
            .only => invocation.only,
            .instead => invocation.instead != null,
            .limb => invocation.limb != null,
            .ease => invocation.ease != null,
            .save_as => invocation.save_as != null,
            .bones => invocation.bones != null,
            .turns => invocation.turns != null,
            .stride => invocation.stride != null,
            .feet => invocation.feet != null,
            .hands => invocation.hands != null,
            .detail => invocation.detail,
            .into => invocation.into != null,
            .kinds => invocation.kinds != null,
            .within => invocation.within != null,
            .fit_height => invocation.fit_height != null,
            .mass => invocation.mass != null,
            .with_body => invocation.with_body,
            .license => invocation.license != null,
            .author => invocation.author != null,
            .source => invocation.source != null,
            .title => invocation.title != null,
            .attribution => invocation.attribution != null,
            .remove => invocation.remove,
            .music_key => invocation.music_key != null,
            .tempo => invocation.tempo != null,
            .bars => invocation.bars != null,
            .intro_bars => invocation.intro_bars != null,
            .instruments => invocation.instruments != null,
            .lead => invocation.lead != null,
            .preview => invocation.preview,
            .merge_plan => invocation.merge_plan,
            .merge_take => invocation.merge_take != null,
            .merge_files => invocation.merge_files != null,
            .merge_entities => invocation.merge_entities != null,
            .components => invocation.components != null,
            .cells => invocation.effect.given(.sheet),
            inline .like, .set, .light, .motion, .lift, .fluid, .side, .start, .replace, .no_strip, .simple => |own| invocation.effect.given(@field(effect_args.Flag, @tagName(own))),
        };
    }
};

/// One flag a row takes, and the tool argument it becomes.
pub const OptionMap = struct {
    option: Option,
    property: []const u8,
};

fn opt(option: Option, property: []const u8) OptionMap {
    return .{ .option = option, .property = property };
}

// ─── The table ─────────────────────────────────────────────────────────────

/// How a row turns its words into arguments.
pub const Builder = enum {
    /// Positional words fill `positionals` in order, typed by the tool's JSON
    /// Schema; a `{…}` word fills the next object-typed slot or, when there is
    /// none, is merged into the arguments as-is; flags come from `options`.
    generic,
    /// `set_variable`: the value is a number, `true`/`false`, or a word.
    variable,
    /// `vars [ls] | set <name> <value> | add <name> <number>` — the CLI's
    /// `zigame vars` group, word for word.
    vars,
    /// `show|hide|only <layer,…>` or `view <name>` for `set_debug_draw`.
    debug_draw,
    /// `/checkpoint <caption>`: a checkpoint of the person's own, `edit:`.
    checkpoint,
    /// `/weather rain --in 10`: `set_environment`'s `weather`.
    weather,
    /// `/play_look "90 up:hold" "jump until=landed"`: a word for each moment, the
    /// same words `zigame play-look` takes.
    moments,
};

/// A person-only op (`api.forbidden_tool_names`): never an agent tool, and so
/// never behind `mcp/tools.call`. Each tag's name is the forbidden name.
pub const Person = enum {
    rollback,
    return_to_latest,
    switch_to,
    make_main_line,
    keep_both,
    delete_version,
    restore_aside,
    redo,
    discard_play_changes,
    delete_scene,
    upload_release,
    connect_itch,
    list_permissions,
    remove_permission,
    reset_permissions,
    /// Always allow or always deny one tool: `/allow_permission`,
    /// `/deny_permission`.
    add_permission,
    /// `/bypass_permissions on|off`: on opens the Permissions page,
    /// whose confirmation is the only way on from the editor.
    set_permission_bypass,
    /// Set up Blender: the setup card in the chat.
    setup_blender,
    /// Set up a coding agent: its card in the chat (`agent_card.zig`).
    setup_agent,
    /// `/turbo <policy>|off`: Turbo mode, the policy answering every prompt
    /// while no one is at the keyboard (`chat_turbo.zig`).
    turbo,
    /// `/lane_rm <name>`: take a lane away (D54 (8)), behind its confirmation.
    lane_rm,
    /// `/lane_keep [max] [on|off]`: the person's kept-copies settings
    /// (how many lane copies are kept, and whether they are uploaded).
    lane_keep,
};

/// Whether a successful command is followed by an `edit:` checkpoint.
pub const Checkpoint = enum {
    /// When the tool mutates (`api.Tool.mutates`) and the scene is stopped.
    auto,
    /// Never: what it changes is live session state (play, the selection, a
    /// bus's gain) or git refs, not a file a checkpoint could hold.
    never,
    /// Always when stopped: a person-only op that deletes a file.
    always,
};

/// One `/` command.
pub const Command = struct {
    /// What follows the `/`.
    name: []const u8,
    /// The `api.tools` row it runs; "" for a person-only op.
    tool: []const u8 = "",
    /// Shown by `--help` and a usage error.
    usage: []const u8,
    /// The popup's one-liner; "" takes the tool description's first sentence.
    help: []const u8 = "",
    /// The tool arguments positional words fill, in order.
    positionals: []const []const u8 = &.{},
    /// How many of `positionals` must be given.
    required: u8 = 0,
    /// The last positional takes every remaining word: joined by one space for
    /// a string, one item each for an array.
    rest: bool = false,
    /// The whole text after the name is the one positional, untouched (a Lua
    /// expression keeps its quotes).
    raw: bool = false,
    options: []const OptionMap = &.{},
    builder: Builder = .generic,
    person: ?Person = null,
    checkpoint: Checkpoint = .auto,
    /// Ask first even though the tool does not say so (a person-only delete).
    confirm: bool = false,
};

/// The credit flags every asset row takes (docs/ASSETS.md -> "Credits and
/// licences").
const credit_options = [_]OptionMap{ opt(.license, "license"), opt(.author, "author"), opt(.source, "source"), opt(.title, "title"), opt(.attribution, "attribution") };

/// What `/import_assets` and `/fetch_asset` take.
const kit_options = [_]OptionMap{ opt(.into, "into"), opt(.kinds, "kinds"), opt(.within, "within"), opt(.fit_height, "fit_height") } ++ credit_options;

/// Every `/` command beyond the built-ins (`mentions.commands`), in the order
/// the popup lists them.
pub const commands = [_]Command{
    // ─── Entities ──────────────────────────────────────────────────────────
    .{ .name = "spawn", .tool = "spawn", .usage = "/spawn <name> [components-json] [--parent <entity>]", .positionals = &.{ "name", "components" }, .required = 1, .options = &.{opt(.parent, "parent")} },
    .{ .name = "set", .tool = "set_component", .usage = "/set <entity> <Component> <fields-json>", .help = "Set some fields of one component (set_component).", .positionals = &.{ "entity", "component", "fields" }, .required = 3 },
    .{ .name = "set_component", .tool = "set_component", .usage = "/set_component <entity> <Component> <fields-json>", .positionals = &.{ "entity", "component", "fields" }, .required = 3 },
    .{ .name = "remove_component", .tool = "remove_component", .usage = "/remove_component <entity> <Component>", .positionals = &.{ "entity", "component" }, .required = 2 },
    .{ .name = "rename", .tool = "rename", .usage = "/rename <entity> <new name>", .positionals = &.{ "entity", "name" }, .required = 2, .rest = true },
    .{ .name = "destroy", .tool = "destroy", .usage = "/destroy <entity>", .positionals = &.{"entity"}, .required = 1, .confirm = true },
    .{ .name = "duplicate", .tool = "duplicate", .usage = "/duplicate <entity> [entity …]", .positionals = &.{"entities"}, .required = 1, .rest = true },
    .{ .name = "planet_stats", .tool = "planet_stats", .usage = "/planet_stats [--entity N]", .help = "What a Planet or TerrainVolume has streamed: chunks per level, triangles, builds and their cost, edits, collision bodies, the digest (planet_stats).", .options = &.{opt(.entity, "entity")} },
    .{ .name = "regenerate_region", .tool = "regenerate_region", .usage = "/regenerate_region <entity> [--at x,y,z] [--radius R]", .help = "Throw away a world's generated chunks (in a region, or all) and stream them back (regenerate_region).", .positionals = &.{"entity"}, .required = 1, .options = &.{ opt(.at_position, "center"), opt(.radius, "radius") } },
    .{ .name = "edit_planet", .tool = "edit_planet", .usage = "/edit_planet <entity> <dig|fill|smooth> --at x,y,z [--radius R]", .help = "Dig, fill or smooth a sphere of a Planet or TerrainVolume at a world point; while stopped the edit log is saved with the scene (edit_planet).", .positionals = &.{ "entity", "op" }, .required = 2, .options = &.{ opt(.at_position, "center"), opt(.radius, "radius") } },
    .{ .name = "list_copies", .tool = "list_copies", .usage = "/list_copies <entity> [--at x,y,z] [--radius R] [--limit N]", .help = "How many copies a ModelScatter's places file has, and where they stand (list_copies).", .positionals = &.{"entity"}, .required = 1, .options = &.{ opt(.at_position, "at"), opt(.radius, "radius"), opt(.limit, "limit") } },
    .{ .name = "edit_copies", .tool = "edit_copies", .usage = "/edit_copies <entity> <place|remove> --at x,y,z [--standing] [--turn D] [--scale S] [--radius R]", .help = "Put a copy of a ModelScatter's model at a point, or take out the nearest one, or all within a radius (edit_copies).", .positionals = &.{ "entity", "op" }, .required = 2, .options = &.{ opt(.at_position, "at"), opt(.standing, "standing"), opt(.turn, "turn"), opt(.scale, "scale"), opt(.radius, "radius") } },
    .{ .name = "make_ragdoll", .tool = "make_ragdoll", .usage = "/make_ragdoll [--at x,y,z] [--parent <entity>] [--name N]", .help = "A humanoid ragdoll of eleven jointed bodies in the scene; Play drops it (make_ragdoll).", .options = &.{ opt(.at_position, "position"), opt(.parent, "parent"), opt(.name, "name") } },
    .{ .name = "break_now", .tool = "break_now", .usage = "/break_now <entity>", .help = "Shatter a Breakable now into the pieces of its file (break_now).", .positionals = &.{"entity"}, .required = 1 },
    .{ .name = "ragdoll_pose", .tool = "ragdoll_pose", .usage = "/ragdoll_pose <entity> [pose-json] [--strength S] [--balance B] [--limp|--recover]", .help = "An active ragdoll's strength, balance, limp switch and pose, on its root (ragdoll_pose).", .positionals = &.{ "entity", "pose" }, .required = 1, .options = &.{ opt(.strength, "strength"), opt(.balance, "balance"), opt(.limp, "limp"), opt(.recover, "limp") } },
    .{ .name = "reparent", .tool = "reparent", .usage = "/reparent <entity> <parent|none> [--index N] [--local]", .positionals = &.{ "entity", "parent" }, .required = 1, .options = &.{ opt(.index, "index"), opt(.local, "keep_world") } },
    .{ .name = "move", .tool = "transform", .usage = "/move <entity[,entity…]> <x> <y> <z> [--absolute] [--space world|local]", .help = "Move entities by (or, with --absolute, to) x y z metres (transform).", .positionals = &.{ "entities", "position" }, .required = 2, .rest = true, .options = &.{ opt(.absolute, "mode"), opt(.space, "space") } },
    .{ .name = "rotate", .tool = "transform", .usage = "/rotate <entity[,entity…]> <x> <y> <z> [--absolute] [--space world|local]", .help = "Turn entities by x y z degrees (transform).", .positionals = &.{ "entities", "rotation" }, .required = 2, .rest = true, .options = &.{ opt(.absolute, "mode"), opt(.space, "space") } },
    .{ .name = "scale", .tool = "transform", .usage = "/scale <entity[,entity…]> <x> <y> <z> [--absolute] [--space world|local]", .help = "Multiply entities' scale by x y z (transform).", .positionals = &.{ "entities", "scale" }, .required = 2, .rest = true, .options = &.{ opt(.absolute, "mode"), opt(.space, "space") } },
    .{ .name = "transform", .tool = "transform", .usage = "/transform <entity[,entity…]> {\"position\":[x,y,z]} [--absolute] [--space world|local]", .positionals = &.{"entities"}, .required = 1, .options = &.{ opt(.absolute, "mode"), opt(.space, "space") } },
    .{ .name = "aim", .tool = "aim", .usage = "/aim <entity> <x> <y> <z> [--flat]", .help = "Turn an entity to look at a world point (aim).", .positionals = &.{ "entity", "at" }, .required = 2, .rest = true, .options = &.{opt(.flat, "flat")} },
    .{ .name = "look_at", .tool = "aim", .usage = "/look_at <entity> <target> [--flat]", .help = "Turn an entity to face another entity (aim).", .positionals = &.{ "entity", "target" }, .required = 2, .options = &.{opt(.flat, "flat")} },
    .{ .name = "place", .tool = "place", .usage = "/place <rows-json> [--scene scenes/x.json|ui/x.json] [--group G] [--clear]", .help = "Place many entities and prefab instances in one call, one checkpoint (place).", .positionals = &.{"entities"}, .required = 1, .options = &.{ opt(.scene, "scene"), opt(.group, "group"), opt(.clear, "clear") }, .checkpoint = .never },
    .{ .name = "edit_entities", .tool = "edit_entities", .usage = "/edit_entities <rows-json>", .help = "Change many entities in one call, all or nothing, one checkpoint (edit_entities).", .positionals = &.{"edits"}, .required = 1, .confirm = true },
    .{ .name = "select", .tool = "select", .usage = "/select <@tag|%layer|:Component|#id|name>", .positionals = &.{"filter"}, .rest = true, .checkpoint = .never },
    .{ .name = "get_selection", .tool = "get_selection", .usage = "/get_selection" },
    .{ .name = "list_entities", .tool = "list_entities", .usage = "/list_entities" },
    .{ .name = "get_entity", .tool = "get_entity", .usage = "/get_entity <entity>", .positionals = &.{"entity"}, .required = 1 },
    .{ .name = "get_entities", .tool = "get_entities", .usage = "/get_entities [entity,entity…] [--filter F] [--component C] [--components A,B]", .help = "Read many entities with their components' fields in one call (get_entities).", .positionals = &.{"entities"}, .rest = true, .options = &.{ opt(.filter, "filter"), opt(.component, "component"), opt(.components, "components") } },
    .{ .name = "how_to", .tool = "how_to", .usage = "/how_to <what you want to do>", .help = "Ask the engine how to do something: the component, the script function, the tool or the recipe, with a real example (how_to).", .positionals = &.{"about"}, .required = 1, .raw = true },
    .{ .name = "get_schema", .tool = "get_schema", .usage = "/get_schema [Component|Component.field ...]", .positionals = &.{"components"}, .rest = true },
    .{ .name = "eval", .tool = "eval", .usage = "/eval <Lua expression>", .positionals = &.{"expression"}, .required = 1, .raw = true },
    // The writing door (D24 as amended): typed here it is the person's —
    // while playing, a play-mode edit the Keep card offers; stopped, the
    // row's own `edit:` checkpoint, whose body names the chunk.
    .{ .name = "lua", .tool = "run_lua", .usage = "/lua <Lua chunk>", .help = "Run a chunk of Lua with the scripts' API against the live game (run_lua).", .positionals = &.{"code"}, .required = 1, .raw = true },
    .{ .name = "run_lua", .tool = "run_lua", .usage = "/run_lua <Lua chunk>", .positionals = &.{"code"}, .required = 1, .raw = true },

    // ─── Scenes ────────────────────────────────────────────────────────────
    .{ .name = "list_scenes", .tool = "list_scenes", .usage = "/list_scenes" },
    .{ .name = "load_scene", .tool = "load_scene", .usage = "/load_scene <scenes/x.json> [replace|additive|unload]", .positionals = &.{ "path", "mode" }, .required = 1, .checkpoint = .never },
    .{ .name = "save_scene", .tool = "save_scene", .usage = "/save_scene <scenes/x.json>", .positionals = &.{"path"}, .required = 1 },
    .{ .name = "create_scene", .tool = "create_scene", .usage = "/create_scene <scenes/x.json>", .positionals = &.{"path"}, .required = 1 },
    .{ .name = "duplicate_scene", .tool = "duplicate_scene", .usage = "/duplicate_scene <from> <to>", .positionals = &.{ "from", "to" }, .required = 2 },
    .{ .name = "rename_scene", .tool = "rename_scene", .usage = "/rename_scene <from> <to>", .positionals = &.{ "from", "to" }, .required = 2 },
    .{ .name = "set_start_scene", .tool = "set_start_scene", .usage = "/set_start_scene <scenes/x.json>", .positionals = &.{"path"}, .required = 1 },
    .{ .name = "set_active_scene", .tool = "set_active_scene", .usage = "/set_active_scene <scenes/x.json>", .positionals = &.{"path"}, .required = 1, .checkpoint = .never },

    // ─── Prefabs ───────────────────────────────────────────────────────────
    .{ .name = "list_prefabs", .tool = "list_prefabs", .usage = "/list_prefabs" },
    .{ .name = "make_prefab", .tool = "make_prefab", .usage = "/make_prefab <entity> [prefabs/x.json]", .positionals = &.{ "entity", "path" }, .required = 1, .options = &.{opt(.out, "path")} },
    .{ .name = "instantiate", .tool = "instantiate", .usage = "/instantiate <prefabs/x.json> [--at x,y,z] [--standing] [--parent <entity>] [--name N]", .positionals = &.{"path"}, .required = 1, .options = &.{ opt(.at_position, "position"), opt(.standing, "standing"), opt(.parent, "parent"), opt(.name, "name") } },
    .{ .name = "apply_prefab", .tool = "apply_prefab", .usage = "/apply_prefab <entity>", .positionals = &.{"entity"}, .required = 1 },
    .{ .name = "revert_overrides", .tool = "revert_overrides", .usage = "/revert_overrides <entity> [--component C [--field F]]", .positionals = &.{"entity"}, .required = 1, .options = &.{ opt(.component, "component"), opt(.field, "field") } },

    // ─── Game state ────────────────────────────────────────────────────────
    .{ .name = "vars", .tool = "set_variable", .usage = "/vars [ls] | set <name> <value> | add <name> <number>", .help = "Read the game's variables, or set or add to one (set_variable).", .builder = .vars },
    .{ .name = "get_variables", .tool = "get_variables", .usage = "/get_variables" },
    .{ .name = "set_variable", .tool = "set_variable", .usage = "/set_variable <name> <number|true|false|word>", .positionals = &.{ "name", "value" }, .required = 2, .builder = .variable },
    .{ .name = "spawn_now", .tool = "spawn_now", .usage = "/spawn_now <entity with a Spawner>", .positionals = &.{"entity"}, .required = 1, .checkpoint = .never },
    .{ .name = "unpack_spawner", .tool = "unpack_spawner", .usage = "/unpack_spawner <entity with a Spawner>", .help = "Make a Spawner's burst ordinary entities the scene saves; its burst goes to 0 (one undo step).", .positionals = &.{"entity"}, .required = 1 },
    .{ .name = "save_game", .tool = "save_game", .usage = "/save_game <slot>", .positionals = &.{"slot"}, .required = 1, .checkpoint = .never },
    .{ .name = "load_game", .tool = "load_game", .usage = "/load_game <slot>", .positionals = &.{"slot"}, .required = 1, .checkpoint = .never },
    .{ .name = "list_saves", .tool = "list_saves", .usage = "/list_saves" },
    .{ .name = "keep_save", .tool = "keep_save", .usage = "/keep_save <slot|progress> [name]", .positionals = &.{ "slot", "name" }, .required = 1, .checkpoint = .never },
    .{ .name = "check_saves", .tool = "check_saves", .usage = "/check_saves [name]", .positionals = &.{"name"} },
    // The levels and the player's progress (docs/PROJECT_FORMAT.md -> "Levels
    // and progression"): what is open, best times, the player's options.
    .{ .name = "get_progress", .tool = "get_progress", .usage = "/get_progress" },
    .{ .name = "reset_progress", .tool = "reset_progress", .usage = "/reset_progress", .checkpoint = .never },
    .{ .name = "start_level", .tool = "start_level", .usage = "/start_level [name|number|next|current]", .positionals = &.{"level"}, .checkpoint = .never },
    // The player's own controls and options (docs/CONTROLS.md).
    .{ .name = "player_settings", .tool = "player_settings", .usage = "/player_settings [option] [value]", .positionals = &.{ "option", "value" }, .checkpoint = .never },
    .{ .name = "bind", .tool = "player_settings", .usage = "/bind <control> <input> [swap|take|both]", .positionals = &.{ "control", "input", "way" }, .required = 2, .checkpoint = .never },
    .{ .name = "snapshot", .tool = "snapshot", .usage = "/snapshot <name>", .positionals = &.{"name"}, .required = 1 },
    .{ .name = "load_snapshot", .tool = "load_snapshot", .usage = "/load_snapshot <name>", .positionals = &.{"name"}, .required = 1, .checkpoint = .never },
    .{ .name = "list_snapshots", .tool = "list_snapshots", .usage = "/list_snapshots" },
    .{ .name = "replay", .tool = "replay", .usage = "/replay <replays/x.replay> [--until N]", .positionals = &.{"path"}, .required = 1, .options = &.{opt(.until, "until")} },
    // Photo mode: a full-resolution still (docs/RENDERING.md -> "Capture").
    .{ .name = "capture", .tool = "capture", .usage = "/capture [--out x.png] [--size WxH] [--camera game|editor|<bookmark>]", .options = &.{ opt(.out, "path"), opt(.size, "size"), opt(.camera, "camera") }, .checkpoint = .never },
    .{ .name = "list_play_changes", .tool = "list_play_changes", .usage = "/list_play_changes" },
    .{ .name = "keep_play_changes", .tool = "keep_play_changes", .usage = "/keep_play_changes" },

    // ─── Screens, theme, strings, input ────────────────────────────────────
    .{ .name = "get_screens", .tool = "get_screens", .usage = "/get_screens" },
    .{ .name = "show_screen", .tool = "show_screen", .usage = "/show_screen <name> [true to toggle]", .positionals = &.{ "name", "toggle" }, .required = 1, .checkpoint = .never },
    .{ .name = "hide_screen", .tool = "hide_screen", .usage = "/hide_screen [name]", .positionals = &.{"name"}, .checkpoint = .never },
    .{ .name = "screen_layout", .tool = "screen_layout", .usage = "/screen_layout [screen] [--size WxH]", .positionals = &.{"screen"}, .options = &.{opt(.size, "size")} },
    .{ .name = "screen_check", .tool = "screen_check", .usage = "/screen_check [screen] [language]", .positionals = &.{ "screen", "language" } },
    // Reached only WITH a preset: a bare `/theme` is the built-in sheet.
    .{ .name = "theme", .tool = "set_theme", .usage = "/theme <clean|pixel|rounded>", .help = "Restyle every screen from one preset (set_theme).", .positionals = &.{ "preset", "theme" }, .required = 1 },
    .{ .name = "get_theme", .tool = "get_theme", .usage = "/get_theme" },
    .{ .name = "list_fonts", .tool = "list_fonts", .usage = "/list_fonts" },
    .{ .name = "set_theme", .tool = "set_theme", .usage = "/set_theme <clean|pixel|rounded> [theme-json]", .positionals = &.{ "preset", "theme" } },
    .{ .name = "get_strings", .tool = "get_strings", .usage = "/get_strings" },
    .{ .name = "set_string", .tool = "set_string", .usage = "/set_string <key> <text>", .positionals = &.{ "key", "value" }, .required = 1, .rest = true },
    .{ .name = "subtitles", .tool = "subtitles", .usage = "/subtitles [<sound> <words>]", .positionals = &.{ "sound", "text" }, .rest = true },
    .{ .name = "check_colorblind", .tool = "check_colorblind", .usage = "/check_colorblind <picture.png> [protan|deutan|tritan]", .positionals = &.{ "picture", "seen_by" }, .required = 1 },
    .{ .name = "get_input_map", .tool = "get_input_map", .usage = "/get_input_map" },
    .{ .name = "set_input_map", .tool = "set_input_map", .usage = "/set_input_map <action> [--keys A,B] [--buttons south] [--axes leftx] [--kind digital|axis] [--dead-zone F] [--invert] [--scale F]", .positionals = &.{"action"}, .options = &.{ opt(.kind, "kind"), opt(.keys, "keys"), opt(.negative_keys, "negative_keys"), opt(.mouse_buttons, "mouse"), opt(.pad_buttons, "buttons"), opt(.negative_pad_buttons, "negative_buttons"), opt(.pad_axes, "axes"), opt(.dead_zone, "dead_zone"), opt(.invert, "invert"), opt(.scale, "scale") } },
    .{ .name = "inject_input", .tool = "inject_input", .usage = "/inject_input <name> [press|hold|release] [--kind key|action|…] [--frames N]", .positionals = &.{ "name", "phase" }, .options = &.{ opt(.kind, "kind"), opt(.frames, "frames") }, .checkpoint = .never },
    .{ .name = "play_look", .tool = "play_look", .usage = "/play_look \"90 up:hold\" \"jump until=landed\" … [--size WxH] [--sheet]", .help = "Play a list of moments from the start and picture each: a number is the frames, any other word an input.", .positionals = &.{"moment"}, .required = 1, .rest = true, .options = &.{ opt(.size, "size"), opt(.sheet, "sheet") }, .builder = .moments, .checkpoint = .never },
    .{ .name = "rumble", .tool = "rumble", .usage = "/rumble [--low L] [--high H] [--seconds N] [--pad N]", .options = &.{ opt(.low, "low"), opt(.high, "high"), opt(.seconds, "seconds"), opt(.pad, "pad") } },
    .{ .name = "controllers", .tool = "controllers", .usage = "/controllers [<controller> <player>]", .positionals = &.{ "controller", "player" } },
    .{ .name = "join", .tool = "controllers", .usage = "/join open|close", .positionals = &.{"join"}, .required = 1 },
    .{ .name = "join_press", .tool = "controllers", .usage = "/join_press <device> [button]", .positionals = &.{ "press", "button" }, .required = 1 },

    // ─── Sound ─────────────────────────────────────────────────────────────
    .{ .name = "play_sound", .tool = "play_sound", .usage = "/play_sound <assets/x.wav> [--volume V] [--pitch P] [--bus B]", .positionals = &.{"clip"}, .required = 1, .options = &.{ opt(.volume, "volume"), opt(.pitch, "pitch"), opt(.bus, "bus") } },
    .{ .name = "play_cue", .tool = "play_cue", .usage = "/play_cue <cue> [entity]", .positionals = &.{ "name", "entity" }, .required = 1, .checkpoint = .never },
    .{ .name = "get_buses", .tool = "get_buses", .usage = "/get_buses" },
    .{ .name = "set_bus_volume", .tool = "set_bus_volume", .usage = "/set_bus_volume <bus> <volume>", .positionals = &.{ "bus", "volume" }, .required = 2, .checkpoint = .never },

    // ─── Assets ────────────────────────────────────────────────────────────
    .{ .name = "remove_file", .tool = "remove_file", .usage = "/remove_file <path>", .positionals = &.{"path"}, .required = 1, .rest = true, .confirm = true },
    .{ .name = "import_asset", .tool = "import_asset", .usage = "/import_asset <file> [--kind texture|model|sound|font|hdri] [--at x,y,z] [--onto <entity>] [--fit-height M] [--license L] [--author A] [--source S]", .positionals = &.{"path"}, .required = 1, .options = &([_]OptionMap{ opt(.kind, "kind"), opt(.at_position, "at"), opt(.onto, "onto"), opt(.fit_height, "fit_height") } ++ credit_options) },
    .{ .name = "list_assets", .tool = "list_assets", .usage = "/list_assets" },
    // A kit in one call, the web, and where things came from (docs/ASSETS.md).
    .{ .name = "import_assets", .tool = "import_assets", .usage = "/import_assets <file|folder|kit.zip> [more …] [--into F] [--kinds model,texture] [--within F] [--fit-height M] [--license L] [--author A] [--source S]", .positionals = &.{"paths"}, .required = 1, .rest = true, .options = &kit_options },
    .{ .name = "fetch_asset", .tool = "fetch_asset", .usage = "/fetch_asset <https-url> [--into F] [--kinds K] [--within F] [--fit-height M] [--license L] [--author A] [--source S]", .positionals = &.{"url"}, .required = 1, .options = &kit_options },
    .{ .name = "credit_asset", .tool = "credit_asset", .usage = "/credit_asset <assets/x.glb|assets/kit/> [--license L] [--author A] [--source S] [--title T] [--attribution TEXT] [--remove]", .positionals = &.{"path"}, .required = 1, .options = &(credit_options ++ [_]OptionMap{opt(.remove, "remove")}) },
    // The engine's own views of one model file (docs/ASSETS.md → "The engine's own views"):
    // pictures under .zigame/ only, nothing to checkpoint.
    .{ .name = "render_asset", .tool = "render_asset", .usage = "/render_asset <assets/x.glb[#Node]> [--views front,left,top,turntable|none] [--clip NAME] [--frames N] [--size WxH] [--body] [--detail] [--out .zigame/<folder>]", .positionals = &.{"file"}, .required = 1, .options = &.{ opt(.views, "views"), opt(.clip, "clip"), opt(.frames, "turntable_frames"), opt(.size, "size"), opt(.with_body, "body"), opt(.detail, "detail"), opt(.out, "out_dir") }, .checkpoint = .never },
    // Tripo on the person's own account (docs/ASSETS.md → "Tripo"): the
    // free steps of a job; each op makes its own checkpoint.
    .{ .name = "tripo_jobs", .tool = "tripo_jobs", .usage = "/tripo_jobs", .checkpoint = .never },
    .{ .name = "tripo_poll", .tool = "tripo_poll", .usage = "/tripo_poll <job>", .positionals = &.{"job"}, .required = 1, .checkpoint = .never },
    .{ .name = "tripo_download", .tool = "tripo_download", .usage = "/tripo_download <job>", .positionals = &.{"job"}, .required = 1, .checkpoint = .never },
    .{ .name = "tripo_clean", .tool = "tripo_clean", .usage = "/tripo_clean <job> [--fit-height M]", .positionals = &.{"job"}, .required = 1, .options = &.{opt(.fit_height, "height")}, .checkpoint = .never },
    .{ .name = "tripo_import", .tool = "tripo_import", .usage = "/tripo_import <job> [--into F] [--fit-height M]", .positionals = &.{"job"}, .required = 1, .options = &.{ opt(.into, "into"), opt(.fit_height, "fit_height") }, .checkpoint = .never },

    // ─── Play and time ─────────────────────────────────────────────────────
    .{ .name = "set_time_controls", .tool = "set_time_controls", .usage = "/set_time_controls <speed 0.05..8> [true|false pause on error]", .positionals = &.{ "scale", "pause_on_error" }, .options = &.{opt(.scale, "scale")}, .checkpoint = .never },
    .{ .name = "play_from_here", .tool = "play_from_here", .usage = "/play_from_here [camera view]", .positionals = &.{"camera"}, .checkpoint = .never },
    .{ .name = "restart_from_checkpoint", .tool = "restart_from_checkpoint", .usage = "/restart_from_checkpoint", .checkpoint = .never },

    // ─── Looking and measuring ─────────────────────────────────────────────
    .{ .name = "logs", .tool = "logs", .usage = "/logs [max]", .positionals = &.{"max"}, .options = &.{opt(.max, "max")} },
    .{ .name = "get_state", .tool = "get_state", .usage = "/get_state [entity]", .positionals = &.{"entity"} },
    .{ .name = "probe_pixels", .tool = "probe_pixels", .usage = "/probe_pixels [x] [y] [width] [height] [--camera game|editor]", .positionals = &.{ "x", "y", "width", "height" }, .options = &.{opt(.camera, "camera")} },
    .{ .name = "bench", .tool = "bench", .usage = "/bench [--scene S] [--frames N] [--runs N] [--compare] [--write-baseline] [--baseline file.json] [--reason TEXT] [--chrome-trace out.json]", .options = &.{ opt(.scene, "scene"), opt(.frames, "frames"), opt(.runs, "runs"), opt(.compare, "compare"), opt(.write_baseline, "write_baseline"), opt(.baseline, "baseline"), opt(.reason, "reason"), opt(.chrome_trace, "chrome_trace") } },
    .{ .name = "get_timings", .tool = "get_timings", .usage = "/get_timings" },
    .{ .name = "net_simulate", .tool = "net_simulate", .usage = "/net_simulate [--peers N] [--players N] [--model lockstep|rollback|state_sync] [--latency MS] [--jitter MS] [--loss P] [--seconds N] [--seed N]", .options = &.{ opt(.peers, "peers"), opt(.players, "players"), opt(.net_model, "model"), opt(.latency, "latency_ms"), opt(.jitter, "jitter_ms"), opt(.loss, "loss_percent"), opt(.seconds, "seconds"), opt(.seed, "seed") }, .checkpoint = .never },
    .{ .name = "net_status", .tool = "net_status", .usage = "/net_status" },
    .{ .name = "who_is_told", .tool = "who_is_told", .usage = "/who_is_told [player] [--entity ID] [--max N]", .positionals = &.{"player"}, .options = &.{ opt(.entity, "entity"), opt(.max, "max") } },
    .{ .name = "judged_shots", .tool = "judged_shots", .usage = "/judged_shots [player] [--max N]", .positionals = &.{"player"}, .options = &.{opt(.max, "max")} },
    .{ .name = "fighter_frames", .tool = "fighter_frames", .usage = "/fighter_frames <moveset> [--move NAME]", .positionals = &.{"path"}, .required = 1, .options = &.{opt(.move, "move")} },
    .{ .name = "bake_vat", .tool = "bake_vat", .usage = "/bake_vat <model> [--clips A,B] [--fps N]", .positionals = &.{"model"}, .required = 1, .options = &.{ opt(.clips, "clips"), opt(.fps, "fps") } },
    .{ .name = "get_perf", .tool = "get_perf", .usage = "/get_perf [--memory] [--frames N] [--frame N] [--scene S] [{\"replay\":\"replays/x.replay\"}]", .options = &.{ opt(.memory, "memory"), opt(.frames, "frames"), opt(.frame, "frame"), opt(.scene, "scene") } },
    // Crowds (docs/SCALE.md): live rows, never a file, so no checkpoint.
    .{ .name = "crowd_stats", .tool = "crowd_stats", .usage = "/crowd_stats" },
    .{ .name = "crowd_spawn", .tool = "crowd_spawn", .usage = "/crowd_spawn <entity> [count] [--at x,y,z] [{\"radius\":R}]", .positionals = &.{ "entity", "count" }, .required = 1, .options = &.{opt(.at_position, "position")}, .checkpoint = .never },
    .{ .name = "crowd_damage", .tool = "crowd_damage", .usage = "/crowd_damage <entity> <radius> --at x,y,z [{\"amount\":A}]", .positionals = &.{ "entity", "radius" }, .required = 2, .options = &.{opt(.at_position, "position")}, .checkpoint = .never },
    .{ .name = "crowd_query", .tool = "crowd_query", .usage = "/crowd_query <entity> <radius> --at x,y,z [{\"max\":N}]", .positionals = &.{ "entity", "radius" }, .required = 2, .options = &.{opt(.at_position, "position")} },
    .{ .name = "cloth_stats", .tool = "cloth_stats", .usage = "/cloth_stats" },
    .{ .name = "animation_states", .tool = "animation_states", .usage = "/animation_states <entity> [--frames N]", .positionals = &.{"entity"}, .required = 1, .options = &.{opt(.frames, "frames")} },
    .{ .name = "animation_graph", .tool = "animation_graph", .usage = "/animation_graph [entity] [--file assets/x.states.json] [--out x.png] [--scale S]", .positionals = &.{"entity"}, .options = &.{ opt(.file, "file"), opt(.out, "out"), opt(.scale, "scale") }, .checkpoint = .never },
    .{ .name = "limb_stats", .tool = "limb_stats", .usage = "/limb_stats [filter]", .positionals = &.{"filter"} },
    .{ .name = "check_creature", .tool = "check_creature", .usage = "/check_creature <model> [{\"detail\":true}]", .positionals = &.{"model"}, .checkpoint = .never },
    .{ .name = "nav_report", .tool = "nav_report", .usage = "/nav_report [entity] [--at x,y,z] [--radius M] [--out map.png] [{\"detail\":true}]", .positionals = &.{"entity"}, .options = &.{ opt(.at_position, "near"), opt(.radius, "reach"), opt(.out, "out") }, .checkpoint = .never },
    .{ .name = "nav_route", .tool = "nav_route", .usage = "/nav_route <entity> [target] [--at x,y,z] [--out map.png] [{\"jump_far\":M}]", .positionals = &.{ "entity", "target" }, .options = &.{ opt(.at_position, "to"), opt(.out, "out") }, .checkpoint = .never },
    .{ .name = "ragdoll_stats", .tool = "ragdoll_stats", .usage = "/ragdoll_stats [filter]", .positionals = &.{"filter"} },
    .{ .name = "pose_bones", .tool = "pose_bones", .usage = "/pose_bones <entity> [bones-json] [--release] [--limb NAME --to fk|ik] [--ease S] [--save-as NAME] [--detail]", .positionals = &.{ "entity", "bones" }, .required = 1, .options = &.{ opt(.release, "release_all"), opt(.limb, "limb"), opt(.to, "to"), opt(.ease, "ease"), opt(.save_as, "save_as"), opt(.detail, "detail") } },
    .{ .name = "blend_shapes", .tool = "blend_shapes", .usage = "/blend_shapes <entity> [shapes-json] [--only] [--instead on|off] [--filter TEXT] [--detail]", .positionals = &.{ "entity", "shapes" }, .required = 1, .options = &.{ opt(.only, "only"), opt(.instead, "replace"), opt(.filter, "filter"), opt(.detail, "detail") } },
    .{ .name = "borrow_clips", .tool = "borrow_clips", .usage = "/borrow_clips <assets/x.glb> [assets/y.glb] [{\"Walk\":\"walk_forward\"}] [--bones JSON] [--turns JSON] [--stride N] [--feet on|off] [--hands on|off] [--remove] [--detail]", .positionals = &.{ "model", "from", "clips" }, .required = 1, .options = &.{ opt(.bones, "bones"), opt(.turns, "turns"), opt(.stride, "stride"), opt(.feet, "feet"), opt(.hands, "hands"), opt(.remove, "remove"), opt(.detail, "detail") } },
    .{ .name = "make_body", .tool = "make_body", .usage = "/make_body <assets/x.glb> [--mass KG] [--force]", .positionals = &.{"model"}, .required = 1, .options = &.{ opt(.mass, "mass"), opt(.force, "replace") }, .checkpoint = .never },
    .{ .name = "get_body", .tool = "get_body", .usage = "/get_body <assets/x.glb>", .positionals = &.{"model"}, .required = 1 },
    .{ .name = "get_debug_draw", .tool = "get_debug_draw", .usage = "/get_debug_draw" },
    .{ .name = "set_debug_draw", .tool = "set_debug_draw", .usage = "/set_debug_draw show|hide|only <colliders,triggers,…|all>, or view <overdraw|lights|…|none>", .builder = .debug_draw },

    // ─── History ───────────────────────────────────────────────────────────
    .{ .name = "checkpoint", .tool = "checkpoint", .usage = "/checkpoint <caption>", .help = "Commit what is on disk now as a checkpoint of your own.", .positionals = &.{"summary"}, .required = 1, .raw = true, .builder = .checkpoint },
    .{ .name = "start_history", .tool = "start_history", .usage = "/start_history", .help = "Begin the history of a project that has none: what is in its folder now is the first checkpoint (start_history).", .checkpoint = .never },
    .{ .name = "plan_rollback", .tool = "plan_rollback", .usage = "/plan_rollback <checkpoint id>", .positionals = &.{"id"}, .required = 1 },
    .{ .name = "save_version", .tool = "save_version", .usage = "/save_version <name> [--at <checkpoint id>]", .positionals = &.{"name"}, .required = 1, .rest = true, .options = &.{opt(.at, "at")}, .checkpoint = .never },
    .{ .name = "list_versions", .tool = "list_versions", .usage = "/list_versions" },
    .{ .name = "fork", .tool = "fork", .usage = "/fork <name> [--from <checkpoint id>]", .positionals = &.{"name"}, .required = 1, .rest = true, .options = &.{opt(.from, "from")}, .checkpoint = .never },
    .{ .name = "list_forks", .tool = "list_forks", .usage = "/list_forks" },
    .{ .name = "plan_switch", .tool = "plan_switch", .usage = "/plan_switch <fork>", .positionals = &.{"fork"}, .required = 1 },
    .{ .name = "compare", .tool = "compare", .usage = "/compare <a> <b>", .positionals = &.{ "a", "b" }, .required = 2 },
    .{ .name = "list_aside", .tool = "list_aside", .usage = "/list_aside" },
    .{ .name = "delete_aside", .tool = "delete_aside", .usage = "/delete_aside <id>", .help = "Delete one set of files kept aside, for good. Asks first; /history shows what each takes.", .positionals = &.{"id"}, .required = 1, .confirm = true, .checkpoint = .never },
    // What you changed in this copy, as the agent hears it (docs/HISTORY.md →
    // "The edit trail"). A person's own call: the agent is not told it was read.
    .{ .name = "edit_trail", .tool = "edit_trail", .usage = "/edit_trail [since]", .positionals = &.{"since"} },

    // ─── Project settings ──────────────────────────────────────────────────
    .{ .name = "get_window_settings", .tool = "get_window_settings", .usage = "/get_window_settings" },
    .{ .name = "set_window_settings", .tool = "set_window_settings", .usage = "/set_window_settings {\"title\":…,\"width\":…,\"fullscreen\":…}", .positionals = &.{"window"}, .required = 1 },
    .{ .name = "get_audio_settings", .tool = "get_audio_settings", .usage = "/get_audio_settings" },
    .{ .name = "set_audio_settings", .tool = "set_audio_settings", .usage = "/set_audio_settings {\"buses\":{…}}", .positionals = &.{"settings"}, .required = 1 },
    .{ .name = "get_rendering_settings", .tool = "get_rendering_settings", .usage = "/get_rendering_settings" },
    .{ .name = "set_rendering_settings", .tool = "set_rendering_settings", .usage = "/set_rendering_settings {\"post_process\":{…},\"resolution\":{…},\"textures\":{…},\"air_quality\":…,\"cloud_quality\":…,\"weather_quality\":…}", .positionals = &.{"settings"}, .required = 1 },
    .{ .name = "get_metadata_settings", .tool = "get_metadata_settings", .usage = "/get_metadata_settings" },
    .{ .name = "set_metadata_settings", .tool = "set_metadata_settings", .usage = "/set_metadata_settings {\"version\":…,\"author\":…,\"icon\":…}", .positionals = &.{"settings"}, .required = 1 },
    .{ .name = "get_physics_settings", .tool = "get_physics_settings", .usage = "/get_physics_settings" },
    .{ .name = "set_physics_settings", .tool = "set_physics_settings", .usage = "/set_physics_settings {\"mode\":…,\"gravity\":[x,y,z]}", .positionals = &.{"settings"}, .required = 1 },
    .{ .name = "get_snap_settings", .tool = "get_snap_settings", .usage = "/get_snap_settings" },
    .{ .name = "set_snap_settings", .tool = "set_snap_settings", .usage = "/set_snap_settings {\"grid\":…,\"angle_degrees\":…}", .positionals = &.{"settings"}, .required = 1 },
    .{ .name = "get_perf_settings", .tool = "get_perf_settings", .usage = "/get_perf_settings" },
    .{ .name = "set_perf_settings", .tool = "set_perf_settings", .usage = "/set_perf_settings {\"budget_ms\":33.3}", .positionals = &.{"settings"}, .required = 1 },
    .{ .name = "get_net_settings", .tool = "get_net_settings", .usage = "/get_net_settings" },
    .{ .name = "set_net_settings", .tool = "set_net_settings", .usage = "/set_net_settings {\"tick_rate\":30}", .positionals = &.{"settings"}, .required = 1 },
    .{ .name = "get_environment", .tool = "get_environment", .usage = "/get_environment" },
    .{ .name = "set_environment", .tool = "set_environment", .usage = "/set_environment <noon|sunset|night> | {\"fog\":…}", .positionals = &.{ "preset", "environment" } },
    .{ .name = "weather", .tool = "set_environment", .usage = "/weather [ls] | <clear|cloudy|overcast|rain|storm|snow|fog|sandstorm> [--in seconds]", .help = "Give the scene a weather, or read what it has (set_environment).", .positionals = &.{"kind"}, .options = &.{opt(.in_seconds, "blend_seconds")}, .builder = .weather },
    // The art style (docs/RENDERING.md -> "Art styles"). Reached only WITH a
    // name: a bare `/style` is the built-in swatch sheet. The op makes its
    // own checkpoint, so the row makes none.
    .{ .name = "style", .tool = "set_art_style", .usage = "/style <realistic|low_poly|toon|anime|comic|pixel|painterly|retro|none>", .help = "Dress the whole game in one art style, one checkpoint (set_art_style).", .positionals = &.{"style"}, .required = 1, .checkpoint = .never },
    .{ .name = "get_art_style", .tool = "get_art_style", .usage = "/get_art_style" },
    .{ .name = "set_art_style", .tool = "set_art_style", .usage = "/set_art_style <realistic|low_poly|toon|anime|comic|pixel|painterly|retro|none>", .positionals = &.{"style"}, .required = 1, .checkpoint = .never },
    .{ .name = "list_camera_bookmarks", .tool = "list_camera_bookmarks", .usage = "/list_camera_bookmarks" },
    .{ .name = "set_camera_bookmark", .tool = "set_camera_bookmark", .usage = "/set_camera_bookmark <slot 1-9> {\"name\":…,\"position\":[x,y,z],\"look_at\":[x,y,z]}", .positionals = &.{"slot"}, .required = 1 },
    .{ .name = "delete_camera_bookmark", .tool = "delete_camera_bookmark", .usage = "/delete_camera_bookmark <slot|name>", .positionals = &.{"bookmark"}, .required = 1, .confirm = true },
    .{ .name = "list_tag_colors", .tool = "list_tag_colors", .usage = "/list_tag_colors" },
    .{ .name = "set_tag_color", .tool = "set_tag_color", .usage = "/set_tag_color <tag> <red|…|#rrggbb|auto>", .positionals = &.{ "tag", "color" }, .required = 1 },
    // The person's own pick (the chat's agent picker, `zigame agent-model`): it
    // writes only under .zigame/, so there is nothing to checkpoint.
    .{ .name = "agent_model", .tool = "set_agent_model", .usage = "/agent_model [model|default] [effort|default]", .help = "The model and reasoning effort your agent CLI starts with (set_agent_model).", .positionals = &.{ "model", "effort" }, .checkpoint = .never },
    .{ .name = "set_agent_model", .tool = "set_agent_model", .usage = "/set_agent_model [model|default] [effort|default]", .positionals = &.{ "model", "effort" }, .checkpoint = .never },
    .{ .name = "get_signing", .tool = "get_signing", .usage = "/get_signing" },
    // The person's own setup file, never the project: nothing to checkpoint.
    .{ .name = "set_signing", .tool = "set_signing", .usage = "/set_signing {\"windows\":{\"thumbprint\":\"<40 hex>\"}}", .help = "Code signing on this machine (never in the project).", .checkpoint = .never },
    .{ .name = "test_signing", .tool = "test_signing", .usage = "/test_signing", .help = "Sign a scratch program with this machine's setup and verify it.", .checkpoint = .never },
    // The editor's own version check: reads editor.json, never the project.
    .{ .name = "check_engine_update", .tool = "check_engine_update", .usage = "/check_engine_update", .help = "Whether a newer zigame is out (the daily check's setting and last result).", .checkpoint = .never },
    // zigame's own install, never the project: nothing to checkpoint.
    .{ .name = "apply_engine_update", .tool = "apply_engine_update", .usage = "/apply_engine_update", .help = "Update zigame and restart into the new version (asks first).", .checkpoint = .never },
    .{ .name = "rollback_engine_update", .tool = "rollback_engine_update", .usage = "/rollback_engine_update", .help = "Go back to the zigame version the last update replaced (asks first).", .checkpoint = .never },
    .{ .name = "set_update_channel", .tool = "set_update_channel", .usage = "/set_update_channel stable|pre-release", .help = "Offer betas and release candidates too (pre-release), or full releases only (stable); asks first.", .positionals = &.{"channel"}, .checkpoint = .never },
    // The person's own store of engines, never the project's files.
    .{ .name = "list_engines", .tool = "list_engines", .usage = "/list_engines", .help = "The zigame versions on this computer and the one this project runs on.", .checkpoint = .never },
    .{ .name = "fetch_engine", .tool = "fetch_engine", .usage = "/fetch_engine <version>", .help = "Download a zigame version and keep it beside the others (asks first).", .positionals = &.{"version"}, .required = 1, .checkpoint = .never },
    .{ .name = "keep_engine", .tool = "keep_engine", .usage = "/keep_engine", .help = "Keep the zigame version this project runs on in the project, so it opens with no network (asks first).", .checkpoint = .never },
    .{ .name = "get_behaviour", .tool = "get_behaviour", .usage = "/get_behaviour" },
    .{ .name = "set_behaviour", .tool = "set_behaviour", .usage = "/set_behaviour <name|all> [true|false]", .positionals = &.{ "name", "on" }, .required = 1, .checkpoint = .never },

    // ─── Publishing ────────────────────────────────────────────────────────
    .{ .name = "get_publish_settings", .tool = "get_publish_settings", .usage = "/get_publish_settings" },
    .{ .name = "set_publish_settings", .tool = "set_publish_settings", .usage = "/set_publish_settings {\"targets\":[…],\"itch\":\"user/game\"}", .positionals = &.{"settings"}, .required = 1 },
    .{ .name = "plan_publish", .tool = "plan_publish", .usage = "/plan_publish [--bump none|patch|minor|major|<version>]", .options = &.{opt(.bump, "bump")} },
    // The CLI's `zigame agent-files` has the short name too (`-` stands for `_`).
    .{ .name = "agent_files", .tool = "write_agent_files", .usage = "/agent_files", .help = "Regenerate the project's agent guide (write_agent_files)." },
    .{ .name = "write_agent_files", .tool = "write_agent_files", .usage = "/write_agent_files" },
    .{ .name = "write_publish_workflow", .tool = "write_publish_workflow", .usage = "/write_publish_workflow [--targets windows-x86_64,linux-x86_64,macos-aarch64] [--sign]", .options = &.{ opt(.targets, "targets"), opt(.sign, "sign") } },

    // ─── Native code ─────────────────────────────────────────────────
    // The person's click for "build src/ and load it": the tool asks first
    // (requires_user_interaction), and it writes only under .zigame/, so
    // there is never anything to checkpoint.
    .{ .name = "native", .tool = "build_native", .usage = "/native [--force]", .help = "Build the project's Zig (src/) and load it, the world kept (build_native).", .options = &.{opt(.force, "force")}, .checkpoint = .never },
    .{ .name = "build_native", .tool = "build_native", .usage = "/build_native [--force]", .options = &.{opt(.force, "force")}, .checkpoint = .never },
    // ─── Packages and project tools ──────────────────────────────────
    // The package ops make their own `edit:` checkpoint, so the rows make none.
    .{ .name = "packages", .tool = "list_packages", .usage = "/packages", .help = "The project's packages: what each offers, and whether its files still match (list_packages)." },
    .{ .name = "list_packages", .tool = "list_packages", .usage = "/list_packages" },
    .{ .name = "add_package", .tool = "add_package", .usage = "/add_package <git-url|/path/to/repo|zigame:<name>>[#rev] [rev]", .positionals = &.{ "url", "rev" }, .required = 1, .checkpoint = .never },
    .{ .name = "update_package", .tool = "update_package", .usage = "/update_package <name> [rev]", .positionals = &.{ "name", "rev" }, .required = 1, .checkpoint = .never },
    .{ .name = "remove_package", .tool = "remove_package", .usage = "/remove_package <name> [--force]", .positionals = &.{"name"}, .required = 1, .options = &.{opt(.force, "force")}, .checkpoint = .never, .confirm = true },
    .{ .name = "tools", .tool = "list_project_tools", .usage = "/tools", .help = "The tools this project gives its agent, from tools/*.lua (list_project_tools)." },
    .{ .name = "list_project_tools", .tool = "list_project_tools", .usage = "/list_project_tools" },
    // A project tool typed by the person runs as theirs: no first-use approval
    // (`mcp_tools.Context.person`), and the row's own `edit:` checkpoint.
    .{ .name = "tool", .tool = "call_project_tool", .usage = "/tool <name> [arguments-json]", .help = "Run one of the project's own tools yourself (call_project_tool).", .positionals = &.{ "name", "arguments" }, .required = 1 },
    .{ .name = "call_project_tool", .tool = "call_project_tool", .usage = "/call_project_tool <name> [arguments-json]", .positionals = &.{ "name", "arguments" }, .required = 1 },

    // ─── Sounds and music made for the game (docs/AUDIO.md) ───────────────
    // Each op makes its own `edit:` checkpoint (a preview makes none), so the
    // rows make none.
    .{ .name = "make_sound", .tool = "make_sound", .usage = "/make_sound <preset> [--seed N] [--params {json}] [--out assets/sounds/x.wav] [--from assets/sounds/x.wav] [--preview]", .positionals = &.{"preset"}, .options = &.{ opt(.seed, "seed"), opt(.params, "params"), opt(.out, "path"), opt(.from, "from"), opt(.preview, "preview") }, .checkpoint = .never },
    .{ .name = "make_music", .tool = "make_music", .usage = "/make_music [mood] [--key K] [--tempo N] [--bars N] [--intro N] [--instruments melody,bass,pads,drums,arpeggio] [--lead W] [--seed N] [--volume V] [--params {json}] [--out assets/music/x.wav] [--from assets/music/x.wav] [--preview]", .positionals = &.{"mood"}, .options = &.{ opt(.music_key, "key"), opt(.tempo, "tempo"), opt(.bars, "bars"), opt(.intro_bars, "intro_bars"), opt(.instruments, "instruments"), opt(.lead, "lead"), opt(.seed, "seed"), opt(.volume, "volume"), opt(.params, "params"), opt(.out, "path"), opt(.from, "from"), opt(.preview, "preview") }, .checkpoint = .never },
    .{ .name = "make_texture", .tool = "make_texture", .usage = "/make_texture <dot|star|ring|gradient|puff> [size] [{\"color\":[1,0.8,0.2],\"softness\":0,\"points\":5}] [--seed N] [--out assets/textures/x.png]", .help = "Draw a small PNG (a particle's texture, a glow, a sparkle) under assets/textures/, credited as made for this game (make_texture).", .positionals = &.{ "shape", "size" }, .required = 1, .options = &.{ opt(.seed, "seed"), opt(.out, "path") }, .checkpoint = .never },
    // ─── Effect files (docs/EFFECTS.md) ───────────────────────────────
    .{ .name = "effects", .tool = "effects", .usage = "/effects [name]", .help = "List the effects this project can play, or read one (effects).", .positionals = &.{"name"} },
    .{ .name = "make_effect", .tool = "make_effect", .usage = "/make_effect <what it looks like, in a sentence> [--name N] [--like fire] [--set \"size=2\"] [--replace] [--no-strip]", .help = "Make an effect file from a sentence and draw it as a strip of pictures (make_effect).", .positionals = &.{"words"}, .required = 1, .rest = true, .options = &.{ opt(.name, "name"), opt(.like, "like"), opt(.set, "settings"), opt(.replace, "replace"), opt(.no_strip, "strip") }, .checkpoint = .never },
    .{ .name = "effect_strip", .tool = "effect_strip", .usage = "/effect_strip <name> [--set \"size=2\"] [--frames N] [--seconds S] [--size WxH] [--light night] [--motion swing] [--lift M] [--seed N] [--simple]", .help = "Draw an effect from its start to its end as a strip of pictures (effect_strip).", .positionals = &.{"name"}, .required = 1, .options = &.{ opt(.set, "settings"), opt(.frames, "frames"), opt(.seconds, "seconds"), opt(.size, "size"), opt(.light, "light"), opt(.motion, "motion"), opt(.lift, "lift"), opt(.seed, "seed"), opt(.simple, "simple") } },
    .{ .name = "bake_effect", .tool = "bake_effect", .usage = "/bake_effect <name> [--fluid F] [--sheet 8x8] [--side 128] [--start S] [--seconds S] [--out assets/effects/x.six.jpg]", .help = "Turn an effect's simulated smoke or fire into a sheet of frames (bake_effect).", .positionals = &.{"name"}, .required = 1, .options = &.{ opt(.fluid, "fluid"), opt(.cells, "columns"), opt(.side, "side"), opt(.start, "from"), opt(.seconds, "seconds"), opt(.out, "out") }, .checkpoint = .never },

    // ─── Scenes on a time line (docs/STORY.md) ────────────────────────────
    .{ .name = "get_timeline", .tool = "get_timeline", .usage = "/get_timeline [intro] [{\"at\":2.5}]", .positionals = &.{"name"} },
    .{ .name = "set_timeline", .tool = "set_timeline", .usage = "/set_timeline <intro> '<shots in words; one after another>' | {\"edits\":[{\"path\":\"keys[3].at\",\"value\":2}]}", .positionals = &.{ "name", "shots" }, .required = 1, .rest = true },
    .{ .name = "timeline_strip", .tool = "timeline_strip", .usage = "/timeline_strip <intro> [seconds …] [--out strip.png]", .positionals = &.{ "name", "at" }, .required = 1, .rest = true, .options = &.{opt(.out, "out")}, .checkpoint = .never },
    .{ .name = "play_timeline", .tool = "play_timeline", .usage = "/play_timeline <intro> [play|pause|resume|skip|stop|seek] [seconds] [{\"speed\":2}]", .positionals = &.{ "name", "action", "at" }, .required = 1, .checkpoint = .never },

    // ─── The art pipeline (docs/ASSETS.md → "The art pipeline") ───────
    // Renders and checks write only under .zigame/ (nothing to checkpoint);
    // an export writes assets/, which the row's `edit:` checkpoint carries;
    // blender_run saves a .blend under art/, the same.
    .{ .name = "blender_status", .tool = "blender_status", .usage = "/blender_status", .help = "What this machine has for the art pipeline: Blender, its version, the add-on, every art/*.blend (blender_status)." },
    .{ .name = "blender_run", .tool = "blender_run", .usage = "/blender_run <art/name.blend> --stage <stage> [--params {json}] [--background]", .help = "Run a shipped pipeline stage (base_mesh, retopo, uvs, materials, rig, poses, export, character; made to a bar: creature, rock, island, tree, bush, crystal, lantern; levels of detail: lods) in Blender against a .blend under art/ (blender_run).", .positionals = &.{"file"}, .required = 1, .options = &.{ opt(.stage, "stage"), opt(.params, "params"), opt(.background, "background") } },
    .{ .name = "blender_stage", .tool = "blender_stage", .usage = "/blender_stage <stage> <art/name.blend> [--params {json}] [--spawn {json}]", .help = "Run one of the engine's shipped stages headless on a .blend under art/; no approval, only the engine's own script runs (blender_stage; /blender_stages lists them).", .positionals = &.{ "stage", "file" }, .required = 2, .options = &.{ opt(.params, "params"), opt(.spawn, "spawn") } },
    .{ .name = "blender_stages", .tool = "blender_stages", .usage = "/blender_stages [stage]", .help = "The shipped Blender stages, or one stage's parameters with their types, defaults and what each does (blender_stages).", .positionals = &.{"stage"}, .required = 0, .checkpoint = .never },
    .{ .name = "blender_render", .tool = "blender_render", .usage = "/blender_render <art/name.blend> [--views front,three_quarter,turntable] [--size WxH] [--object <name>]", .positionals = &.{"file"}, .required = 1, .options = &.{ opt(.views, "views"), opt(.size, "size"), opt(.object, "object") }, .checkpoint = .never },
    .{ .name = "blender_export", .tool = "blender_export", .usage = "/blender_export <art/name.blend> [--to assets/….glb] [--object <name>]", .positionals = &.{"file"}, .required = 1, .options = &.{ opt(.to, "to"), opt(.object, "object") } },
    .{ .name = "art_check_mesh", .tool = "art_check_mesh", .usage = "/art_check_mesh <art/name.blend> [--object <name>] [--params {json}]", .positionals = &.{"file"}, .required = 1, .options = &.{ opt(.object, "object"), opt(.params, "params") }, .checkpoint = .never },
    .{ .name = "art_check_rig", .tool = "art_check_rig", .usage = "/art_check_rig <art/name.blend> [--object <name>] [--params {json}]", .positionals = &.{"file"}, .required = 1, .options = &.{ opt(.object, "object"), opt(.params, "params") }, .checkpoint = .never },
    .{ .name = "art_check_animation", .tool = "art_check_animation", .usage = "/art_check_animation <art/name.blend> [--object <name>] [--params {json}]", .positionals = &.{"file"}, .required = 1, .options = &.{ opt(.object, "object"), opt(.params, "params") }, .checkpoint = .never },
    // Setting up Blender is the person's: the card, never a tool.
    .{ .name = "blender", .person = .setup_blender, .usage = "/blender", .help = "Set up Blender: find it, or install it for you from blender.org, and enable zigame's add-on (the setup card)." },
    .{ .name = "setup_blender", .person = .setup_blender, .usage = "/setup_blender", .help = "Open the Set up Blender card." },
    // So is an agent: `zigame agent-setup` in a terminal.
    .{ .name = "setup_agent", .person = .setup_agent, .usage = "/setup_agent", .help = "Set up a coding agent: install Claude Code, Codex or Antigravity CLI, and sign in, on a card in the chat." },

    // ─── The person's own (never agent tools) ──────────────────────────────
    .{ .name = "rollback", .person = .rollback, .usage = "/rollback <checkpoint id>", .help = "Restore an older checkpoint, through the confirmation card.", .positionals = &.{"id"}, .required = 1 },
    .{ .name = "return_to_latest", .person = .return_to_latest, .usage = "/return_to_latest", .help = "Undo the rollbacks: back to the newest checkpoint, through the card." },
    .{ .name = "switch_to", .person = .switch_to, .usage = "/switch_to <fork>", .help = "Check out a fork, through the confirmation card.", .positionals = &.{"fork"}, .required = 1 },
    .{ .name = "make_main_line", .person = .make_main_line, .usage = "/make_main_line <fork>", .help = "Make the fork you are on the main line; the old one is kept as a fork.", .positionals = &.{"fork"}, .required = 1 },
    .{ .name = "keep_both", .person = .keep_both, .usage = "/keep_both <fork>", .help = "Keep the fork and the main line side by side; nothing is merged.", .positionals = &.{"fork"}, .required = 1 },
    .{ .name = "delete_version", .person = .delete_version, .usage = "/delete_version <name>", .help = "Forget a version's name (the checkpoint stays). Asks first.", .positionals = &.{"name"}, .required = 1, .rest = true, .confirm = true },
    .{ .name = "restore_aside", .person = .restore_aside, .usage = "/restore_aside <id>", .help = "Put files a rollback kept aside back, through the confirmation card.", .positionals = &.{"id"}, .required = 1 },
    .{ .name = "redo", .person = .redo, .usage = "/redo", .help = "Put back what the last undo took away." },
    .{ .name = "discard_play_changes", .person = .discard_play_changes, .usage = "/discard_play_changes", .help = "Show the Keep card for what you tuned while playing; Discard is there." },
    .{ .name = "delete_scene", .person = .delete_scene, .usage = "/delete_scene <scenes/x.json> [--force]", .help = "Delete a scene file, as one checkpoint Undo brings back. Asks first.", .positionals = &.{"path"}, .required = 1, .options = &.{opt(.force, "force")}, .checkpoint = .always, .confirm = true },
    .{ .name = "upload_release", .person = .upload_release, .usage = "/upload_release", .help = "Open /publish, where a built release is uploaded to itch.io." },
    .{ .name = "connect_itch", .person = .connect_itch, .usage = "/connect_itch", .help = "Open /publish, where Connect itch.io installs butler and logs it in." },
    // What the person always allows: theirs to see and take back.
    .{ .name = "permissions", .person = .list_permissions, .usage = "/permissions", .help = "What the agent may do without asking in this project: what you always allow and always deny, and whether every prompt is skipped (Settings > Permissions)." },
    .{ .name = "allow_permission", .person = .add_permission, .usage = "/allow_permission <tool> [all]", .help = "Always allow one tool in this project (with all: in every project), from its next call.", .positionals = &.{ "tool", "scope" }, .required = 1, .checkpoint = .never },
    .{ .name = "deny_permission", .person = .add_permission, .usage = "/deny_permission <tool> [all]", .help = "Always deny one tool in this project (with all: in every project): the agent is refused it without a card, and told why.", .positionals = &.{ "tool", "scope" }, .required = 1, .checkpoint = .never },
    .{ .name = "remove_permission", .person = .remove_permission, .usage = "/remove_permission <tool> [all]", .help = "Take one tool off what you always allow and always deny in this project (with all: every project's lists); it asks again from its next call.", .positionals = &.{ "tool", "scope" }, .required = 1, .checkpoint = .never },
    .{ .name = "bypass_permissions", .person = .set_permission_bypass, .usage = "/bypass_permissions on|off", .help = "Skip every permission prompt in this project (dangerous: on opens Settings > Permissions to confirm it), or ask again (off, at once).", .positionals = &.{"state"}, .required = 1, .checkpoint = .never },
    .{ .name = "turbo", .person = .turbo, .usage = "/turbo [policy|off]", .help = "Turbo mode: no one at the keyboard. The policy (turbo/<policy>.json in your own config folder; safe, built in, when none is named) answers every prompt and no card comes up, the agent decides its own questions, and the next message starts a run held to the policy's time, money and turn limits. off turns it off.", .positionals = &.{"policy"}, .required = 0, .checkpoint = .never },
    .{ .name = "reset_permissions", .person = .reset_permissions, .usage = "/reset_permissions", .help = "Make every always-allowed tool of this project ask again.", .checkpoint = .never },
    // Lanes: copies of the project at .claude/worktrees/.
    .{ .name = "lane_new", .tool = "lane_new", .usage = "/lane_new [name] [label]", .help = "Make a lane: a copy of the project from the last checkpoint, at .claude/worktrees/<name>, with its own worker (lane_new).", .positionals = &.{ "name", "label" }, .required = 0, .checkpoint = .never },
    .{ .name = "lane_ls", .tool = "lane_ls", .usage = "/lane_ls", .help = "List the lanes and their workers (lane_ls).", .checkpoint = .never },
    .{ .name = "lane_stop", .tool = "lane_stop", .usage = "/lane_stop <name>", .help = "Stop a lane's worker; its folder stays (lane_stop).", .positionals = &.{"name"}, .required = 1, .checkpoint = .never },
    .{ .name = "lane_rm", .person = .lane_rm, .usage = "/lane_rm <name> [--force]", .help = "Take a lane away: its worker stopped, its folder removed, its branch kept as fork/<name>. Files not in a checkpoint refuse it unless --force. Asks first.", .positionals = &.{"name"}, .required = 1, .options = &.{opt(.force, "force")}, .checkpoint = .never, .confirm = true },
    .{ .name = "merge_lane", .tool = "merge_lane", .usage = "/merge_lane <name> [--plan] [--take lane|main] [--files a,b] [--entities scenes/main.json#4,...] [{\"choices\":{\"<item>\":\"lane\"}}]", .help = "Merge a lane back into the main copy as one checkpoint Undo takes back; a conflict changes nothing and is named, to choose with --take or choices; --plan writes nothing (merge_lane).", .positionals = &.{"name"}, .required = 1, .options = &.{ opt(.merge_plan, "plan"), opt(.merge_take, "take"), opt(.merge_files, "files"), opt(.merge_entities, "entities") }, .checkpoint = .never },
    .{ .name = "lane_keep", .person = .lane_keep, .usage = "/lane_keep [max-kept] [on|off]", .help = "How many lane copies are kept as forks after their lanes are taken away (the oldest past it are deleted when the next is kept; your own forks never are), and whether each is uploaded to the project's git remote (on|off). With nothing, says what they are (Settings > Lanes).", .positionals = &.{ "max_kept", "upload" }, .required = 0, .checkpoint = .never },
};

/// **Tools whose `/` door is a built-in command of the same job**
/// (`mentions.commands`). The built-in keeps its name and its card or sheet;
/// the table test checks each one exists.
pub const builtin_doors = [_]struct { tool: []const u8, command: []const u8 }{
    .{ .tool = "play", .command = "play" },
    .{ .tool = "pause", .command = "pause" },
    .{ .tool = "stop", .command = "stop" },
    .{ .tool = "step", .command = "step" },
    .{ .tool = "screenshot", .command = "screenshot" },
    .{ .tool = "check", .command = "check" },
    .{ .tool = "events", .command = "events" },
    .{ .tool = "run_tests", .command = "test" },
    .{ .tool = "list_replays", .command = "replays" },
    .{ .tool = "history", .command = "history" },
    // The sheet IS publish's confirmation: version, changelog, targets, then
    // the person's click.
    .{ .tool = "publish", .command = "publish" },
    // The card is the try's every step: start, how far, the report, take,
    // play again and leave, each a click.
    .{ .tool = "upgrade_project", .command = "upgrade" },
    .{ .tool = "upgrade_report", .command = "upgrade" },
    // A person-only op (`api.forbidden_tool_names`), long since a built-in.
    .{ .tool = "undo", .command = "undo" },
};

/// **Tools with no `/` door, and why.** Anything here is a decision, not an
/// omission; the table test fails for a tool that is in neither this list nor
/// the table.
pub const excluded = [_]struct { tool: []const u8, reason: []const u8 }{
    .{ .tool = "approve", .reason = "the agent's permission bridge: it answers a card the agent raised, and a person answers that card by clicking it" },
    // No CLI door either: a question belongs to a live conversation.
    .{ .tool = "ask_person", .reason = "the agent's question to the person: the person's door is the question card it raises, and there is nobody else to ask" },
    // Codex's lane sessions:
    // a session the main agent starts and waits for, inside its own turn.
    .{ .tool = "lane_agent", .reason = "the main agent's call that starts a Codex session in a lane, a paid turn of its own; the person's doors are lane_new and the lanes' views" },
    .{ .tool = "lane_wait", .reason = "the main agent's wait for a lane session it started; the person sees each session's group in the chat and its lane's view" },
    // Tripo: the pictures are named per view, and generating spends the
    // person's credits; the person's doors are the agent and the terminal.
    .{ .tool = "tripo_check", .reason = "the agent's planning step before tripo_generate, its pictures named per view (image, sheet, front …): the person runs it as `zigame tripo <dir> check`" },
    .{ .tool = "tripo_generate", .reason = "spends the person's Tripo credits: the person starts it by asking the agent, whose approval card shows the plan's summary, or as `zigame tripo <dir> generate` in a terminal" },
    // No CLI door either: the request lives in the agent's running game.
    .{ .tool = "allow_game_network", .reason = "answers a network request the game made in the AGENT's run: the person's door is the approval card the agent's call raises; their own Play opens the network without asking, and `zigame net host` / `join` are theirs in a terminal" },
};

/// **The row a typed name runs**, or null. A `-` may stand for a `_`
/// (`/set-component` is `/set_component`).
pub fn find(name: []const u8) ?*const Command {
    for (&commands) |*command| {
        if (sameName(command.name, name)) return command;
    }
    return null;
}

fn sameName(table_name: []const u8, typed: []const u8) bool {
    if (table_name.len != typed.len) return false;
    for (table_name, typed) |wanted, got| {
        const folded = if (got == '-') '_' else got;
        if (wanted != folded) return false;
    }
    return true;
}

/// The `api.tools` row a command runs, or null for a person-only op.
pub fn toolOf(command: *const Command) ?api.Tool {
    if (command.tool.len == 0) return null;
    for (api.tools) |tool| {
        if (std.mem.eql(u8, tool.name, command.tool)) return tool;
    }
    return null;
}

/// **The popup's one line**: the row's own help, else the first sentence of
/// its tool's description — the words the agent reads for the same capability.
pub fn oneLine(command: *const Command) []const u8 {
    if (command.help.len > 0) return command.help;
    const tool = toolOf(command) orelse return "";
    return firstSentence(tool.description);
}

/// Everything up to and including the first full stop that ends a sentence
/// (one followed by a space, or the end); the whole text when there is none.
pub fn firstSentence(text: []const u8) []const u8 {
    var index: usize = 0;
    while (index < text.len) : (index += 1) {
        if (text[index] != '.') continue;
        if (index + 1 == text.len) return text;
        if (text[index + 1] == ' ') return text[0 .. index + 1];
    }
    return text;
}

/// Whether the confirmation card comes first: the tool is never
/// auto-approvable (`requires_user_interaction`) or the row deletes.
pub fn needsConfirmation(command: *const Command) bool {
    if (command.confirm) return true;
    const tool = toolOf(command) orelse return false;
    return tool.requires_user_interaction;
}

// ─── Words ────────────────────────────────────────────────────────────────

pub const SplitError = error{ UnclosedQuote, UnclosedBracket, TooManyWords, OutOfMemory };

/// Most words one command line is split into.
pub const max_words = 64;

/// **One line into words, the way a shell hands them to the CLI.** Spaces
/// separate words; `"…"` or `'…'` keeps spaces in one (a backslash escapes the
/// quote inside double quotes); a word that starts with `{` or `[` runs until
/// its brackets balance, strings included, so JSON needs no quoting at all.
pub fn splitWords(arena: Allocator, text: []const u8) SplitError![]const []const u8 {
    var words: std.ArrayList([]const u8) = .empty;
    var index: usize = 0;
    while (true) {
        while (index < text.len and isSpace(text[index])) index += 1;
        if (index >= text.len) break;
        if (words.items.len == max_words) return error.TooManyWords;
        const start = index;
        switch (text[index]) {
            '"', '\'' => {
                const quote = text[index];
                index += 1;
                var word: std.ArrayList(u8) = .empty;
                while (true) {
                    if (index >= text.len) return error.UnclosedQuote;
                    const byte = text[index];
                    if (byte == quote) {
                        index += 1;
                        break;
                    }
                    if (quote == '"' and byte == '\\' and index + 1 < text.len and (text[index + 1] == '"' or text[index + 1] == '\\')) {
                        try word.append(arena, text[index + 1]);
                        index += 2;
                        continue;
                    }
                    try word.append(arena, byte);
                    index += 1;
                }
                try words.append(arena, word.items);
            },
            '{', '[' => {
                index = try jsonEnd(text, index);
                try words.append(arena, text[start..index]);
            },
            else => {
                while (index < text.len and !isSpace(text[index])) index += 1;
                try words.append(arena, text[start..index]);
            },
        }
    }
    return words.items;
}

/// The index just past the JSON value that starts at `start` (a `{` or `[`).
fn jsonEnd(text: []const u8, start: usize) SplitError!usize {
    var depth: usize = 0;
    var index = start;
    var in_string = false;
    while (index < text.len) : (index += 1) {
        const byte = text[index];
        if (in_string) {
            if (byte == '\\') {
                index += 1;
            } else if (byte == '"') {
                in_string = false;
            }
            continue;
        }
        switch (byte) {
            '"' => in_string = true,
            '{', '[' => depth += 1,
            '}', ']' => {
                depth -= 1;
                if (depth == 0) return index + 1;
            },
            else => {},
        }
    }
    return error.UnclosedBracket;
}

fn isSpace(byte: u8) bool {
    return byte == ' ' or byte == '\t' or byte == '\r' or byte == '\n';
}

/// A `/name tail` line: the name, and everything after it (trimmed).
pub const Line = struct { name: []const u8, tail: []const u8 };

/// Split a composer line into its command name and the rest; null when it does
/// not start with `/` or names nothing.
pub fn splitLine(text: []const u8) ?Line {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    if (trimmed.len < 2 or trimmed[0] != '/') return null;
    const body = trimmed[1..];
    const space = std.mem.indexOfAny(u8, body, " \t\r\n");
    const name = if (space) |at| body[0..at] else body;
    const tail = if (space) |at| std.mem.trim(u8, body[at + 1 ..], " \t\r\n") else "";
    if (name.len == 0) return null;
    return .{ .name = name, .tail = tail };
}

// ─── Arguments ─────────────────────────────────────────────────────────────

/// The live entities, listed once per command and only when a word names one.
/// Tests hand a fixed `list` and no session.
pub const Entities = struct {
    session: ?*Session = null,
    list: ?[]const api.EntitySummary = null,

    fn all(self: *Entities, arena: Allocator) Allocator.Error![]const api.EntitySummary {
        if (self.list) |list| return list;
        const session = self.session orelse return &.{};
        const list: []const api.EntitySummary = session.ops().listEntities(arena) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => &.{},
        };
        self.list = list;
        return list;
    }
};

/// What a command's words became.
pub const Built = union(enum) {
    /// Run `tool` with these arguments.
    call: struct { tool: []const u8, arguments: ObjectMap },
    /// The words do not fit: the reason, in words.
    problem: []const u8,
    /// `--help` was asked for.
    help,
    /// The positional words, for a row with no tool behind it (a person-only
    /// op, `/checkpoint`).
    words: struct { positionals: []const []const u8, invocation: Invocation },
};

/// **The words after the name, turned into the tool's arguments** (or the
/// reason they cannot be). Pure but for entity names, which `entities`
/// resolves.
pub fn build(arena: Allocator, command: *const Command, tail: []const u8, entities: *Entities) !Built {
    if (command.raw) {
        if (std.mem.eql(u8, tail, "--help")) return .help;
        if (command.builder == .checkpoint) {
            return .{ .words = .{ .positionals = if (tail.len > 0) try arena.dupe([]const u8, &.{tail}) else &.{}, .invocation = .{ .command = .editor } } };
        }
        var arguments: ObjectMap = .empty;
        if (tail.len == 0) return .{ .problem = try missing(arena, command, 0) };
        try arguments.put(arena, command.positionals[0], .{ .string = tail });
        return .{ .call = .{ .tool = command.tool, .arguments = arguments } };
    }
    const words = splitWords(arena, tail) catch |err| return .{ .problem = switch (err) {
        error.UnclosedQuote => "a quote is not closed",
        error.UnclosedBracket => "a { or [ is not closed",
        error.TooManyWords => "too many words",
        error.OutOfMemory => return error.OutOfMemory,
    } };
    const invocation = args.parseWords(words) catch |err| return .{ .problem = args.describeError(err) };
    if (invocation.command == .help) return .help;
    if (invocation.command == .version) return .{ .problem = "--version is not a flag of any command" };
    const positionals = invocation.positionals[0..invocation.positional_count];

    // Every flag given must be one the row takes.
    for (std.enums.values(Option)) |option| {
        if (!option.given(&invocation)) continue;
        if (takes(command, option)) continue;
        // `--at` is two flags in one: x,y,z places, a bare word names a checkpoint.
        if (option == .at and takes(command, .at_position)) return .{ .problem = "--at wants x,y,z here" };
        if (option == .at_position and takes(command, .at)) return .{ .problem = "--at wants a checkpoint id here" };
        return .{ .problem = try std.fmt.allocPrint(arena, "{s} does nothing for /{s}", .{ option.flag(), command.name }) };
    }

    if (command.person != null or command.builder == .checkpoint) {
        if (positionals.len < command.required) return .{ .problem = try missing(arena, command, positionals.len) };
        if (positionals.len > command.positionals.len and !command.rest) return .{ .problem = "too many words" };
        return .{ .words = .{ .positionals = try arena.dupe([]const u8, positionals), .invocation = invocation } };
    }

    return switch (command.builder) {
        .generic => buildGeneric(arena, command, command.tool, positionals, &invocation, entities),
        .variable => buildVariable(arena, positionals, false),
        .vars => buildVars(arena, positionals),
        .debug_draw => buildDebugDraw(arena, positionals),
        .weather => buildWeather(arena, positionals, invocation.in_seconds),
        .moments => buildMoments(arena, positionals, &invocation),
        .checkpoint => unreachable,
    };
}

fn takes(command: *const Command, option: Option) bool {
    for (command.options) |mapped| {
        if (mapped.option == option) return true;
    }
    return false;
}

fn missing(arena: Allocator, command: *const Command, have: usize) ![]const u8 {
    const wanted = if (have < command.positionals.len) command.positionals[have] else "an argument";
    return std.fmt.allocPrint(arena, "missing <{s}>", .{wanted});
}

/// The schema's `properties` object for a tool.
fn propertiesOf(arena: Allocator, tool_name: []const u8) !?ObjectMap {
    for (api.tools) |tool| {
        if (!std.mem.eql(u8, tool.name, tool_name)) continue;
        const root = try std.json.parseFromSliceLeaky(Value, arena, tool.input_schema, .{});
        if (root != .object) return null;
        const properties = root.object.get("properties") orelse return null;
        return if (properties == .object) properties.object else null;
    }
    return null;
}

const Kind = enum { integer, number, boolean, string, object, array, any };

/// What one tool argument accepts, read from its JSON Schema.
const Property = struct {
    name: []const u8,
    kind: Kind = .any,
    nullable: bool = false,
    item: Kind = .any,

    /// An entity id: named by an id, `#id`, `@Name`, `Name#id` or a name.
    fn isEntity(self: Property) bool {
        const names = [_][]const u8{ "entity", "parent", "onto", "primary", "entities", "target" };
        const integer = self.kind == .integer or (self.kind == .array and self.item == .integer);
        if (!integer) return false;
        for (names) |name| {
            if (std.mem.eql(u8, self.name, name)) return true;
        }
        return false;
    }
};

fn kindOf(schema: Value) struct { kind: Kind, nullable: bool } {
    if (schema != .object) return .{ .kind = .any, .nullable = false };
    if (schema.object.get("type")) |type_value| {
        switch (type_value) {
            .string => |name| return .{ .kind = kindNamed(name), .nullable = false },
            .array => |list| {
                var kind: Kind = .any;
                var nullable = false;
                for (list.items) |item| {
                    if (item != .string) continue;
                    if (std.mem.eql(u8, item.string, "null")) {
                        nullable = true;
                    } else if (kind == .any) {
                        kind = kindNamed(item.string);
                    }
                }
                return .{ .kind = kind, .nullable = nullable };
            },
            else => {},
        }
    }
    if (schema.object.get("enum")) |choices| {
        var nullable = false;
        if (choices == .array) {
            for (choices.array.items) |choice| {
                if (choice == .null) nullable = true;
            }
        }
        return .{ .kind = .string, .nullable = nullable };
    }
    return .{ .kind = .any, .nullable = false };
}

fn kindNamed(name: []const u8) Kind {
    return std.meta.stringToEnum(Kind, name) orelse .any;
}

fn propertyOf(properties: ?ObjectMap, name: []const u8) Property {
    var property: Property = .{ .name = name };
    const map = properties orelse return property;
    const schema = map.get(name) orelse return property;
    const kind = kindOf(schema);
    property.kind = kind.kind;
    property.nullable = kind.nullable;
    if (schema == .object) {
        if (schema.object.get("items")) |items| property.item = kindOf(items).kind;
    }
    return property;
}

const Converted = union(enum) { value: Value, problem: []const u8 };

fn buildGeneric(
    arena: Allocator,
    command: *const Command,
    tool_name: []const u8,
    positionals: []const []const u8,
    invocation: *const Invocation,
    entities: *Entities,
) !Built {
    const properties = try propertiesOf(arena, tool_name);
    var arguments: ObjectMap = .empty;
    var slot: usize = 0;
    var index: usize = 0;
    while (index < positionals.len) : (index += 1) {
        const word = positionals[index];
        const is_object = word.len > 0 and word[0] == '{';
        if (is_object) {
            // A `{…}` word fills the next object-typed slot, else it is the
            // tool's arguments themselves.
            var target: ?usize = null;
            var look = slot;
            while (look < command.positionals.len) : (look += 1) {
                if (propertyOf(properties, command.positionals[look]).kind == .object) {
                    target = look;
                    break;
                }
            }
            if (target == null) {
                const parsed = std.json.parseFromSliceLeaky(Value, arena, word, .{}) catch return .{ .problem = "that {…} is not valid JSON" };
                if (parsed != .object) return .{ .problem = "that {…} is not a JSON object" };
                for (parsed.object.keys(), parsed.object.values()) |key, value| try arguments.put(arena, key, value);
                continue;
            }
            slot = target.?;
        }
        if (slot >= command.positionals.len) {
            return .{ .problem = try std.fmt.allocPrint(arena, "too many words (from \"{s}\")", .{word}) };
        }
        const property = propertyOf(properties, command.positionals[slot]);
        const last = slot + 1 == command.positionals.len;
        if (command.rest and last and index + 1 < positionals.len) {
            // The rest of the words: one string, or one item each.
            const remaining = positionals[index..];
            const converted = if (property.kind == .array)
                try convertItems(arena, property, remaining, entities)
            else
                try convert(arena, property, try std.mem.join(arena, " ", remaining), entities);
            switch (converted) {
                .value => |value| try arguments.put(arena, property.name, value),
                .problem => |problem| return .{ .problem = problem },
            }
            slot += 1;
            break;
        }
        switch (try convert(arena, property, word, entities)) {
            .value => |value| try arguments.put(arena, property.name, value),
            .problem => |problem| return .{ .problem = problem },
        }
        slot += 1;
    }
    for (command.positionals[0..command.required], 0..) |name, position| {
        if (!arguments.contains(name)) return .{ .problem = try missing(arena, command, position) };
    }
    for (command.options) |mapped| {
        if (!mapped.option.given(invocation)) continue;
        try putOption(arena, &arguments, mapped, invocation);
    }
    return .{ .call = .{ .tool = tool_name, .arguments = arguments } };
}

/// A flag's value, written where the row says it goes.
fn putOption(arena: Allocator, arguments: *ObjectMap, mapped: OptionMap, invocation: *const Invocation) !void {
    const property = mapped.property;
    const value: Value = switch (mapped.option) {
        .at_position => try vec3(arena, invocation.at_position.?),
        .at => .{ .string = invocation.at.? },
        .parent => .{ .integer = invocation.parent.? },
        .name => .{ .string = invocation.name.? },
        .standing, .invert, .compare, .write_baseline, .force, .sign, .background, .remove, .preview, .replace, .simple, .with_body => .{ .bool = true },
        .no_strip => .{ .bool = false },
        .like => .{ .string = invocation.effect.like.? },
        .set => .{ .string = try invocation.effect.settings(arena) },
        .light => .{ .string = invocation.effect.light.? },
        .motion => .{ .string = invocation.effect.motion.? },
        .lift => .{ .float = invocation.effect.lift.? },
        .fluid => .{ .string = invocation.effect.fluid.? },
        .cells => {
            try arguments.put(arena, "columns", .{ .integer = invocation.effect.columns.? });
            try arguments.put(arena, "rows", .{ .integer = invocation.effect.rows.? });
            return;
        },
        .side => .{ .integer = invocation.effect.side.? },
        .start => .{ .float = invocation.effect.start.? },
        .music_key => .{ .string = invocation.music_key.? },
        .tempo => .{ .float = invocation.tempo.? },
        .bars => .{ .integer = invocation.bars.? },
        .intro_bars => .{ .integer = invocation.intro_bars.? },
        .instruments => .{ .string = invocation.instruments.? },
        .lead => .{ .string = invocation.lead.? },
        .into => .{ .string = invocation.into.? },
        .kinds => .{ .string = invocation.kinds.? },
        .within => .{ .string = invocation.within.? },
        .fit_height => .{ .float = invocation.fit_height.? },
        .mass => .{ .float = invocation.mass.? },
        .license => .{ .string = invocation.license.? },
        .author => .{ .string = invocation.author.? },
        .source => .{ .string = invocation.source.? },
        .title => .{ .string = invocation.title.? },
        .attribution => .{ .string = invocation.attribution.? },
        .stage => .{ .string = invocation.stage.? },
        // `--params {…}`: the object itself, so the tool sees an object.
        .params => std.json.parseFromSliceLeaky(Value, arena, invocation.params.?, .{}) catch return error.InvalidJson,
        .spawn => std.json.parseFromSliceLeaky(Value, arena, invocation.spawn.?, .{}) catch return error.InvalidJson,
        .file => .{ .string = invocation.file.? },
        .views => try commaList(arena, invocation.views.?),
        .merge_plan => .{ .bool = true },
        .merge_take => .{ .string = invocation.merge_take.? },
        .merge_files => try commaList(arena, invocation.merge_files.?),
        .merge_entities => try commaList(arena, invocation.merge_entities.?),
        .components => try commaList(arena, invocation.components.?),
        .to => .{ .string = invocation.to.? },
        .object => .{ .string = invocation.object.? },
        .index => .{ .integer = invocation.index.? },
        // `--local` keeps the LOCAL transform: `keep_world` false.
        .local => .{ .bool = false },
        .absolute => .{ .string = "absolute" },
        .flat, .sheet => .{ .bool = true },
        .memory => .{ .bool = true },
        .group => .{ .string = invocation.group.? },
        .clear => .{ .bool = true },
        .space => .{ .string = @tagName(invocation.space) },
        .kind => .{ .string = invocation.kind.? },
        .onto => .{ .integer = invocation.onto.? },
        .out => .{ .string = invocation.out.? },
        .component => .{ .string = invocation.component.? },
        .field => .{ .string = invocation.field.? },
        .keys => try commaList(arena, invocation.keys.?),
        .negative_keys => try commaList(arena, invocation.negative_keys.?),
        .mouse_buttons => try commaList(arena, invocation.mouse_buttons.?),
        .pad_buttons => try commaList(arena, invocation.pad_buttons.?),
        .negative_pad_buttons => try commaList(arena, invocation.negative_pad_buttons.?),
        .pad_axes => try commaList(arena, invocation.pad_axes.?),
        .targets => try commaList(arena, invocation.targets.?),
        .dead_zone => .{ .float = invocation.dead_zone.? },
        .scale => .{ .float = invocation.scale.? },
        .from => .{ .string = invocation.from.? },
        .limit => .{ .integer = @intCast(@min(invocation.limit.?, std.math.maxInt(i64))) },
        .low => .{ .float = invocation.low.? },
        .high => .{ .float = invocation.high.? },
        .pad => .{ .integer = invocation.pad.? },
        .seconds => .{ .float = invocation.seconds.? },
        .in_seconds => .{ .float = invocation.in_seconds.? },
        .peers => .{ .integer = invocation.peers.? },
        .players => .{ .integer = invocation.players.? },
        .net_model => .{ .string = @tagName(invocation.net_model.?) },
        .latency => .{ .integer = invocation.latency_ms.? },
        .jitter => .{ .integer = invocation.jitter_ms.? },
        .loss => .{ .float = invocation.loss_percent.? },
        .seed => .{ .integer = @intCast(invocation.seed.?) },
        .volume => .{ .float = invocation.volume.? },
        .pitch => .{ .float = invocation.pitch.? },
        .bus => .{ .string = invocation.bus.? },
        .size => {
            try arguments.put(arena, "width", .{ .integer = invocation.width.? });
            try arguments.put(arena, "height", .{ .integer = invocation.height.? });
            return;
        },
        .scene => .{ .string = invocation.scene.? },
        .frames => .{ .integer = invocation.frames.? },
        .frame => .{ .integer = std.math.cast(i64, invocation.frame.?) orelse std.math.maxInt(i64) },
        .baseline => .{ .string = invocation.baseline.? },
        .runs => .{ .integer = invocation.runs.? },
        .reason => .{ .string = invocation.reason.? },
        .chrome_trace => .{ .string = invocation.chrome_trace.? },
        .bump => {
            // A named bump, or the version itself.
            if (invocation.release_version) |version| {
                try arguments.put(arena, "version", .{ .string = version });
            } else {
                try arguments.put(arena, property, .{ .string = @tagName(invocation.bump) });
            }
            return;
        },
        .max => .{ .integer = invocation.max.? },
        .until => .{ .integer = @intCast(@min(invocation.until.?, std.math.maxInt(i64))) },
        .since => .{ .integer = @intCast(@min(invocation.since.?, std.math.maxInt(i64))) },
        .entity => .{ .integer = invocation.entity.? },
        .camera => .{ .string = invocation.camera_bookmark orelse @tagName(invocation.camera) },
        .filter => .{ .string = invocation.filter.? },
        .radius => .{ .float = invocation.radius.? },
        .turn => .{ .float = invocation.turn_degrees.? },
        .move => .{ .string = invocation.move.? },
        .clips => .{ .string = invocation.clips.? },
        .clip => .{ .string = invocation.clip.? },
        .fps => .{ .integer = invocation.fps.? },
        .strength => .{ .float = invocation.strength.? },
        .balance => .{ .float = invocation.balance.? },
        // `--limp` and `--recover` are the two values of one property.
        .limp => .{ .bool = true },
        .recover => .{ .bool = false },
        .release, .only, .detail => .{ .bool = true },
        .instead => .{ .bool = invocation.instead.? },
        .limb => .{ .string = invocation.limb.? },
        .ease => .{ .float = invocation.ease.? },
        .save_as => .{ .string = invocation.save_as.? },
        .bones => std.json.parseFromSliceLeaky(Value, arena, invocation.bones.?, .{}) catch return error.InvalidJson,
        .turns => std.json.parseFromSliceLeaky(Value, arena, invocation.turns.?, .{}) catch return error.InvalidJson,
        .stride => .{ .float = invocation.stride.? },
        .feet => .{ .bool = invocation.feet.? },
        .hands => .{ .bool = invocation.hands.? },
    };
    try arguments.put(arena, property, value);
}

fn vec3(arena: Allocator, lanes: [3]f32) !Value {
    var array = std.json.Array.init(arena);
    for (lanes) |lane| try array.append(.{ .float = lane });
    return .{ .array = array };
}

/// `A,B` as a list of strings (the CLI's comma lists).
fn commaList(arena: Allocator, text: []const u8) !Value {
    var array = std.json.Array.init(arena);
    var parts = std.mem.splitScalar(u8, text, ',');
    while (parts.next()) |part| {
        const trimmed = std.mem.trim(u8, part, " ");
        if (trimmed.len == 0) continue;
        try array.append(.{ .string = trimmed });
    }
    return .{ .array = array };
}

/// One word as the value of `property`.
fn convert(arena: Allocator, property: Property, word: []const u8, entities: *Entities) Allocator.Error!Converted {
    if (property.nullable and std.mem.eql(u8, word, "null")) return .{ .value = .null };
    if (property.isEntity() and property.kind == .integer) {
        // "none" or "root" puts an entity at the top: no parent.
        if (std.mem.eql(u8, property.name, "parent") and (std.mem.eql(u8, word, "none") or std.mem.eql(u8, word, "root"))) {
            return .{ .value = .null };
        }
        return resolveEntity(arena, word, entities);
    }
    return switch (property.kind) {
        .integer => if (std.fmt.parseInt(i64, word, 10)) |number| .{ .value = .{ .integer = number } } else |_| .{
            .problem = try std.fmt.allocPrint(arena, "<{s}> wants a whole number, not \"{s}\"", .{ property.name, word }),
        },
        .number => blk: {
            const number = std.fmt.parseFloat(f64, word) catch break :blk .{
                .problem = try std.fmt.allocPrint(arena, "<{s}> wants a number, not \"{s}\"", .{ property.name, word }),
            };
            if (!std.math.isFinite(number)) break :blk .{ .problem = try std.fmt.allocPrint(arena, "<{s}> wants a finite number", .{property.name}) };
            break :blk .{ .value = .{ .float = number } };
        },
        .boolean => if (parseBool(word)) |flag| .{ .value = .{ .bool = flag } } else .{
            .problem = try std.fmt.allocPrint(arena, "<{s}> wants true or false, not \"{s}\"", .{ property.name, word }),
        },
        .object => blk: {
            const parsed = std.json.parseFromSliceLeaky(Value, arena, word, .{}) catch break :blk .{
                .problem = try std.fmt.allocPrint(arena, "<{s}> wants a JSON object like {{\"key\":1}}", .{property.name}),
            };
            if (parsed != .object) break :blk .{ .problem = try std.fmt.allocPrint(arena, "<{s}> wants a JSON object like {{\"key\":1}}", .{property.name}) };
            break :blk .{ .value = parsed };
        },
        .array => blk: {
            if (word.len > 0 and word[0] == '[') {
                const parsed = std.json.parseFromSliceLeaky(Value, arena, word, .{}) catch break :blk .{
                    .problem = try std.fmt.allocPrint(arena, "<{s}> is not a valid JSON list", .{property.name}),
                };
                if (parsed != .array) break :blk .{ .problem = try std.fmt.allocPrint(arena, "<{s}> wants a list", .{property.name}) };
                break :blk .{ .value = parsed };
            }
            break :blk try convertItems(arena, property, &.{word}, entities);
        },
        .string => .{ .value = .{ .string = word } },
        .any => blk: {
            if (word.len > 0 and (word[0] == '{' or word[0] == '[')) {
                if (std.json.parseFromSliceLeaky(Value, arena, word, .{})) |parsed| break :blk .{ .value = parsed } else |_| {}
            }
            break :blk .{ .value = .{ .string = word } };
        },
    };
}

/// Words (each maybe `a,b,c`) as the items of an array argument.
fn convertItems(arena: Allocator, property: Property, words: []const []const u8, entities: *Entities) Allocator.Error!Converted {
    var array = std.json.Array.init(arena);
    const item: Property = .{ .name = property.name, .kind = property.item, .nullable = false };
    const entity_items = property.isEntity();
    for (words) |word| {
        var parts = std.mem.splitScalar(u8, word, ',');
        while (parts.next()) |part| {
            const trimmed = std.mem.trim(u8, part, " ");
            if (trimmed.len == 0) continue;
            const converted = if (entity_items) try resolveEntity(arena, trimmed, entities) else try convert(arena, item, trimmed, entities);
            switch (converted) {
                .value => |value| try array.append(value),
                .problem => |problem| return .{ .problem = problem },
            }
        }
    }
    return .{ .value = .{ .array = array } };
}

fn parseBool(word: []const u8) ?bool {
    const yes = [_][]const u8{ "true", "yes", "on", "1" };
    const no = [_][]const u8{ "false", "no", "off", "0" };
    for (yes) |candidate| {
        if (std.ascii.eqlIgnoreCase(word, candidate)) return true;
    }
    for (no) |candidate| {
        if (std.ascii.eqlIgnoreCase(word, candidate)) return false;
    }
    return null;
}

/// **An entity named the ways the chat names one**: `12`, `#12`, `@Cube`,
/// `Cube#12` or `Cube`. A name must be unambiguous: two entities called
/// `Cube` is an answer that says which ids to pick from, never a guess.
fn resolveEntity(arena: Allocator, word: []const u8, entities: *Entities) Allocator.Error!Converted {
    var text = word;
    if (text.len > 0 and text[0] == '@') text = text[1..];
    if (std.mem.lastIndexOfScalar(u8, text, '#')) |hash| {
        if (std.fmt.parseInt(u32, text[hash + 1 ..], 10)) |id| return .{ .value = .{ .integer = id } } else |_| {}
    }
    if (std.fmt.parseInt(u32, text, 10)) |id| return .{ .value = .{ .integer = id } } else |_| {}
    if (text.len == 0) return .{ .problem = "an entity needs an id or a name" };
    const all = try entities.all(arena);
    for ([_]bool{ true, false }) |exact_case| {
        var found: std.ArrayList(api.Entity) = .empty;
        for (all) |summary| {
            const same = if (exact_case) std.mem.eql(u8, summary.name, text) else std.ascii.eqlIgnoreCase(summary.name, text);
            if (same) try found.append(arena, summary.id);
        }
        if (found.items.len == 1) return .{ .value = .{ .integer = found.items[0] } };
        if (found.items.len > 1) {
            var ids: []const u8 = "";
            for (found.items, 0..) |id, position| {
                if (position == 4) {
                    ids = try std.fmt.allocPrint(arena, "{s}, …", .{ids});
                    break;
                }
                ids = try std.fmt.allocPrint(arena, "{s}{s}#{d}", .{ ids, if (position == 0) "" else ", ", id });
            }
            return .{ .problem = try std.fmt.allocPrint(arena, "{d} entities are called \"{s}\" ({s}): name one by its id, e.g. #{d}", .{ found.items.len, text, ids, found.items[0] }) };
        }
    }
    return .{ .problem = try std.fmt.allocPrint(arena, "no entity is called \"{s}\"", .{text}) };
}

/// `set_variable`'s value, typed the way `zigame vars set` types it: a number,
/// `true`/`false`, or a word.
fn buildVariable(arena: Allocator, positionals: []const []const u8, adding: bool) !Built {
    if (positionals.len < 2) return .{ .problem = if (positionals.len == 0) "missing <name>" else "missing <value>" };
    if (positionals.len > 2) return .{ .problem = "too many words: a value with spaces goes in quotes" };
    var arguments: ObjectMap = .empty;
    try arguments.put(arena, "name", .{ .string = positionals[0] });
    const value = positionals[1];
    if (std.fmt.parseFloat(f64, value)) |number| {
        if (!std.math.isFinite(number)) return .{ .problem = "the value must be a finite number" };
        try arguments.put(arena, "number", .{ .float = number });
    } else |_| {
        if (adding) return .{ .problem = try std.fmt.allocPrint(arena, "add needs a number, not \"{s}\"", .{value}) };
        if (std.mem.eql(u8, value, "true") or std.mem.eql(u8, value, "false")) {
            try arguments.put(arena, "flag", .{ .bool = value[0] == 't' });
        } else {
            try arguments.put(arena, "text", .{ .string = value });
        }
    }
    if (adding) try arguments.put(arena, "add", .{ .bool = true });
    return .{ .call = .{ .tool = "set_variable", .arguments = arguments } };
}

/// `vars [ls] | set <name> <value> | add <name> <number>` — the CLI group.
fn buildVars(arena: Allocator, positionals: []const []const u8) !Built {
    if (positionals.len == 0 or std.mem.eql(u8, positionals[0], "ls")) {
        if (positionals.len > 1) return .{ .problem = "too many words" };
        return .{ .call = .{ .tool = "get_variables", .arguments = .empty } };
    }
    if (std.mem.eql(u8, positionals[0], "set")) return buildVariable(arena, positionals[1..], false);
    if (std.mem.eql(u8, positionals[0], "add")) return buildVariable(arena, positionals[1..], true);
    return .{ .problem = try std.fmt.allocPrint(arena, "vars takes ls, set or add, not \"{s}\"", .{positionals[0]}) };
}

/// `ls`, or a kind (or an object of `Weather` fields) and how long it takes.
fn buildWeather(arena: Allocator, positionals: []const []const u8, seconds: ?f64) !Built {
    if (positionals.len > 1) return .{ .problem = "too many words" };
    if (positionals.len == 0 or std.mem.eql(u8, positionals[0], "ls")) {
        if (seconds != null) return .{ .problem = "--in wants a weather: /weather rain --in 10" };
        return .{ .call = .{ .tool = "get_environment", .arguments = .empty } };
    }
    const wanted = @import("../ops/weather_part.zig").wanted(arena, positionals[0], seconds) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidJson => return .{ .problem = "that {…} is not valid JSON" },
    };
    var arguments: ObjectMap = .empty;
    try arguments.put(arena, "weather", wanted);
    return .{ .call = .{ .tool = "set_environment", .arguments = arguments } };
}

/// `show|hide|only <layers>` or `view <name>` for `set_debug_draw`.
fn buildDebugDraw(arena: Allocator, positionals: []const []const u8) !Built {
    if (positionals.len == 0) return .{ .problem = "missing show, hide, only or view" };
    const verb = positionals[0];
    if (std.mem.eql(u8, verb, "view")) {
        if (positionals.len != 2) return .{ .problem = "view takes one name: " ++ @import("../debug_draw/views.zig").names };
        var chosen: ObjectMap = .empty;
        try chosen.put(arena, "view", .{ .string = positionals[1] });
        return .{ .call = .{ .tool = "set_debug_draw", .arguments = chosen } };
    }
    const verbs = [_][]const u8{ "show", "hide", "only" };
    var known = false;
    for (verbs) |candidate| {
        if (std.mem.eql(u8, verb, candidate)) known = true;
    }
    if (!known) return .{ .problem = try std.fmt.allocPrint(arena, "set_debug_draw takes show, hide, only or view, not \"{s}\"", .{verb}) };
    if (positionals.len < 2) return .{ .problem = "missing the layers (colliders, triggers, … or all)" };
    var array = std.json.Array.init(arena);
    for (positionals[1..]) |word| {
        var parts = std.mem.splitScalar(u8, word, ',');
        while (parts.next()) |part| {
            const trimmed = std.mem.trim(u8, part, " ");
            if (trimmed.len > 0) try array.append(.{ .string = trimmed });
        }
    }
    var arguments: ObjectMap = .empty;
    try arguments.put(arena, verb, .{ .array = array });
    return .{ .call = .{ .tool = "set_debug_draw", .arguments = arguments } };
}

/// The moments as the tool's own list; the tool reads each word (`api.parseMoment`).
fn buildMoments(arena: Allocator, positionals: []const []const u8, invocation: *const args.Invocation) !Built {
    var moments = std.json.Array.init(arena);
    for (positionals) |word| try moments.append(.{ .string = word });
    var arguments: ObjectMap = .empty;
    try arguments.put(arena, "moments", .{ .array = moments });
    if (invocation.sheet) try arguments.put(arena, "sheet", .{ .bool = true });
    if (invocation.width) |width| try arguments.put(arena, "width", .{ .integer = width });
    if (invocation.height) |height| try arguments.put(arena, "height", .{ .integer = height });
    return .{ .call = .{ .tool = "play_look", .arguments = arguments } };
}

// ─── Running ───────────────────────────────────────────────────────────────

pub const RunOptions = struct {
    /// The person already said yes on the approval card.
    confirmed: bool = false,
    /// **Every permission prompt is skipped in this project** (`AgentSession.bypassOn`): a command's own card does not come up —
    /// except for a tool the person always denies, whose card they still
    /// answer themselves (it is their own command, so it is neither refused
    /// nor waved through).
    skip_prompts: bool = false,
};

/// What a command did, for the chat pane to show.
pub const Outcome = union(enum) {
    /// Not a command this table knows: the caller says so.
    unknown,
    /// It ran (or could not): one compact row, maybe a checkpoint.
    done: Done,
    /// It deletes or is never auto-approvable: ask first, then run it again
    /// with `confirmed`.
    confirm: Confirm,
    /// A person-only history action whose own card the chat pane puts up.
    route: Route,
};

pub const Done = struct {
    /// The row: what was typed, then what changed or why not.
    text: []const u8,
    failed: bool = false,
    /// The `edit:` checkpoint it made; null when nothing was committed.
    checkpoint: ?api.CheckpointResult = null,
    /// The checkpoint's caption (what was typed, clipped).
    caption: []const u8 = "",
};

pub const Confirm = struct { title: []const u8, detail: []const u8 };

pub const Route = union(enum) {
    /// Plan a rollback to this checkpoint and show the confirmation card.
    plan_rollback: []const u8,
    /// Plan "return to latest" and show the card.
    return_to_latest,
    /// Plan a switch to this fork and show the card.
    plan_switch: []const u8,
    /// Show the card for this kept-aside set.
    restore_aside: []const u8,
    /// Show the Keep card (with Discard) for this many play-mode changes.
    keep_card: u32,
    /// Open the `/publish` sheet.
    publish_sheet,
    /// Open `/settings` on Permissions.
    permissions_page,
    /// Show the Set up Blender card in the chat.
    blender_card,
    /// Show the card that sets up a coding agent, with every agent on it.
    agent_card,
    /// `/replay` of a recording another zigame made and plays: off the frame,
    /// with its card (`ops/replay_background.zig`).
    replay_elsewhere: struct { request: api.ReplayRequest, frames: u64 },
    /// Every permission prompt asks again: the store's switch is off
    /// already; the chat ends this run's flag too and says so.
    turn_off_bypass,
    /// Turbo mode on under this policy, or off (`off`): the chat's own
    /// state, so the chat does it (`chat_turbo.zig`).
    turbo: []const u8,
};

/// Longest checkpoint caption (the chat's commit-subject limit).
pub const caption_max_len = 72;
/// Most lines and bytes a result row shows before it says how much it left out.
pub const max_result_lines = 12;
pub const max_result_bytes = 1500;

/// **Run one composer line.** `.unknown` when it names no row. Everything the
/// person needs to read comes back in words; only allocation failure is an
/// error. Allocates into `arena`, which the caller owns.
pub fn run(arena: Allocator, session: *Session, line: []const u8, options: RunOptions) !Outcome {
    const parts = splitLine(line) orelse return .unknown;
    const command = find(parts.name) orelse return .unknown;
    const shown = std.mem.trim(u8, line, " \t\r\n");
    var entities: Entities = .{ .session = session };
    const built = try build(arena, command, parts.tail, &entities);
    switch (built) {
        .help => return .{ .done = .{ .text = try helpText(arena, command) } },
        .problem => |problem| return .{ .done = .{
            .failed = true,
            .text = try std.fmt.allocPrint(arena, "{s} → {s}\nusage: {s}", .{ shown, problem, command.usage }),
        } },
        else => {},
    }
    // A tool the person always allows in this project does not ask them
    // either (D33 (4)): one answer, whoever calls it.
    var always_allowed: ?permissions.Key = null;
    var skipped = false;
    if (needsConfirmation(command) and !options.confirmed) {
        const key = keyFor(arena, session, command, built);
        const denied = key != null and permission_ops.alwaysDenies(session, key.?.tool);
        skipped = options.skip_prompts and !denied and (key == null or permissions.skippable(key.?.tool));
        if (!skipped and (key == null or !permission_ops.alwaysAllows(session, key.?))) {
            return .{ .confirm = .{
                .title = try std.fmt.allocPrint(arena, "Run {s}?", .{shown}),
                .detail = oneLine(command),
            } };
        }
        if (!skipped) always_allowed = key;
    }
    var outcome = switch (built) {
        .words => |words| if (command.person) |person|
            try runPerson(arena, session, command, person, words.positionals, &words.invocation, shown)
        else
            try runCheckpoint(arena, session, words.positionals, shown),
        .call => |call| elsewhere(session, call.tool, call.arguments) orelse try runTool(arena, session, command, call.tool, call.arguments, shown),
        .help, .problem => unreachable,
    };
    if (always_allowed) |key| switch (outcome) {
        .done => |*done| done.text = try std.fmt.allocPrint(arena, "{s}\n(no card: you always allow {s} in this project — /permissions to change that)", .{ done.text, key.tool }),
        else => {},
    };
    if (skipped) switch (outcome) {
        .done => |*done| done.text = try std.fmt.allocPrint(arena, "{s}\n(no card: every permission prompt is skipped in this project — /permissions to change that)", .{done.text}),
        else => {},
    };
    return outcome;
}

/// The route of a `/replay` that another version plays; null for everything
/// else, which runs in line.
fn elsewhere(session: *Session, tool: []const u8, arguments: ObjectMap) ?Outcome {
    if (!std.mem.eql(u8, tool, "replay")) return null;
    const path = arguments.get("path") orelse return null;
    const until = arguments.get("until") orelse .null;
    if (path != .string or (until != .null and (until != .integer or until.integer < 0))) return null;
    const request: api.ReplayRequest = .{ .path = path.string, .until = if (until == .integer) @intCast(until.integer) else null };
    const frames = session.replays.framesElsewhere(session, request) orelse return null;
    return .{ .route = .{ .replay_elsewhere = .{ .request = request, .frames = frames } } };
}

/// **What an Always allow on this command's confirmation card remembers**
/// (D33 (4)): the tool it runs by the engine's name — for `/tool`,
/// `project_<name>` at the digest of the file that registers it now — or a
/// person-only op by its own name (`delete_scene`). Null when there is
/// nothing it could remember (a `/tool` naming no registered tool).
fn keyFor(arena: Allocator, session: *Session, command: *const Command, built: Built) ?permissions.Key {
    if (command.person) |person| return permissions.Key.of(@tagName(person));
    const call = switch (built) {
        .call => |call| call,
        else => return if (command.tool.len > 0) permissions.Key.of(command.tool) else null,
    };
    if (!std.mem.eql(u8, call.tool, "call_project_tool")) return permissions.Key.of(call.tool);
    const named = call.arguments.get("name") orelse return null;
    if (named != .string) return null;
    const listed = session.ops().listProjectTools(arena) catch return null;
    const tool = listed.find(named.string) orelse return null;
    const key_tool = std.fmt.allocPrint(arena, "{s}{s}", .{ api.project_tool_prefix, tool.name }) catch return null;
    return .{ .tool = key_tool, .digest = tool.digest };
}

/// **The key an Always allow on `line`'s confirmation card writes** — what
/// the chat's card remembers when the person clicks it (the line is parsed
/// again at the click, the way Allow runs it again). Null when the line names
/// no row, does not parse, or there is nothing to remember.
pub fn alwaysAllowKey(arena: Allocator, session: *Session, line: []const u8) !?permissions.Key {
    const parts = splitLine(line) orelse return null;
    const command = find(parts.name) orelse return null;
    var entities: Entities = .{ .session = session };
    const built = try build(arena, command, parts.tail, &entities);
    switch (built) {
        .help, .problem => return null,
        else => {},
    }
    return keyFor(arena, session, command, built);
}

fn helpText(arena: Allocator, command: *const Command) ![]const u8 {
    const description = if (toolOf(command)) |tool| tool.description else command.help;
    return std.fmt.allocPrint(arena, "{s}\n{s}", .{ command.usage, description });
}

/// The tool through the MCP door's own handler, then the checkpoint.
fn runTool(arena: Allocator, session: *Session, command: *const Command, tool_name: []const u8, arguments: ObjectMap, shown: []const u8) !Outcome {
    var document: std.Io.Writer.Allocating = .init(arena);
    var stringify: std.json.Stringify = .{ .writer = &document.writer };
    var problem: []const u8 = "";
    const context: mcp_tools.Context = .{
        .arena = arena,
        .io = session.io,
        .ops = session.ops(),
        .project_dir = session.project.root,
        // What is typed here is the person's own: a project tool runs without
        // the approval an agent's first call needs.
        .person = true,
    };
    mcp_tools.call(context, tool_name, arguments, &stringify, &problem) catch |err| switch (err) {
        error.InvalidParams => return .{ .done = .{
            .failed = true,
            .text = try std.fmt.allocPrint(arena, "{s} → {s}\nusage: {s}", .{ shown, problem, command.usage }),
        } },
        error.UnknownTool => return .{ .done = .{ .failed = true, .text = try std.fmt.allocPrint(arena, "{s} → no tool called {s}", .{ shown, tool_name }) } },
        error.OutOfMemory => return error.OutOfMemory,
        error.WriteFailed => return error.OutOfMemory,
    };
    const answer = try readAnswer(arena, document.written());
    // The tool answers a program with the slug; the person reads the name.
    const said = if (!answer.failed and std.mem.eql(u8, tool_name, "set_agent_model")) try agentModelWords(arena, session) orelse answer.text else answer.text;
    var done: Done = .{ .failed = answer.failed, .text = try row(arena, shown, said) };
    const tool = toolOf(command);
    const wants = switch (command.checkpoint) {
        .never => false,
        .always => true,
        .auto => if (tool) |found| found.mutates else false,
    };
    // A change the person typed is on the copy's edit trail like one they
    // clicked (docs/HISTORY.md → "The edit trail").
    const changed = if (tool) |found| found.mutates else wants;
    if (changed and !answer.failed) edit_trail_ops.recordPerson(session, .{ .caption = clip(shown, caption_max_len) });
    if (wants and !answer.failed) try commitEdit(arena, session, shown, &done);
    return .{ .done = done };
}

/// What the project's agent starts with, as the chat says it: "Claude Code
/// starts with Opus 5.6, reasoning high." Null when it cannot be read back.
fn agentModelWords(arena: Allocator, session: *Session) error{OutOfMemory}!?[]const u8 {
    const choice = session.ops().setAgentModel(arena, .{}) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else null;
    const provider = std.meta.stringToEnum(agent_mod.Provider, choice.provider) orelse return null;
    var buffer: [model_names.max_len]u8 = undefined;
    return try std.fmt.allocPrint(arena, "{s} starts with {s}, reasoning {s}.", .{
        agent_mod.capabilitiesOf(provider).display_name,
        if (choice.model) |slug| model_names.format(&buffer, slug) else "its own default model",
        choice.effort orelse "as the CLI sets it",
    });
}

/// One `edit:` checkpoint captioned with what was typed — stopped only: while
/// the scene plays the world is a snapshot Stop throws away.
fn commitEdit(arena: Allocator, session: *Session, shown: []const u8, done: *Done) !void {
    if (session.play_state != .stopped) return;
    const caption = clip(shown, caption_max_len);
    const result = session.ops().checkpoint(arena, .{ .summary = caption, .kind = .direct_edit }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            done.text = try std.fmt.allocPrint(arena, "{s}\n(not checkpointed: {s})", .{ done.text, mcp_tools.describeOpsError(err) });
            return;
        },
    };
    done.checkpoint = result;
    done.caption = caption;
}

/// `/checkpoint <caption>`: what is on disk now, committed as the person's.
fn runCheckpoint(arena: Allocator, session: *Session, positionals: []const []const u8, shown: []const u8) !Outcome {
    const caption = clip(if (positionals.len > 0) positionals[0] else "", caption_max_len);
    if (session.play_state != .stopped) return .{ .done = .{ .failed = true, .text = try std.fmt.allocPrint(arena, "{s} → the scene is playing: Stop first, so the checkpoint holds the scene and not the game", .{shown}) } };
    const result = session.ops().checkpoint(arena, .{ .summary = caption, .kind = .direct_edit }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .done = .{ .failed = true, .text = try std.fmt.allocPrint(arena, "{s} → {s}", .{ shown, mcp_tools.describeOpsError(err) }) } },
    };
    if (result.files_changed == 0) return .{ .done = .{ .text = try std.fmt.allocPrint(arena, "{s} → nothing to commit: the project is as its last checkpoint left it", .{shown}) } };
    return .{ .done = .{
        .text = try std.fmt.allocPrint(arena, "{s} → committed {d} file{s}", .{ shown, result.files_changed, plural(result.files_changed) }),
        .checkpoint = result,
        .caption = caption,
    } };
}

/// The person-only ops: their own flows, never `mcp/tools`.
fn runPerson(arena: Allocator, session: *Session, command: *const Command, person: Person, positionals: []const []const u8, invocation: *const Invocation, shown: []const u8) !Outcome {
    const first = if (positionals.len > 0) positionals[0] else "";
    const ops = session.ops();
    switch (person) {
        .rollback => return .{ .route = .{ .plan_rollback = first } },
        .return_to_latest => return .{ .route = .return_to_latest },
        .switch_to => return .{ .route = .{ .plan_switch = first } },
        .restore_aside => return .{ .route = .{ .restore_aside = first } },
        .upload_release, .connect_itch => return .{ .route = .publish_sheet },
        .list_permissions => return .{ .route = .permissions_page },
        .setup_blender => return .{ .route = .blender_card },
        .setup_agent => return .{ .route = .agent_card },
        .turbo => return .{ .route = .{ .turbo = first } },
        .remove_permission => {
            const all_projects = scopeAll(positionals) orelse return badScope(arena, shown, command);
            const allowed = ops.removePermission(.{ .tool = first, .all_projects = all_projects }) catch |err| return failedWith(arena, shown, err);
            const denied = ops.removePermission(.{ .tool = first, .kind = .deny, .all_projects = all_projects }) catch |err| return failedWith(arena, shown, err);
            if (!allowed and !denied) return .{ .done = .{ .failed = true, .text = try std.fmt.allocPrint(arena, "{s} → {s} was neither always allowed nor always denied {s} (/permissions lists what is)", .{ shown, first, if (all_projects) "in every project" else "in this project" }) } };
            return .{ .done = .{ .text = try std.fmt.allocPrint(arena, "{s} → {s} asks again, from its next call", .{ shown, permissions.toolKey(first) }) } };
        },
        .set_permission_bypass => {
            // On: the page's confirmation says what will run without asking,
            // and only its Turn on turns it on. Off: at once, here and for
            // this run's `--dangerously-skip-permissions` (the chat's route).
            if (std.ascii.eqlIgnoreCase(first, "on")) return .{ .route = .permissions_page };
            if (!std.ascii.eqlIgnoreCase(first, "off")) return .{ .done = .{ .failed = true, .text = try std.fmt.allocPrint(arena, "{s} → on or off\nusage: {s}", .{ shown, command.usage }) } };
            _ = ops.setPermissionBypass(false) catch |err| return failedWith(arena, shown, err);
            return .{ .route = .turn_off_bypass };
        },
        .add_permission => {
            const all_projects = scopeAll(positionals) orelse return badScope(arena, shown, command);
            const kind: api.PermissionKind = if (std.mem.eql(u8, command.name, "deny_permission")) .deny else .allow;
            const added = ops.addPermission(.{ .tool = first, .kind = kind, .all_projects = all_projects }) catch |err| return failedWith(arena, shown, err);
            const name = permissions.toolKey(first);
            if (added == .refused) {
                const why = if (!permissions.isDeniable(first))
                    "always asks: the plan card and a question are yours to answer each time, and the approval bridge is never on a list"
                else if (permissions.isProjectTool(name))
                    "is a project tool: press Always allow on its card, which keeps it for its tools file as it is now"
                else
                    "is not a tool name";
                return .{ .done = .{ .failed = true, .text = try std.fmt.allocPrint(arena, "{s} → {s} {s}", .{ shown, name, why }) } };
            }
            const where = if (all_projects) "every project" else "this project";
            if (kind == .allow) return .{ .done = .{ .text = try std.fmt.allocPrint(arena, "{s} → {s} is always allowed in {s}: the agent runs it without asking", .{ shown, name, where }) } };
            return .{ .done = .{ .text = try std.fmt.allocPrint(arena, "{s} → {s} is always denied in {s}: the agent is refused it without a card, and told why", .{ shown, name, where }) } };
        },
        .reset_permissions => {
            const count = ops.resetPermissions() catch |err| return failedWith(arena, shown, err);
            return .{ .done = .{ .text = try std.fmt.allocPrint(arena, "{s} → {d} tool{s} ask again, from their next call", .{ shown, count, plural(count) }) } };
        },
        .discard_play_changes => {
            const changes = ops.listPlayChanges(arena) catch |err| return failedWith(arena, shown, err);
            if (changes.changes.len == 0) return .{ .done = .{ .text = try std.fmt.allocPrint(arena, "{s} → nothing was tuned while playing, so there is nothing to discard", .{shown}) } };
            return .{ .route = .{ .keep_card = @intCast(@min(changes.changes.len, std.math.maxInt(u32))) } };
        },
        .make_main_line => {
            const result = ops.makeMainLine(arena, first) catch |err| return historyFailed(arena, shown, err);
            defer result.deinit();
            return .{ .done = .{ .text = try std.fmt.allocPrint(arena, "{s} → \"{s}\" is the main line now; the old one is kept as {s}", .{ shown, result.main_line, result.kept_as }) } };
        },
        .keep_both => {
            const result = ops.keepBoth(arena, first) catch |err| return historyFailed(arena, shown, err);
            defer result.deinit();
            return .{ .done = .{ .text = try std.fmt.allocPrint(arena, "{s} → keeping both: {s} and {s}; nothing was merged and nothing was lost", .{ shown, result.main_line, result.fork_branch }) } };
        },
        .delete_version => {
            const name = try std.mem.join(arena, " ", positionals);
            ops.deleteVersion(arena, name) catch |err| return historyFailed(arena, shown, err);
            return .{ .done = .{ .text = try std.fmt.allocPrint(arena, "{s} → the name is gone; the checkpoint itself is untouched", .{shown}) } };
        },
        .redo => {
            const result = session.redoLastUndo(arena) catch |err| {
                const reason: []const u8 = switch (err) {
                    error.NotAnUndo => "the last commit is not an undo",
                    error.WorkingTreeDirty => "save or undo your edits first, then redo",
                    error.FileInTheWay => checkpoint_ops.in_the_way_of_redo,
                    error.OutOfMemory => return error.OutOfMemory,
                    else => |narrow| mcp_tools.describeOpsError(@errorCast(narrow)),
                };
                return .{ .done = .{ .failed = true, .text = try std.fmt.allocPrint(arena, "{s} → {s}", .{ shown, reason }) } };
            };
            return .{ .done = .{ .text = try std.fmt.allocPrint(arena, "{s} → redone: \"{s}\" ({d} file{s}, scene reloaded){f}", .{ shown, result.caption(), result.files_changed, plural(result.files_changed), history_cards.AsideNote{ .note = result.aside.note } }) } };
        },
        .lane_rm => {
            const answer = ops.laneRm(arena, .{ .name = first, .force = invocation.force }) catch |err| return failedWith(arena, shown, err);
            defer answer.deinit();
            if (answer.refused.len > 0) return .{ .done = .{ .failed = true, .text = try std.fmt.allocPrint(arena, "{s} → {s}", .{ shown, answer.refused }) } };
            return .{ .done = .{ .text = try std.fmt.allocPrint(arena, "{s} → {s}", .{ shown, try ops_mod.lane_ops.removedText(arena, answer) }) } };
        },
        .lane_keep => {
            // `/lane_keep 5`, `/lane_keep on`, `/lane_keep 5 off`: a number is
            // the limit, on|off the upload, in either order.
            var request: api.LaneKeepRequest = .{};
            for (positionals) |word| {
                if (std.ascii.eqlIgnoreCase(word, "on") or std.ascii.eqlIgnoreCase(word, "off")) {
                    request.upload = std.ascii.eqlIgnoreCase(word, "on");
                } else {
                    request.max_kept = std.fmt.parseInt(u32, word, 10) catch
                        return .{ .done = .{ .failed = true, .text = try std.fmt.allocPrint(arena, "{s} → {s} is neither a number of copies nor on|off ({s})", .{ shown, word, command.usage }) } };
                }
            }
            const answer = ops.laneKeep(arena, request) catch |err| return failedWith(arena, shown, err);
            defer answer.deinit();
            if (answer.refused.len > 0) return .{ .done = .{ .failed = true, .text = try std.fmt.allocPrint(arena, "{s} → {s}", .{ shown, answer.refused }) } };
            return .{ .done = .{ .text = try std.fmt.allocPrint(arena, "{s} → {s}", .{ shown, try ops_mod.lane_ops.keepText(arena, answer) }) } };
        },
        .delete_scene => {
            ops.deleteScene(.{ .path = first, .force = invocation.force }) catch |err| return failedWith(arena, shown, err);
            var done: Done = .{ .text = try std.fmt.allocPrint(arena, "{s} → deleted", .{shown}) };
            if (command.checkpoint != .never) try commitEdit(arena, session, shown, &done);
            return .{ .done = done };
        },
    }
}

fn failedWith(arena: Allocator, shown: []const u8, err: api.Error) !Outcome {
    if (err == error.OutOfMemory) return error.OutOfMemory;
    return .{ .done = .{ .failed = true, .text = try std.fmt.allocPrint(arena, "{s} → {s}", .{ shown, mcp_tools.describeOpsError(err) }) } };
}

fn historyFailed(arena: Allocator, shown: []const u8, err: api.HistoryError) !Outcome {
    if (err == error.OutOfMemory) return error.OutOfMemory;
    return .{ .done = .{ .failed = true, .text = try std.fmt.allocPrint(arena, "{s} → {s}", .{ shown, mcp_tools.describeHistoryError(err) }) } };
}

fn plural(count: u32) []const u8 {
    return if (count == 1) "" else "s";
}

/// `text` cut to at most `limit` bytes on a UTF-8 boundary.
pub fn clip(text: []const u8, limit: usize) []const u8 {
    if (text.len <= limit) return text;
    var end = limit;
    while (end > 0 and text[end] & 0xC0 == 0x80) end -= 1;
    return text[0..end];
}

const Answer = struct { text: []const u8, failed: bool };

/// The text blocks of an MCP tool result, and whether it is an error.
fn readAnswer(arena: Allocator, result_json: []const u8) !Answer {
    const root = std.json.parseFromSliceLeaky(Value, arena, result_json, .{}) catch return .{ .text = result_json, .failed = false };
    if (root != .object) return .{ .text = result_json, .failed = false };
    const failed = if (root.object.get("isError")) |flag| flag == .bool and flag.bool else false;
    var text: std.Io.Writer.Allocating = .init(arena);
    if (root.object.get("content")) |content| {
        if (content == .array) {
            for (content.array.items) |block| {
                if (block != .object) continue;
                const body = block.object.get("text") orelse continue;
                if (body != .string) continue;
                if (text.written().len > 0) try text.writer.writeByte('\n');
                try text.writer.writeAll(body.string);
            }
        }
    }
    return .{ .text = text.written(), .failed = failed };
}

/// **One compact row**: what was typed, an arrow, and the answer — JSON lists
/// one item per line, a report's own two sentences, capped at
/// `max_result_lines` / `max_result_bytes` with a count of what was left out.
pub fn row(arena: Allocator, shown: []const u8, answer: []const u8) ![]const u8 {
    const body = try compact(arena, std.mem.trim(u8, answer, " \t\r\n"));
    if (body.len == 0) return std.fmt.allocPrint(arena, "{s} → done", .{shown});
    const separator: []const u8 = if (std.mem.indexOfScalar(u8, body, '\n') != null) " →\n" else " → ";
    return std.fmt.allocPrint(arena, "{s}{s}{s}", .{ shown, separator, body });
}

fn compact(arena: Allocator, text: []const u8) ![]const u8 {
    var lines: std.Io.Writer.Allocating = .init(arena);
    const parsed: ?Value = if (text.len > 0 and (text[0] == '[' or text[0] == '{'))
        std.json.parseFromSliceLeaky(Value, arena, text, .{}) catch null
    else
        null;
    if (parsed) |value| {
        switch (value) {
            .array => |array| {
                if (array.items.len == 0) return "(none)";
                for (array.items, 0..) |item, position| {
                    if (position > 0) try lines.writer.writeByte('\n');
                    try std.json.Stringify.value(item, .{}, &lines.writer);
                }
            },
            else => if (try sentences(arena, value)) |said| {
                try lines.writer.writeAll(said);
            } else try std.json.Stringify.value(value, .{}, &lines.writer),
        }
    } else {
        try lines.writer.writeAll(text);
    }
    return cap(arena, lines.written());
}

/// A report (`get_perf`) says in its own words what it found (`why`) and what
/// to do about it (`next`): a person reads those, as `zigame perf` begins, and
/// the numbers under them are for an agent. Null for any other answer.
fn sentences(arena: Allocator, answer: Value) !?[]const u8 {
    if (answer != .object) return null;
    const why = answer.object.get("why") orelse return null;
    const next = answer.object.get("next") orelse return null;
    if (why != .string or next != .string) return null;
    const lead: []const u8 = if (std.mem.startsWith(u8, next.string, "Nothing ")) "" else "Next: ";
    return try std.fmt.allocPrint(arena, "{s}\n{s}{s}", .{ why.string, lead, next.string });
}

/// The first `max_result_lines` lines and `max_result_bytes` bytes, and how
/// many lines were left out.
fn cap(arena: Allocator, text: []const u8) ![]const u8 {
    var total: usize = 1;
    for (text) |byte| {
        if (byte == '\n') total += 1;
    }
    var end: usize = 0;
    var shown_lines: usize = 0;
    while (end < text.len and shown_lines < max_result_lines) {
        const next = std.mem.indexOfScalarPos(u8, text, end, '\n') orelse text.len;
        if (next > max_result_bytes) break;
        end = next;
        shown_lines += 1;
        if (end < text.len) end += 1;
    }
    if (end >= text.len) return text;
    if (shown_lines == 0) {
        return std.fmt.allocPrint(arena, "{s}…", .{clip(text, max_result_bytes)});
    }
    const kept = std.mem.trimEnd(u8, text[0..end], "\n");
    return std.fmt.allocPrint(arena, "{s}\n… {d} more line{s}", .{ kept, total - shown_lines, if (total - shown_lines == 1) "" else "s" });
}

test {
    _ = @import("slash_commands_tests.zig");
    _ = @import("slash_effects_tests.zig");
    _ = @import("slash_dispatch_tests.zig");
    _ = @import("slash_entity_batch_tests.zig");
    // What the person always allows, from the chat.
    _ = @import("permissions_slash_tests.zig");
    _ = @import("slash_popup_tests.zig");
    // `run_lua`'s change carried by the turn's checkpoint (D24 as amended).
    _ = @import("run_lua_turn_tests.zig");
}

/// `/allow_permission <tool> [all]`'s scope: false for this project,
/// true for `all` (every project), null for any other word.
fn scopeAll(positionals: []const []const u8) ?bool {
    if (positionals.len < 2) return false;
    if (std.ascii.eqlIgnoreCase(positionals[1], "all")) return true;
    return null;
}

fn badScope(arena: Allocator, shown: []const u8, command: *const Command) !Outcome {
    return .{ .done = .{ .failed = true, .text = try std.fmt.allocPrint(arena, "{s} → the second word may only be all (every project)\nusage: {s}", .{ shown, command.usage }) } };
}
