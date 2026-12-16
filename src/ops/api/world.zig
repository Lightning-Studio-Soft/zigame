//! The ops contract's types for the world's entities and components, game variables, scene files,
//! transforms and the selection, prefabs and ragdolls.
//!
//! Part of the ops contract, split out of `api.zig`, which re-exports every public name here:
//! callers say `api.<Name>`.
const api = @import("../api.zig");

const Entity = api.Entity;

pub const EntitySummary = struct {
    id: Entity,
    name: []const u8,
    /// Registered component names present on the entity.
    components: []const []const u8,
};

pub const EntityDetail = struct {
    id: Entity,
    name: []const u8,
    parent: ?Entity,
    children: []const Entity,
    /// `{"Transform": {...}, "MeshRenderer": {...}}` — one object per component,
    /// fields per the JSON conventions above.
    components_json: []const u8,
    /// For an entity of a prefab instance, `{"source","root","entity",
    /// "overrides":[{"component","field","kind"}]}` (docs/PROJECT_FORMAT.md →
    /// "Prefabs"); empty otherwise. `components_json` holds the EFFECTIVE
    /// values — the prefab's with the instance's overrides on top.
    prefab_json: []const u8 = "",
    /// With several scenes loaded: the scene file the entity is saved
    /// in, and its id in that file (null until its first save gives it one).
    /// "" and null with one scene, where the live id IS the file id.
    scene: []const u8 = "",
    file_id: ?Entity = null,
};

pub const SpawnRequest = struct {
    name: []const u8,
    /// Same shape as `EntityDetail.components_json`; components not listed are not
    /// added. An empty object spawns a bare named entity.
    components_json: []const u8 = "{}",
    parent: ?Entity = null,
};

pub const SetComponentRequest = struct {
    entity: Entity,
    /// Registered component name (e.g. "Transform").
    component: []const u8,
    /// Partial update: only the listed fields change. Adds the component with
    /// defaults first when the entity does not have it.
    fields_json: []const u8,
};

/// **A game variable** as the drawer, the CLI and the agent see one: the
/// scene's `Variables` component, one row at a time (docs/PROJECT_FORMAT.md).
pub const VariableValue = struct {
    name: []const u8,
    /// `number`, `text` or `flag` — which of the three below is the value.
    kind: []const u8,
    number: f64,
    text: []const u8,
    flag: bool,
    /// What the person said this number is for.
    description: []const u8,
};

/// Write one game variable. Exactly one of `number`, `text` and `flag` says
/// what to write; with `add` the number is added to what is there.
pub const SetVariableRequest = struct {
    name: []const u8,
    number: ?f64 = null,
    text: ?[]const u8 = null,
    flag: ?bool = null,
    /// Add to the current number instead of replacing it.
    add: bool = false,
    /// Create the variable when the scene does not declare it yet. Off (the
    /// default) makes a typo an error instead of a new, silent variable.
    declare: bool = false,
};

// ─── Several scenes (docs/PROJECT_FORMAT.md -> "Several scenes at once") ─

/// What a `load_scene` does with the scenes already loaded.
pub const LoadMode = enum {
    /// Everything goes; this scene (and the `SubScenes` it lists) comes in.
    /// Stops play and resets the harness, exactly as a scene load always has.
    replace,
    /// Add this scene under the ones loaded, with fresh live ids. Play goes on.
    additive,
    /// Take this one loaded scene out. Play goes on.
    unload,
};

pub const LoadSceneRequest = struct {
    path: []const u8,
    mode: LoadMode = .replace,
};

/// One scene file, and whether and how it is loaded right now. Free a list
/// of these with `Session.freeSceneList`.
pub const SceneInfo = struct {
    /// Project-relative (`scenes/level1.json`).
    path: []const u8,
    loaded: bool,
    /// The first loaded scene: the one `load_scene` replaced everything with,
    /// whose file ids are the live ids.
    base: bool,
    /// Where a new root entity goes (`set_active_scene`).
    active: bool,
    /// `project.json` `default_scene`: what the game opens with.
    start: bool,
    /// Live entities it has (0 when not loaded).
    entities: u32,
};

/// Copy a scene file to a new one.
pub const DuplicateSceneRequest = struct {
    from: []const u8,
    to: []const u8,
};

/// Rename (move) a scene file and every reference to it.
pub const RenameSceneRequest = struct {
    from: []const u8,
    to: []const u8,
};

/// What a rename rewrote. Free with `Session.freeRenameResult`.
pub const RenameSceneResult = struct {
    /// Files whose references were rewritten (project.json, scenes, screens,
    /// saves, snapshots, replays), project-relative.
    files: []const []const u8,
    /// How many references in them.
    references: u32,
    /// Scripts and play tests that mention the old path as text. They are
    /// NOT changed: a string in a program is the author's to rewrite.
    mentions: []const []const u8,
};

/// Delete a scene file. The person's action, never an MCP tool.
pub const DeleteSceneRequest = struct {
    path: []const u8,
    /// Delete it even though another file still names it.
    force: bool = false,
};

/// Whether a `transform` adds to what is there or replaces it.
pub const TransformMode = enum {
    /// Add the position, compose the rotation, **multiply** the scale — so a
    /// delta of nothing is `position [0,0,0]`, `rotation [0,0,0]`, `scale
    /// [1,1,1]`. This is what a gizmo drag and "move it two metres left" mean.
    delta,
    /// Replace whichever of the three is given. "Put it at the origin."
    absolute,
};

/// Which frame a `transform` is expressed in.
pub const TransformSpace = enum {
    /// The scene's axes, whatever the entity's parents do. A world move of
    /// `[0,1,0]` raises the entity by a metre even inside a rotated parent —
    /// the entity's own `Transform` is recomputed under its parent so that it
    /// lands there.
    world,
    /// The entity's own `Transform`, i.e. its parent's axes. Cheaper, and the
    /// right answer for "nudge it along its own X".
    local,
};

/// Move, rotate or scale entities in one call — what a gizmo drag, a nudge key
/// and "make the crate twice as big" all are. It changes only `Transform`; it
/// makes no checkpoint (the caller does that when the work is finished).
pub const TransformRequest = struct {
    /// The entities to move. Each is transformed on its own; a parent and its
    /// child both listed both move, and the child moves twice (once with its
    /// parent, once itself) — list only what you mean.
    entities: []const Entity,
    mode: TransformMode = .delta,
    space: TransformSpace = .world,
    /// Metres, X/Y/Z. Null leaves the position alone.
    position: ?[3]f32 = null,
    /// **Degrees** about X, Y and Z, in the engine's YXZ order. Null leaves the
    /// rotation alone. (The `Transform` component stores a quaternion; this is
    /// the door a person and an agent can actually type.)
    rotation: ?[3]f32 = null,
    /// A factor in `delta` mode, the scale itself in `absolute`. Null leaves it.
    scale: ?[3]f32 = null,
};

/// What the person has selected: the editor mirrors this into its own selection
/// and the agent reads it to answer "make THIS one red".
pub const SelectRequest = struct {
    /// The whole selection, replacing whatever was there. Empty clears it.
    entities: []const Entity,
    /// The one an inspector focuses. Must be in `entities`; null takes the
    /// first of them.
    primary: ?Entity = null,
    /// Instead of `entities`: every entity this scene-tree filter matches, in
    /// id order — `@enemy` (tag), `%player` (collision layer), `:RigidBody`
    /// (component), `#12`, or a name. The tree's own grammar
    /// (`scene/entity_filter.zig`), so "select every enemy" is one call.
    filter: ?[]const u8 = null,
};

/// `get_selection`'s answer. Free with `Session.freeSelection`.
pub const SelectionResult = struct {
    primary: ?Entity,
    entities: []const Entity,
    /// `names[i]` is `entities[i]`'s name, so a reader never needs a second call.
    names: []const []const u8,
};

// ─── Prefabs (docs/PROJECT_FORMAT.md → "Prefabs") ───

/// One file under `prefabs/`, as `/prefabs` and `list_prefabs` show it.
pub const PrefabSummary = struct {
    /// Project-relative, forward slashes: `prefabs/player.json`.
    path: []const u8,
    /// The prefab root's name ("" when it has none or does not load).
    name: []const u8,
    /// How many entities one instance makes (nested prefabs included).
    entities: u32,
    /// Instance entries naming it across `scenes/` and `prefabs/` on disk.
    used_by: u32,
    /// Instances of it in the open world right now.
    in_scene: u32,
    /// Why it does not load; empty when it does.
    problem: []const u8,
};

/// Save an entity and its subtree as a prefab; the subtree becomes an instance.
pub const MakePrefabRequest = struct {
    entity: Entity,
    /// Where to write it, project-relative under `prefabs/`; null derives
    /// `prefabs/<name>.json` from the entity's name.
    path: ?[]const u8 = null,
    /// One `edit:` checkpoint (the drawer and the CLI; the agent's turn ends
    /// in its own).
    checkpoint: bool = false,
};

/// What `make_prefab` did. Free with `Session.freeMadePrefab`.
pub const MadePrefab = struct {
    path: []const u8,
    /// The instance root (the entity the prefab was made from).
    entity: Entity,
    /// References out of the subtree the prefab could not keep (the instance
    /// keeps them as its own overrides).
    cleared: u32,
};

/// A humanoid ragdoll written into the open scene (docs/PHYSICS.md ->
/// "Ragdolls"): eleven bodies with joints under one root.
pub const MakeRagdollRequest = struct {
    /// Where its feet stand (local to `parent`); null is the origin.
    position: ?[3]f32 = null,
    /// Standing height in metres (0.3 … 10).
    height: f32 = 1.8,
    /// Total mass in kilograms.
    mass: f32 = 70,
    /// The root's name; null is "Ragdoll".
    name: ?[]const u8 = null,
    parent: ?Entity = null,
};

/// `ragdoll_pose` (docs/PHYSICS.md -> "Active ragdolls"): an active
/// ragdoll's dials and pose, on its root. A field left null is not touched;
/// the `ActiveRagdoll` is added when the root has none.
pub const RagdollPoseRequest = struct {
    entity: Entity,
    /// How hard every joint chases its pose: 0 (limp) to 2 (stiff).
    strength: ?f32 = null,
    /// How hard the pelvis is kept over the feet and upright: 0 to 2.
    balance: ?f32 = null,
    /// An ordinary ragdoll until false again.
    limp: ?bool = null,
    /// A JSON object of part name -> a hinge's angle in degrees, three
    /// degrees about the part's own axes, {"angle" | "degrees", "strength"},
    /// or null to chase the rest pose again. Live state, never saved.
    pose_json: ?[]const u8 = null,
};

/// A new instance of a prefab in the open world.
pub const InstantiateRequest = struct {
    /// Project-relative prefab file: `prefabs/player.json`.
    path: []const u8,
    /// Where the instance root stands (local to `parent`); null keeps the
    /// prefab's own placement.
    position: ?[3]f32 = null,
    parent: ?Entity = null,
    /// The root's name; null takes the prefab root's, made unique the way a
    /// duplicate's is (`Player`, then `Player_2`, `Player_3` …).
    name: ?[]const u8 = null,
    /// `position` is a point ON a surface (the floor under a cursor): the
    /// instance is lifted so its lowest point rests there, the way a dropped
    /// model stands on the point (`scene/footprint.zig`).
    standing: bool = false,
    checkpoint: bool = false,
};

/// Write an instance back into its prefab file.
pub const ApplyPrefabRequest = struct {
    /// Any entity of the instance (its root or one under it).
    entity: Entity,
    checkpoint: bool = false,
};

/// What `apply_prefab` did. Free with `Session.freeAppliedPrefab`.
pub const AppliedPrefab = struct {
    path: []const u8,
    /// Other instances in the open world the change reached.
    instances: u32,
};

/// Put an instance, one entity of it, one component or one field back to its prefab.
pub const RevertOverridesRequest = struct {
    /// An entity of the instance. Its root with no component reverts the
    /// whole instance (keeping where it stands and what was added under it).
    entity: Entity,
    component: ?[]const u8 = null,
    /// With `component`, one field; alone, only `"name"` (the entity's name).
    field: ?[]const u8 = null,
    checkpoint: bool = false,
};

/// Move an entity in the scene tree — what a drag in the entity tree does.
pub const ReparentRequest = struct {
    entity: Entity,
    /// The new parent, or null to make it a root.
    parent: ?Entity = null,
    /// Recompute the local `Transform` so the entity does not visibly move.
    keep_world: bool = true,
    /// Where among the new parent's children (the scene roots, for no
    /// parent) the entity lands: its position once it is there, 0 first,
    /// clamped to the end. Null appends — except that a root with no index
    /// goes where a new root goes (its id's place in a scene nobody
    /// reordered), so no `"roots"` list appears for nothing. With the parent
    /// it already has, this is a pure reorder and `Transform` is not touched.
    index: ?u32 = null,
};
