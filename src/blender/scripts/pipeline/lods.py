# Stage: lods. Levels of detail sized by what a player could see (docs/ASSETS.md
# -> "Levels of detail"): every shown mesh is reduced as far as its surface
# stays within a tolerance of the detailed one -- the tolerance in pixels at
# the closest view, never a triangle count -- and the levels are written to
# one .glb whose nodes LOD0 (the detailed mesh, untouched), LOD1 and LOD2 are
# the names a `Lod` component reads (`assets/x.glb#LOD1`). The .blend is not
# changed: the levels are made from it each run. The answer gives each level's
# triangles and largest deviation in millimetres and in pixels, the distances
# at which each stays under `tolerance` pixels on the game's camera, and the
# `MeshRenderer` and `Lod` fields to set (`apply`: the `fields` of
# `set_component`).
#
# The reduction is Blender's Decimate in collapse mode (quadric edge
# collapse: each step removes the edge whose removal moves the surface
# least, so detail goes where it is flattest first) at the strongest ratio
# whose deviation stays within the level's tolerance, found by halving on
# the ratio's logarithm; then a second halving below its answer, where a
# try that fails on a few points (a thin fin the collapse cuts early) holds
# their vertices and runs again, the holds kept only with the lightest
# level. The
# deviation is measured between the surfaces as drawn, both ways (the
# detailed points to the level's surface and the level's points to the
# detailed surface; vertices and triangle centres, in the world) and
# material by material, so a colour border that moved counts; a polygon that
# is not flat is split into triangles first. UV seams, material borders and
# open edges keep every vertex -- an inverted vertex group locks them in the
# collapse -- so a texture never smears across an island's edge and a colour
# border never moves; every detailed border must stay within the tolerance
# of one of the level's, and how far they moved is answered (`border_mm`, 0
# when kept).
#
# params:
#   view: object -- the closest look at it
#   view.distance: number(>0) = 2.0 -- how close the camera comes (m)
#   view.fov: number(>0..<180) = 60 -- its vertical field of view (degrees)
#   view.height: number(>0) = 1080 -- the picture's height (pixels)
#   levels: array of number(>0) = [2, 8] -- LOD1 and LOD2: one or two, the second larger: how far each may move from
#       the detailed surface (pixels at the view)
#   tolerance: number(>0) = 1 -- the change a player may see as a level swaps in (pixels); sets the distances
#   camera: object -- the game's camera, for the distances
#   camera.fov: number(>0..<180) -- its vertical field of view (degrees); default the view's
#   camera.height: number(>0) -- the picture's height (pixels); default the view's
#   objects: array of string -- the meshes to reduce; empty takes every shown mesh
#   to: string -- the .glb path; default assets/models/<file name>_lods.glb
#
import math
import os
import time

import bmesh
import bpy
import numpy as np
from mathutils.bvhtree import BVHTree
from mathutils.kdtree import KDTree

lib = zigame.lib
p = zigame.params

KEEP = "zigame_lod_keep"
UV_EQUAL = 1e-6
# A try that fails on at most HOLD_POINTS points holds their vertices and
# runs again, at most HOLD_ROUNDS times (search()).
HOLD_ROUNDS = 4
HOLD_POINTS = 256


def number(value, name, low=0.0, high=None):
    try:
        value = float(value)
    except (TypeError, ValueError):
        raise lib.Refused("lods: %s must be a number" % name)
    if not value > low or (high is not None and not value < high):
        raise lib.Refused("lods: %s must be above %g%s" % (name, low, "" if high is None else " and below %g" % high))
    return value


view = p.get("view") or {}
view_distance = number(view.get("distance", 2.0), "view.distance")
view_fov = number(view.get("fov", 60.0), "view.fov", 0.0, 180.0)
view_height = number(view.get("height", 1080), "view.height")
level_pixels = [number(value, "levels[%d]" % index) for index, value in enumerate(p.get("levels", [2.0, 8.0]))]
if not 1 <= len(level_pixels) <= 2:
    raise lib.Refused("lods: give one or two levels (a Lod swaps in two)")
if any(later <= earlier for earlier, later in zip(level_pixels, level_pixels[1:])):
    raise lib.Refused("lods: the levels must grow (LOD2 may move further than LOD1)")
tolerance = number(p.get("tolerance", 1.0), "tolerance")
camera = p.get("camera") or {}
camera_fov = number(camera.get("fov", view_fov), "camera.fov", 0.0, 180.0)
camera_height = number(camera.get("height", view_height), "camera.height")
stem = os.path.splitext(os.path.basename(zigame.file or "model.blend"))[0]
to = (p.get("to") or "assets/models/%s_lods.glb" % stem).replace("\\", "/")
if not to.startswith("assets/") or not to.lower().endswith(".glb") or ".." in to.split("/"):
    raise lib.Refused("lods: `to` must be a .glb under assets/ (the name a Lod reads), not %r" % to)


def metres_per_pixel(distance, fov, height):
    """the size of one pixel on a surface `distance` metres from a camera whose view is `fov` degrees tall over `height` pixels"""
    return 2.0 * distance * math.tan(math.radians(fov) * 0.5) / height


view_pixel = metres_per_pixel(view_distance, view_fov, view_height)


def swap_distance(deviation):
    """the nearest distance to the surface (m) at which `deviation` metres is `tolerance` pixels on the game's camera"""
    return deviation / (tolerance * metres_per_pixel(1.0, camera_fov, camera_height))


# --- measuring --------------------------------------------------------------

def mesh_arrays(mesh, matrix):
    """a mesh's points in the world and its triangles as Blender draws and
    exports them (each polygon's own triangulation): corners, material, centre.
    A polygon's centre is not enough: one that is not flat (a wavy cap, a
    filled opening) has its centre off its own surface (1.6 mm on the test's
    post), and the level could never come within the tolerance."""
    points = np.empty(len(mesh.vertices) * 3)
    mesh.vertices.foreach_get("co", points)
    m = np.array(matrix, dtype=float)
    points = points.reshape(-1, 3) @ m[:3, :3].T + m[:3, 3]
    if hasattr(mesh, "calc_loop_triangles"):
        mesh.calc_loop_triangles()
    count = len(mesh.loop_triangles)
    corners = np.empty(count * 3, dtype=np.int64)
    mesh.loop_triangles.foreach_get("vertices", corners)
    corners = corners.reshape(-1, 3)
    materials = np.empty(count, dtype=np.int64)
    mesh.loop_triangles.foreach_get("material_index", materials)
    centres = points[corners].mean(1) if count else np.zeros((0, 3))
    return points, corners, materials, centres


class Surface:
    """A mesh in the world, material by material: a BVH of its triangles and
    the points that sample it (vertices and triangle centres)."""

    def __init__(self, mesh, matrix):
        points, corners, materials, centres = mesh_arrays(mesh, matrix)
        self.triangles = len(corners)
        self.parts = {}
        listed = points.tolist()
        for material in np.unique(materials).tolist():
            chosen = materials == material
            triangles = corners[chosen]
            bvh = BVHTree.FromPolygons(listed, triangles.tolist(), all_triangles=True)
            self.parts[material] = (bvh, np.concatenate([points[np.unique(triangles)], centres[chosen]]))


def farthest(bvh, points, limit):
    """the largest distance from `points` to the BVH's surface; past `limit` it stops and answers inf"""
    worst = 0.0
    find = bvh.find_nearest
    reach = min(limit, 1e30)
    for point in points.tolist():
        hit = find(point, reach)
        if hit[0] is None:
            return math.inf
        if hit[3] > worst:
            worst = hit[3]
    return worst


def beyond(bvh, points, limit, room):
    """the points further than `limit` from the BVH's surface, or None when
    there are more than `room`"""
    find = bvh.find_nearest
    reach = min(limit, 1e30)
    found = []
    for point in points.tolist():
        if find(point, reach)[0] is None:
            found.append(point)
            if len(found) > room:
                return None
    return found


def deviation(detailed, level, limit=math.inf):
    """the largest distance between two surfaces, both ways, material by material (inf when a material went)"""
    if detailed.parts.keys() != level.parts.keys():
        return math.inf
    worst = 0.0
    for material, (bvh, points) in detailed.parts.items():
        other_bvh, other_points = level.parts[material]
        worst = max(worst, farthest(other_bvh, points, limit), farthest(bvh, other_points, limit))
        if worst > limit:
            return math.inf
    return worst


def seam(edge, layers):
    """True when a vertex of `edge` has two UVs across it (in any UV map)"""
    first, second = edge.link_loops[0], edge.link_loops[1]
    if first.vert == second.vert:
        pairs = ((first, second), (first.link_loop_next, second.link_loop_next))
    else:
        pairs = ((first, second.link_loop_next), (first.link_loop_next, second))
    for layer in layers:
        for one, other in pairs:
            if (one[layer].uv - other[layer].uv).length_squared > UV_EQUAL * UV_EQUAL:
                return True
    return False


def borders(mesh):
    """the mesh's border edges as vertex pairs: UV seams, material borders and open edges"""
    bm = bmesh.new()
    bm.from_mesh(mesh)
    layers = list(bm.loops.layers.uv.values())
    found = []
    for edge in bm.edges:
        faces = edge.link_faces
        if len(faces) != 2 or faces[0].material_index != faces[1].material_index or seam(edge, layers):
            found.append((edge.verts[0].index, edge.verts[1].index))
    bm.free()
    return found


class Outline:
    """A mesh's borders in the world: the points that sample them (ends and
    middles) and a BVH of slivers, each segment a triangle whose third corner
    is 0.1 micrometre off its middle, so the nearest point is the segment's
    (a hair's 10,677 border edges took a minute by brute force)."""

    def __init__(self, mesh, matrix, pairs):
        points = mesh_arrays(mesh, matrix)[0]
        segments = points[np.array(pairs, dtype=np.int64).reshape(-1, 2)]
        start, end = segments[:, 0], segments[:, 1]
        self.count = len(segments)
        self.points = np.concatenate([start, end, (start + end) * 0.5])
        run = end - start
        side = np.cross(run, (0.0, 0.0, 1.0))
        other = np.cross(run, (1.0, 0.0, 0.0))
        weak = (side * side).sum(1) < (other * other).sum(1)
        side[weak] = other[weak]
        side /= np.maximum(np.sqrt((side * side).sum(1)), 1e-30)[:, None]
        tips = (start + end) * 0.5 + side * 1e-7
        index = np.arange(self.count)
        slivers = np.stack([index, index + self.count, index + 2 * self.count], 1)
        self.bvh = BVHTree.FromPolygons(np.concatenate([start, end, tips]).tolist(), slivers.tolist(), all_triangles=True) if self.count else None


def border_deviation(detailed, level, limit=math.inf):
    """how far the detailed mesh's borders (seams, material borders, open
    edges) moved: each of their points to the level's nearest border. One
    way: an edge the collapse turns into a border is no border that moved
    (in a fan of three or more faces on one edge, as a hair's cards meet, it
    reclassifies one at any ratio, 0.41 mm from any border of the dealer's
    hair, and the hair was never reduced), and the surface test covers it."""
    if detailed.count == 0:
        return 0.0
    if level.count == 0:
        return math.inf
    return farthest(level.bvh, detailed.points, limit)


def offenders(detailed, detailed_borders, level, mesh, matrix, limit):
    """the points of a failed level further than `limit` (either surface to
    the other, the detailed borders to the level's), or None when more than
    HOLD_POINTS failed: then the ratio is too strong, not a few points cut"""
    found = []
    for material, (bvh, points) in detailed.parts.items():
        if material not in level.parts:
            return None
        other_bvh, other_points = level.parts[material]
        for target, samples in ((other_bvh, points), (bvh, other_points)):
            some = beyond(target, samples, limit, HOLD_POINTS - len(found))
            if some is None:
                return None
            found += some
    if detailed_borders.count:
        level_borders = Outline(mesh, matrix, borders(mesh))
        if level_borders.count == 0:
            return None
        some = beyond(level_borders.bvh, detailed_borders.points, limit, HOLD_POINTS - len(found))
        if some is None:
            return None
        found += some
    return found


def vertex_tree(mesh, matrix):
    """a KD tree of a mesh's vertices in the world, to find those nearest a point"""
    points = mesh_arrays(mesh, matrix)[0]
    tree = KDTree(len(points))
    for index, point in enumerate(points.tolist()):
        tree.insert(point, index)
    tree.balance()
    return tree


# --- reducing ---------------------------------------------------------------

def reduce(work, ratio):
    """the work object's mesh through a Decimate (collapse) at `ratio`, its borders locked"""
    decimate = work.modifiers.new("zigame_lod", "DECIMATE")
    decimate.decimate_type = "COLLAPSE"
    decimate.ratio = ratio
    decimate.use_collapse_triangulate = False
    decimate.use_symmetry = False
    if KEEP in work.vertex_groups:
        # Any factor above 0 locks a vertex of weight 0 after the inversion:
        # the group's vertices never collapse (measured on Blender 5.2.2).
        decimate.vertex_group = KEEP
        decimate.invert_vertex_group = True
        decimate.vertex_group_factor = 1.0
    graph = bpy.context.evaluated_depsgraph_get()
    mesh = bpy.data.meshes.new_from_object(work.evaluated_get(graph), preserve_all_data_layers=True, depsgraph=graph)
    work.modifiers.remove(decimate)
    return mesh


def measured(work, mesh, ratio, detailed, detailed_borders, limit=math.inf):
    """a reduced mesh measured against the detailed one, or None when its
    surface or its borders went further than `limit`; and its surface"""
    surface = Surface(mesh, work.matrix_world)
    largest = deviation(detailed, surface, limit)
    if largest > limit:
        return None, surface
    pairs = borders(mesh)
    border = border_deviation(detailed_borders, Outline(mesh, work.matrix_world, pairs), limit)
    if border > limit:
        return None, surface
    return {"mesh": mesh, "ratio": ratio, "triangles": surface.triangles, "largest": largest, "border": border, "border_edges": len(pairs)}, surface


def hold(work, nearest, points, held):
    """locks the detailed vertices nearest the offending points (three each,
    at most HOLD_POINTS points); answers those not held before"""
    fresh = set()
    for point in points[:HOLD_POINTS]:
        for _, index, _ in nearest.find_n(point, 3):
            if index not in held:
                fresh.add(index)
    if fresh:
        group = work.vertex_groups.get(KEEP) or work.vertex_groups.new(name=KEEP)
        group.add(sorted(fresh), 1.0, "REPLACE")
        held |= fresh
    return fresh


def release(work, indices, held):
    """lets held vertices go again"""
    if indices:
        work.vertex_groups[KEEP].remove(sorted(indices))
        held -= indices


def search(work, detailed, detailed_borders, limit, ceiling, previous, nearest, held, steps=10):
    """the strongest reduction within `limit` metres, surface and borders:
    halving on the ratio's logarithm between a floor and `ceiling` (the
    previous level's ratio). The halving assumes the error grows as the mesh
    is reduced; a thin fin breaks that (every plane at its rim is nearly the
    fin's, so the collapse cuts it early, at a cost it can barely see, and
    the search stopped there: a glove of CharLab's dealer, the test's finned
    balls). So a second halving runs below the first one's answer, where a
    try that fails on a few points (at most HOLD_POINTS) holds their nearest
    vertices, locked like the borders, and runs again at the same ratio, at
    most HOLD_ROUNDS times; a try that fails on more has gone too far. There
    a try passes only when it is lighter than the best so far: holds can pass
    a strong ratio by stopping the collapse short (the test's post held 172
    vertices and passed at the floor with 648 triangles of 956, its plain
    answer 590), and only the best's holds stay. Answers the level and the
    tries."""
    floor = math.log(max(4.0 / max(detailed.triangles, 1), 1e-4))
    tries = 0

    def attempt(ratio, holding):
        nonlocal tries
        added = set()
        for round in range(HOLD_ROUNDS + 1 if holding else 1):
            tries += 1
            mesh = reduce(work, ratio)
            level, surface = measured(work, mesh, ratio, detailed, detailed_borders, limit)
            if level is not None:
                return level, added
            points = offenders(detailed, detailed_borders, surface, mesh, work.matrix_world, limit) if holding and round < HOLD_ROUNDS else None
            bpy.data.meshes.remove(mesh)
            fresh = hold(work, nearest, points, held) if points else set()
            if not fresh:
                break
            added |= fresh
        # Held for nothing: let them go (kept, the low tries' holds left the
        # dealer's right glove at 7,795 triangles where it had reached 4,891).
        release(work, added, held)
        return None, set()

    best = None
    low, high = floor, math.log(ceiling)
    if high > low:
        best = attempt(math.exp(low), False)[0]
        for _ in range(steps if best is None else 0):
            middle = (low + high) * 0.5
            found = attempt(math.exp(middle), False)[0]
            if found is None:
                low = middle
                continue
            if best is not None:
                bpy.data.meshes.remove(best["mesh"])
            best, high = found, middle
        low = floor
        for _ in range(steps if high > low else 0):
            middle = (low + high) * 0.5
            found, added = attempt(math.exp(middle), True)
            if found is not None and best is not None and found["triangles"] >= best["triangles"]:
                bpy.data.meshes.remove(found["mesh"])
                release(work, added, held)
                found = None
            if found is None:
                low = middle
                continue
            if best is not None:
                bpy.data.meshes.remove(best["mesh"])
            best, high = found, middle
    before = previous if previous is not None else work.data
    before.calc_loop_triangles()
    if best is not None and best["triangles"] >= len(before.loop_triangles):
        bpy.data.meshes.remove(best["mesh"])
        best = None
    if best is None:
        # Nothing lighter passed: the previous level again (the detailed
        # mesh for LOD1), which is within this level's tolerance too.
        best = measured(work, before.copy(), ceiling, detailed, detailed_borders)[0]
    return best, tries


def triangulate_bent(mesh, matrix, reach):
    """Split into triangles the polygons that are not flat (a corner further
    than `reach` metres from the polygon's plane); answers how many. The
    collapse triangulates such a polygon its own way, which moves its drawn
    surface: the test's wavy cap moved 1.6 mm at any ratio, so the post could
    not be reduced at all. A flat polygon draws the same either way and stays."""
    count = len(mesh.polygons)
    if count == 0:
        return 0
    points = np.empty(len(mesh.vertices) * 3)
    mesh.vertices.foreach_get("co", points)
    m = np.array(matrix, dtype=float)
    points = points.reshape(-1, 3) @ m[:3, :3].T + m[:3, 3]
    starts = np.empty(count, dtype=np.int64)
    totals = np.empty(count, dtype=np.int64)
    mesh.polygons.foreach_get("loop_start", starts)
    mesh.polygons.foreach_get("loop_total", totals)
    corners = np.empty(len(mesh.loops), dtype=np.int64)
    mesh.loops.foreach_get("vertex_index", corners)
    at = points[corners]
    centres = np.add.reduceat(at, starts) / totals[:, None]
    # Newell's normal of each polygon, from its corners in order.
    following = np.arange(len(corners)) + 1
    ends = starts + totals
    following[ends - 1] = starts
    after = at[following]
    normals = np.stack([np.add.reduceat((at[:, 1] - after[:, 1]) * (at[:, 2] + after[:, 2]), starts),
                        np.add.reduceat((at[:, 2] - after[:, 2]) * (at[:, 0] + after[:, 0]), starts),
                        np.add.reduceat((at[:, 0] - after[:, 0]) * (at[:, 1] + after[:, 1]), starts)], 1)
    normals /= np.maximum(np.sqrt((normals * normals).sum(1)), 1e-30)[:, None]
    away = np.abs(((at - np.repeat(centres, totals, axis=0)) * np.repeat(normals, totals, axis=0)).sum(1))
    bent = np.nonzero((np.maximum.reduceat(away, starts) > reach) & (totals > 3))[0]
    if len(bent) == 0:
        return 0
    bm = bmesh.new()
    bm.from_mesh(mesh)
    bm.faces.ensure_lookup_table()
    bmesh.ops.triangulate(bm, faces=[bm.faces[index] for index in bent.tolist()], quad_method="BEAUTY", ngon_method="BEAUTY")
    bm.to_mesh(mesh)
    bm.free()
    return len(bent)


def rigged(obj):
    return (obj.parent is not None and obj.parent.type == "ARMATURE") or any(m.type == "ARMATURE" for m in obj.modifiers)


def joined(pairs, name, holder):
    """one object named `name`: copies of the meshes, each placed in the world, joined"""
    pieces = []
    for mesh, matrix in pairs:
        copy = mesh.copy()
        copy.transform(matrix)
        if matrix.determinant() < 0.0:
            copy.flip_normals()
        piece = bpy.data.objects.new("zigame_lod_piece", copy)
        holder.objects.link(piece)
        pieces.append(piece)
    bpy.ops.object.select_all(action="DESELECT")
    for piece in pieces:
        piece.select_set(True)
    bpy.context.view_layer.objects.active = pieces[0]
    if len(pieces) > 1:
        bpy.ops.object.join()
    result = bpy.context.view_layer.objects.active
    result.name = name
    result.data.name = name
    return result


# --- the levels -------------------------------------------------------------

lib.ensure_object_mode()
scene = bpy.context.scene
names = p.get("objects") or []
if names:
    parts = []
    for name in names:
        parts.append(lib.named_object(name, "MESH", "mesh"))
else:
    parts = [obj for obj in scene.objects if obj.type == "MESH" and not obj.hide_render and obj.visible_get()]
if not parts:
    raise lib.Refused("lods: the file has no shown mesh")
for obj in parts:
    if rigged(obj):
        raise lib.Refused("lods: %s is rigged; levels for a skinned mesh are not made yet" % obj.name)

# Everything made here is temporary and goes before the answer: the file
# keeps only what it had.
holder = bpy.data.collections.new("zigame_lods")
scene.collection.children.link(holder)
levels = [{"level": index + 1, "node": "LOD%d" % (index + 1), "pixels": pixels, "tolerance_mm": pixels * view_pixel * 1000.0,
           "triangles": 0, "largest_mm": 0.0, "border_mm": 0.0, "border_edges": 0, "held": 0} for index, pixels in enumerate(level_pixels)]
detailed_total = 0
detailed_border_edges = 0
objects = {}
# Per level (0 = detailed): the (mesh, matrix) pairs joined into its node.
made = [[] for _ in range(len(levels) + 1)]
graph = bpy.context.evaluated_depsgraph_get()
for obj in parts:
    started = time.time()
    # The detailed mesh as the game gets it: its modifiers applied.
    base = bpy.data.meshes.new_from_object(obj.evaluated_get(graph), preserve_all_data_layers=True, depsgraph=graph)
    work = bpy.data.objects.new("zigame_lod_work", base)
    work.matrix_world = obj.matrix_world.copy()
    holder.objects.link(work)
    bent = triangulate_bent(base, work.matrix_world, min(level_pixels) * view_pixel * 0.01)
    outline = borders(base)
    locked = sorted({index for pair in outline for index in pair})
    if locked:
        work.vertex_groups.new(name=KEEP).add(locked, 1.0, "REPLACE")
    detailed = Surface(base, work.matrix_world)
    detailed_borders = Outline(base, work.matrix_world, outline)
    detailed_total += detailed.triangles
    detailed_border_edges += len(outline)
    record = {"triangles": detailed.triangles, "border_edges": len(outline), "bent_polygons": bent}
    made[0].append((base, work.matrix_world.copy()))
    # The vertices locked: the borders', then those a search held.
    held = set(locked)
    nearest = vertex_tree(base, work.matrix_world)
    ceiling, previous = 1.0, None
    for entry in levels:
        level_started = time.time()
        # Each level holds its own: LOD1's, kept, left the test's post no
        # lighter at LOD2 (its holds locked what LOD2 could take).
        release(work, held - set(locked), held)
        level, tries = search(work, detailed, detailed_borders, entry["pixels"] * view_pixel, ceiling, previous, nearest, held)
        mesh, largest, border = level["mesh"], level["largest"], level["border"]
        ceiling, previous = min(level["ratio"], 1.0), mesh
        record[entry["node"]] = {
            "triangles": level["triangles"],
            "ratio": round(level["ratio"], 5),
            "largest_mm": round(largest * 1000.0, 4),
            "largest_pixels": round(largest / view_pixel, 4),
            "border_mm": round(border * 1000.0, 3),
            "border_edges": level["border_edges"],
            "held": len(held) - len(locked),
            "tries": tries,
            "seconds": round(time.time() - level_started, 2),
        }
        entry["triangles"] += level["triangles"]
        entry["largest_mm"] = max(entry["largest_mm"], largest * 1000.0)
        entry["border_mm"] = max(entry["border_mm"], border * 1000.0)
        entry["border_edges"] += level["border_edges"]
        entry["held"] += len(held) - len(locked)
        made[entry["level"]].append((mesh, work.matrix_world.copy()))
    record["seconds"] = round(time.time() - started, 2)
    objects[obj.name] = record
    bpy.data.objects.remove(work, do_unlink=True)


# --- the export -------------------------------------------------------------

# An object already named like a node steps aside while the export runs.
stepped_aside = []
for node in ["LODs"] + ["LOD%d" % index for index in range(len(levels) + 1)]:
    other = bpy.data.objects.get(node)
    if other is not None:
        other.name = node + ".zigame_kept"
        stepped_aside.append((other, node))
root = bpy.data.objects.new("LODs", None)
holder.objects.link(root)
points = np.concatenate([mesh_arrays(mesh, matrix)[0] for mesh, matrix in made[0]])
radius = float(np.sqrt((points * points).sum(1)).max()) if len(points) else 0.0
for index, pairs in enumerate(made):
    joined(pairs, "LOD%d" % index, holder).parent = root
summary = lib.export_gltf(os.path.join(zigame.project, to), only_object=root)
for obj in list(holder.objects):
    mesh = obj.data
    bpy.data.objects.remove(obj, do_unlink=True)
    if mesh is not None and mesh.users == 0:
        bpy.data.meshes.remove(mesh)
bpy.data.collections.remove(holder)
for pairs in made:
    for mesh, _ in pairs:
        if mesh.users == 0:
            bpy.data.meshes.remove(mesh)
for other, node in stepped_aside:
    other.name = node


# --- the distances ----------------------------------------------------------

# The Lod measures from the camera to the entity's origin; the surface can be
# `radius` nearer than that, so each distance adds it.
applied = []
previous = detailed_total
for entry in levels:
    largest = entry["largest_mm"] / 1000.0
    entry["share"] = round(entry["triangles"] / float(max(detailed_total, 1)), 4)
    entry["largest_pixels"] = round(largest / view_pixel, 4)
    entry["distance_to_surface"] = round(swap_distance(largest), 4)
    entry["distance"] = math.ceil((swap_distance(largest) + radius) * 100.0) / 100.0
    entry["largest_mm"] = round(entry["largest_mm"], 4)
    entry["border_mm"] = round(entry["border_mm"], 3)
    entry["tolerance_mm"] = round(entry["tolerance_mm"], 4)
    # A level no lighter than the one before it is not worth a swap.
    entry["applied"] = entry["triangles"] < previous
    if entry["applied"]:
        previous = entry["triangles"]
        applied.append(entry)
lod_fields = {}
nearest = 0.0
for slot, entry in enumerate(applied):
    nearest = max(entry["distance"], nearest + 0.01) if slot else entry["distance"]
    lod_fields["mesh%d" % (slot + 1)] = "%s#%s" % (to, entry["node"])
    lod_fields["distance%d" % (slot + 1)] = round(nearest, 2)

zigame.result({
    "ok": True,
    "to": to,
    "nodes": ["LOD%d" % index for index in range(len(levels) + 1)],
    "method": "decimate collapse (quadric edge collapse), the strongest ratio within each level's tolerance, by halving, then below it holding the few points that failed; UV seams, material borders and open edges locked",
    "view": {"distance": view_distance, "fov": view_fov, "height": view_height, "pixel_mm": round(view_pixel * 1000.0, 5)},
    "camera": {"fov": camera_fov, "height": camera_height},
    "tolerance": tolerance,
    "radius": round(radius, 4),
    "LOD0": {"triangles": detailed_total, "border_edges": detailed_border_edges},
    "levels": levels,
    "objects": objects,
    "apply": {"MeshRenderer": {"mesh": "%s#LOD0" % to}, "Lod": lod_fields or None},
    "bytes": summary.get("bytes", 0),
})
