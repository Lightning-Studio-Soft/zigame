# art_check_mesh: is this mesh ready to rig? (docs/ASSETS.md -> "The art
# pipeline" -> "The stage checks"). Numbers, then findings against them.
#
# params: {"object": "", "triangle_budget": 20000, "symmetry_tolerance": 0.005,
#          "scrap_polygons": 5, "polygons": "auto", "weld_distance": 0.00001}
#
# `polygons` says what a polygon is for the topology numbers: "faces" (the
# mesh's own), "fans" (a GLB's triangles read back into the polygons they
# were: glTF stores triangles only, and a polygon exported as a fan keeps
# all its triangles on its first vertex, one after the other, which
# Blender's glTF importer keeps in order), or "auto" (fans when every face
# is a triangle and at least a quarter of them continue a fan, else faces).
# A mesh read from fans is welded by position first (`weld_distance`): the
# importer splits vertices along UV seams, and every seam would read as a
# hole.
import bmesh
import bpy
from mathutils import Vector
from mathutils.kdtree import KDTree

lib = zigame.lib
params = zigame.params
budget = int(params.get("triangle_budget", 20000))
tolerance = float(params.get("symmetry_tolerance", 0.005))
scrap_polygons = int(params.get("scrap_polygons", 5))
reading = str(params.get("polygons", "auto"))
weld_distance = float(params.get("weld_distance", 0.00001))
if reading not in ("auto", "faces", "fans"):
    raise lib.Refused("polygons is auto, faces or fans, not %r" % reading)


def fan_polygons(faces):
    """Consecutive triangles that start at one vertex and share an edge with
    the triangle before are one polygon (the FB_ngon_encoding convention;
    after CharLab's experiment 056 glb_polys.py). Answers the polygons as
    vertex-index lists and how many triangles continued a fan."""
    out = []
    joined = 0
    current = None
    for face in faces:
        if current is not None and len(face) == 3 and face[0] == current[0] and face[1] == current[-1]:
            current.append(face[2])
            joined += 1
            continue
        if current is not None:
            out.append(current)
        current = list(face)
    if current is not None:
        out.append(current)
    return out, joined


def topology(polygons):
    """What the polygons say about the surface: their sizes, the edges and
    how many polygons meet at each, facing flips (after CharLab's
    harness/topology.py `facing_flips`: an edge both of whose polygons run it
    the same way, so one of them faces inward), the vertices by how many
    edges meet there, and the pieces (polygons joined across ordinary
    edges, after experiment 056's pieces.py)."""
    edges = {}
    for index, polygon in enumerate(polygons):
        count = len(polygon)
        for corner in range(count):
            a = polygon[corner]
            b = polygon[(corner + 1) % count]
            if a == b:
                continue
            key = (a, b) if a < b else (b, a)
            edges.setdefault(key, []).append((index, a < b))
    flips = 0
    open_edges = 0
    crowded = 0
    valence = {}
    boundary = set()
    parent = list(range(len(polygons)))

    def find(item):
        while parent[item] != item:
            parent[item] = parent[parent[item]]
            item = parent[item]
        return item

    for (a, b), uses in edges.items():
        valence[a] = valence.get(a, 0) + 1
        valence[b] = valence.get(b, 0) + 1
        if len(uses) == 1:
            open_edges += 1
            boundary.add(a)
            boundary.add(b)
        elif len(uses) == 2:
            if uses[0][1] == uses[1][1]:
                flips += 1
            first, second = find(uses[0][0]), find(uses[1][0])
            if first != second:
                parent[first] = second
        else:
            crowded += 1
    sizes = {}
    for polygon in polygons:
        sizes[len(polygon)] = sizes.get(len(polygon), 0) + 1
    pieces = {}
    for index in range(len(polygons)):
        root = find(index)
        pieces[root] = pieces.get(root, 0) + 1
    piece_sizes = sorted(pieces.values(), reverse=True)
    quads = sizes.get(4, 0)
    quad_share = quads / len(polygons) if polygons else 0.0
    regular = 4 if quad_share >= 0.5 else 6
    inner = [count for vertex, count in valence.items() if vertex not in boundary]
    by_valence = {}
    for count in inner:
        by_valence[str(count)] = by_valence.get(str(count), 0) + 1
    regular_count = sum(1 for count in inner if count == regular)
    scraps = [size for size in piece_sizes if size <= scrap_polygons]
    return {
        "polygons": len(polygons),
        "by_size": {"3": sizes.get(3, 0), "4": quads, "5+": sum(n for size, n in sizes.items() if size > 4)},
        "quad_share": round(quad_share, 4),
        "regular_valence": regular,
        "inner_vertices_by_valence": by_valence,
        "regular_share": round(regular_count / len(inner), 4) if inner else 0.0,
        "facing_flips": flips,
        "open_edges": open_edges,
        "edges_on_3_or_more_faces": crowded,
        "pieces": len(piece_sizes),
        "largest_pieces": piece_sizes[:8],
        "scraps": len(scraps),
        "scrap_polygons": scrap_polygons,
    }


lib.ensure_object_mode()
obj = lib.find_mesh(params.get("object", ""))
depsgraph = bpy.context.evaluated_depsgraph_get()
evaluated = obj.evaluated_get(depsgraph)
mesh = evaluated.to_mesh()
try:
    bm = bmesh.new()
    bm.from_mesh(mesh)
    bm.verts.ensure_lookup_table()
    bm.edges.ensure_lookup_table()
    bm.faces.ensure_lookup_table()

    triangles = sum(max(len(face.verts) - 2, 0) for face in bm.faces)
    quads = sum(1 for face in bm.faces if len(face.verts) == 4)
    ngons = sum(1 for face in bm.faces if len(face.verts) > 4)

    # The polygons the topology numbers read: the faces, or a GLB's fans.
    faces = [[vert.index for vert in face.verts] for face in bm.faces]
    all_triangles = bool(faces) and all(len(face) == 3 for face in faces)
    fans, joined = fan_polygons(faces) if all_triangles else (faces, 0)
    fan_share = joined / len(faces) if all_triangles else 0.0
    from_fans = reading == "fans" or (reading == "auto" and all_triangles and fan_share >= 0.25)
    polygons = fans if from_fans else faces
    welded = 0
    if from_fans:
        # Weld by position (the importer split every UV seam), and carry
        # the polygons over to the welded vertices.
        targets = bmesh.ops.find_doubles(bm, verts=bm.verts, dist=weld_distance)["targetmap"]
        survivor = [targets.get(vert, vert) for vert in bm.verts]
        welded = len(targets)
        if targets:
            bmesh.ops.weld_verts(bm, targetmap=targets)
            bm.verts.index_update()
            bm.verts.ensure_lookup_table()
            bm.edges.ensure_lookup_table()
            bm.faces.ensure_lookup_table()
            polygons = [[survivor[index].index for index in polygon] for polygon in polygons]
    shape = topology(polygons)
    shape["read_from"] = "triangle_fans" if from_fans else "faces"
    shape["fan_share"] = round(fan_share, 4)
    shape["welded_vertices"] = welded

    non_manifold = sum(1 for edge in bm.edges if not edge.is_manifold)
    boundary = sum(1 for edge in bm.edges if edge.is_boundary)
    wire = sum(1 for edge in bm.edges if edge.is_wire)
    crowded = sum(1 for edge in bm.edges if len(edge.link_faces) > 2)

    # Loose parts: connected components over vertices.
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

    # Symmetry: every vertex mirrored in X should land on a vertex.
    matrix = obj.matrix_world
    world = [matrix @ vert.co for vert in bm.verts]
    tree = KDTree(len(world))
    for index, co in enumerate(world):
        tree.insert(co, index)
    tree.balance()
    errors = []
    for co in world:
        mirrored = Vector((-co.x, co.y, co.z))
        _, _, distance = tree.find(mirrored)
        errors.append(distance)
    mean_error = sum(errors) / len(errors) if errors else 0.0
    max_error = max(errors) if errors else 0.0
    paired = sum(1 for error in errors if error <= tolerance) / len(errors) if errors else 1.0
    bm.free()

    has_uvs = bool(mesh.uv_layers)
    materials = len([slot for slot in obj.material_slots if slot.material])
    low, high = lib.world_bounds(obj)
finally:
    evaluated.to_mesh_clear()

# A mesh made of closed pieces on purpose says how many (`zigame_parts` on
# the object: a crowd's mid-distance creature keeps its parts unjoined, since
# two closed parts meeting draw exactly the seam a union would cut).
expected_parts = int(obj.get("zigame_parts", 1))

findings = []
if triangles > budget:
    findings.append({"severity": "err", "message": "%d triangles, over the budget of %d" % (triangles, budget)})
if non_manifold > 0:
    findings.append({"severity": "err", "message": "%d non-manifold edges: %d open (holes in the surface), %d on three or more faces (internal faces or fins), %d with no face" % (
        non_manifold, boundary, crowded, wire)})
if shape["facing_flips"] > 0:
    findings.append({"severity": "warn", "message": "%d edges where neighbouring faces wind opposite ways: some faces point inward (culling and outlines show them); recalculate normals outside" % shape["facing_flips"]})
if shape["scraps"] > 0:
    findings.append({"severity": "warn", "message": "%d loose scraps of %d polygons or fewer: stray faces to delete" % (shape["scraps"], scrap_polygons)})
if parts != expected_parts and expected_parts == 1:
    findings.append({"severity": "warn", "message": "%d loose parts (a character should be one piece)" % parts})
elif parts != expected_parts:
    findings.append({"severity": "warn", "message": "%d loose parts where the mesh declares %d (zigame_parts)" % (parts, expected_parts)})
# A prop that is not mirrored on purpose (a rock, an island: `zigame_symmetric`
# false) is measured but not held to symmetry.
symmetric = bool(obj.get("zigame_symmetric", True))
if max_error > tolerance and symmetric:
    findings.append({"severity": "warn", "message": "left-right symmetry off by up to %.4f m (tolerance %.4f): %.1f %% of vertices have a mirror partner" % (
        max_error, tolerance, paired * 100.0)})
if not has_uvs:
    findings.append({"severity": "warn", "message": "no UV map: textures cannot be applied"})
if ngons > 0:
    findings.append({"severity": "info", "message": "%d n-gons (the exporter triangulates them)" % ngons})

ok = not any(finding["severity"] == "err" for finding in findings)
zigame.result({
    "ok": ok,
    "object": obj.name,
    "triangles": triangles,
    "budget": budget,
    "quads": quads,
    "ngons": ngons,
    "non_manifold_edges": non_manifold,
    "boundary_edges": boundary,
    "loose_parts": parts,
    "declared_parts": expected_parts,
    "symmetry": {"axis": "x", "mean_error": round(mean_error, 5), "max_error": round(max_error, 5), "tolerance": tolerance,
                 "paired_share": round(paired, 4), "held": symmetric},
    "topology": shape,
    "has_uvs": has_uvs,
    "materials": materials,
    "bounds": {"min": [round(v, 4) for v in low], "max": [round(v, 4) for v in high], "height": round(high.z - low.z, 4)},
    "findings": findings,
})
