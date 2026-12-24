# art_check_rig: is this rig ready to export? Bones, influences per vertex
# (the engine skins 4), weights normalised -- and a sweep that bends EVERY
# deforming bone on its own three axes, both ways, and measures each pose as
# the engine will skin it (linear blend skinning, the 4 largest weights
# normalised): triangles turned over or collapsed, the joint's volume, and
# weight leaks. Nothing here knows a bone's name, so a fox, a swarmling, a
# humanoid and a 300-joint character are swept alike. The worst poses are
# rendered, as measured, on one contact sheet. (After CharLab's
# harness/deform.py; docs/ASSETS.md -> "The stage checks".)
#
# params: {"object": "", "render_poses": true, "influence_limit": 4,
#          "angle": 30, "fold_share": [0.01, 0.05], "collapse_ratio": 0.2,
#          "collapse_share": [0.01, 0.05], "volume_tolerance": [0.15, 0.3],
#          "leak_move": 0.0012, "leak_reach": 3.0, "leak_share": [0.002, 0.02],
#          "worst": 6, "tile": 256}
#
# A joint is the bent bone's head; its radius is the median distance from
# there to the vertices the bend moves about half way, and its zone is the
# skin within 1.5 radii (CharLab's zones). Each bound is a pair: past the
# first is an info finding (worth a look), past the second a warn (to fix);
# a single number is the warn bound alone. The defaults are CharLab's grades
# (harness/grades.py), with the skin counted by area, so a sliver weighs what
# it shows.
# - turned over: a triangle whose posed normal points away from its rest
#   normal carried by its share of the bend (the skin folds through itself);
#   `fold_share` bounds their share of the zone's area;
# - collapsed: a triangle not turned over whose area fell under
#   `collapse_ratio` of its rest area (a pinch, a candy wrapper);
#   `collapse_share` bounds their share of the zone's area;
# - volume: the zone's cone volume about the joint, posed over rest (only
#   where the zone wraps the joint: half the sphere round it or more);
#   `volume_tolerance` bounds how far it moves off 1;
# - weight leak: a vertex owned by a bone the bend does not move that still
#   moves more than `leak_move` (a fraction of the model's largest side, 2 mm
#   on a 1.7 m figure) and lies farther than `leak_reach` joint radii from
#   the joint in a straight line, or from the skin the bone carries along
#   the surface (a hand's weight on the thigh); `leak_share` bounds their
#   share of the whole skin's area.
import heapq
import math
import os
import time

import bpy
import numpy as np
from mathutils import Vector
from mathutils.bvhtree import BVHTree

lib = zigame.lib
params = zigame.params
limit = int(params.get("influence_limit", 4))
render_poses = bool(params.get("render_poses", True))
angle_degrees = float(params.get("angle", 30.0))


def bounds(name, note, warn):
    """A param's (info, warn) pair; a single number is the warn bound."""
    value = params.get(name, [note, warn])
    if isinstance(value, (int, float)):
        return (math.inf, float(value))
    if not isinstance(value, (list, tuple)) or len(value) != 2:
        raise lib.Refused("%s is a number or a pair [info, warn], not %r" % (name, value))
    return (float(value[0]), float(value[1]))


fold_share = bounds("fold_share", 0.01, 0.05)
collapse_ratio = float(params.get("collapse_ratio", 0.2))
collapse_share = bounds("collapse_share", 0.01, 0.05)
volume_tolerance = bounds("volume_tolerance", 0.15, 0.3)
leak_move = float(params.get("leak_move", 0.0012))
leak_share = bounds("leak_share", 0.002, 0.02)
leak_reach = float(params.get("leak_reach", 3.0))
worst_count = max(int(params.get("worst", 6)), 0)
tile = max(int(params.get("tile", 256)), 64)

lib.ensure_object_mode()
# A prop made without a rig on purpose answers green (nothing to check).
lib.answer_static_prop(zigame, "rig", params.get("object", ""))
armature = lib.find_armature(params.get("object", ""))
meshes = [obj for obj in lib.objects_of("MESH")
          if any(m.type == "ARMATURE" and m.object == armature for m in obj.modifiers) or obj.parent == armature]
if not meshes:
    raise lib.Refused("no mesh is skinned to %s" % armature.name)
mesh_obj = max(meshes, key=lambda obj: len(obj.data.vertices))
mesh = mesh_obj.data

bones = armature.data.bones
deform = [bone for bone in bones if bone.use_deform]
deform_index = {bone.name: index for index, bone in enumerate(deform)}
group_bone = {group.index: deform_index.get(group.name) for group in mesh_obj.vertex_groups}

# The weights as the engine reads them: per vertex the `limit` largest deform
# weights, normalised (the exporter does the same).
count = len(mesh.vertices)
weights = np.zeros((count, limit))
joints = np.full((count, limit), -1, dtype=np.int64)
max_influences = 0
unweighted = 0
unnormalized = 0
for vertex in mesh.vertices:
    pairs = [(g.weight, group_bone[g.group]) for g in vertex.groups
             if g.weight > 0.0 and group_bone.get(g.group) is not None]
    max_influences = max(max_influences, len(pairs))
    if not pairs:
        unweighted += 1
        continue
    if abs(sum(weight for weight, _ in pairs) - 1.0) > 1e-3:
        unnormalized += 1
    pairs.sort(reverse=True)
    kept = pairs[:limit]
    kept_total = sum(weight for weight, _ in kept)
    for slot, (weight, bone_index) in enumerate(kept):
        weights[vertex.index, slot] = weight / kept_total
        joints[vertex.index, slot] = bone_index

findings = []
if max_influences > limit:
    findings.append({"severity": "err", "message": "a vertex has %d influences; the engine skins %d (limit total to %d)" % (max_influences, limit, limit)})
if unweighted > 0:
    findings.append({"severity": "err", "message": "%d vertices follow no bone" % unweighted})
if unnormalized > 0:
    findings.append({"severity": "warn", "message": "%d vertices' weights do not sum to 1 (normalise them)" % unnormalized})
if not deform:
    findings.append({"severity": "err", "message": "the armature has no deform bones"})


# --- the sweep ----------------------------------------------------------------

def rotation(axis, theta):
    """The 3x3 rotation by `theta` about the unit `axis` (Rodrigues)."""
    x, y, z = axis
    c, s = math.cos(theta), math.sin(theta)
    t = 1.0 - c
    return np.array([[t * x * x + c, t * x * y - s * z, t * x * z + s * y],
                     [t * x * y + s * z, t * y * y + c, t * y * z - s * x],
                     [t * x * z - s * y, t * y * z + s * x, t * z * z + c]])


def rotate_vectors(vectors, axis, angles):
    """Each row of `vectors` turned by its own angle about one axis."""
    cos = np.cos(angles)[:, None]
    sin = np.sin(angles)[:, None]
    along = (vectors @ axis)[:, None] * axis[None, :]
    return vectors * cos + np.cross(axis[None, :], vectors) * sin + along * (1.0 - cos)


def cone_volume(points, tris, apex):
    a = points[tris[:, 0]] - apex
    b = points[tris[:, 1]] - apex
    c = points[tris[:, 2]] - apex
    return float((a * np.cross(b, c)).sum() / 6.0)


def solid_angle(points, tris, apex):
    """How much of the sphere round `apex` the triangles cover, signed by
    their facing (4 pi: all of it; Van Oosterom and Strackee)."""
    a = points[tris[:, 0]] - apex
    b = points[tris[:, 1]] - apex
    c = points[tris[:, 2]] - apex
    la, lb, lc = (np.linalg.norm(v, axis=1) for v in (a, b, c))
    top = (a * np.cross(b, c)).sum(axis=1)
    bottom = la * lb * lc + (a * b).sum(axis=1) * lc + (a * c).sum(axis=1) * lb + (b * c).sum(axis=1) * la
    return float((2.0 * np.arctan2(top, bottom)).sum())


started = time.time()
matrix = np.array(mesh_obj.matrix_world)
rest = np.empty(count * 3)
mesh.vertices.foreach_get("co", rest)
rest = rest.reshape(count, 3) @ matrix[:3, :3].T + matrix[:3, 3]
mesh.calc_loop_triangles()
triangles = np.empty(len(mesh.loop_triangles) * 3, dtype=np.int32)
mesh.loop_triangles.foreach_get("vertices", triangles)
triangles = triangles.reshape(-1, 3).astype(np.int64)
edge_pairs = np.empty(len(mesh.edges) * 2, dtype=np.int32)
mesh.edges.foreach_get("vertices", edge_pairs)
edge_pairs = edge_pairs.reshape(-1, 2)

rest_cross = np.cross(rest[triangles[:, 1]] - rest[triangles[:, 0]], rest[triangles[:, 2]] - rest[triangles[:, 0]])
rest_area = np.linalg.norm(rest_cross, axis=1)
rest_normal = rest_cross / np.maximum(rest_area, 1e-20)[:, None]
size = float((rest.max(axis=0) - rest.min(axis=0)).max()) if count else 1.0
vertex_area = np.zeros(count)
for corner in range(3):
    np.add.at(vertex_area, triangles[:, corner], rest_area / 6.0)
skin_area = float(vertex_area.sum()) or 1.0
move_threshold = leak_move * size
dominant = joints[:, 0]
world3 = np.array(armature.matrix_world.to_3x3())
world4 = np.array(armature.matrix_world)
theta = math.radians(angle_degrees)

adjacency = []


def neighbours():
    """The mesh's edges as an adjacency list with lengths (built once)."""
    if not adjacency:
        adjacency.extend([] for _ in range(count))
        lengths = np.linalg.norm(rest[edge_pairs[:, 0]] - rest[edge_pairs[:, 1]], axis=1)
        for (a, b), length in zip(edge_pairs.tolist(), lengths.tolist()):
            adjacency[a].append((b, length))
            adjacency[b].append((a, length))
    return adjacency


def far_along_surface(seeds, cutoff, targets):
    """Of `targets`, those farther than `cutoff` along the surface from the
    seeds (starting distance, vertex): a Dijkstra that stops at the cutoff."""
    graph = neighbours()
    remaining = set(targets)
    reached = set()
    heap = list(seeds)
    heapq.heapify(heap)
    while heap and remaining:
        distance, vertex = heapq.heappop(heap)
        if vertex in reached:
            continue
        reached.add(vertex)
        remaining.discard(vertex)
        for other, length in graph[vertex]:
            further = distance + length
            if further <= cutoff and other not in reached:
                heapq.heappush(heap, (further, other))
    return remaining


def bone_frame(bone):
    """The bone's axes in world space (columns X, Y along the bone, Z)."""
    frame = world3 @ np.array(bone.matrix_local.to_3x3())
    return frame / np.maximum(np.linalg.norm(frame, axis=0), 1e-20)[None, :]


def joint(bone):
    """What every bend of `bone` shares: the share of each vertex that turns
    with it (its weights on the bone and the deform bones under it), the
    joint, its radius and zone."""
    moving = np.zeros(len(deform) + 1, dtype=bool)
    moving[deform_index[bone.name]] = True
    for child in bone.children_recursive:
        if child.use_deform:
            moving[deform_index[child.name]] = True
    share = (weights * moving[joints]).sum(axis=1)
    affected = share > 1e-6
    if not affected.any():
        return None
    head = world4[:3, :3] @ np.array(bone.head_local) + world4[:3, 3]
    distance = np.linalg.norm(rest - head, axis=1)
    ring = (share > 0.3) & (share < 0.7)
    if ring.sum() >= 3:
        radius = float(np.median(distance[ring]))
    else:
        nearest = min(8, count - 1)
        radius = float(np.partition(distance, nearest)[nearest])
    radius = max(radius, 1e-4)
    inside = distance < 1.5 * radius
    zone = triangles[inside[triangles].all(axis=1)]
    touching = inside[triangles].any(axis=1)
    # What can turn over or collapse: the zone's triangles the bend moves
    # (skin farther off that moves is a leak, told as one).
    tri_index = np.nonzero(touching & affected[triangles].any(axis=1) & (rest_area > 1e-12))[0]
    wraps = len(zone) >= 10 and solid_angle(rest, zone, head) >= 2.0 * math.pi
    # Along the surface, distance is counted from the skin the bone carries
    # (half its turn or more), so a shoulder next to a neck is near it and a
    # thigh beside a hanging hand is not.
    seed_mask = share >= 0.5
    if not seed_mask.any():
        seed_mask = share >= share.max() - 1e-6
    return {
        "share": share,
        "moved": np.nonzero(affected)[0],
        "head": head,
        "frame": bone_frame(bone),
        "distance": distance,
        "radius": radius,
        "zone": zone,
        "zone_area": float(rest_area[touching].sum()) or 1.0,
        "volume_rest": cone_volume(rest, zone, head) if wraps else 0.0,
        "tri_index": tri_index,
        "tri_share": share[triangles[tri_index]].mean(axis=1),
        "static": ~moving[dominant] & affected,
        "seeds": [(0.0, int(v)) for v in np.nonzero(seed_mask)[0]],
    }


def bend(ctx, axis_name, sign):
    """One pose: the bone bent by the angle on one of its axes. Answers the
    posed points (world space) and what turned over, collapsed and leaked."""
    axis = ctx["frame"][:, "XYZ".index(axis_name)]
    turn = rotation(axis, sign * theta) - np.eye(3)
    moved = ctx["moved"]
    posed = rest.copy()
    posed[moved] += ctx["share"][moved, None] * ((rest[moved] - ctx["head"]) @ turn.T)
    tri_index = ctx["tri_index"]
    tris = triangles[tri_index]
    cross = np.cross(posed[tris[:, 1]] - posed[tris[:, 0]], posed[tris[:, 2]] - posed[tris[:, 0]])
    area = np.linalg.norm(cross, axis=1)
    expected = rotate_vectors(rest_normal[tri_index], axis, sign * theta * ctx["tri_share"])
    turned = (cross * expected).sum(axis=1) < 0.0
    collapsed = ~turned & (area < collapse_ratio * rest_area[tri_index])
    displacement = np.linalg.norm(posed - rest, axis=1)
    candidates = ctx["static"] & (displacement > move_threshold)
    reach = leak_reach * ctx["radius"]
    leaked = candidates & (ctx["distance"] > reach)
    close = np.nonzero(candidates & ~leaked)[0]
    if len(close):
        far = far_along_surface(ctx["seeds"], reach, close.tolist())
        if far:
            leaked[list(far)] = True
    least = float((area / rest_area[tri_index]).min()) if len(tri_index) else 1.0
    return posed, tri_index[turned], tri_index[collapsed], np.nonzero(leaked)[0], displacement, least


poses = []
quiet = []
contexts = {}
for bone in deform:
    ctx = joint(bone)
    if ctx is None:
        quiet.append(bone.name)
        continue
    contexts[bone.name] = ctx
    for axis_name in ("X", "Z", "Y"):
        for sign in (1.0, -1.0):
            posed, turned, collapsed, leaked, displacement, least = bend(ctx, axis_name, sign)
            ratio = None
            if ctx["volume_rest"] > 1e-12:
                ratio = cone_volume(posed, ctx["zone"], ctx["head"]) / ctx["volume_rest"]
            poses.append({
                "bone": bone.name,
                "axis": ("+" if sign > 0 else "-") + axis_name,
                "turned_over": len(turned),
                "turned_share": round(float(rest_area[turned].sum()) / ctx["zone_area"], 4),
                "collapsed": len(collapsed),
                "collapsed_share": round(float(rest_area[collapsed].sum()) / ctx["zone_area"], 4),
                "volume_ratio": round(ratio, 4) if ratio is not None else None,
                "leaks": len(leaked),
                "leak_share": round(float(vertex_area[leaked].sum()) / skin_area, 5),
                "leak_max": round(float(displacement[leaked].max()), 4) if len(leaked) else 0.0,
                "least_area_ratio": round(least, 4),
                "joint_radius": round(ctx["radius"], 4),
            })
sweep_seconds = time.time() - started


# Each kind of trouble: its pose's number, its bounds. `tier` 1 is past the
# info bound, 2 past the warn bound.
def fold_value(pose):
    return pose["turned_share"]


def collapse_value(pose):
    return pose["collapsed_share"]


def volume_value(pose):
    ratio = pose["volume_ratio"]
    return abs(1.0 - ratio) if ratio is not None else 0.0


def leak_value(pose):
    return pose["leak_share"]


KINDS = [(fold_value, fold_share), (collapse_value, collapse_share), (volume_value, volume_tolerance), (leak_value, leak_share)]


def past(pose, value, pair, tier):
    return value(pose) > pair[tier - 1]


def problem(pose, tier=2):
    return any(past(pose, value, pair, tier) for value, pair in KINDS)


def badness(pose):
    """Problems first, then how hard the pose is on the skin."""
    ratio = pose["volume_ratio"]
    return ((1000.0 if problem(pose) else 0.0) + (100.0 if problem(pose, 1) else 0.0) + pose["turned_share"] * 100.0 + pose["collapsed_share"] * 20.0
            + min(pose["leaks"], 100) * 0.5 + (abs(1.0 - ratio) * 10.0 if ratio is not None else 0.0)
            + (1.0 - pose["least_area_ratio"]))


def by_bone(selected):
    """The worst pose of each bone among `selected`, worst first."""
    best = {}
    for pose in selected:
        known = best.get(pose["bone"])
        if known is None or badness(pose) > badness(known):
            best[pose["bone"]] = pose
    return sorted(best.values(), key=badness, reverse=True)


def listing(rows, describe, most=5):
    words = ", ".join(describe(row) for row in rows[:most])
    if len(rows) > most:
        words += " and %d more" % (len(rows) - most)
    return words


severity = {1: "info", 2: "warn"}
for tier in (2, 1):
    def only(value, pair):
        return [pose for pose in poses if past(pose, value, pair, tier) and (tier == 2 or not past(pose, value, pair, 2))]

    fold_rows = by_bone(only(fold_value, fold_share))
    collapse_rows = by_bone(only(collapse_value, collapse_share))
    volume_rows = by_bone(only(volume_value, volume_tolerance))
    leak_rows = by_bone(only(leak_value, leak_share))
    if fold_rows:
        findings.append({"severity": severity[tier], "message": "bent %g deg, the skin folds through itself (turned over, share of the joint's skin over %g): %s" % (
            angle_degrees, fold_share[tier - 1], listing(fold_rows, lambda row: "%s %s (%d triangles, %.1f %%)" % (
                row["bone"], row["axis"], row["turned_over"], row["turned_share"] * 100.0)))})
    if collapse_rows:
        findings.append({"severity": severity[tier], "message": "bent %g deg, triangles collapse under %g of their area (share of the joint's skin over %g): %s" % (
            angle_degrees, collapse_ratio, collapse_share[tier - 1], listing(collapse_rows, lambda row: "%s %s (%d triangles, %.1f %%)" % (
                row["bone"], row["axis"], row["collapsed"], row["collapsed_share"] * 100.0)))})
    if volume_rows:
        findings.append({"severity": severity[tier], "message": "bent %g deg, the joint's volume moves more than %g off its rest: %s" % (
            angle_degrees, volume_tolerance[tier - 1], listing(volume_rows, lambda row: "%s %s (%.2f)" % (row["bone"], row["axis"], row["volume_ratio"])))})
    if leak_rows:
        findings.append({"severity": severity[tier], "message": "weights leak: skin %g joint radii or more from a bone moves with it (over %g %% of the skin): %s" % (
            leak_reach, leak_share[tier - 1] * 100.0, listing(leak_rows, lambda row: "%s %s (%d vertices, %.2f %%, up to %.3f m)" % (
                row["bone"], row["axis"], row["leaks"], row["leak_share"] * 100.0, row["leak_max"])))})

ranked = sorted(poses, key=badness, reverse=True)
# The sheet's poses: the worst bones, each by its worst pose.
worst = by_bone(poses)[:worst_count]
flagged = [pose for pose in ranked if problem(pose)]
ratios = [pose["volume_ratio"] for pose in poses if pose["volume_ratio"] is not None]


# --- the contact sheet ----------------------------------------------------------

def save_sheet(paths, path, columns):
    """The tiles on one PNG, read left to right and top to bottom. Blender's
    image pixels run bottom row first, so the top row of tiles goes at the
    END of the buffer."""
    images = [bpy.data.images.load(tile_path, check_existing=False) for tile_path in paths]
    width, height = images[0].size
    rows = (len(images) + columns - 1) // columns
    sheet = np.full((rows * height, columns * width, 4), 0.1, dtype=np.float32)
    sheet[:, :, 3] = 1.0
    for number, image in enumerate(images):
        pixels = np.empty(width * height * 4, dtype=np.float32)
        image.pixels.foreach_get(pixels)
        row, column = divmod(number, columns)
        bottom = (rows - 1 - row) * height
        sheet[bottom:bottom + height, column * width:(column + 1) * width] = pixels.reshape(height, width, 4)
        bpy.data.images.remove(image)
    out = bpy.data.images.new("zigame_sweep_sheet", columns * width, rows * height, alpha=False)
    out.pixels.foreach_set(sheet.ravel())
    out.filepath_raw = path
    out.file_format = "PNG"
    out.save()
    bpy.data.images.remove(out)


def best_view(ctx, axis_name, posed, focus, wrong):
    """`lib.frame_camera`'s azimuth and elevation: along the bend's axis
    (its profile) or across the bone, whichever side sees most of the
    `wrong` vertices (what folded, collapsed or leaked), spread across the
    picture rather than end on, then of the `focus` vertices, unhidden by the
    rest of the posed mesh."""
    frame = ctx["frame"]
    candidates = []
    if axis_name != "Y":
        profile = frame[:, "XYZ".index(axis_name)]
        candidates += [(profile, 0.15), (-profile, 0.15)]
    for column in (0, 2):
        candidates += [(frame[:, column], 0.0), (-frame[:, column], 0.0)]
    candidates += [(np.array([0.0, -1.0, 0.0]), 0.05), (np.array([1.0, 0.0, 0.0]), 0.0), (np.array([-1.0, 0.0, 0.0]), 0.0),
                   (np.array([0.0, -0.05, 1.0]), 0.0)]
    tree = BVHTree.FromPolygons([Vector(p) for p in posed.tolist()], triangles.tolist())
    def thin(indices):
        return indices if len(indices) <= 160 else indices[np.linspace(0, len(indices) - 1, 160).astype(np.int64)]

    samples = [(thin(focus), 1.0)]
    if len(wrong):
        samples.append((thin(wrong), 2.0))
    centre = posed[focus].mean(axis=0)
    reach = float(np.linalg.norm(posed[focus] - centre, axis=1).max()) * 3.0 + ctx["radius"] * 4.0
    spread = posed[wrong] - posed[wrong].mean(axis=0) if len(wrong) >= 3 else None
    best, best_score = np.array([0.0, -1.0, 0.0]), -1.0
    for vector, bonus in candidates:
        vector = vector / max(float(np.linalg.norm(vector)), 1e-20)
        if abs(vector[2]) > 0.9995:
            continue
        eye = centre + vector * reach
        score = bonus
        for sample, weight in samples:
            seen = 0
            for index in sample.tolist():
                ray = posed[index] - eye
                length = float(np.linalg.norm(ray))
                hit = tree.ray_cast(Vector(eye.tolist()), Vector((ray / max(length, 1e-20)).tolist()), length)
                if hit[0] is None or hit[3] >= length - max(ctx["radius"] * 0.05, 1e-4):
                    seen += 1
            score += weight * seen / max(len(sample), 1)
        if spread is not None:
            total = float((spread * spread).sum())
            if total > 1e-20:
                score += 1.5 * (1.0 - float(((spread @ vector) ** 2).sum()) / total)
        if score > best_score:
            best, best_score = vector, score
    azimuth = math.degrees(math.atan2(best[0], -best[1]))
    elevation = math.degrees(math.asin(max(-1.0, min(1.0, float(best[2])))))
    return azimuth, elevation


renders = []
if render_poses and zigame.out and worst:
    # The pose drawn is the pose measured: the mesh's points as the engine
    # skins them, in a copy of the mesh -- not Blender's own armature (whose
    # constraints or volume-preserving skinning are not the engine's).
    scene = bpy.context.scene
    lib.setup_workbench(tile, tile)
    scene.display.shading.color_type = "VERTEX"
    for name in dir(scene.render):
        if name.startswith("use_stamp_"):
            try:
                setattr(scene.render, name, False)
            except (AttributeError, TypeError):
                pass
    scene.render.use_stamp = True
    scene.render.use_stamp_note = True
    scene.render.stamp_font_size = max(10, tile // 24)
    camera = lib.ensure_camera()
    hidden = [obj for obj in lib.objects_of("MESH") if not obj.hide_render]
    for obj in hidden:
        obj.hide_render = True
    copy = mesh.copy()
    shown = bpy.data.objects.new("zigame_sweep_pose", copy)
    scene.collection.objects.link(shown)
    paint = copy.color_attributes.new("zigame_sweep", "FLOAT_COLOR", "POINT")
    copy.color_attributes.active_color = paint
    try:
        copy.color_attributes.render_color_index = list(copy.color_attributes).index(paint)
    except (AttributeError, ValueError):
        pass
    tiles = []
    for number, pose in enumerate(worst, 1):
        ctx = contexts[pose["bone"]]
        sign = 1.0 if pose["axis"][0] == "+" else -1.0
        posed, turned, collapsed, leaked, _, _ = bend(ctx, pose["axis"][1], sign)
        copy.vertices.foreach_set("co", posed.ravel())
        copy.update()
        colours = np.empty((count, 4), dtype=np.float32)
        colours[:] = (0.72, 0.72, 0.72, 1.0)
        colours[:, 2] += 0.28 * ctx["share"]
        colours[:, 0] -= 0.3 * ctx["share"]
        problems = np.unique(triangles[np.concatenate([turned, collapsed])].ravel())
        if len(problems):
            colours[problems] = (1.0, 0.55, 0.0, 1.0)
        if len(leaked):
            colours[leaked] = (0.95, 0.05, 0.05, 1.0)
        paint.data.foreach_set("color", colours.ravel())
        # Frame the joint and whatever went wrong.
        focus_mask = ctx["distance"] < 2.0 * ctx["radius"]
        focus_mask[problems] = True
        focus_mask[leaked] = True
        focus = np.nonzero(focus_mask)[0]
        if not len(focus):
            focus = ctx["moved"]
        azimuth, elevation = best_view(ctx, pose["axis"][1], posed, focus, np.concatenate([problems, leaked]).astype(np.int64))
        low = Vector(posed[focus].min(axis=0).tolist())
        high = Vector(posed[focus].max(axis=0).tolist())
        lib.frame_camera(camera, low, high, azimuth, elevation, margin=1.25)
        volume = "%.2f" % pose["volume_ratio"] if pose["volume_ratio"] is not None else "-"
        scene.render.stamp_note_text = "%d. %s %s %g deg: %d turned, %d collapsed, %d leaks, volume %s" % (
            number, pose["bone"], pose["axis"], angle_degrees, pose["turned_over"], pose["collapsed"], pose["leaks"], volume)
        path = os.path.join(zigame.out, "worst_%d.png" % number)
        lib.render_to(path)
        tiles.append(path)
    bpy.data.objects.remove(shown, do_unlink=True)
    bpy.data.meshes.remove(copy)
    for obj in hidden:
        obj.hide_render = False
    scene.render.use_stamp = False
    sheet = os.path.join(zigame.out, "worst_poses.png")
    save_sheet(tiles, sheet, min(3, len(tiles)))
    renders = ["worst_poses.png"] + [os.path.basename(path) for path in tiles]

ok = not any(finding["severity"] == "err" for finding in findings)
zigame.result({
    "ok": ok,
    "armature": armature.name,
    "mesh": mesh_obj.name,
    "bones": len(bones),
    "deform_bones": len(deform),
    "max_influences": max_influences,
    "influence_limit": limit,
    "unweighted_vertices": unweighted,
    "unnormalized_vertices": unnormalized,
    "vertices": count,
    "sweep": {
        "measured_as": "linear blend skinning, the %d largest weights normalised (as the engine skins)" % limit,
        "angle": angle_degrees,
        "axes": ["+X", "-X", "+Z", "-Z", "+Y", "-Y"],
        "bones_bent": len(contexts),
        "bones_moving_nothing": quiet[:20],
        "poses": len(poses),
        "seconds": round(sweep_seconds, 3),
        "thresholds": {"fold_share": [fold_share[0] if fold_share[0] != math.inf else None, fold_share[1]],
                       "collapse_ratio": collapse_ratio,
                       "collapse_share": [collapse_share[0] if collapse_share[0] != math.inf else None, collapse_share[1]],
                       "volume_tolerance": [volume_tolerance[0] if volume_tolerance[0] != math.inf else None, volume_tolerance[1]],
                       "leak_move_m": round(move_threshold, 5), "leak_reach": leak_reach,
                       "leak_share": [leak_share[0] if leak_share[0] != math.inf else None, leak_share[1]]},
        "poses_folding": sum(1 for pose in poses if past(pose, fold_value, fold_share, 2)),
        "poses_collapsing": sum(1 for pose in poses if past(pose, collapse_value, collapse_share, 2)),
        "poses_off_volume": sum(1 for pose in poses if past(pose, volume_value, volume_tolerance, 2)),
        "poses_leaking": sum(1 for pose in poses if past(pose, leak_value, leak_share, 2)),
        "poses_to_look_at": sum(1 for pose in poses if problem(pose, 1) and not problem(pose)),
        "most_leak_share": max((pose["leak_share"] for pose in poses), default=0.0),
        "most_turned_share": max((pose["turned_share"] for pose in poses), default=0.0),
        "most_collapsed_share": max((pose["collapsed_share"] for pose in poses), default=0.0),
        "volume_ratio_range": [round(min(ratios), 4), round(max(ratios), 4)] if ratios else None,
        "worst": worst,
        "flagged": flagged[:40],
        "flagged_total": len(flagged),
    },
    "renders": renders,
    "findings": findings,
})
