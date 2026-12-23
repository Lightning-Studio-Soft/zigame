# zigame's Blender library (docs/ASSETS.md -> "The art pipeline").
#
# One file, shared by the two ways zigame drives Blender:
#   * headless: `blender --background [file] --python bootstrap.py -- ...`
#     (`bootstrap.py` sits beside a copy of this file in the job folder);
#   * a window: the zigame add-on (`__init__.py` beside this file under
#     Blender's user add-ons) runs the same `run_job` for a job the socket
#     brought.
#
# A JOB is a folder zigame wrote: `script.py` (the Python to run), `params.json`
# (what the script reads as `zigame.params`), and the arguments zigame passed
# after `--` (`--job <dir> --kind <k> --out <path> --file <blend> --save 0|1
# --project <root> [--views a,b]`). The script runs with a `zigame` object in
# scope: `zigame.params`, `zigame.result(value)` (what to answer; printed as
# JSON between two marker lines on stdout, where the engine reads it),
# `zigame.out`, `zigame.file`, `zigame.project`, `zigame.kind`, `zigame.lib`
# (this module) and `zigame.args`.
#
# Everything here is plain bpy/bmesh; no add-on but glTF's exporter (shipped
# with Blender) is needed. Blender 4.2+ / 5.x.
import json
import math
import os
import sys
import threading
import time
import traceback
import types

try:
    import bpy  # noqa: F401
    import bmesh  # noqa: F401
    from mathutils import Vector, Matrix  # noqa: F401
except ImportError:  # pragma: no cover - only outside Blender
    bpy = None

RESULT_BEGIN = "ZIGAME_RESULT_BEGIN"
RESULT_END = "ZIGAME_RESULT_END"

VIEWS = ("front", "back", "left", "right", "top", "three_quarter", "turntable")


# --- the job ----------------------------------------------------------------

def parse_args(argv):
    """The `--key value` pairs after `--` as a dict (flags without a value are True)."""
    if "--" in argv:
        argv = argv[argv.index("--") + 1:]
    out = {}
    index = 0
    while index < len(argv):
        word = argv[index]
        if word.startswith("--"):
            key = word[2:]
            if index + 1 < len(argv) and not argv[index + 1].startswith("--"):
                out[key] = argv[index + 1]
                index += 2
                continue
            out[key] = True
        index += 1
    return out


def emit_result(value):
    """Print `value` as JSON between the markers, flushed, so the engine finds it."""
    sys.stdout.write("\n" + RESULT_BEGIN + "\n")
    sys.stdout.write(json.dumps(value, indent=1, sort_keys=True, default=str))
    sys.stdout.write("\n" + RESULT_END + "\n")
    sys.stdout.flush()


class Finished(Exception):
    """Raised by `zigame.finish(value)`: the script's answer is given and the
    rest of it does not run (a check that has nothing to check)."""


class Refused(ValueError):
    """What was asked cannot be made from what is there (a mesh the file does
    not have, sizes nothing is left of), said in words for whoever asked. One
    of the engine's own scripts then answers the words: nothing is saved, and
    nobody reads a traceback for a wrong argument. What a parameter may be is
    checked before Blender starts (`src/blender/stage_params.zig`); this is for
    what only the file or the finished shape can tell."""


_ACTIVE_PROJECT_ROOT = ""


def _image_inside_project(image, project_root):
    """True when `image` is packed, generated, or resolves inside `project_root`."""
    if not project_root:
        return True
    if getattr(image, "packed_file", None) is not None:
        return True
    raw = getattr(image, "filepath", "") or ""
    if not raw:
        return True
    resolved = os.path.realpath(bpy.path.abspath(raw))
    root = os.path.realpath(project_root)
    try:
        return os.path.commonpath([root, resolved]) == root
    except ValueError:
        return False


def run_job(job_dir, args, lib_module=None):
    """Run the job in `job_dir` in THIS Blender: returns the script's result."""
    global _ACTIVE_PROJECT_ROOT
    started = time.time()
    prev_project = _ACTIVE_PROJECT_ROOT
    _ACTIVE_PROJECT_ROOT = args.get("project", "") or ""
    try:
        return _run_job_body(job_dir, args, lib_module, started)
    finally:
        _ACTIVE_PROJECT_ROOT = prev_project


def _run_job_body(job_dir, args, lib_module, started):
    with open(os.path.join(job_dir, "params.json"), "r", encoding="utf-8") as handle:
        params = json.load(handle)
    with open(os.path.join(job_dir, "script.py"), "r", encoding="utf-8") as handle:
        source = handle.read()
    holder = {"result": None, "set": False}

    def result(value):
        holder["result"] = value
        holder["set"] = True

    zigame = types.SimpleNamespace(
        params=params,
        result=result,
        out=args.get("out", ""),
        file=args.get("file", ""),
        project=args.get("project", ""),
        kind=args.get("kind", "run"),
        job=job_dir,
        args=args,
        lib=lib_module or sys.modules[__name__],
        stages={},
    )

    def stage(name, stage_params=None):
        """Run one of the shipped pipeline stages (`<job>/pipeline/<name>.py`)
        with its own parameters, answering what it returned."""
        path = os.path.join(job_dir, "pipeline", name + ".py")
        if not os.path.isfile(path):
            raise ValueError("no pipeline stage named %r" % name)
        with open(path, "r", encoding="utf-8") as handle:
            stage_source = handle.read()
        inner_holder = {"result": None}
        inner = types.SimpleNamespace(**vars(zigame))
        inner.params = dict(params)
        inner.params.update(stage_params or {})
        inner.result = lambda value: inner_holder.__setitem__("result", value)
        inner_scope = {"__name__": "__zigame_stage_" + name, "zigame": inner, "bpy": bpy}
        exec(compile(stage_source, path, "exec"), inner_scope)
        zigame.stages[name] = inner_holder["result"]
        return inner_holder["result"]

    def finish(value):
        """Answer `value` and stop the script here."""
        result(value)
        raise Finished()

    zigame.stage = stage
    zigame.finish = finish
    scope = {"__name__": "__zigame_job__", "zigame": zigame, "bpy": bpy}
    code = compile(source, os.path.join(job_dir, "script.py"), "exec")
    try:
        exec(code, scope)
    except Finished:
        pass
    except Refused as words:
        if zigame.kind == "run":
            raise  # The caller's own script: which line it was is worth more.
        return {REFUSED: str(words)}
    if args.get("save", "0") == "1" and zigame.file:
        save_file(zigame.file)
    answer = holder["result"] if holder["set"] else {"ok": True}
    if isinstance(answer, dict) and "milliseconds" not in answer:
        answer = dict(answer)
        answer["milliseconds"] = int((time.time() - started) * 1000)
    return answer


REFUSED = "zigame_refused"


def was_refused(answer):
    """Whether `run_job`'s answer is words of refusal (`Refused`)."""
    return isinstance(answer, dict) and REFUSED in answer


def end_with_parent(every=0.5):
    """End this Blender when the program that started it is gone. The engine
    ends its jobs itself when it closes or is told to stop; after a crash
    nobody would. (On Windows its job object ends them.)"""
    if os.name != "posix":
        return
    parent = os.getppid()

    def watch():
        while os.getppid() == parent:
            time.sleep(every)
        os._exit(3)

    threading.Thread(target=watch, name="zigame-parent", daemon=True).start()


def make_twin(job_dir, args):
    """The saved file's `.glb`, when the job folder asks for it (`twin.json`):
    the file is read back first, so the exporter sees what a Blender started for
    the export alone would, and it is written into the job's folder for the
    engine to move into place. Never fails the job, whose file is saved: what
    went wrong is in `twin-problem.txt`."""
    global _ACTIVE_PROJECT_ROOT
    order = os.path.join(job_dir, "twin.json")
    path = args.get("file", "")
    if not os.path.isfile(order) or not path:
        return
    _ACTIVE_PROJECT_ROOT = args.get("project", "") or ""
    try:
        with open(order, "r", encoding="utf-8") as handle:
            wanted = json.load(handle)
        seen = os.stat(path)
        bpy.ops.wm.open_mainfile(filepath=path, load_ui=False, use_scripts=False)
        only = find_mesh(wanted["object"]) if wanted.get("object") else None
        export_gltf(os.path.join(job_dir, "twin.glb"), only_object=only)
        with open(os.path.join(job_dir, "twin-from.json"), "w", encoding="utf-8") as handle:
            json.dump({"size": seen.st_size, "mtime_ns": seen.st_mtime_ns}, handle)
    except Exception as error:  # noqa: BLE001 - said, never raised: the job is done
        traceback.print_exc()
        with open(os.path.join(job_dir, "twin-problem.txt"), "w", encoding="utf-8") as handle:
            handle.write("%s: %s" % (type(error).__name__, error))


def save_file(path):
    """Save the open file as `path` (making its folder), relative paths kept,
    and no `.blend1` beside it (a source folder the watcher reads)."""
    folder = os.path.dirname(path)
    if folder and not os.path.isdir(folder):
        os.makedirs(folder, exist_ok=True)
    try:
        bpy.context.preferences.filepaths.save_version = 0
    except AttributeError:
        pass
    bpy.ops.wm.save_as_mainfile(filepath=path, compress=False, relative_remap=True)


# --- the scene --------------------------------------------------------------

def clear_scene():
    """Delete every object, mesh, armature, action and material: an empty file."""
    bpy.ops.object.select_all(action="DESELECT")
    for obj in list(bpy.data.objects):
        bpy.data.objects.remove(obj, do_unlink=True)
    for collection in (bpy.data.meshes, bpy.data.armatures, bpy.data.actions,
                       bpy.data.materials, bpy.data.cameras, bpy.data.lights, bpy.data.images):
        for block in list(collection):
            if block.users == 0 or collection in (bpy.data.actions,):
                try:
                    collection.remove(block)
                except Exception:  # noqa: BLE001
                    pass


def objects_of(kind):
    return [obj for obj in bpy.data.objects if obj.type == kind]


def named_object(name, kind, word):
    """The object `name` of `kind`, or words that say what the file has."""
    obj = bpy.data.objects.get(name)
    if obj is not None and obj.type == kind:
        return obj
    there = [other.name for other in objects_of(kind)]
    has = "it has no %s at all" % word
    if there:
        has = "it has %s" % ", ".join(there[:12]) + (" and %d more" % (len(there) - 12) if len(there) > 12 else "")
    raise Refused("the file has no %s named %s: %s" % (word, name, has))


def find_mesh(name=""):
    """The mesh object named, else the largest mesh (a character, not a prop)."""
    if name:
        return named_object(name, "MESH", "mesh")
    meshes = objects_of("MESH")
    if not meshes:
        raise Refused("the file has no mesh to work on: make one first (a stage such as base_mesh, creature or rock, or a script)")
    return max(meshes, key=lambda obj: len(obj.data.vertices))


def find_armature(name=""):
    """The armature named, else the file's first."""
    if name:
        return named_object(name, "ARMATURE", "armature")
    armatures = objects_of("ARMATURE")
    if not armatures:
        raise Refused("the file has no armature: the rig stage makes one for a figure of base_mesh, and creature comes with its own")
    return armatures[0]


def answer_static_prop(zigame, check, name=""):
    """For the rig and animation checks: when the file has no armature and
    its mesh is a prop made without one on purpose (`zigame_static`, set by
    the rock, island, bush, crystal and lantern stages), answer green with
    one info finding and stop -- there is nothing to check, which is not a
    failure. Anything else carries on to the check (and its "the file has no
    armature" error)."""
    if objects_of("ARMATURE"):
        return
    meshes = objects_of("MESH")
    if name:
        meshes = [obj for obj in meshes if obj.name == name]
    static = [obj for obj in meshes if obj.get("zigame_static", False)]
    if not static or len(static) != len(meshes):
        return
    zigame.finish({
        "ok": True,
        "static": True,
        "object": static[0].name,
        "findings": [{"severity": "info", "message": "%s is a static prop (zigame_static): no %s to check" % (static[0].name, check)}],
    })


def set_active(obj):
    bpy.ops.object.select_all(action="DESELECT")
    obj.select_set(True)
    bpy.context.view_layer.objects.active = obj


def ensure_object_mode():
    if bpy.context.object is not None and bpy.context.object.mode != "OBJECT":
        bpy.ops.object.mode_set(mode="OBJECT")


def world_bounds(obj):
    """(min, max) of the object's bounding box in world space."""
    corners = [obj.matrix_world @ Vector(corner) for corner in obj.bound_box]
    low = Vector((min(c.x for c in corners), min(c.y for c in corners), min(c.z for c in corners)))
    high = Vector((max(c.x for c in corners), max(c.y for c in corners), max(c.z for c in corners)))
    return low, high


def scene_bounds(objects):
    lows, highs = [], []
    for obj in objects:
        low, high = world_bounds(obj)
        lows.append(low)
        highs.append(high)
    if not lows:
        return Vector((0, 0, 0)), Vector((1, 1, 1))
    low = Vector((min(v.x for v in lows), min(v.y for v in lows), min(v.z for v in lows)))
    high = Vector((max(v.x for v in highs), max(v.y for v in highs), max(v.z for v in highs)))
    return low, high


# --- actions across Blender versions ----------------------------------------
#
# Blender 4.4 made actions "slotted": an action holds layers > strips >
# channel bags > F-curves, and an object plays a SLOT of it. `Action.fcurves`
# is gone in 5.x; assigning an action needs its slot assigned too. These three
# do the right thing on 4.2 and 5.x alike.

def action_fcurves(action):
    """Every F-curve of `action`, whatever the version."""
    if hasattr(action, "fcurves"):
        return list(action.fcurves)
    curves = []
    for layer in action.layers:
        for strip in layer.strips:
            for bag in strip.channelbags:
                curves.extend(bag.fcurves)
    return curves


def assign_action(obj, action):
    """Make `obj` play `action` (its first object slot, on a slotted Blender)."""
    if obj.animation_data is None:
        obj.animation_data_create()
    obj.animation_data.action = action
    if action is not None and hasattr(obj.animation_data, "action_slot"):
        slots = [slot for slot in action.slots if getattr(slot, "target_id_type", "OBJECT") in ("OBJECT", "UNSPECIFIED")]
        if slots and obj.animation_data.action_slot is None:
            obj.animation_data.action_slot = slots[0]


def set_action_frame_range(action, start, end):
    """Pin the clip's range (what the exporter and the check read)."""
    if hasattr(action, "use_frame_range"):
        action.use_frame_range = True
        action.frame_start = float(start)
        action.frame_end = float(end)
    else:
        action.frame_range = (float(start), float(end))


def action_frame_range(action):
    start, end = action.frame_range
    return float(start), float(end)


# --- rendering --------------------------------------------------------------

def setup_workbench(width, height, transparent=False):
    """Workbench: fast, no GPU shaders to compile, flat colours and an outline —
    what a stylized character's turntable wants, and what a headless machine
    can draw."""
    scene = bpy.context.scene
    scene.render.engine = "BLENDER_WORKBENCH"
    scene.render.resolution_x = int(width)
    scene.render.resolution_y = int(height)
    scene.render.resolution_percentage = 100
    scene.render.image_settings.file_format = "PNG"
    scene.render.image_settings.color_mode = "RGBA" if transparent else "RGB"
    scene.render.film_transparent = transparent
    shading = scene.display.shading
    shading.light = "STUDIO"
    shading.color_type = "MATERIAL"
    shading.show_object_outline = True
    shading.show_shadows = False
    shading.show_cavity = False
    try:
        scene.display.render_aa = "8"
    except TypeError:
        pass
    if scene.world is None:
        scene.world = bpy.data.worlds.new("World")
    scene.world.use_nodes = False
    scene.world.color = (0.16, 0.17, 0.2)


def ensure_camera():
    camera = next((obj for obj in bpy.data.objects if obj.type == "CAMERA" and obj.name == "zigame_camera"), None)
    if camera is None:
        data = bpy.data.cameras.new("zigame_camera")
        camera = bpy.data.objects.new("zigame_camera", data)
        bpy.context.scene.collection.objects.link(camera)
    bpy.context.scene.camera = camera
    return camera


LENS_DEGREES = 40


def view_of(low, high, azimuth_degrees, elevation_degrees, margin=1.15):
    """(where a camera stands, how it is turned, its distance, the box's
    radius) to see the whole box from a direction through the one lens."""
    centre = (low + high) * 0.5
    radius = max((high - low).length * 0.5, 0.05)
    distance = radius * margin / math.sin(math.radians(LENS_DEGREES) * 0.5)
    azimuth = math.radians(azimuth_degrees)
    elevation = math.radians(elevation_degrees)
    direction = Vector((math.sin(azimuth) * math.cos(elevation),
                        -math.cos(azimuth) * math.cos(elevation),
                        math.sin(elevation)))
    location = centre + direction * distance
    return location, (centre - location).normalized().to_track_quat("-Z", "Y"), distance, radius


def frame_camera(camera, low, high, azimuth_degrees, elevation_degrees, margin=1.15):
    """Point `camera` at the centre of the box from a direction, far enough to
    see the whole of it (a perspective camera with a 40 degree lens)."""
    camera.data.lens_unit = "FOV"
    camera.data.angle = math.radians(LENS_DEGREES)
    camera.location, turn, distance, radius = view_of(low, high, azimuth_degrees, elevation_degrees, margin)
    camera.rotation_euler = turn.to_euler()
    camera.data.clip_start = max(distance * 0.01, 0.001)
    camera.data.clip_end = distance * 4 + radius * 4


# Each view is named for the side of the model it shows: a model faces -Y,
# so its OWN left is +X and `left` looks from +X (Blender's Left view, from
# -X, shows its right). The engine's `render_asset` names them the same way.
# Azimuth turns from the front toward the model's left; a turntable too.
VIEW_ANGLES = {
    "front": (0, 8),
    "back": (180, 8),
    "left": (90, 8),
    "right": (-90, 8),
    "top": (0, 89),
    "three_quarter": (35, 20),
}


def render_to(path):
    scene = bpy.context.scene
    folder = os.path.dirname(path)
    if folder:
        os.makedirs(folder, exist_ok=True)
    scene.render.filepath = path
    bpy.ops.render.render(write_still=True)
    return path


def render_views(out_dir, views, width, height, objects=None, turntable_frames=8):
    """Render each named view (or a turntable) of `objects` (default: every
    visible mesh) into `out_dir`; returns the paths in order."""
    ensure_object_mode()
    targets = objects or [obj for obj in objects_of("MESH") if not obj.hide_render]
    low, high = scene_bounds(targets)
    setup_workbench(width, height)
    camera = ensure_camera()
    paths = []
    for view in views:
        if view == "turntable":
            for frame in range(int(turntable_frames)):
                azimuth = 360.0 * frame / max(int(turntable_frames), 1)
                frame_camera(camera, low, high, azimuth, 12)
                paths.append(render_to(os.path.join(out_dir, "turntable_%02d.png" % frame)))
            continue
        azimuth, elevation = VIEW_ANGLES[view]
        frame_camera(camera, low, high, azimuth, elevation)
        paths.append(render_to(os.path.join(out_dir, view + ".png")))
    return paths


# --- export -----------------------------------------------------------------

def gltf_export_options():
    """The exporter's options this Blender knows (names differ across versions)."""
    return set(bpy.ops.export_scene.gltf.get_rna_type().properties.keys())


def export_gltf(path, only_object=None):
    """Export to a binary glTF: the mesh(es), skins, every action as a clip,
    morph targets, vertex colours. Returns a small summary."""
    ensure_object_mode()
    if _ACTIVE_PROJECT_ROOT:
        for image in bpy.data.images:
            if not _image_inside_project(image, _ACTIVE_PROJECT_ROOT):
                raise ValueError("image %r points outside the project (%s)" % (image.name, image.filepath))
    folder = os.path.dirname(path)
    if folder:
        os.makedirs(folder, exist_ok=True)
    known = gltf_export_options()
    wanted = {
        "filepath": path,
        "export_format": "GLB",
        "export_apply": True,
        "export_yup": True,
        "export_skins": True,
        "export_animations": True,
        "export_animation_mode": "ACTIONS",
        "export_nla_strips": False,
        "export_morph": True,
        "export_morph_normal": True,
        "export_morph_tangent": False,
        "export_texcoords": True,
        "export_normals": True,
        "export_materials": "EXPORT",
        "export_image_format": "AUTO",
        "export_vertex_color": "MATERIAL",
        "export_all_vertex_colors": True,
        "export_active_vertex_color_when_no_material": True,
        "export_frame_range": False,
        "export_force_sampling": True,
        "export_optimize_animation_size": False,
        "export_def_bones": False,
        "export_rest_position_armature": True,
        "export_influence_nb": 4,
        "export_all_influences": False,
        "use_selection": only_object is not None,
        "export_extras": True,
        "export_lights": False,
        "export_cameras": False,
    }
    options = {key: value for key, value in wanted.items() if key in known}
    if only_object is not None:
        select_with_dependencies(only_object)
    bpy.ops.export_scene.gltf(**options)
    actions = [action.name for action in bpy.data.actions]
    return {
        "path": path,
        "bytes": os.path.getsize(path),
        "objects": len([o for o in bpy.data.objects if o.type in ("MESH", "ARMATURE")]),
        "actions": len(actions),
        "action_names": actions,
        "options_used": sorted(options.keys()),
    }


def select_with_dependencies(obj):
    """Select `obj`, its armature (modifier or parent) and its children."""
    bpy.ops.object.select_all(action="DESELECT")
    stack = [obj]
    while stack:
        current = stack.pop()
        current.select_set(True)
        if current.parent is not None and current.parent.type == "ARMATURE":
            current.parent.select_set(True)
        for modifier in getattr(current, "modifiers", []):
            if modifier.type == "ARMATURE" and modifier.object is not None:
                modifier.object.select_set(True)
        stack.extend(current.children)
    bpy.context.view_layer.objects.active = obj


# --- a scene report ---------------------------------------------------------

def report_scene():
    """What the file holds: every object with its type, verts, modifiers,
    materials, and every action with its frame range."""
    objects = []
    for obj in bpy.data.objects:
        entry = {"name": obj.name, "type": obj.type, "parent": obj.parent.name if obj.parent else None}
        if obj.type == "MESH":
            entry["vertices"] = len(obj.data.vertices)
            entry["polygons"] = len(obj.data.polygons)
            entry["materials"] = [slot.material.name for slot in obj.material_slots if slot.material]
            entry["modifiers"] = [modifier.type for modifier in obj.modifiers]
            entry["shape_keys"] = len(obj.data.shape_keys.key_blocks) - 1 if obj.data.shape_keys else 0
        if obj.type == "ARMATURE":
            entry["bones"] = len(obj.data.bones)
        objects.append(entry)
    actions = [{"name": action.name, "frame_start": action.frame_range[0], "frame_end": action.frame_range[1]}
               for action in bpy.data.actions]
    return {"objects": objects, "actions": actions, "fps": bpy.context.scene.render.fps,
            "blender": bpy.app.version_string}


# --- made to a bar: organic forms, regions, pieces --------------------------
#
# What the creature and prop stages build with (docs/ASSETS.md -> "Made to a
# bar"). A form is blocked out the way a sculptor blocks one: closed PARTS
# (ellipsoids and lofted tubes) overlapped, FUSED into one surface by a voxel
# remesh, SMOOTHED so every join is a soft fillet with its volume kept, made
# exactly symmetric when it should be, then coloured by REGIONS whose borders
# are pulled onto smooth curves -- never a sphere on a stick, never a
# staircase of faces between two colours. Every part keeps an approximate
# signed distance, so a face can still be painted by the part it came from
# once the fuse has made them one surface.

try:
    import numpy as np
except ImportError:  # pragma: no cover - Blender ships numpy
    np = None


def rotation_matrix(rotate):
    """A 3x3 rotation: XYZ Euler degrees, or a Matrix already."""
    if isinstance(rotate, Matrix):
        return rotate.to_3x3()
    from mathutils import Euler
    return Euler([math.radians(value) for value in rotate], "XYZ").to_matrix()


def columns_of(points):
    """The x, the y and the z of every row of `points`, each in its own run of
    memory: numpy goes through three such runs several times faster than
    through rows of three, and a fuse asks for some millions of distances."""
    return tuple(np.ascontiguousarray(points[:, axis]) for axis in range(3))


def moved_columns(columns, step):
    """`columns` moved by `step` along x, back along x, along y, back along y,
    along z and back along z: where a gradient by differences looks."""
    for axis in range(3):
        for shift in (step, -step):
            moved = list(columns)
            moved[axis] = columns[axis] + shift
            yield moved


def look_around(part, columns, step):
    """(the part's distance at every point, a function of `beyond` answering
    its distances at the six `moved_columns`). A point whose distance is over
    its `beyond` may keep the one it has: it no longer counts there. A part
    may have its own way (a tube's); a stage's own kind of part needs `sdf`
    alone."""
    if hasattr(part, "look_around"):
        return part.look_around(columns, step)
    at = part.sdf_at if hasattr(part, "sdf_at") else lambda some: part.sdf(np.stack(some, axis=1))
    return at(columns), lambda beyond: [at(moved) for moved in moved_columns(columns, step)]


_SPHERES = {}


def _unit_sphere(segments, rings):
    """(corners, faces) of Blender's own sphere of radius one. Its operator
    goes over the whole mesh it adds to, several times: once here, and every
    ellipsoid after that is a copy."""
    made = _SPHERES.get((segments, rings))
    if made is None:
        bm = bmesh.new()
        bmesh.ops.create_uvsphere(bm, u_segments=segments, v_segments=rings, radius=1.0)
        bm.verts.index_update()
        made = ([vert.co.copy() for vert in bm.verts], [[vert.index for vert in face.verts] for face in bm.faces])
        bm.free()
        _SPHERES[(segments, rings)] = made
    return made


class Ellipsoid:
    """An ellipsoid part: `centre`, `radii`, a `rotate` (degrees or a Matrix)."""

    kind = "ellipsoid"

    def __init__(self, name, centre, radii, rotate=(0.0, 0.0, 0.0), segments=24, rings=16, bone=""):
        self.name = name
        self.centre = Vector(centre)
        self.radii = Vector(radii)
        self.rotation = rotation_matrix(rotate)
        self.segments = int(segments)
        self.rings = int(rings)
        self.bone = bone

    def build(self, bm):
        corners, faces = _unit_sphere(self.segments, self.rings)
        verts = [bm.verts.new(corner) for corner in corners]
        for face in faces:
            bm.faces.new([verts[index] for index in face])
        matrix = Matrix.Translation(self.centre) @ self.rotation.to_4x4() @ Matrix.Diagonal((self.radii.x, self.radii.y, self.radii.z, 1.0))
        bmesh.ops.transform(bm, matrix=matrix, verts=verts)

    def _local(self, columns, axis):
        x, y, z = columns
        turn = self.rotation
        along = (x - self.centre.x) * turn[0][axis]
        along += (y - self.centre.y) * turn[1][axis]
        along += (z - self.centre.z) * turn[2][axis]
        return along

    def sdf(self, points):
        """An approximate signed distance for every row of `points` (N x 3)."""
        return self.sdf_at(columns_of(points))

    def sdf_at(self, columns):
        k0 = np.zeros(len(columns[0]))
        k1 = np.zeros(len(columns[0]))
        radii = np.array(self.radii)
        for axis, (radius, square) in enumerate(zip(radii.tolist(), (radii * radii).tolist())):
            along = self._local(columns, axis)
            share = along / radius
            share *= share
            k0 += share
            along /= square
            along *= along
            k1 += along
        np.sqrt(k0, out=k0)
        np.sqrt(k1, out=k1)
        return k0 * (k0 - 1.0) / np.maximum(k1, 1e-9)

    def param(self, points):
        """0 at the bottom of its local Z, 1 at the top."""
        return np.clip(self._local(columns_of(points), 2) / (2.0 * self.radii.z) + 0.5, 0.0, 1.0)


def _catmull(p0, p1, p2, p3, t):
    t2 = t * t
    t3 = t2 * t
    return 0.5 * ((2.0 * p1) + (-p0 + p2) * t + (2.0 * p0 - 5.0 * p1 + 4.0 * p2 - p3) * t2 + (-p0 + 3.0 * p1 - 3.0 * p2 + p3) * t3)


class Tube:
    """A lofted tube along a smooth curve through `points`, its radius from
    `radii` (one per point), round-capped. `flatten` < 1 squashes the cross
    section along `thin` (a direction: an ear is thin front to back)."""

    kind = "tube"

    def __init__(self, name, points, radii, sides=16, steps=6, flatten=1.0, thin=None, bone="", cap=0.6):
        if len(points) < 2 or len(points) != len(radii):
            raise ValueError("tube %s: give two or more points and a radius for each" % name)
        self.name = name
        self.points = [Vector(point) for point in points]
        self.radii = [float(radius) for radius in radii]
        self.sides = int(sides)
        self.steps = int(steps)
        self.flatten = float(flatten)
        self.thin = Vector(thin).normalized() if thin is not None else None
        self.bone = bone
        self.cap = float(cap)
        self._sample()

    def _sample(self):
        points = self.points
        count = len(points)
        ext = [points[0] + (points[0] - points[1])] + points + [points[-1] + (points[-1] - points[-2])]
        radii = [self.radii[0]] + self.radii + [self.radii[-1]]
        positions, sizes, params = [], [], []
        for index in range(count - 1):
            for step in range(self.steps):
                t = step / float(self.steps)
                positions.append(_catmull(ext[index], ext[index + 1], ext[index + 2], ext[index + 3], t))
                sizes.append(max(_catmull(radii[index], radii[index + 1], radii[index + 2], radii[index + 3], t), 0.0005))
                params.append((index + t) / float(count - 1))
        positions.append(points[-1].copy())
        sizes.append(max(self.radii[-1], 0.0005))
        params.append(1.0)
        tangents = []
        for index in range(len(positions)):
            ahead = positions[min(index + 1, len(positions) - 1)]
            behind = positions[max(index - 1, 0)]
            tangents.append((ahead - behind).normalized())
        # Frames: the thin axis when one is given, else parallel transport.
        normals = []
        for index, tangent in enumerate(tangents):
            if self.thin is not None:
                normal = self.thin - tangent * self.thin.dot(tangent)
                if normal.length < 1e-6:
                    normal = tangent.orthogonal()
            elif index == 0:
                normal = tangent.orthogonal()
            else:
                previous = normals[-1]
                normal = previous - tangent * previous.dot(tangent)
                if normal.length < 1e-6:
                    normal = tangent.orthogonal()
            normals.append(normal.normalized())
        self.positions = positions
        self.sizes = sizes
        self.params = params
        self.tangents = tangents
        self.normals = normals
        self._pieces = self._measure_pieces()

    def ring(self, index):
        position = self.positions[index]
        tangent = self.tangents[index]
        normal = self.normals[index]
        binormal = tangent.cross(normal).normalized()
        radius = self.sizes[index]
        out = []
        for side in range(self.sides):
            angle = 2.0 * math.pi * side / self.sides
            out.append(position + binormal * (math.cos(angle) * radius) + normal * (math.sin(angle) * radius * self.flatten))
        return out

    def build(self, bm):
        rings = [[bm.verts.new(point) for point in self.ring(index)] for index in range(len(self.positions))]
        for first, second in zip(rings, rings[1:]):
            for side in range(self.sides):
                after = (side + 1) % self.sides
                bm.faces.new((first[side], first[after], second[after], second[side]))
        start = bm.verts.new(self.positions[0] - self.tangents[0] * self.sizes[0] * self.cap)
        end = bm.verts.new(self.positions[-1] + self.tangents[-1] * self.sizes[-1] * self.cap)
        for side in range(self.sides):
            after = (side + 1) % self.sides
            bm.faces.new((start, rings[0][after], rings[0][side]))
            bm.faces.new((end, rings[-1][side], rings[-1][after]))

    def _measure_pieces(self):
        """The tube between each ring and the next, a column each: where it
        starts, its span, its thin axis, its radius there and how much that
        grows, and `slack`: how far apart two pieces' distances can be at a
        point when either may be the nearest one a metre away from it."""
        positions = np.array([tuple(point) for point in self.positions])
        thin = np.array([tuple(normal) for normal in self.normals])[:-1]
        sizes = np.array(self.sizes)
        spans = positions[1:] - positions[:-1]
        length2 = np.maximum((spans * spans).sum(axis=1), 1e-12)
        grows = sizes[1:] - sizes[:-1]
        stretch = 1.0 / max(self.flatten, 1e-3) - 1.0
        # A metre's step moves the offset by a metre at most (the thin axis
        # stretches it) and the place along the piece by 1 / its length.
        steepest = max(1.0, abs(1.0 + stretch)) + np.abs(grows) * np.sqrt((spans * spans).sum(axis=1)) / length2
        slack = steepest + steepest.max()
        return (positions[:-1].T, spans.T, length2, thin.T, sizes[:-1], grows, stretch), slack

    @staticmethod
    def _from_piece(columns, piece):
        """(distance, place along the piece 0..1) at every point: from one
        piece (its numbers), or each point from its own (columns of them)."""
        (start_x, start_y, start_z), (span_x, span_y, span_z), length2, (thin_x, thin_y, thin_z), size, grow, stretch = piece
        x, y, z = columns[0] - start_x, columns[1] - start_y, columns[2] - start_z
        t = x * span_x
        t += y * span_y
        t += z * span_z
        t /= length2
        np.maximum(t, 0.0, out=t)
        np.minimum(t, 1.0, out=t)
        x -= t * span_x
        y -= t * span_y
        z -= t * span_z
        if stretch != 0.0:
            along = x * thin_x
            along += y * thin_y
            along += z * thin_z
            along *= stretch
            x += along * thin_x
            y += along * thin_y
            z += along * thin_z
        x *= x
        y *= y
        z *= z
        x += y
        x += z
        np.sqrt(x, out=x)
        x -= t * grow
        x -= size
        return x, t

    def _each_piece(self, columns, places=None):
        """Every piece's distance at every point (pieces x points); their
        places along it into `places` when given."""
        (starts, spans, length2, thin, sizes, grows, stretch), slack = self._pieces
        table = np.empty((len(length2), len(columns[0])))
        for index in range(len(length2)):
            piece = (starts[:, index], spans[:, index], length2[index], thin[:, index], sizes[index], grows[index], stretch)
            table[index], place = self._from_piece(columns, piece)
            if places is not None:
                places[index] = place
        return table

    def closest(self, points):
        """(signed distance, param along the tube) for every row of `points`."""
        columns = columns_of(points)
        places = np.empty((len(self.params) - 1, len(points)))
        table = self._each_piece(columns, places)
        nearest = table.argmin(axis=0)
        every = np.arange(len(points))
        params = np.array(self.params)
        return table[nearest, every], params[nearest] + (params[nearest + 1] - params[nearest]) * places[nearest, every]

    def sdf(self, points):
        return self.sdf_at(columns_of(points))

    def sdf_at(self, columns):
        return self._each_piece(columns).min(axis=0)

    def look_around(self, columns, step):
        """See `look_around` above. Only the pieces that can be the nearest
        within `step` of a point are measured again there (two or three of
        some twenty): the six are the numbers all the pieces would give."""
        table = self._each_piece(columns)
        here = table.min(axis=0)
        (starts, spans, length2, thin, sizes, grows, stretch), slack = self._pieces

        def moved(beyond):
            within = np.flatnonzero(here <= beyond + slack.max() * step)
            rows = [here.copy() for _ in range(6)]
            if len(within) == 0:
                return rows
            near = table.take(within, 1) <= here.take(within) + (slack * (step * 1.000001) + 1e-12)[:, None]
            point, piece = np.nonzero(near.T)
            first = np.flatnonzero(np.diff(point, prepend=-1))
            own = (starts.take(piece, 1), spans.take(piece, 1), length2.take(piece), thin.take(piece, 1), sizes.take(piece),
                   grows.take(piece), stretch)
            point = within.take(point)
            spots = [column.take(point) for column in columns]
            for row, some in zip(rows, moved_columns(spots, step)):
                row[within] = np.minimum.reduceat(self._from_piece(some, own)[0], first)
            return rows
        return here, moved

    def param(self, points):
        return self.closest(points)[1]


def build_parts(parts):
    """Every part's closed mesh in one bmesh (normals outward)."""
    bm = bmesh.new()
    for part in parts:
        part.build(bm)
    bmesh.ops.recalc_face_normals(bm, faces=bm.faces[:])
    return bm


def mesh_object(name, bm):
    """A new object in the scene holding `bm` (which is freed)."""
    mesh = bpy.data.meshes.new(name + "Mesh")
    bm.to_mesh(mesh)
    bm.free()
    obj = bpy.data.objects.new(name, mesh)
    bpy.context.scene.collection.objects.link(obj)
    return obj


def smooth_surface(bm, iterations, factor=0.5):
    """Laplacian smoothing that keeps the volume (no shrinking limbs)."""
    for _ in range(int(iterations)):
        bmesh.ops.smooth_laplacian_vert(bm, verts=bm.verts[:], lambda_factor=float(factor), lambda_border=0.0,
                                        use_x=True, use_y=True, use_z=True, preserve_volume=True)


class Field:
    """The parts' smooth union as one signed distance: every soft part blended
    by an exponential smooth minimum `blend` metres wide (the fillet where an
    ear meets the head), every part marked `hard` (a scarf, a belt) joined to
    that by one a quarter as wide -- a crisp edge, never a crease."""

    BLOCK = 8192

    def __init__(self, parts, blend):
        self.soft = [part for part in parts if not getattr(part, "hard", False)]
        self.hard = [part for part in parts if getattr(part, "hard", False)]
        self.blend = float(blend)

    @staticmethod
    def _smooth_min(rows, blend):
        table = np.stack(rows, axis=0)
        low = table.min(axis=0)
        if blend <= 0.0:
            return low
        table -= low
        table /= -blend
        np.exp(table, out=table)
        return low - blend * np.log(table.sum(axis=0))

    def _join(self, soft, hard):
        rows = [self._smooth_min(soft, self.blend)] if soft else []
        rows += hard
        return rows[0] if len(rows) == 1 else self._smooth_min(rows, self.blend * 0.25)

    def __call__(self, points):
        return self._join([part.sdf(points) for part in self.soft], [part.sdf(points) for part in self.hard])

    def around(self, points, step):
        """(value, gradient) at every row of `points`: the gradient by the
        differences between a `step` ahead and one behind along each axis."""
        value = np.empty(len(points))
        gradient = np.empty((len(points), 3))
        # Some thousands of points at a time: what is worked out for them
        # stays in the processor's cache.
        for start in range(0, len(points), self.BLOCK):
            block = slice(start, start + self.BLOCK)
            value[block], rows = self._around(columns_of(points[block]), step)
            for axis in range(3):
                gradient[block, axis] = (rows[axis * 2] - rows[axis * 2 + 1]) / (2.0 * step)
        return value, gradient

    def _around(self, columns, step):
        """(the value at every point, the values at its six `moved_columns`).
        A part 30 blends behind the nearest adds exp(-30) to a sum of one or
        more: a step more or less in its distance there is lost in the last
        digit of a double, so it keeps the one it has."""
        soft = [look_around(part, columns, step) for part in self.soft]
        hard = [look_around(part, columns, step) for part in self.hard]
        value = self._join([here for here, _moved in soft], [here for here, _moved in hard])
        soft_beyond = np.min([here for here, _moved in soft], axis=0) + 30.0 * self.blend + 10.0 * step if soft else None
        hard_beyond = value + 30.0 * self.blend * 0.25 + 10.0 * step
        soft = [moved(soft_beyond) for _here, moved in soft]
        hard = [moved(hard_beyond) for _here, moved in hard]
        return value, [self._join([rows[index] for rows in soft], [rows[index] for rows in hard]) for index in range(6)]

    def gradient(self, points, step):
        return self.around(points, step)[1]


def one_side(points):
    """(the points with their x made positive, each once; where each row's own
    is among them; each row's side): a mesh just mirrored in X is half that
    many places to work out."""
    folded = points.copy()
    folded[:, 0] = np.abs(folded[:, 0])
    order = np.lexsort(folded.T)
    first = np.ones(len(order), dtype=bool)
    first[1:] = (np.diff(folded[order], axis=0) != 0.0).any(axis=1)
    place = np.empty(len(order), dtype=np.int64)
    place[order] = np.cumsum(first) - 1
    return folded[order[first]], place, np.where(points[:, 0] < 0.0, -1.0, 1.0)


def project(bm, field, iterations=3, step=0.001, reach=0.02, mirrored=False):
    """Move every vertex of `bm` onto the field's zero surface (Newton steps
    along the gradient, each at most `reach`): the voxels' staircase and the
    decimation's flats become the smooth surface the parts describe. With
    `mirrored` (a mesh just mirrored in X) one side is worked out and the
    other copied from it, when the parts are mirrored as well."""
    verts = bm.verts[:]
    points = np.array([tuple(vert.co) for vert in verts])
    place = None
    if mirrored:
        half, where, side = one_side(points)
        some = half[::max(len(half) // 500, 1)]
        if np.abs(field(some) - field(some * (-1.0, 1.0, 1.0))).max() < 1e-12:
            points, place = half, where
    for _ in range(int(iterations)):
        value, gradient = field.around(points, step)
        length2 = np.maximum((gradient * gradient).sum(axis=1), 1e-12)
        move = -gradient * (value / length2)[:, None]
        size = np.linalg.norm(move, axis=1)
        move = move * np.minimum(1.0, reach / np.maximum(size, 1e-12))[:, None]
        points = points + move
    if place is not None:
        points = points[place]
        points[:, 0] *= side
    for vert, point in zip(verts, points):
        vert.co = Vector(tuple(point))


def relax(bm, field, iterations=2, factor=0.5, step=0.001, reach=0.02):
    """Even the triangles out without changing the shape: a Laplacian step
    (every vertex towards its neighbours' centre), then back onto the field."""
    for _ in range(int(iterations)):
        bmesh.ops.smooth_vert(bm, verts=bm.verts[:], factor=float(factor), use_axis_x=True, use_axis_y=True, use_axis_z=True)
        project(bm, field, 2, step, reach)


# The most voxels along a shape's longest side: twice that is eight times the
# grid, and all the machine's memory.
MOST_STEPS = 1000


def share_of(budget, share):
    """A part of a triangle budget. Never rounded down to 0, which is no budget
    at all (every triangle is kept)."""
    return max(int(budget * share), 1) if budget > 0 else 0


def fuse(name, parts, voxel, budget=0, symmetric=False, blend=None, smooth=None, reach=None):
    """The parts as ONE closed, smooth surface: their union voxel-remeshed at
    `voxel` metres (one manifold piece, whatever overlapped), every vertex
    projected onto the parts' smooth union (`blend` metres of fillet; the
    voxel steps go), decimated to `budget` triangles when given and projected
    again, relaxed, cut and mirrored in X when `symmetric` (the mesh check's
    symmetry is then exact), shaded smooth. `smooth` is accepted for older
    callers and ignored. `reach` is how far a vertex may move onto the
    surface (three voxels by default; a part with noise on it needs its
    amplitude and more)."""
    blend = float(voxel) * 2.0 if blend is None else float(blend)
    field = Field(parts, blend)
    obj = mesh_object(name, build_parts(parts))
    set_active(obj)
    low, high = world_bounds(obj)
    longest = max(high - low)
    if longest > float(voxel) * MOST_STEPS:
        raise Refused("voxel %.3g m is too fine for %s, %.3g m across: give %.2g or more" % (float(voxel), name, longest, longest / MOST_STEPS * 1.1))
    # The voxel lattice is laid half a voxel off the mirror plane: a lattice
    # line ON x = 0 puts flat faces in the plane, and symmetrize folds those
    # (edges with three faces, which the decimate then multiplies).
    shift = Vector((float(voxel) * 0.5, 0.0, 0.0))
    obj.data.transform(Matrix.Translation(shift))
    remesh = obj.modifiers.new("Fuse", "REMESH")
    remesh.mode = "VOXEL"
    remesh.voxel_size = float(voxel)
    remesh.adaptivity = 0.0
    bpy.ops.object.modifier_apply(modifier=remesh.name)
    if len(obj.data.polygons) == 0:
        raise Refused("nothing is left of %s: these sizes make it thinner than a voxel (%.3g m), or cut all of it away" % (name, float(voxel)))
    obj.data.transform(Matrix.Translation(-shift))
    step = float(voxel) * 0.25
    reach = max(float(voxel) * 3.0, float(reach or 0.0))
    bm = bmesh.new()
    bm.from_mesh(obj.data)
    if symmetric:
        bmesh.ops.symmetrize(bm, input=bm.verts[:] + bm.edges[:] + bm.faces[:], direction="X", dist=float(voxel) * 0.02)
    project(bm, field, 3, step, reach, mirrored=symmetric)
    bm.to_mesh(obj.data)
    bm.free()
    if budget and triangles_of(obj) > budget:
        decimate_to(obj, int(budget * 0.97), symmetric)
    bm = bmesh.new()
    bm.from_mesh(obj.data)
    bmesh.ops.triangulate(bm, faces=bm.faces[:])
    relax(bm, field, 3, 0.5, step, reach)
    if symmetric and not mirror_positions(bm, float(voxel)):
        bmesh.ops.symmetrize(bm, input=bm.verts[:] + bm.edges[:] + bm.faces[:], direction="X", dist=float(voxel) * 0.02)
    bmesh.ops.recalc_face_normals(bm, faces=bm.faces[:])
    bm.to_mesh(obj.data)
    bm.free()
    for polygon in obj.data.polygons:
        polygon.use_smooth = True
    obj.data.update()
    obj["zigame_voxel"] = float(voxel)
    return obj, field


def field_normals(obj, field, step=None, vertices=None):
    """Shade `obj` by the field it was projected onto: every vertex's normal
    the field's gradient there, set as custom normals. A stone's facets then
    shade flat to their soft edge, however big the decimate left their
    triangles (an averaged vertex normal bends a whole facet round). With
    `vertices` (indices) only those take the field's normal; every other
    corner keeps the one it had (a flat crystal's face, a berry's own)."""
    mesh = obj.data
    if len(mesh.vertices) == 0:
        return
    points = np.array([tuple(vertex.co) for vertex in mesh.vertices])
    step = float(step) if step else float(obj.get("zigame_voxel", 0.01)) * 0.25
    chosen = np.ones(len(points), dtype=bool)
    if vertices is not None:
        chosen[:] = False
        chosen[np.array(list(vertices), dtype=np.int64)] = True
    gradient = np.zeros_like(points)
    gradient[chosen] = field.gradient(points[chosen], step)
    length = np.maximum(np.linalg.norm(gradient, axis=1), 1e-12)
    gradient = gradient / length[:, None]
    corners = np.zeros(len(mesh.loops) * 3)
    mesh.corner_normals.foreach_get("vector", corners)
    corners = corners.reshape(-1, 3)
    loop_vertices = np.zeros(len(mesh.loops), dtype=np.int64)
    mesh.loops.foreach_get("vertex_index", loop_vertices)
    take = chosen[loop_vertices]
    corners[take] = gradient[loop_vertices[take]]
    mesh.normals_split_custom_set([tuple(row) for row in corners])
    mesh.update()


def mirror_positions(bm, reach):
    """Make a mesh whose TOPOLOGY is already mirrored in X (a symmetric
    decimate keeps it so) exactly symmetric by moving vertices only: each
    vertex paired with the one nearest its mirror image (within `reach`),
    the pair set to the mean of the two, a vertex paired with itself put on
    the plane. Re-cutting with symmetrize instead left a few faces folded
    over the plane (edges with three faces). False, and nothing moved, when
    the pairing is not one-to-one."""
    from mathutils.kdtree import KDTree
    verts = bm.verts[:]
    tree = KDTree(len(verts))
    for index, vert in enumerate(verts):
        tree.insert(vert.co, index)
    tree.balance()
    partner = []
    for vert in verts:
        _co, index, distance = tree.find(Vector((-vert.co.x, vert.co.y, vert.co.z)))
        if index is None or distance > reach:
            return False
        partner.append(index)
    if any(partner[other] != index for index, other in enumerate(partner)):
        return False
    moved = [None] * len(verts)
    for index, vert in enumerate(verts):
        other = verts[partner[index]].co
        if partner[index] == index:
            moved[index] = Vector((0.0, vert.co.y, vert.co.z))
        else:
            moved[index] = Vector(((vert.co.x - other.x) * 0.5, (vert.co.y + other.y) * 0.5, (vert.co.z + other.z) * 0.5))
    for vert, co in zip(verts, moved):
        vert.co = co
    return True


def triangles_of(obj):
    return len(obj.data.loops) - 2 * len(obj.data.polygons)


def decimate_to(obj, budget, symmetric=False):
    """Under `budget` triangles (Decimate, collapse; symmetric in X when asked)."""
    before = triangles_of(obj)
    if before <= budget:
        return before
    set_active(obj)
    decimate = obj.modifiers.new("Budget", "DECIMATE")
    decimate.decimate_type = "COLLAPSE"
    decimate.ratio = max(min(0.98 * budget / float(before), 1.0), 0.01)
    decimate.use_symmetry = bool(symmetric)
    decimate.symmetry_axis = "X"
    bpy.ops.object.modifier_apply(modifier=decimate.name)
    return triangles_of(obj)


# --- regions: colour by part, by place, by facing ---------------------------
#
# A region rule is a dict; the last rule a face's centre satisfies colours it
# (faces no rule takes keep the first colour). Its tests, all of which must
# hold:
#   "part": "tail" | "parts": ["ear", "leg*"]  -- the part the face is nearest
#                                                 ("*" ends a prefix);
#   "from": 0.7, "to": 1.0                     -- along that part (a tube's
#                                                 curve, an ellipsoid's height);
#   "below": z, "above": z                     -- the face's height, metres;
#   "ellipsoid": {"centre", "radii", "rotate"} -- inside it;
#   "facing": [x, y, z], "min": 0.3            -- the face's normal along it;
#   "wobble": metres, "scale": metres          -- noise on the border, for an
#                                                 organic edge (a grass lip).
# The mesh is cut along every rule's border first, so the colour edge is the
# rule's smooth level set, never a staircase of faces.

def _matches(name, pattern):
    return name.startswith(pattern[:-1]) if pattern.endswith("*") else name == pattern


class Regions:
    """Fields over a set of parts; `mirror` reads every point at |x| (a
    symmetric body whose parts are built on its +X side). With `surface`
    (the body's Field) a "facing" test reads the surface's own smooth normal,
    so a border drawn by facing is as smooth as the form."""

    def __init__(self, parts, mirror=False, surface=None):
        self.parts = list(parts)
        self.mirror = bool(mirror)
        self.surface = surface
        self._kept = {}

    def _points(self, points):
        if not self.mirror:
            return points
        mirrored = points.copy()
        mirrored[:, 0] = np.abs(mirrored[:, 0])
        return mirrored

    def distances(self, points):
        """Every part's distance at every point (parts x points)."""
        def measure(some):
            some = self._points(some)
            return np.stack([part.sdf(some) for part in self.parts], axis=0)
        return self._measured("distances", points, measure)

    def _measured(self, what, points, measure):
        """`measure(points)` (its last axis the points), asked only for the
        points that are new since the last time: one rule's cut after another
        adds vertices at the end and moves none."""
        known, values = self._kept.get(what, (points[:0], None))
        count = len(known)
        if values is None or count > len(points) or not np.array_equal(known, points[:count]):
            values = measure(points)
        elif count < len(points):
            values = np.concatenate([values, measure(points[count:])], axis=-1)
        self._kept[what] = (points, values)
        return values

    def field(self, rule, points, normals=None):
        """The rule's signed field at `points` (inside where < 0)."""
        mirrored = self._points(points)
        terms = []
        names = rule.get("parts") or ([rule["part"]] if "part" in rule else [])
        if names:
            chosen = [index for index, part in enumerate(self.parts) if any(_matches(part.name, pattern) for pattern in names)]
            if not chosen:
                return np.full(len(points), 1.0)
            table = self.distances(points)
            mine = table[chosen].min(axis=0)
            others = [index for index in range(len(self.parts)) if index not in chosen]
            rest = table[others].min(axis=0) if others else np.full(len(points), 1e9)
            terms.append(mine - rest)
            if "from" in rule or "to" in rule:
                nearest = np.array(chosen)[table[chosen].argmin(axis=0)]
                param = np.zeros(len(points))
                for index in chosen:
                    mask = nearest == index
                    if mask.any():
                        param[mask] = self.parts[index].param(mirrored[mask])
                scale = 0.05  # a param step read as metres, so the pull is even
                if "from" in rule:
                    terms.append((float(rule["from"]) - param) * scale)
                if "to" in rule:
                    terms.append((param - float(rule["to"])) * scale)
        if "below" in rule:
            terms.append(points[:, 2] - float(rule["below"]))
        if "above" in rule:
            terms.append(float(rule["above"]) - points[:, 2])
        if "ellipsoid" in rule:
            shape = rule["ellipsoid"]
            terms.append(Ellipsoid("rule", shape["centre"], shape["radii"], shape.get("rotate", (0, 0, 0))).sdf(mirrored))
        if "facing" in rule and self.surface is not None:
            gradient = self._measured("gradient", points, lambda some: self.surface.gradient(some, 0.001).T).T
            normals = gradient / np.maximum(np.linalg.norm(gradient, axis=1), 1e-9)[:, None]
        if "facing" in rule and normals is not None:
            facing = np.array(rule["facing"], dtype=float)
            facing = facing / max(np.linalg.norm(facing), 1e-9)
            seen = normals.copy()
            if self.mirror:
                seen[:, 0] = seen[:, 0] * np.where(points[:, 0] < 0.0, -1.0, 1.0)
            terms.append((float(rule.get("min", 0.0)) - seen @ facing) * 0.05)
        if not terms:
            return np.full(len(points), -1.0)
        total = np.max(np.stack(terms, axis=0), axis=0)
        if rule.get("wobble"):
            from mathutils import noise
            scale = float(rule.get("scale", 0.3))
            amplitude = float(rule["wobble"])
            total = total + np.array([amplitude * noise.noise(Vector(point) / scale) for point in mirrored])
        return total


def _face_arrays(mesh):
    count = len(mesh.polygons)
    centres = np.zeros(count * 3)
    normals = np.zeros(count * 3)
    mesh.polygons.foreach_get("center", centres)
    mesh.polygons.foreach_get("normal", normals)
    return centres.reshape(count, 3), normals.reshape(count, 3)


def _vertex_arrays(mesh):
    count = len(mesh.vertices)
    positions = np.zeros(count * 3)
    normals = np.zeros(count * 3)
    mesh.vertices.foreach_get("co", positions)
    mesh.vertices.foreach_get("normal", normals)
    return positions.reshape(count, 3), normals.reshape(count, 3)


def material_for(name, rgb, emission=None, strength=1.0, roughness=0.85, metallic=0.0):
    """A flat base-colour material (what a toon look bands): Principled with
    the colour, rough and dielectric; a glow when `emission` is given. The
    Workbench preview reads `diffuse_color`. A palette may give a whole
    material for a colour (`palette_of`): what that says wins."""
    if isinstance(rgb, dict):
        spec = rgb
        rgb = spec["color"]
        emission = spec.get("emission", emission)
        strength = spec.get("strength", strength)
        roughness = spec.get("roughness", roughness)
        metallic = spec.get("metallic", metallic)
    if isinstance(emission, dict):
        emission = emission["color"]
    material = bpy.data.materials.get(name) or bpy.data.materials.new(name)
    material.use_nodes = True
    rgb = list(rgb)[:3]
    principled = next((node for node in material.node_tree.nodes if node.type == "BSDF_PRINCIPLED"), None)
    if principled is not None:
        principled.inputs["Base Color"].default_value = (rgb[0], rgb[1], rgb[2], 1.0)
        principled.inputs["Roughness"].default_value = float(roughness)
        principled.inputs["Metallic"].default_value = float(metallic)
        if emission is not None:
            for key in ("Emission Color", "Emission"):
                if key in principled.inputs:
                    principled.inputs[key].default_value = (emission[0], emission[1], emission[2], 1.0)
                    break
            if "Emission Strength" in principled.inputs:
                principled.inputs["Emission Strength"].default_value = float(strength)
    material.diffuse_color = (rgb[0], rgb[1], rgb[2], 1.0)
    return material


def paint(obj, regions, rules, palette, base, relax=None):
    """Colour `obj`'s faces by `rules` (see above) from `palette` (name ->
    [r, g, b] or a material spec dict), `base` the colour no rule takes. The
    mesh is first CUT along every rule's border (a vertex where the border
    crosses an edge, the faces split between them), so no face straddles a
    border and each colour edge is the rule's smooth level set. Returns faces
    per colour. `relax` is accepted for older callers and ignored."""
    mesh = obj.data
    names = [base] + [rule["color"] for rule in rules if rule["color"] != base]
    order = []
    for name in names:
        if name not in order:
            order.append(name)
    obj.data.materials.clear()
    for name in order:
        mesh.materials.append(material_for(obj.name + "_" + name, palette[name]))
    bm = bmesh.new()
    bm.from_mesh(mesh)
    for rule in rules:
        _cut_along(bm, regions, rule)
    # A face the cuts left with more than four corners is made triangles (the
    # exporter would, without the beauty rule).
    bmesh.ops.triangulate(bm, faces=[face for face in bm.faces if len(face.verts) > 4],
                          quad_method="BEAUTY", ngon_method="BEAUTY")
    # A face takes a rule when the mean of the rule's field over its corners
    # is inside: after the cuts no face has corners on both sides, so this is
    # exactly the side of the border it lies on.
    bm.verts.ensure_lookup_table()
    bm.verts.index_update()
    bm.normal_update()
    points = np.array([tuple(vert.co) for vert in bm.verts])
    normals = np.array([tuple(vert.normal) for vert in bm.verts])
    by_size = {}
    for index, face in enumerate(bm.faces):
        faces, corners = by_size.setdefault(len(face.verts), ([], []))
        faces.append(index)
        corners.append([vert.index for vert in face.verts])
    by_size = [(np.array(faces), np.array(corners)) for faces, corners in by_size.values()]
    chosen = np.zeros(len(bm.faces), dtype=int)
    for rule in rules:
        values = regions.field(rule, points, normals)
        for faces, corners in by_size:
            chosen[faces[values[corners].mean(axis=1) < 0.0]] = order.index(rule["color"])
    for face, slot in zip(bm.faces, chosen):
        face.material_index = int(slot)
    bm.to_mesh(mesh)
    bm.free()
    mesh.update()
    counts = {name: int((chosen == slot).sum()) for slot, name in enumerate(order)}
    return counts


def _cut_along(bm, regions, rule, snap=0.15):
    """Cut `bm` along the rule's zero level set: a crossing within `snap` of
    an edge's end is taken at that vertex, any other gets a new vertex, and
    every face with two such points not already joined is split between
    them."""
    bm.normal_update()
    bm.verts.index_update()
    verts = bm.verts[:]
    points = np.array([tuple(vert.co) for vert in verts])
    normals = np.array([tuple(vert.normal) for vert in verts])
    values = regions.field(rule, points, normals)
    # Only the edges that cross the border as it is now can be cut (a snap
    # takes edges away, never adds one), and only the faces round a point on
    # it: a few hundred of a body's tens of thousands, in the mesh's order.
    ends = np.fromiter((vert.index for edge in bm.edges for vert in edge.verts), dtype=np.int64).reshape(-1, 2)
    sides = values[ends]
    crosses = (sides != 0.0).all(axis=1) & ((sides[:, 0] < 0.0) != (sides[:, 1] < 0.0))
    bm.edges.ensure_lookup_table()
    crossing = [(bm.edges[index], *ends[index]) for index in np.flatnonzero(crosses).tolist()]
    for _edge, first, second in crossing:
        a, b = values[first], values[second]
        if a == 0.0 or b == 0.0:
            continue
        t = a / (a - b)
        if t < snap:
            values[first] = 0.0
        elif t > 1.0 - snap:
            values[second] = 0.0
    on_border = {verts[index] for index in np.flatnonzero(values == 0.0).tolist()}
    splits = [(edge, edge.verts[0], values[first] / (values[first] - values[second]))
              for edge, first, second in crossing if values[first] != 0.0 and values[second] != 0.0]
    for edge, start, t in splits:
        _new_edge, new_vert = bmesh.utils.edge_split(edge, start, float(t))
        on_border.add(new_vert)
    bm.faces.index_update()
    touched = {face.index: face for vert in on_border for face in vert.link_faces}
    for _index, face in sorted(touched.items()):
        loop_verts = [loop.vert for loop in face.loops]
        marks = [index for index, vert in enumerate(loop_verts) if vert in on_border]
        if len(marks) != 2:
            continue
        first, second = marks
        if second - first in (1, len(loop_verts) - 1):
            continue
        if bm.edges.get((loop_verts[first], loop_verts[second])) is not None:
            continue  # joined already elsewhere: a split would give that edge a third face
        try:
            bmesh.utils.face_split(face, loop_verts[first], loop_verts[second], use_exist=False)
        except ValueError:
            pass


def write_colors(obj, alpha=None):
    """COLOR_0 per face corner: each face's material colour, and an alpha per
    vertex (`alpha`: a function of the vertex's position, 1 by default) the
    outline reads as its width (Outline.vertex_alpha_width)."""
    mesh = obj.data
    layer = mesh.color_attributes.get("Col") or mesh.color_attributes.new(name="Col", type="BYTE_COLOR", domain="CORNER")
    mesh.color_attributes.active_color = layer
    colours = [tuple(slot.material.diffuse_color)[:3] if slot.material else (1.0, 1.0, 1.0) for slot in obj.material_slots]
    slots, corners = np.zeros((2, len(mesh.polygons)), dtype=np.int64)
    mesh.polygons.foreach_get("material_index", slots)
    mesh.polygons.foreach_get("loop_total", corners)
    table = np.array(colours + [(1.0, 1.0, 1.0)])
    values = np.ones((len(mesh.loops), 4))
    values[:, :3] = table[np.repeat(np.minimum(slots, len(colours)), corners)]
    if alpha is not None:
        vertices = np.zeros(len(mesh.loops), dtype=np.int64)
        mesh.loops.foreach_get("vertex_index", vertices)
        values[:, 3] = np.array([float(alpha(vertex.co)) for vertex in mesh.vertices])[vertices]
    layer.data.foreach_set("color", values.ravel())
    mesh.update()


# --- pieces on a surface ----------------------------------------------------

def surface_hit(obj, origin, direction):
    """Where a ray from `origin` along `direction` meets `obj` (its mesh at
    rest): (location, normal), or (None, None)."""
    from mathutils.bvhtree import BVHTree
    bm = bmesh.new()
    bm.from_mesh(obj.data)
    tree = BVHTree.FromBMesh(bm)
    location, normal, _index, _distance = tree.ray_cast(Vector(origin), Vector(direction).normalized())
    bm.free()
    return location, normal


def frame_from(normal, up):
    """A rotation whose Z is `normal` and whose Y leans to `up`."""
    depth = Vector(normal).normalized()
    height = Vector(up) - depth * Vector(up).dot(depth)
    if height.length < 1e-6:
        height = depth.orthogonal()
    height.normalize()
    width = height.cross(depth).normalized()
    return Matrix((width, height, depth)).transposed()


def join_pieces(target, pieces, materials):
    """Each piece (an Ellipsoid, a Tube) built as its own closed shell inside
    `target`, wearing `materials[i]` (a material already on `target` or a new
    one), smooth-shaded. Returns the new vertex indices per piece."""
    mesh = target.data
    bm = bmesh.new()
    bm.from_mesh(mesh)
    made = []
    for piece, material in zip(pieces, materials):
        if material.name not in [slot.name for slot in mesh.materials if slot]:
            mesh.materials.append(material)
        slot = [m.name if m else "" for m in mesh.materials].index(material.name)
        before = set(bm.verts)
        piece_bm = bmesh.new()
        piece.build(piece_bm)
        bmesh.ops.recalc_face_normals(piece_bm, faces=piece_bm.faces[:])
        mapping = {}
        for vert in piece_bm.verts:
            mapping[vert] = bm.verts.new(vert.co)
        for face in piece_bm.faces:
            new_face = bm.faces.new([mapping[vert] for vert in face.verts])
            new_face.material_index = slot
            new_face.smooth = True
        piece_bm.free()
        made.append([vert for vert in bm.verts if vert not in before])
    bm.verts.index_update()
    indices = [[vert.index for vert in group] for group in made]
    bm.to_mesh(mesh)
    bm.free()
    mesh.update()
    return indices


# --- measuring a made thing -------------------------------------------------

def loose_parts(obj):
    """Connected pieces of the mesh."""
    bm = bmesh.new()
    bm.from_mesh(obj.data)
    seen = set()
    parts = 0
    for start in bm.verts:
        if start.index in seen:
            continue
        parts += 1
        stack = [start]
        seen.add(start.index)
        while stack:
            vert = stack.pop()
            for edge in vert.link_edges:
                other = edge.other_vert(vert)
                if other.index not in seen:
                    seen.add(other.index)
                    stack.append(other)
    bm.free()
    return parts


def smoothness(obj):
    """How faceted the surface reads: the angle between the normals of every
    two faces that share an edge, as a 95th percentile and a maximum (a smooth
    sculpt stays under ~20 degrees; an 8-sided primitive is 45), the share of
    faces shaded smooth, and how many edges bend past 40 degrees."""
    bm = bmesh.new()
    bm.from_mesh(obj.data)
    angles = []
    for edge in bm.edges:
        if len(edge.link_faces) == 2:
            angles.append(math.degrees(edge.calc_face_angle(0.0)))
    smooth = sum(1 for face in bm.faces if face.smooth)
    faces = len(bm.faces)
    bm.free()
    angles.sort()
    if not angles:
        return {"p95_degrees": 0.0, "max_degrees": 0.0, "sharp_edges": 0, "smooth_shaded": 0.0}
    return {
        "p95_degrees": round(angles[int(0.95 * (len(angles) - 1))], 2),
        "max_degrees": round(angles[-1], 2),
        "sharp_edges": sum(1 for angle in angles if angle > 40.0),
        "smooth_shaded": round(smooth / float(max(faces, 1)), 4),
    }


def outline_mask(objects, view, size):
    """Which pixels of a `size` square picture the objects cover, seen from a
    named view the way `frame_camera` frames it. Worked out here, a triangle's
    span of pixels a row: a render for this alone starts the graphics card,
    which took longer than making a small prop did."""
    location, turn, _distance, _radius = view_of(*scene_bounds(objects), *VIEW_ANGLES[view])
    away = turn.to_matrix().transposed()
    scale = size * 0.5 / math.tan(math.radians(LENS_DEGREES) * 0.5)
    graph = bpy.context.evaluated_depsgraph_get()
    corners = []
    for obj in objects:
        shown = obj.evaluated_get(graph)
        mesh = shown.to_mesh()
        mesh.calc_loop_triangles()
        points = np.zeros(len(mesh.vertices) * 3)
        mesh.vertices.foreach_get("co", points)
        triangles = np.zeros(len(mesh.loop_triangles) * 3, dtype=np.int64)
        mesh.loop_triangles.foreach_get("vertices", triangles)
        shown.to_mesh_clear()
        placed = away @ obj.matrix_world.to_3x3()
        points = points.reshape(-1, 3) @ np.array(placed.transposed(), dtype=float)
        points += np.array(away @ (obj.matrix_world.translation - location), dtype=float)
        flat = points[:, :2] * (scale / -points[:, 2:3]) + size * 0.5
        corners.append(flat[triangles.reshape(-1, 3)])
    corners = np.concatenate(corners) if corners else np.zeros((0, 3, 2))
    # Each triangle's rows (those whose middle it crosses), then where its
    # edges meet the middle of the row.
    first = np.clip(np.ceil(corners[:, :, 1].min(axis=1) - 0.5), 0, size).astype(np.int64)
    last = np.clip(np.floor(corners[:, :, 1].max(axis=1) - 0.5), -1, size - 1).astype(np.int64)
    rows = np.maximum(last - first + 1, 0)
    which = np.repeat(np.arange(len(corners)), rows)
    row = first[which] + np.arange(len(which)) - np.repeat(np.cumsum(rows) - rows, rows)
    middle = row + 0.5
    left, right = np.full(len(which), np.inf), np.full(len(which), -np.inf)
    for corner in range(3):
        start, end = corners[which, corner], corners[which, (corner + 1) % 3]
        meets = (start[:, 1] <= middle) != (end[:, 1] <= middle)
        rise = np.where(meets, end[:, 1] - start[:, 1], 1.0)
        at = start[:, 0] + (middle - start[:, 1]) * (end[:, 0] - start[:, 0]) / rise
        left = np.where(meets, np.minimum(left, at), left)
        right = np.where(meets, np.maximum(right, at), right)
    crossed = right >= left
    row, left, right = row[crossed], left[crossed], right[crossed]
    # A span opens at its first pixel and closes after its last: the running
    # count along the row says which pixels any triangle covers.
    spans = np.zeros((size, size + 1), dtype=np.int64)
    np.add.at(spans, (row, np.clip(np.ceil(left - 0.5), 0, size).astype(np.int64)), 1)
    np.add.at(spans, (row, np.clip(np.floor(right - 0.5) + 1, 0, size).astype(np.int64)), -1)
    return np.cumsum(spans, axis=1)[:, :size] > 0


def silhouette(objects, folder=None, view="three_quarter", size=192):
    """The objects' silhouette from a named view, as a mask: how much of the
    picture it covers (`fill`), how much of its bounding box (`box_fill`), and
    its SOLIDITY -- its area over its convex hull's. A blob is near 1; ears, a
    tail and legs bring it down. `folder` is accepted for older callers and
    ignored (no picture is rendered for it)."""
    mask = outline_mask(objects, view, size)
    area = int(mask.sum())
    if area == 0:
        return {"fill": 0.0, "box_fill": 0.0, "solidity": 0.0, "view": view}
    rows = np.where(mask.any(axis=1))[0]
    cols = np.where(mask.any(axis=0))[0]
    box = float((rows[-1] - rows[0] + 1) * (cols[-1] - cols[0] + 1))
    points = []
    for row in rows:
        line = np.where(mask[row])[0]
        points.append((float(line[0]), float(row)))
        points.append((float(line[-1] + 1), float(row)))
        points.append((float(line[0]), float(row + 1)))
        points.append((float(line[-1] + 1), float(row + 1)))
    hull = _hull_area(points)
    return {"fill": round(area / float(size * size), 4), "box_fill": round(area / box, 4),
            "solidity": round(area / max(hull, 1.0), 4), "view": view}


def _hull_area(points):
    points = sorted(set(points))
    if len(points) < 3:
        return 0.0

    def cross(origin, first, second):
        return (first[0] - origin[0]) * (second[1] - origin[1]) - (first[1] - origin[1]) * (second[0] - origin[0])

    lower, upper = [], []
    for point in points:
        while len(lower) >= 2 and cross(lower[-2], lower[-1], point) <= 0:
            lower.pop()
        lower.append(point)
    for point in reversed(points):
        while len(upper) >= 2 and cross(upper[-2], upper[-1], point) <= 0:
            upper.pop()
        upper.append(point)
    hull = lower[:-1] + upper[:-1]
    area = 0.0
    for index in range(len(hull)):
        x1, y1 = hull[index]
        x2, y2 = hull[(index + 1) % len(hull)]
        area += x1 * y2 - x2 * y1
    return abs(area) * 0.5


# --- posing: matrices to keys -----------------------------------------------
#
# The creature and prop stages pose a rig by WORLD (armature-space) matrices
# -- a leg solved onto where its paw stands, a tail swung by a wave -- and
# turn them into each pose bone's local basis here, parent before child, with
# no depsgraph update in between: basis = (P_rest^-1 B_rest)^-1 P_pose^-1 B_pose.

def basis_from_pose(rig, posed):
    """{bone name: armature-space Matrix} -> {bone name: basis Matrix}, every
    bone of the rig (a bone not in `posed` follows its parent at rest)."""
    out = {}
    full = {}
    for bone in rig.data.bones:  # parents come before children
        rest = bone.matrix_local
        if bone.parent is None:
            parent_pose = None
            relative = rest
        else:
            parent_pose = full[bone.parent.name]
            relative = bone.parent.matrix_local.inverted() @ rest
        if bone.name in posed:
            matrix = posed[bone.name]
        else:
            matrix = (parent_pose @ relative) if parent_pose is not None else rest
        full[bone.name] = matrix
        base = (parent_pose @ relative) if parent_pose is not None else rest
        out[bone.name] = base.inverted() @ matrix
    return out, full


def rest_pose(rig):
    """{bone name: armature-space rest Matrix}."""
    return {bone.name: bone.matrix_local.copy() for bone in rig.data.bones}


def aim(matrix, direction, origin=None):
    """`matrix` turned (the least turn) so its Y axis points along `direction`,
    moved to `origin` when given."""
    rotation = matrix.to_3x3()
    current = rotation.col[1].normalized()
    turn = current.rotation_difference(Vector(direction).normalized()).to_matrix()
    out = (turn @ rotation).to_4x4()
    out.translation = origin if origin is not None else matrix.translation
    return out


def two_bone(root, target, first, second, pole):
    """The middle joint of a two-bone chain from `root` reaching for `target`
    with lengths `first` and `second`, bending towards `pole` (a direction);
    a target out of reach is met with the chain straight."""
    span = target - root
    distance = max(min(span.length, (first + second) * 0.9999), abs(first - second) + 1e-5)
    axis = span.normalized()
    side = Vector(pole) - axis * Vector(pole).dot(axis)
    if side.length < 1e-6:
        side = axis.orthogonal()
    side.normalize()
    along = (first * first - second * second + distance * distance) / (2.0 * distance)
    height = math.sqrt(max(first * first - along * along, 0.0))
    return root + axis * along + side * height


class Keyer:
    """Keys every bone's basis on a frame: rotation as a quaternion kept on
    the same hemisphere as the frame before (no flips between keys), location
    on every bone that is not connected, scale when it is not 1."""

    def __init__(self, rig):
        self.rig = rig
        self.previous = {}
        for pose_bone in rig.pose.bones:
            pose_bone.rotation_mode = "QUATERNION"

    def key(self, frame, basis):
        for pose_bone in self.rig.pose.bones:
            matrix = basis.get(pose_bone.name)
            if matrix is None:
                continue
            location, rotation, scale = matrix.decompose()
            last = self.previous.get(pose_bone.name)
            if last is not None and last.dot(rotation) < 0.0:
                rotation.negate()
            self.previous[pose_bone.name] = rotation.copy()
            pose_bone.rotation_quaternion = rotation
            pose_bone.keyframe_insert(data_path="rotation_quaternion", frame=frame)
            if not pose_bone.bone.use_connect:
                pose_bone.location = location
                pose_bone.keyframe_insert(data_path="location", frame=frame)
            pose_bone.scale = scale
            pose_bone.keyframe_insert(data_path="scale", frame=frame)


# --- rigs for made things ---------------------------------------------------

def build_armature(name, bones, up=(0.0, 0.0, 1.0)):
    """An armature object from `bones`: (name, head, tail, parent, connected)
    in order, parents first, every bone deforming, each rolled so its Z leans
    to `up` (or to -Y for a bone that points up or down) -- the poses then
    turn every bone about the same world axes."""
    for old in [obj for obj in bpy.data.objects if obj.type == "ARMATURE" and obj.name == name]:
        bpy.data.objects.remove(old, do_unlink=True)
    data = bpy.data.armatures.new(name)
    rig = bpy.data.objects.new(name, data)
    bpy.context.scene.collection.objects.link(rig)
    set_active(rig)
    bpy.ops.object.mode_set(mode="EDIT")
    made = {}
    for bone_name, head, tail, parent, connected in bones:
        bone = data.edit_bones.new(bone_name)
        bone.head = Vector(head)
        bone.tail = Vector(tail)
        if (bone.tail - bone.head).length < 1e-4:
            bone.tail = bone.head + Vector((0.0, 0.0, 0.02))
        axis = (bone.tail - bone.head).normalized()
        lean = Vector(up)
        if abs(axis.dot(lean)) > 0.9:
            lean = Vector((0.0, -1.0, 0.0))
        bone.align_roll(lean)
        bone.use_deform = True
        if parent is not None:
            bone.parent = made[parent]
            bone.use_connect = bool(connected)
        made[bone_name] = bone
    bpy.ops.object.mode_set(mode="OBJECT")
    return rig


def skin(mesh_obj, rig, rigid=None, limit=4):
    """Skin `mesh_obj` to `rig`: automatic (bone heat) weights, then every
    vertex in `rigid` ({bone: [vertex indices]}) following that bone alone
    (an eye, a nose), any vertex the heat left out following the nearest
    bone, and every vertex limited to `limit` influences and normalised.
    Answers (max influences, unweighted vertices)."""
    bpy.ops.object.select_all(action="DESELECT")
    mesh_obj.select_set(True)
    rig.select_set(True)
    bpy.context.view_layer.objects.active = rig
    bpy.ops.object.parent_set(type="ARMATURE_AUTO")
    groups = {group.name: group for group in mesh_obj.vertex_groups}
    for bone in rig.data.bones:
        if bone.name not in groups:
            groups[bone.name] = mesh_obj.vertex_groups.new(name=bone.name)
    for bone_name, indices in (rigid or {}).items():
        if not indices:
            continue
        for group in mesh_obj.vertex_groups:
            group.remove(indices)
        groups[bone_name].add(indices, 1.0, "REPLACE")
    # Anything the heat could not reach follows the nearest bone segment.
    deform = [bone for bone in rig.data.bones if bone.use_deform]
    names = {group.index: group.name for group in mesh_obj.vertex_groups}
    for vertex in mesh_obj.data.vertices:
        if any(g.weight > 0.0 and names.get(g.group) in rig.data.bones for g in vertex.groups):
            continue
        best, best_distance = None, 1e9
        for bone in deform:
            head, tail = bone.head_local, bone.tail_local
            span = tail - head
            t = max(0.0, min(1.0, (vertex.co - head).dot(span) / max(span.length_squared, 1e-12)))
            distance = (vertex.co - (head + span * t)).length
            if distance < best_distance:
                best, best_distance = bone, distance
        if best is not None:
            groups[best.name].add([vertex.index], 1.0, "REPLACE")
    set_active(mesh_obj)
    bpy.ops.object.vertex_group_limit_total(group_select_mode="ALL", limit=int(limit))
    bpy.ops.object.vertex_group_clean(group_select_mode="ALL", limit=0.001, keep_single=True)
    bpy.ops.object.vertex_group_normalize_all(group_select_mode="ALL", lock_active=False)
    most = 0
    unweighted = 0
    for vertex in mesh_obj.data.vertices:
        count = sum(1 for g in vertex.groups if g.weight > 0.0)
        most = max(most, count)
        if count == 0:
            unweighted += 1
    return most, unweighted


def curve(keys, t):
    """A smooth curve through `keys` [(time, value), ...] (sorted by time):
    Catmull-Rom between the keys, held flat before the first and after the
    last. A value may be a number or a tuple of numbers."""
    if t <= keys[0][0]:
        return keys[0][1]
    if t >= keys[-1][0]:
        return keys[-1][1]
    index = 0
    while keys[index + 1][0] < t:
        index += 1
    t0, v1 = keys[index]
    t1, v2 = keys[index + 1]
    v0 = keys[index - 1][1] if index > 0 else v1
    v3 = keys[index + 2][1] if index + 2 < len(keys) else v2
    local = (t - t0) / max(t1 - t0, 1e-9)
    if isinstance(v1, (tuple, list)):
        return tuple(_catmull(a, b, c, d, local) for a, b, c, d in zip(v0, v1, v2, v3))
    return _catmull(v0, v1, v2, v3, local)


def pulse(t, centre, width):
    """A smooth bump: 1 at `centre`, 0 beyond `width` either side (wrapping
    round a loop's [0, 1))."""
    distance = abs(((t - centre + 0.5) % 1.0) - 0.5)
    if distance >= width:
        return 0.0
    x = 1.0 - distance / width
    return x * x * (3.0 - 2.0 * x)


class Poser:
    """Poses a rig frame by frame in armature space: `follow` carries a bone
    with its parent (turned about a pivot, moved, scaled in its own axes),
    `leg` solves a two-bone limb onto a target with its foot set flat or
    curled, and `key` keys the frame through basis_from_pose."""

    def __init__(self, rig):
        self.rig = rig
        self.rest = rest_pose(rig)
        self.bones = rig.data.bones
        self.posed = {}

    def start(self):
        self.posed = {}

    def follow(self, name, rotation=None, pivot=None, offset=None, scale=None):
        bone = self.bones[name]
        if bone.parent is not None:
            matrix = self.posed[bone.parent.name] @ self.rest[bone.parent.name].inverted() @ self.rest[name]
        else:
            matrix = self.rest[name].copy()
        if offset is not None:
            matrix = Matrix.Translation(Vector(offset)) @ matrix
        if rotation is not None:
            centre = Vector(pivot) if pivot is not None else matrix.translation.copy()
            matrix = Matrix.Translation(centre) @ rotation.to_4x4() @ Matrix.Translation(-centre) @ matrix
        if scale is not None:
            matrix = matrix @ Matrix.Diagonal((scale[0], scale[1], scale[2], 1.0))
        self.posed[name] = matrix
        return matrix

    def leg(self, upper, lower, foot, target, pole, foot_rotation=None):
        start = self.follow(upper)
        root = start.translation.copy()
        first = self.bones[upper].length
        second = self.bones[lower].length
        joint = two_bone(root, Vector(target), first, second, pole)
        self.posed[upper] = aim(start, joint - root, root)
        middle = self.posed[upper] @ self.rest[upper].inverted() @ self.rest[lower]
        direction = (Vector(target) - joint)
        if direction.length < 1e-9:
            direction = Vector((0.0, 0.0, -1.0))
        direction.normalize()
        self.posed[lower] = aim(middle, direction, joint)
        end = joint + direction * second
        matrix = self.rest[foot].copy()
        if foot_rotation is not None:
            matrix = foot_rotation.to_4x4() @ matrix
        matrix.translation = end
        self.posed[foot] = matrix
        return end

    def key(self, keyer, frame):
        basis, _full = basis_from_pose(self.rig, self.posed)
        keyer.key(frame, basis)


def bake_clip(rig, clip_name, frames, pose_frame):
    """A new action `clip_name` on `rig`, every frame 0..frames keyed by
    `pose_frame(poser, t)` (t from 0 to 1), its range pinned, kept with a
    fake user. A loop's last frame is its first."""
    action = bpy.data.actions.new(clip_name)
    action.use_fake_user = True
    assign_action(rig, action)
    poser = Poser(rig)
    keyer = Keyer(rig)
    for frame in range(int(frames) + 1):
        poser.start()
        pose_frame(poser, frame / float(frames))
        poser.key(keyer, frame)
    set_action_frame_range(action, 0, frames)
    return action


def clear_pose(rig):
    """The rig in its bind pose with no clip playing (what the mesh check
    and the exporter's rest want)."""
    assign_action(rig, None)
    for pose_bone in rig.pose.bones:
        pose_bone.location = (0.0, 0.0, 0.0)
        pose_bone.rotation_quaternion = (1.0, 0.0, 0.0, 0.0)
        pose_bone.scale = (1.0, 1.0, 1.0)


# --- props: noise, cut stones, lathes, prisms --------------------------------
#
# The prop stages (rock, island, tree, bush, crystal, lantern) build on the
# same kit as the creature: parts fused into one smooth surface and painted by
# region. Three more kinds of part: a `Cut` (an ellipsoid sliced by planes
# with soft edges -- a stylised stone's chunky facets), a `Noisy` part (any
# part with a little fractal noise on its surface) and pieces built straight
# (a lathe's profile turned round, a crystal's prism).

_PERMUTATIONS = {}

# The sixteen directions of improved Perlin noise: two of the three axes, each
# forwards or back.
_DIRECTIONS = ((1, 1, 0), (-1, 1, 0), (1, -1, 0), (-1, -1, 0), (1, 0, 1), (-1, 0, 1), (1, 0, -1), (-1, 0, -1),
               (0, 1, 1), (0, -1, 1), (0, 1, -1), (0, -1, -1), (1, 1, 0), (0, -1, 1), (-1, 1, 0), (0, -1, -1))


def _permutation(seed):
    """(the seed's permutation of 0..255, twice over; the direction each of
    its places stands for, one column an axis)."""
    made = _PERMUTATIONS.get(seed)
    if made is None:
        order = np.random.RandomState(int(seed) & 0x7FFFFFFF).permutation(256)
        table = np.concatenate([order, order]).astype(np.int64)
        directions = np.array(_DIRECTIONS, dtype=float)[table & 15]
        made = _PERMUTATIONS[seed] = (table, tuple(directions[:, axis].copy() for axis in range(3)))
    return made


def noise3(points, seed=0):
    """Gradient noise (improved Perlin) at every row of `points` (N x 3),
    about -1..1, one lattice cell per unit. Deterministic for a seed."""
    return _noise_at(columns_of(points), seed)


def _noise_at(columns, seed):
    table, (toward_x, toward_y, toward_z) = _permutation(seed)
    cells, locals_, fades = [], [], []
    for column in columns:
        floor = np.floor(column)
        local = column - floor
        cells.append(floor.astype(np.int64) & 255)
        locals_.append((local, local - 1.0))
        fades.append(local * local * local * (local * (local * 6.0 - 15.0) + 10.0))
    x0, y0, z0 = cells
    u, v, w = fades

    def mix(low, high, amount):
        high -= low
        high *= amount
        high += low
        return high

    # The lattice cell's eight corners, two at a time along z.
    edges = []
    for dx in (0, 1):
        across = table[x0 + dx]
        across += y0
        for dy in (0, 1):
            along = table[across + dy]
            along += z0
            ends = []
            for dz in (0, 1):
                index = along + dz
                corner = toward_x[index]
                corner *= locals_[0][dx]
                part = toward_y[index]
                part *= locals_[1][dy]
                corner += part
                part = toward_z[index]
                part *= locals_[2][dz]
                corner += part
                ends.append(corner)
            edges.append(ends)
    (a0, a1), (b0, b1), (c0, c1), (d0, d1) = edges  # by x then y: 00, 01, 10, 11
    lower = mix(mix(a0, c0, u), mix(b0, d0, u), v)
    upper = mix(mix(a1, c1, u), mix(b1, d1, u), v)
    return mix(lower, upper, w)


def fbm(points, scale, octaves=3, seed=0):
    """Fractal noise: `octaves` of noise3, each twice as fine and half as
    strong, the first `scale` metres to a cell; about -1..1."""
    return _fbm_at(columns_of(points), scale, octaves, seed)


def _fbm_at(columns, scale, octaves, seed):
    total = np.zeros(len(columns[0]))
    weight = 1.0
    norm = 0.0
    frequency = 1.0 / max(float(scale), 1e-6)
    for octave in range(int(octaves)):
        total += weight * _noise_at([column * frequency for column in columns], seed + octave * 31)
        norm += weight
        weight *= 0.5
        frequency *= 2.0
    return total / max(norm, 1e-9)


_NOISE_AROUND = [None, None, {}]


def _fbm_around(columns, step, scale, octaves, seed):
    """fbm at `columns`, then at the six `moved_columns`. The parts of one
    form mostly wear one noise (an island's stack of rocks), so what the last
    points gave is kept until other points are asked about."""
    if _NOISE_AROUND[0] is not columns or _NOISE_AROUND[1] != step:
        _NOISE_AROUND[:] = [columns, step, {}]
    made = _NOISE_AROUND[2]
    key = (scale, octaves, seed)
    if key not in made:
        made[key] = [_fbm_at(some, *key) for some in (columns, *moved_columns(columns, step))]
    return made[key]


def _smooth_max(values, blend):
    high = values.max(axis=0)
    if blend <= 0.0:
        return high
    return high + blend * np.log(np.exp((values - high[None, :]) / blend).sum(axis=0))


class Cut:
    """A stone: an ellipsoid sliced by planes (each a unit `normal` and the
    distance `offset` from the centre to keep), the edges rounded `bevel`
    metres -- the chunky, soft-cornered facets a stylised rock is drawn
    with. Its mesh is the ellipsoid bisected by every plane and capped."""

    kind = "cut"

    def __init__(self, name, centre, radii, planes, bevel=0.02, rotate=(0.0, 0.0, 0.0), bone="", segments=32, rings=20):
        self.name = name
        self.base = Ellipsoid(name, centre, radii, rotate, segments=segments, rings=rings)
        self.centre = Vector(centre)
        self.planes = [(Vector(normal).normalized(), float(offset)) for normal, offset in planes]
        self.bevel = float(bevel)
        self.bone = bone

    def build(self, bm):
        piece = bmesh.new()
        self.base.build(piece)
        for normal, offset in self.planes:
            cut = bmesh.ops.bisect_plane(piece, geom=piece.verts[:] + piece.edges[:] + piece.faces[:],
                                         plane_co=self.centre + normal * offset, plane_no=normal, clear_outer=True)
            boundary = [edge for edge in piece.edges if edge.is_boundary]
            if boundary:
                bmesh.ops.holes_fill(piece, edges=boundary, sides=0)
        bmesh.ops.triangulate(piece, faces=piece.faces[:])
        mapping = {vert: bm.verts.new(vert.co) for vert in piece.verts}
        for face in piece.faces:
            try:
                bm.faces.new([mapping[vert] for vert in face.verts])
            except ValueError:
                pass
        piece.free()

    def sdf(self, points):
        return self.sdf_at(columns_of(points))

    def sdf_at(self, columns):
        rows = [self.base.sdf_at(columns)]
        x, y, z = (column - centre for column, centre in zip(columns, self.centre))
        for normal, offset in self.planes:
            row = x * normal.x
            row += y * normal.y
            row += z * normal.z
            row -= offset
            rows.append(row)
        return _smooth_max(np.stack(rows, axis=0), self.bevel * 0.5)

    def param(self, points):
        return self.base.param(points)


def stone_planes(radii, count, seed, depth=(0.72, 0.9), floor=None, up_bias=0.35):
    """`count` random cutting planes for a Cut of these radii: normals spread
    round the stone (leaning up by `up_bias`), each cutting to between
    depth[0] and depth[1] of the ellipsoid's reach along it; a flat `floor`
    (a distance below the centre) when given."""
    rng = np.random.RandomState(int(seed) & 0x7FFFFFFF)
    planes = []
    golden = math.pi * (3.0 - math.sqrt(5.0))
    for index in range(int(count)):
        height = 1.0 - (index + 0.5) / float(count) * 1.6
        height = max(min(height + up_bias * 0.3, 0.95), -0.6)
        around = golden * index + rng.uniform(-0.5, 0.5)
        flat = math.sqrt(max(1.0 - height * height, 0.0))
        normal = Vector((math.cos(around) * flat, math.sin(around) * flat, height)).normalized()
        reach = math.sqrt((radii[0] * normal.x) ** 2 + (radii[1] * normal.y) ** 2 + (radii[2] * normal.z) ** 2)
        planes.append((tuple(normal), reach * rng.uniform(depth[0], depth[1])))
    if floor is not None:
        planes.append(((0.0, 0.0, -1.0), float(floor)))
    return planes


class Noisy:
    """Any part with fractal noise `amplitude` metres on its surface, `scale`
    metres to a cell (its mesh is the part's own: the projection carries the
    vertices out onto the noise)."""

    def __init__(self, part, amplitude, scale, octaves=3, seed=0):
        self.part = part
        self.name = part.name
        self.kind = part.kind
        self.bone = getattr(part, "bone", "")
        self.hard = getattr(part, "hard", False)
        self.amplitude = float(amplitude)
        self.scale = float(scale)
        self.octaves = int(octaves)
        self.seed = int(seed)

    def build(self, bm):
        self.part.build(bm)

    def sdf(self, points):
        return self.part.sdf(points) - self.amplitude * fbm(points, self.scale, self.octaves, self.seed)

    def look_around(self, columns, step):
        here, moved = look_around(self.part, columns, step)
        noise = [self.amplitude * bump for bump in _fbm_around(columns, step, self.scale, self.octaves, self.seed)]
        return here - noise[0], lambda beyond: [row - bump for row, bump in zip(moved(beyond + self.amplitude * 2.0), noise[1:])]

    def param(self, points):
        return self.part.param(points)


class Lathe:
    """A closed piece turned round the Z axis from a profile [(radius, z),
    ...] bottom to top (each end on the axis or capped), `sides` round, its
    radius at each angle times 1 + `ribs[1]` * cos(ribs[0] * angle) -- a paper
    lantern's ribs, a pot's flutes."""

    kind = "lathe"

    def __init__(self, name, profile, centre=(0.0, 0.0, 0.0), sides=24, ribs=(0, 0.0), bone=""):
        self.name = name
        self.profile = [(float(radius), float(height)) for radius, height in profile]
        self.centre = Vector(centre)
        self.sides = int(sides)
        self.ribs = (int(ribs[0]), float(ribs[1]))
        self.bone = bone

    def build(self, bm):
        rings = []
        profile = self.profile
        # An end ON the axis is the cap's apex, never a ring of one point.
        if profile[0][0] < 1e-6:
            profile = profile[1:]
        if profile[-1][0] < 1e-6:
            profile = profile[:-1]
        for radius, height in profile:
            ring = []
            for side in range(self.sides):
                angle = 2.0 * math.pi * side / self.sides
                scale = 1.0 + self.ribs[1] * math.cos(self.ribs[0] * angle)
                ring.append(bm.verts.new(self.centre + Vector((math.cos(angle) * radius * scale, math.sin(angle) * radius * scale, height))))
            rings.append(ring)
        for lower, upper in zip(rings, rings[1:]):
            for side in range(self.sides):
                after = (side + 1) % self.sides
                bm.faces.new((lower[side], lower[after], upper[after], upper[side]))
        bottom = bm.verts.new(self.centre + Vector((0.0, 0.0, self.profile[0][1])))
        top = bm.verts.new(self.centre + Vector((0.0, 0.0, self.profile[-1][1])))
        for side in range(self.sides):
            after = (side + 1) % self.sides
            bm.faces.new((bottom, rings[0][after], rings[0][side]))
            bm.faces.new((top, rings[-1][side], rings[-1][after]))


class Prism:
    """A crystal: a `sides`-sided prism from `base` along `axis`, `length`
    long and `radius` round, ending in a point `tip` long -- flat-faced on
    purpose (a gem's facets ARE its look)."""

    kind = "prism"

    def __init__(self, name, base, axis, length, radius, tip, sides=6, twist=0.0, bone=""):
        self.name = name
        self.base = Vector(base)
        self.axis = Vector(axis).normalized()
        self.length = float(length)
        self.radius = float(radius)
        self.tip = float(tip)
        self.sides = int(sides)
        self.twist = float(twist)
        self.bone = bone

    def build(self, bm):
        side_axis = self.axis.orthogonal().normalized()
        other = self.axis.cross(side_axis).normalized()

        def ring(centre, radius):
            out = []
            for side in range(self.sides):
                angle = 2.0 * math.pi * side / self.sides + self.twist
                out.append(bm.verts.new(centre + side_axis * (math.cos(angle) * radius) + other * (math.sin(angle) * radius)))
            return out
        bottom = ring(self.base - self.axis * self.radius * 0.4, self.radius * 0.8)
        lower = ring(self.base, self.radius)
        upper = ring(self.base + self.axis * self.length, self.radius)
        point = bm.verts.new(self.base + self.axis * (self.length + self.tip))
        foot = bm.verts.new(self.base - self.axis * self.radius * 0.6)
        for first, second in ((bottom, lower), (lower, upper)):
            for side in range(self.sides):
                after = (side + 1) % self.sides
                bm.faces.new((first[side], first[after], second[after], second[side]))
        for side in range(self.sides):
            after = (side + 1) % self.sides
            bm.faces.new((upper[side], upper[after], point))
            bm.faces.new((bottom[after], bottom[side], foot))


def static_prop(obj, symmetric=False):
    """Mark `obj` a prop with no rig (the rig and animation checks answer it
    so) and, unless `symmetric`, not mirrored (the mesh check skips its
    left-right test)."""
    obj["zigame_static"] = True
    obj["zigame_symmetric"] = bool(symmetric)


def flat_pieces(target, pieces, materials, smooth=False):
    """join_pieces, shaded flat unless `smooth` (a crystal's facets)."""
    indices = join_pieces(target, pieces, materials)
    if not smooth:
        chosen = set(index for group in indices for index in group)
        for polygon in target.data.polygons:
            if polygon.vertices[0] in chosen:
                polygon.use_smooth = False
    return indices


def srgb(value):
    """'#rrggbb' or [r, g, b] in sRGB -> linear [r, g, b] (what Blender keeps)."""
    if isinstance(value, str):
        text = value.lstrip("#")
        value = [int(text[index:index + 2], 16) / 255.0 for index in (0, 2, 4)]
    out = []
    for channel in list(value)[:3]:
        channel = float(channel)
        out.append(channel / 12.92 if channel <= 0.04045 else ((channel + 0.055) / 1.055) ** 2.4)
    return out


def palette_of(defaults, given):
    """A palette: the stage's `defaults` with the caller's colours over them,
    every one in linear RGB (a spec dict keeps its other keys)."""
    table = dict(defaults)
    table.update(given or {})
    out = {}
    for key, value in table.items():
        if isinstance(value, dict):
            spec = dict(value)
            spec["color"] = srgb(spec["color"])
            if spec.get("emission") is not None:
                spec["emission"] = srgb(spec["emission"])
            out[key] = spec
        else:
            out[key] = srgb(value)
    return out


def prop_result(obj, folder, extra, rig=None, budget=0, view="three_quarter"):
    """What a prop stage answers: its size, triangles against the budget,
    smoothness, the silhouette from a view, the materials -- plus `extra`.
    `folder` is accepted for older callers and ignored."""
    low, high = world_bounds(obj)
    shape = silhouette([obj], None, view)
    answer = {
        "ok": True,
        "object": obj.name,
        "triangles": triangles_of(obj),
        "budget": int(budget),
        "vertices": len(obj.data.vertices),
        "parts": int(obj.get("zigame_parts", 1)),
        "size": [round(high.x - low.x, 4), round(high.y - low.y, 4), round(high.z - low.z, 4)],
        "materials": [slot.material.name for slot in obj.material_slots if slot.material],
        "smoothness": smoothness(obj),
        "silhouette": shape,
        "static": bool(obj.get("zigame_static", False)),
    }
    if rig is not None:
        answer["armature"] = rig.name
        answer["bones"] = len(rig.data.bones)
    answer.update(extra)
    return answer
