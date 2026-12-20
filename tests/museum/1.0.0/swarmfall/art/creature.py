# art/creature.py -- Swarmfall's swarmling, made by zigame's art pipeline
# (docs/ASSETS.md). Run it with Blender
# through the engine:
#
#   zigame blender . run art/creature.py --file art/swarmling.blend --params '{"creature": "swarmling"}' --background
#   zigame blender . check mesh art/swarmling.blend
#   zigame blender . check rig art/swarmling.blend
#   zigame blender . check animation art/swarmling.blend
#   zigame blender . export art/swarmling.blend   (art/swarmling.blend.export.json says where)
#
# The creature is DATA: art/<creature>.json describes its body (`parts`:
# ellipsoids, boxes and tubes, each following a `bone` and wearing a
# `material`), its `legs` (hip, knee and claw points on the left side; each
# leg one unbroken four-sided limb with a knob at the knee, no boolean
# between thigh and shin), its `materials` (colour, metal, roughness and glow -- the glTF
# material every primitive carries, which a crowd's units wear when its
# `look` is `model`), its `paint` (faces of a part that face up or sit
# behind a line take another material) and its `clips`. Every piece is
# joined into ONE manifold, symmetric mesh with an exact boolean union (the
# mesh check wants one piece), brought under `triangle_budget` by the
# pipeline's own retopo stage, mapped with a top-down projection (one UV per
# vertex: no seams, so no vertex is split for its UV -- a crowd pays for
# every vertex a million times), and skinned rigidly: each vertex follows
# the bone of the part its faces came from, half and half along a seam.
#
# The rig: `root` on the ground (it carries the walk's travel, which the
# crowd's bake takes out), `body` in the thorax, `head`, `abdomen`, and per
# leg `thigh<n>.<side>` (hip -> knee), `shin<n>.<side>` (knee -> claw) and a
# `foot<n>.<side>` at the claw (no vertices: the animation check measures
# planted feet by it). Every clip is baked on every frame with each leg
# solved by two-bone IK onto where its claw stands, so a planted claw never
# moves:
#
#   walk  -- a tripod gait (`groups` a and b alternate), `periods` gait
#            cycles in the clip, the root carried `walk_cycle_metres` a clip
#            at the crowd's scale: the crowd advances a unit's walk phase one
#            cycle every 1.2 m (`crowd/simulation.zig` `stride`), and the
#            model is drawn `unit_height` tall, so a planted claw stands still
#            on the ground in the swarm too;
#   keyed -- poses at frames (`body` loc/rot, `head` and `abdomen` rot, in
#            degrees: pitch up, roll right, yaw left), eased in between; a
#            foot named in `feet` moves by that offset from where it stands,
#            every other foot stays planted.
#
# A LEVEL OF DETAIL (`--params '{"creature": "swarmling", "lod": "mid"}'`)
# is the same creature from the same description with the description's
# `lods.<name>` laid over it: fewer segments and rings per part (`parts`, by
# name), parts left out (`drop`), a thinner leg (`leg_shape`: fewer sides, and
# `"knee": "single"` -- one ring at the knee instead of a knob between two),
# its own `triangle_budget`, and `"join": "pieces"`: the parts kept as closed
# pieces of one mesh instead of unioned (they draw the same seam where they
# meet, and the union's cut nearly doubled the swarmling's mid level, 308 -> 542
# triangles; the object's `zigame_parts` tells the mesh check how many
# pieces it has on purpose). The rig, the weights' rule, the materials and
# every clip are built exactly as the full creature's, so a crowd draws the
# two from one set of frames and switches between them with nothing moving
# but triangles (docs/SCALE.md -> "A mid-distance mesh"). The walk is carried
# the full creature's travel: give it with `"model_metres_per_cycle"` (the
# full build's `stride` reports it), or the level measures its own.
import json
import math
import os

import bmesh
import bpy
from mathutils import Matrix, Quaternion, Vector

lib = zigame.lib
creature = zigame.params.get("creature", "")
if not creature:
    raise ValueError("give the creature: --params '{\"creature\": \"swarmling\"}'")
with open(os.path.join(zigame.project, "art", creature + ".json"), "r", encoding="utf-8") as handle:
    spec = json.load(handle)


def mean_width(sides):
    """The mean width (the average over every direction) of a regular
    polygon of `sides` corners on a unit circle: its perimeter over pi. A
    circle's is 2; a hexagon's 1.910, an octagon's 1.949, a triangle's
    1.654, a square's 1.801."""
    return 2.0 * sides * math.sin(math.pi / sides) / math.pi


def widened(full_sides, lod_sides):
    """How much wider a ring of `lod_sides` corners must be to look, on
    average from every side, as wide as one of `full_sides`: a mid level
    built thinner than its model pops at the switch (7-9 % fewer pixels,
    every distance alike, before this)."""
    return mean_width(full_sides) / mean_width(lod_sides)


def apply_lod(description, name):
    """The description with its level of detail `name` laid over it. A part
    or a leg built with fewer sides than the model's is widened by
    `widened`, so it covers what the model's covers; a part with fewer
    rings is made taller the same way (a meridian of `rings` segments is half
    a 2 x rings-sided polygon)."""
    lods = description.get("lods", {})
    if name not in lods:
        raise ValueError("%s has no level of detail %r (it has: %s)" % (description["name"], name, ", ".join(sorted(lods)) or "none"))
    level = lods[name]
    dropped = set(level.get("drop", []))
    parts = []
    for part in description["parts"]:
        if part["name"] in dropped:
            continue
        changed = dict(part)
        changed.update(level.get("parts", {}).get(part["name"], {}))
        if part["kind"] == "ellipsoid":
            around = widened(part.get("segments", 8), changed.get("segments", 8))
            up = widened(2 * part.get("rings", 6), 2 * changed.get("rings", 6))
            radii = changed["radii"]
            changed["radii"] = [radii[0] * around, radii[1] * around, radii[2] * up]
        elif part["kind"] == "tube":
            around = widened(part.get("segments", 6), changed.get("segments", 6))
            changed["radius"] = [value * around for value in changed["radius"]]
        parts.append(changed)
    description = dict(description)
    description["parts"] = parts
    shape = dict(description["leg_shape"])
    shape.update(level.get("leg_shape", {}))
    around = widened(description["leg_shape"]["segments"], shape["segments"])
    for key in ("thigh_radius", "shin_radius"):
        shape[key] = [value * around for value in shape[key]]
    shape["knee_cap"] = shape["knee_cap"] * around
    description["leg_shape"] = shape
    for key in ("triangle_budget", "join"):
        if key in level:
            description[key] = level[key]
    return description


LOD = zigame.params.get("lod", "")
if LOD:
    spec = apply_lod(spec, LOD)

NAME = spec["name"]
FPS = int(spec.get("fps", 30))
PART_ATTRIBUTE = "zigame_part"


def require(answer, stage):
    if not isinstance(answer, dict) or not answer.get("ok", False):
        raise RuntimeError("stage %s failed: %r" % (stage, answer))
    return answer


# --- the body: pieces joined into one mesh ------------------------------------


def euler_matrix(degrees):
    """[pitch up, roll right, yaw left] in degrees, about the world's axes,
    for a creature facing Blender's -Y: yaw about Z, then pitch, then roll."""
    pitch, roll, yaw = (math.radians(value) for value in degrees)
    return Matrix.Rotation(yaw, 3, "Z") @ Matrix.Rotation(-pitch, 3, "X") @ Matrix.Rotation(roll, 3, "Y")


def new_object(name, bm):
    mesh = bpy.data.meshes.new(name)
    bm.to_mesh(mesh)
    bm.free()
    obj = bpy.data.objects.new(name, mesh)
    bpy.context.scene.collection.objects.link(obj)
    return obj


def ellipsoid(name, centre, radii, segments, rings, rotate):
    bm = bmesh.new()
    bmesh.ops.create_uvsphere(bm, u_segments=segments, v_segments=rings, radius=1.0)
    turn = euler_matrix(rotate)
    for vert in bm.verts:
        vert.co = turn @ Vector((vert.co.x * radii[0], vert.co.y * radii[1], vert.co.z * radii[2])) + centre
    return new_object(name, bm)


def box(name, centre, size, rotate):
    bm = bmesh.new()
    bmesh.ops.create_cube(bm, size=1.0)
    turn = euler_matrix(rotate)
    for vert in bm.verts:
        vert.co = turn @ Vector((vert.co.x * size[0], vert.co.y * size[1], vert.co.z * size[2])) + centre
    return new_object(name, bm)


def tube(name, start, end, radius_start, radius_end, segments):
    """A capped tube (a cone when the radii differ) from `start` to `end`."""
    axis = end - start
    bm = bmesh.new()
    bmesh.ops.create_cone(bm, cap_ends=True, cap_tris=False, segments=segments,
                          radius1=radius_start, radius2=radius_end, depth=axis.length)
    rotation = Vector((0, 0, 1)).rotation_difference(axis.normalized()).to_matrix().to_4x4()
    bmesh.ops.transform(bm, matrix=Matrix.Translation((start + end) * 0.5) @ rotation, verts=bm.verts)
    return new_object(name, bm)


def mirrored(point, side):
    return Vector((point[0] * side, point[1], point[2]))


def limb(name, points, radii, sides, mitre=False):
    """One closed, unbroken limb: a ring of `sides` corners at every point
    (a corner on top), each ring square to the bend there, quads between
    rings, a cap at the first ring (buried in the body) and the last point a
    tip when its radius is 0. With `mitre`, a ring at a bend is stretched
    into the bend by 1 / cos(half the bend), so each limb meeting there keeps
    its inner side's full width measured square to itself (a ring in the
    bisector plane of the swarmling's 117-degree knee, unstretched, left both
    limbs half as wide at the knee). Answers the object and, per face, the
    index of the segment it belongs to (the cap is segment 0)."""
    bm = bmesh.new()
    rings = []
    faces = []
    last = len(points) - 1
    for index, point in enumerate(points):
        if index == last and radii[index] <= 0.0:
            rings.append([bm.verts.new(point)])
            continue
        before = (point - points[index - 1]).normalized() if index > 0 else None
        after = (points[index + 1] - point).normalized() if index < last else None
        normal = ((before or after) + (after or before)).normalized()
        up = Vector((0, 0, 1)) - normal * normal.z
        if up.length < 1e-4:
            up = Vector((0, 1, 0)) - normal * normal.y
        up.normalize()
        across = normal.cross(up)
        bend = None
        stretch = 1.0
        if mitre and before is not None and after is not None and (after - before).length > 1e-6:
            bend = (after - before).normalized()
            stretch = 1.0 / max(math.cos(before.angle(after) * 0.5), 0.25)
        ring = []
        for corner in range(sides):
            angle = 2.0 * math.pi * corner / sides
            offset = (up * math.cos(angle) + across * math.sin(angle)) * radii[index]
            # Only the inside of the bend: the outside keeps its corner where
            # the model's rounded knee has its top (a full mitre pushed the
            # knee 1.9 radii up, spikier and taller than the model).
            if bend is not None and offset.dot(bend) > 0:
                offset = offset + bend * (offset.dot(bend) * (stretch - 1.0))
            ring.append(bm.verts.new(point + offset))
        rings.append(ring)
    faces.append((bm.faces.new(list(reversed(rings[0]))), 0))
    for segment in range(last):
        first, second = rings[segment], rings[segment + 1]
        for corner in range(sides):
            following = (corner + 1) % sides
            if len(second) == 1:
                faces.append((bm.faces.new((first[corner], first[following], second[0])), segment))
            else:
                faces.append((bm.faces.new((first[corner], first[following], second[following], second[corner])), segment))
    bmesh.ops.recalc_face_normals(bm, faces=bm.faces)
    bm.faces.index_update()
    segments = [0] * len(bm.faces)
    for face, segment in faces:
        segments[face.index] = segment
    return new_object(name, bm), segments


def tag_faces(obj, part):
    """`part` for every face, or a list with one per face."""
    attribute = obj.data.attributes.get(PART_ATTRIBUTE) or obj.data.attributes.new(PART_ATTRIBUTE, "INT", "FACE")
    for index, item in enumerate(attribute.data):
        item.value = part[index] if isinstance(part, list) else part


def clean(obj):
    """No doubled vertices, no lone edges or vertices, normals outward."""
    bm = bmesh.new()
    bm.from_mesh(obj.data)
    bmesh.ops.remove_doubles(bm, verts=bm.verts, dist=0.0005)
    bmesh.ops.delete(bm, geom=[edge for edge in bm.edges if not edge.link_faces], context="EDGES")
    bmesh.ops.delete(bm, geom=[vert for vert in bm.verts if not vert.link_faces], context="VERTS")
    bmesh.ops.recalc_face_normals(bm, faces=bm.faces)
    bm.to_mesh(obj.data)
    bm.free()
    obj.data.update()


def build_body():
    """Every part and leg piece, joined onto the first part; answers the
    mesh object and the part table (index -> name, bone, material)."""
    lib.ensure_object_mode()
    lib.clear_scene()
    parts = []  # (name, bone, material); a leg piece's bone has no side yet
    pieces = []

    def part_index(name, bone, material):
        index = next((i for i, part in enumerate(parts) if part[0] == name), None)
        if index is None:
            parts.append((name, bone, material))
            index = len(parts) - 1
        return index

    def add(obj, name, bone, material):
        tag_faces(obj, part_index(name, bone, material))
        pieces.append(obj)

    for part in spec["parts"]:
        sides = (1, -1) if part.get("mirror", False) else (1,)
        for side in sides:
            kind = part["kind"]
            label = part["name"] + ("" if len(sides) == 1 else (".L" if side > 0 else ".R"))
            rotate = part.get("rotate", [0, 0, 0])
            if kind == "ellipsoid":
                obj = ellipsoid(label, mirrored(part["centre"], side), part["radii"], part.get("segments", 8), part.get("rings", 6), rotate)
            elif kind == "box":
                obj = box(label, mirrored(part["centre"], side), part["size"], rotate)
            elif kind == "tube":
                obj = tube(label, mirrored(part["from"], side), mirrored(part["to"], side), part["radius"][0], part["radius"][1], part.get("segments", 6))
            else:
                raise ValueError("no part kind %r (ellipsoid, box, tube)" % kind)
            add(obj, part["name"], part["bone"], part["material"])
    shape = spec["leg_shape"]
    for leg in spec["legs"]:
        for side in (1, -1):
            hip, knee, foot = (mirrored(leg[key], side) for key in ("hip", "knee", "foot"))
            # hip -> a ring above the knee -> the knee's knob -> a ring below
            # it -> the claw. Segments 0-1 follow the thigh, 2-3 the shin:
            # the knob's ring is shared, half and half.
            thigh_axis = (knee - hip).normalized()
            shin_axis = (foot - knee).normalized()
            # The rings either side of the knee stand far enough from it that
            # they cannot meet on the inside of the bend: a ring of radius r
            # clears the other at r / tan(half the knee's angle). Closer, a
            # spider knee folded two faces onto each other (a closed mesh's
            # shadow culls back faces, and a fold is not closed).
            knee_angle = math.acos(max(-1.0, min(1.0, (-thigh_axis).dot(shin_axis))))
            if shape.get("knee", "knob") == "single":
                # One ring at the knee, square to the bend, shared by the
                # thigh and the shin: nothing either side of it to fold.
                points = [hip, knee, foot]
                radii = [shape["thigh_radius"][0], shape["knee_cap"], shape["shin_radius"][1]]
                shin_from = 1
            else:
                clear = max(shape["knee_cap"], shape["thigh_radius"][1], shape["shin_radius"][0]) / math.tan(knee_angle * 0.5) * 1.25
                before = min(max(clear, shape["knee_cap"]), (knee - hip).length * 0.4)
                after = min(max(clear, shape["knee_cap"] * 1.4), (foot - knee).length * 0.4)
                points = [hip, knee - thigh_axis * before, knee, knee + shin_axis * after, foot]
                radii = [shape["thigh_radius"][0], shape["thigh_radius"][1], shape["knee_cap"], shape["shin_radius"][0], shape["shin_radius"][1]]
                shin_from = 2
            obj, segments = limb("leg" + leg["name"], points, radii, shape["segments"], mitre=shin_from == 1)
            thigh = part_index("thigh" + leg["name"], "thigh" + leg["name"], shape["thigh_material"])
            shin = part_index("shin" + leg["name"], "shin" + leg["name"], shape["shin_material"])
            tag_faces(obj, [thigh if segment < shin_from else shin for segment in segments])
            pieces.append(obj)
    body = pieces[0]
    body.name = NAME
    body.data.name = NAME
    others = pieces[1:]
    if spec.get("join", "union") == "pieces":
        # A level of detail keeps its pieces: one mesh of closed parts that
        # meet where they cross. Two closed parts draw exactly the union's
        # seam, and the union's cut costs triangles where they meet (542
        # against 308 for the swarmling's mid level). Every piece is built
        # mirrored or on the middle, so nothing needs symmetrizing.
        lib.set_active(body)
        for obj in others:
            obj.select_set(True)
        bpy.ops.object.join()
        body["zigame_parts"] = len(pieces)
    else:
        collection = bpy.data.collections.new("zigame_parts")
        bpy.context.scene.collection.children.link(collection)
        for obj in others:
            bpy.context.scene.collection.objects.unlink(obj)
            collection.objects.link(obj)
        lib.set_active(body)
        union = body.modifiers.new("Parts", "BOOLEAN")
        union.operation = "UNION"
        union.solver = "EXACT"
        union.operand_type = "COLLECTION"
        union.collection = collection
        bpy.ops.object.modifier_apply(modifier=union.name)
        for obj in others:
            mesh = obj.data
            bpy.data.objects.remove(obj, do_unlink=True)
            bpy.data.meshes.remove(mesh)
        bpy.data.collections.remove(collection)
        # The union's cut is not exactly mirrored: the left half becomes the
        # right's mirror, and the cut's n-gons become triangles.
        bpy.ops.object.mode_set(mode="EDIT")
        bpy.ops.mesh.select_all(action="SELECT")
        bpy.ops.mesh.symmetrize(direction="POSITIVE_X", threshold=0.0005)
        bpy.ops.mesh.select_all(action="DESELECT")
        bpy.ops.object.mode_set(mode="OBJECT")
    bm = bmesh.new()
    bm.from_mesh(body.data)
    bmesh.ops.triangulate(bm, faces=[face for face in bm.faces if len(face.verts) > 4], quad_method="BEAUTY", ngon_method="BEAUTY")
    bm.to_mesh(body.data)
    bm.free()
    clean(body)
    counts = {}
    attribute = body.data.attributes.get(PART_ATTRIBUTE)
    for item in attribute.data:
        name = parts[item.value][0] if 0 <= item.value < len(parts) else "?"
        counts[name] = counts.get(name, 0) + 1
    holes = []
    return body, parts, {"ok": True, "object": body.name, "pieces": len(pieces), "faces": len(body.data.polygons),
                         "triangles": triangles(body), "non_manifold_edges": non_manifold(body, holes), "non_manifold_at": holes, "faces_per_part": counts}


def triangles(obj):
    return sum(len(poly.vertices) - 2 for poly in obj.data.polygons)


def non_manifold(obj, where=None):
    bm = bmesh.new()
    bm.from_mesh(obj.data)
    edges = [edge for edge in bm.edges if not edge.is_manifold]
    if where is not None:
        where.extend([[round(value, 3) for value in (edge.verts[0].co + edge.verts[1].co) * 0.5] + [len(edge.link_faces)] for edge in edges[:12]])
    bm.free()
    return len(edges)


# --- UVs: one per vertex ------------------------------------------------------


def project_uvs(body):
    """A top-down projection over the body's footprint: every vertex has one
    UV, so the exporter splits no vertex for it."""
    mesh = body.data
    while mesh.uv_layers:
        mesh.uv_layers.remove(mesh.uv_layers[0])
    layer = mesh.uv_layers.new(name="UVMap")
    low, high = lib.world_bounds(body)
    span = max(high.x - low.x, high.y - low.y, 1e-4)
    for loop in mesh.loops:
        co = mesh.vertices[loop.vertex_index].co
        layer.data[loop.index].uv = ((co.x - low.x) / span, (co.y - low.y) / span)
    return {"ok": True, "uv_layer": layer.name, "kind": "top-down projection"}


# --- materials and paint -------------------------------------------------------


def make_material(key, description):
    name = NAME + "_" + key
    material = bpy.data.materials.get(name) or bpy.data.materials.new(name)
    material.use_nodes = True
    rgb = description["color"]
    principled = next((node for node in material.node_tree.nodes if node.type == "BSDF_PRINCIPLED"), None)
    if principled is not None:
        principled.inputs["Base Color"].default_value = (rgb[0], rgb[1], rgb[2], 1.0)
        principled.inputs["Metallic"].default_value = description.get("metallic", 0.0)
        principled.inputs["Roughness"].default_value = description.get("roughness", 0.5)
        emission = description.get("emission")
        if emission is not None:
            principled.inputs["Emission Color"].default_value = (emission[0], emission[1], emission[2], 1.0)
            principled.inputs["Emission Strength"].default_value = description.get("strength", 1.0)
    # A closed body: one-sided in the glTF (an entity's draw culls its back).
    material.use_backface_culling = True
    # What Workbench (the pipeline's renders) shows.
    material.diffuse_color = (rgb[0], rgb[1], rgb[2], 1.0)
    material.metallic = description.get("metallic", 0.0)
    material.roughness = description.get("roughness", 0.5)
    return material


def paint(body, parts):
    lib.ensure_object_mode()
    mesh = body.data
    mesh.materials.clear()
    slots = {}
    for key, description in spec["materials"].items():
        mesh.materials.append(make_material(key, description))
        slots[key] = len(mesh.materials) - 1
    attribute = mesh.attributes.get(PART_ATTRIBUTE)
    counts = {key: 0 for key in slots}
    for poly in mesh.polygons:
        name, _bone, material = parts[attribute.data[poly.index].value]
        for rule in spec.get("paint", []):
            if rule["part"] != name:
                continue
            if "up" in rule and poly.normal.z <= rule["up"]:
                continue
            if "behind" in rule and poly.center.y <= rule["behind"]:
                continue
            material = rule["material"]
        poly.material_index = slots[material]
        counts[material] += 1
    mesh.update()
    return {"ok": True, "faces_per_material": counts, "materials": [slot.material.name for slot in body.material_slots]}


# --- the rig and its weights ---------------------------------------------------


def side_of(x):
    return "L" if x >= 0 else "R"


def build_rig(body):
    lib.ensure_object_mode()
    rig_name = NAME + "Rig"
    armature = bpy.data.armatures.new(rig_name)
    rig = bpy.data.objects.new(rig_name, armature)
    bpy.context.scene.collection.objects.link(rig)
    lib.set_active(rig)
    bpy.ops.object.mode_set(mode="EDIT")
    bones = {}

    def bone(name, head, tail, parent=None, deform=True, connect=False):
        edit = armature.edit_bones.new(name)
        edit.head = Vector(head)
        edit.tail = Vector(tail)
        edit.roll = 0.0
        edit.use_deform = deform
        if parent is not None:
            edit.parent = bones[parent]
            edit.use_connect = connect
        bones[name] = edit
        return edit

    thorax = next(part for part in spec["parts"] if part["bone"] == "body")
    head_part = next(part for part in spec["parts"] if part["bone"] == "head")
    abdomen = next(part for part in spec["parts"] if part["bone"] == "abdomen")
    centre = Vector(thorax["centre"])
    bone("root", (0, 0, 0), (0, -0.15, 0), deform=False)
    bone("body", centre, centre + Vector((0, -0.12, 0)), "root")
    neck = centre + Vector((0, -thorax["radii"][1] * 0.85, -0.01))
    bone("head", neck, Vector(head_part["centre"]) + Vector((0, -head_part["radii"][1], 0)), "body")
    waist = centre + Vector((0, thorax["radii"][1] * 0.6, 0.02))
    tip = Vector(abdomen["centre"]) + euler_matrix(abdomen.get("rotate", [0, 0, 0])) @ Vector((0, abdomen["radii"][1], 0))
    bone("abdomen", waist, tip, "body")
    for leg in spec["legs"]:
        for sign, side in ((1, "L"), (-1, "R")):
            hip, knee, foot = (mirrored(leg[key], sign) for key in ("hip", "knee", "foot"))
            name = leg["name"] + "." + side
            bone("thigh" + name, hip, knee, "body")
            bone("shin" + name, knee, foot, "thigh" + name, connect=True)
            outward = Vector((foot.x - hip.x, foot.y - hip.y, 0)).normalized()
            bone("foot" + name, foot, foot + outward * 0.05, "shin" + name, deform=False, connect=True)
    bpy.ops.object.mode_set(mode="OBJECT")
    rig.data.display_type = "STICK"
    return rig


def skin(body, rig, parts):
    """Rigid weights: a vertex follows the bones of the parts its faces came
    from, shared equally where parts meet; a leg piece follows its side's
    bone (the mesh was mirrored, so the side is the vertex's)."""
    lib.ensure_object_mode()
    mesh = body.data
    attribute = mesh.attributes.get(PART_ATTRIBUTE)
    for group in list(body.vertex_groups):
        body.vertex_groups.remove(group)
    groups = {}
    for bone in rig.data.bones:
        if bone.use_deform:
            groups[bone.name] = body.vertex_groups.new(name=bone.name)
    leg_bones = {"thigh" + leg["name"] for leg in spec["legs"]} | {"shin" + leg["name"] for leg in spec["legs"]}
    owners = [dict() for _ in mesh.vertices]
    for poly in mesh.polygons:
        _name, bone, _material = parts[attribute.data[poly.index].value]
        for vertex in poly.vertices:
            name = bone
            if bone in leg_bones:
                name = bone + "." + side_of(mesh.vertices[vertex].co.x)
            owners[vertex][name] = owners[vertex].get(name, 0) + 1
    most = 0
    for index, owner in enumerate(owners):
        names = sorted(owner)
        most = max(most, len(names))
        for name in names[:4]:
            groups[name].add([index], 1.0 / min(len(names), 4), "REPLACE")
    modifier = body.modifiers.new("Armature", "ARMATURE")
    modifier.object = rig
    body.parent = rig
    body.matrix_parent_inverse = rig.matrix_world.inverted()
    return {"ok": most <= 4, "max_influences": most, "deform_bones": len(groups), "bones": len(rig.data.bones)}


# --- clips ---------------------------------------------------------------------


class Pose:
    """The rig's rest frames and a solver that turns a creature pose (root
    offset, body/head/abdomen turns, where every claw stands) into every
    bone's armature-space matrix, then into the local `matrix_basis` Blender
    keys: basis = rest^-1 @ parent_rest @ parent_pose^-1 @ pose."""

    def __init__(self, rig):
        self.rig = rig
        self.rest = {bone.name: bone.matrix_local.copy() for bone in rig.data.bones}
        self.parent = {bone.name: (bone.parent.name if bone.parent else None) for bone in rig.data.bones}
        self.legs = []
        for leg in spec["legs"]:
            for side in ("L", "R"):
                name = leg["name"] + "." + side
                hip = self.rest["thigh" + name].translation.copy()
                knee = self.rest["shin" + name].translation.copy()
                foot = self.rest["foot" + name].translation.copy()
                axis = (foot - hip).normalized()
                pole = (knee - hip) - axis * (knee - hip).dot(axis)
                self.legs.append({
                    "name": name, "hip": hip, "foot": foot, "pole": pole.normalized(),
                    "thigh": (knee - hip).length, "shin": (foot - knee).length,
                })
        for pose_bone in rig.pose.bones:
            pose_bone.rotation_mode = "QUATERNION"
        self.previous = {}

    def leg(self, name):
        return next(leg for leg in self.legs if leg["name"] == name)

    def solve(self, root=(0, 0, 0), body_loc=(0, 0, 0), body_rot=(0, 0, 0), head_rot=(0, 0, 0), abdomen_rot=(0, 0, 0), feet=None):
        """`feet` maps a leg name to where its claw stands (world); a leg not
        named stands where it stands at rest, carried by the root."""
        rest = self.rest
        poses = {}
        root_m = Matrix.Translation(Vector(root))
        poses["root"] = root_m @ rest["root"]

        def about(point, turn):
            return Matrix.Translation(point) @ turn.to_4x4() @ Matrix.Translation(-point)

        body_pivot = rest["body"].translation
        poses["body"] = root_m @ Matrix.Translation(Vector(body_loc)) @ about(body_pivot, euler_matrix(body_rot)) @ rest["body"]
        delta = poses["body"] @ rest["body"].inverted()
        poses["head"] = delta @ about(rest["head"].translation, euler_matrix(head_rot)) @ rest["head"]
        poses["abdomen"] = delta @ about(rest["abdomen"].translation, euler_matrix(abdomen_rot)) @ rest["abdomen"]
        delta3 = delta.to_3x3()
        reached = {}
        for leg in self.legs:
            name = leg["name"]
            target = Vector(feet[name]) if feet and name in feet else leg["foot"] + Vector(root)
            hip = delta @ leg["hip"]
            knee = solve_knee(hip, target, leg["thigh"], leg["shin"], delta3 @ leg["pole"])
            thigh = aimed(delta3 @ rest["thigh" + name].to_3x3(), hip, knee - hip)
            poses["thigh" + name] = thigh
            follow = thigh.to_3x3() @ rest["thigh" + name].to_3x3().inverted() @ rest["shin" + name].to_3x3()
            shin = aimed(follow, knee, target - knee)
            poses["shin" + name] = shin
            poses["foot" + name] = shin @ rest["shin" + name].inverted() @ rest["foot" + name]
            reached[name] = (poses["foot" + name].translation - target).length
        return poses, reached

    def key(self, poses, frame):
        """Key every bone's local rotation and location at `frame`, each
        quaternion on the same side as the last one keyed (no flip for the
        exporter's interpolation to swing through)."""
        for pose_bone in self.rig.pose.bones:
            name = pose_bone.name
            parent = self.parent[name]
            if parent is None:
                basis = self.rest[name].inverted() @ poses[name]
            else:
                basis = self.rest[name].inverted() @ self.rest[parent] @ poses[parent].inverted() @ poses[name]
            location, rotation, _scale = basis.decompose()
            last = self.previous.get(name)
            if last is not None and last.dot(rotation) < 0:
                rotation = Quaternion((-rotation.w, -rotation.x, -rotation.y, -rotation.z))
            self.previous[name] = rotation.copy()
            pose_bone.rotation_quaternion = rotation
            pose_bone.location = location if not pose_bone.bone.use_connect else Vector((0, 0, 0))
            pose_bone.scale = (1, 1, 1)
            pose_bone.keyframe_insert(data_path="rotation_quaternion", frame=frame)
            pose_bone.keyframe_insert(data_path="location", frame=frame)

    def rest_pose(self):
        for pose_bone in self.rig.pose.bones:
            pose_bone.rotation_quaternion = Quaternion()
            pose_bone.location = (0, 0, 0)
            pose_bone.scale = (1, 1, 1)
        self.previous = {}


def solve_knee(hip, foot, thigh, shin, pole):
    """Two-bone IK: the knee on the circle the two lengths allow, on the
    pole's side."""
    span = foot - hip
    length = min(max(span.length, abs(thigh - shin) + 1e-4), (thigh + shin) * 0.9995)
    axis = span.normalized()
    along = (thigh * thigh - shin * shin + length * length) / (2 * length)
    up = math.sqrt(max(thigh * thigh - along * along, 0.0))
    away = pole - axis * pole.dot(axis)
    if away.length < 1e-6:
        away = Vector((0, 0, 1)) - axis * axis.z
    return hip + axis * along + away.normalized() * up


def aimed(frame3, head, direction):
    """A bone's matrix: `frame3` swung (no twist) so its Y axis points along
    `direction`, its head at `head`."""
    swing = frame3.col[1].rotation_difference(direction.normalized()).to_matrix()
    matrix = (swing @ frame3).to_4x4()
    matrix.translation = head
    return matrix


def new_action(rig, name):
    old = bpy.data.actions.get(name)
    if old is not None:
        bpy.data.actions.remove(old)
    action = bpy.data.actions.new(name)
    action.use_fake_user = True
    lib.assign_action(rig, action)
    return action


def finish_action(rig, action, frames):
    lib.assign_action(rig, action)
    for fcurve in lib.action_fcurves(action):
        for point in fcurve.keyframe_points:
            point.interpolation = "LINEAR"
        fcurve.update()
    lib.set_action_frame_range(action, 0, frames)


def eased(t, ease):
    if ease == "in":
        return t * t
    if ease == "out":
        return 1.0 - (1.0 - t) * (1.0 - t)
    if ease == "smooth":
        return t * t * (3.0 - 2.0 * t)
    return t


def walk_clip(pose, clip, travel):
    """The tripod gait: each claw planted half a gait cycle (moving back
    under the body at the walking speed) and swinging forward the other
    half, lifted `lift` m; the root carried `travel` m along -Y over the
    clip, so a planted claw stands still in the world."""
    frames = int(clip["frames"])
    periods = int(clip.get("periods", 2))
    period = frames / periods
    stroke = travel / periods / 2.0
    lift = float(clip.get("lift", 0.08))
    groups = clip["groups"]
    lag = {name: 0.0 for name in groups["a"]}
    lag.update({name: 0.5 for name in groups["b"]})
    action = new_action(pose.rig, clip["name"])
    worst = 0.0
    for frame in range(frames + 1):
        root = Vector((0, -travel * frame / frames, 0))
        cycle = frame / period
        feet = {}
        for leg in pose.legs:
            local = (cycle + lag[leg["name"]]) % 1.0
            if local < 0.5:
                # planted: from half a stroke ahead to half a stroke behind
                offset = -stroke * 0.5 + stroke * (local / 0.5)
                height = 0.0
            else:
                # swinging: off the ground at once (within 2 cm counts as
                # planted to the animation check), forward, then down
                t = (local - 0.5) / 0.5
                offset = stroke * 0.5 - stroke * (t * t * (3.0 - 2.0 * t))
                height = lift * min(1.0, 3.0 * math.sin(math.pi * t))
            feet[leg["name"]] = leg["foot"] + root + Vector((0, offset, height))
        step = 2.0 * math.pi * cycle
        bob = -float(clip.get("bob", 0.01)) * (1.0 - math.cos(2.0 * step)) * 0.5
        body_rot = (float(clip.get("pitch", 0)) * math.sin(2.0 * step), float(clip.get("roll", 0)) * math.sin(step), 0.0)
        head_rot = (0.0, 0.0, -float(clip.get("head_yaw", 0)) * math.sin(step))
        abdomen_rot = (float(clip.get("abdomen_pitch", 0)) * math.sin(2.0 * step - 1.0), 0.0, float(clip.get("head_yaw", 0)) * math.sin(step - 0.6))
        poses, reached = pose.solve(root=root, body_loc=(0, 0, bob), body_rot=body_rot, head_rot=head_rot, abdomen_rot=abdomen_rot, feet=feet)
        worst = max([worst] + list(reached.values()))
        pose.key(poses, frame)
    finish_action(pose.rig, action, frames)
    return {"name": clip["name"], "frames": frames, "seconds": round(frames / FPS, 4), "root_motion": round(travel, 4), "stroke": round(stroke, 4), "claw_off_target": round(worst, 5)}


def lerp(first, second, t):
    return [first[axis] + (second[axis] - first[axis]) * t for axis in range(len(first))]


def keyed_clip(pose, clip):
    keys = sorted(clip["keys"], key=lambda key: key["frame"])
    frames = int(clip["frames"])
    if keys[0]["frame"] != 0 or keys[-1]["frame"] != frames:
        raise ValueError("%s: keys must start on frame 0 and end on frame %d" % (clip["name"], frames))

    def field(key, part, what):
        return list((key.get(part) or {}).get(what, [0, 0, 0]))

    action = new_action(pose.rig, clip["name"])
    worst = 0.0
    for frame in range(frames + 1):
        index = max(i for i, key in enumerate(keys) if key["frame"] <= frame)
        after = min(index + 1, len(keys) - 1)
        span = max(keys[after]["frame"] - keys[index]["frame"], 1)
        t = 0.0 if after == index else eased((frame - keys[index]["frame"]) / span, keys[after].get("ease", "linear"))
        first, second = keys[index], keys[after]
        feet = {}
        for leg in pose.legs:
            name = leg["name"]
            start = (first.get("feet") or {}).get(name, [0, 0, 0])
            end = (second.get("feet") or {}).get(name, [0, 0, 0])
            feet[name] = leg["foot"] + Vector(lerp(start, end, t))
        poses, reached = pose.solve(
            body_loc=lerp(field(first, "body", "loc"), field(second, "body", "loc"), t),
            body_rot=lerp(field(first, "body", "rot"), field(second, "body", "rot"), t),
            head_rot=lerp(field(first, "head", "rot"), field(second, "head", "rot"), t),
            abdomen_rot=lerp(field(first, "abdomen", "rot"), field(second, "abdomen", "rot"), t),
            feet=feet,
        )
        worst = max([worst] + list(reached.values()))
        pose.key(poses, frame)
    finish_action(pose.rig, action, frames)
    return {"name": clip["name"], "frames": frames, "seconds": round(frames / FPS, 4), "keys": len(keys), "claw_off_target": round(worst, 5)}


def drawn_height(body, rig, names):
    """The height of every vertex over every frame of these clips with the
    root's travel taken out -- the box a crowd's bake measures and scales to
    `unit_height`."""
    scene = bpy.context.scene
    depsgraph = bpy.context.evaluated_depsgraph_get()
    low, high = math.inf, -math.inf
    for name in names:
        action = bpy.data.actions[name]
        lib.assign_action(rig, action)
        first, last = lib.action_frame_range(action)
        for frame in range(int(first), int(last)):
            scene.frame_set(frame)
            depsgraph.update()
            evaluated = body.evaluated_get(depsgraph)
            mesh = evaluated.to_mesh()
            for vertex in mesh.vertices:
                z = (evaluated.matrix_world @ vertex.co).z
                low = min(low, z)
                high = max(high, z)
            evaluated.to_mesh_clear()
    return high - low


def clips(body, rig):
    lib.ensure_object_mode()
    scene = bpy.context.scene
    scene.render.fps = FPS
    scene.render.fps_base = 1.0
    for action in list(bpy.data.actions):
        bpy.data.actions.remove(action)
    if rig.animation_data is None:
        rig.animation_data_create()
    lib.set_active(rig)
    pose = Pose(rig)
    crowd = spec.get("crowd", {})
    unit_height = float(crowd.get("unit_height", 0.7))
    cycle_metres = float(crowd.get("walk_cycle_metres", 1.2))
    low, high = lib.world_bounds(body)
    height = high.z - low.z
    made = []
    walk_spec = next((clip for clip in spec["clips"] if clip["kind"] == "walk"), None)
    for clip in spec["clips"]:
        pose.rest_pose()
        if clip["kind"] == "walk":
            made.append(walk_clip(pose, clip, cycle_metres * height / unit_height))
        else:
            made.append(keyed_clip(pose, clip))
    stride = None
    if walk_spec is not None:
        # The crowd scales the model by unit_height / the height its walk and
        # idle reach: walk once more at the travel that height asks for. A
        # level of detail is drawn at the full creature's scale, so it is
        # given the full creature's travel when the caller has it.
        crowd_clips = [walk_spec["name"]] + [clip["name"] for clip in spec["clips"] if clip["name"] == "idle"]
        height = drawn_height(body, rig, crowd_clips)
        travel = cycle_metres * height / unit_height
        given = zigame.params.get("model_metres_per_cycle")
        if given is not None:
            travel = float(given)
        pose.rest_pose()
        made[spec["clips"].index(walk_spec)] = walk_clip(pose, walk_spec, travel)
        stride = {"drawn_height": round(height, 4), "unit_height": unit_height, "world_metres_per_cycle": round(cycle_metres, 4),
                  "model_metres_per_cycle": round(travel, 4), "travel_given": given is not None}
    # A claw under the ground is a pose to fix.
    under = []
    for clip in spec["clips"]:
        action = bpy.data.actions[clip["name"]]
        lib.assign_action(rig, action)
        for frame in range(int(clip["frames"]) + 1):
            scene.frame_set(frame)
            for leg in pose.legs:
                z = (rig.matrix_world @ rig.pose.bones["foot" + leg["name"]].head).z
                if z < -0.005:
                    under.append([clip["name"], frame, leg["name"], round(z, 4)])
    # The file rests in its bind pose with no clip on the rig: the mesh check
    # measures the mesh as modelled (symmetric), the exporter writes every
    # action by name.
    rig.animation_data.action = None
    pose.rest_pose()
    scene.frame_start = 0
    scene.frame_end = int(spec["clips"][0]["frames"])
    scene.frame_set(0)
    off = max(entry.get("claw_off_target", 0.0) for entry in made)
    return {"ok": not under and off < 0.002, "fps": FPS, "clips": made, "stride": stride, "claws_under_ground": under[:20]}


# --- the creature ----------------------------------------------------------------

results = {}
body, parts, results["body"] = build_body()
results["retopo"] = require(zigame.stage("retopo", {"object": NAME, "triangle_budget": spec.get("triangle_budget", 800)}), "retopo")
body = lib.find_mesh(NAME)
results["retopo"]["non_manifold_edges"] = non_manifold(body)
results["uvs"] = project_uvs(body)
results["paint"] = paint(body, parts)
rig = build_rig(body)
results["skin"] = skin(body, rig, parts)
results["clips"] = clips(body, rig)
body["zigame_triangle_budget"] = int(spec.get("triangle_budget", 800))
results["mesh"] = {"triangles": sum(len(poly.vertices) - 2 for poly in body.data.polygons), "vertices": len(body.data.vertices)}
zigame.result({"ok": all(isinstance(value, dict) and value.get("ok", True) for value in results.values()), "creature": NAME, "lod": LOD, "stages": results})
