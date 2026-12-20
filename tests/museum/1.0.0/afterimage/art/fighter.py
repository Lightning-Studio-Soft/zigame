# art/fighter.py -- one of Afterimage's fighters, made by zigame's art
# pipeline (docs/ASSETS.md -> "The art pipeline", docs/FIGHTING.md ->
# "Animation"). Run it with Blender through the engine:
#
#   zigame blender . run art/fighter.py --file art/rei.blend --params '{"character": "rei"}'
#   zigame blender . check mesh art/rei.blend
#   zigame blender . check rig art/rei.blend
#   zigame blender . check animation art/rei.blend
#   zigame blender . export art/rei.blend        (art/rei.blend.export.json says where)
#
# The character is DATA: art/<character>.json describes the body (`body`,
# the base_mesh stage's parameters; `triangle_budget`, the retopo stage's),
# what it wears (`dress`), its colours (`colors`, the materials stage's five
# regions; `paint`, more), and its `poses` and `clips`. This script runs the
# pipeline's own stages -- base_mesh, retopo, uvs, materials, rig -- with that
# description, and adds four steps a fighter needs on top:
#
#   dress   -- coat tails, armour, hair, eyes: solids (`ellipsoid`, `tube`,
#              `box`, `skirt`; `mirror` for a pair) joined to the body with an
#              exact boolean union, so the character stays ONE manifold piece
#              (the mesh check wants one), then made exactly symmetric;
#   paint   -- regions past the materials stage's five, each a rule picking
#              faces by dress `part`, materials `region`, and landmark bounds
#              (`above`, `below`, `inside_x`, `outside_x`, `front`, `back`):
#              flat colour materials AND the `Col` vertex colours the exporter
#              writes as COLOR_0 (toon masks; a lower alpha thins the outline);
#   weights -- a piece's `bones` (what it follows; a mirrored piece names its
#              left side's) or `"skin": "coat"` (tails that follow the hips at
#              the waist and the thighs toward the hem, never the hands);
#   clips   -- every clip the moves file names, at 60 frames a second, so a
#              clip frame IS a fight frame: the pose keyed on frame 5 is the
#              one the fight shows on the move's frame 5. A key names a `pose`
#              and changes it (`bones` replace, `add` adds degrees -- each bone
#              an XYZ Euler in its own space -- `hips` moves in metres, `feet`
#              plants a foot on a spot, null frees it); every frame is baked,
#              planted feet solved onto their spot (two-bone IK in the leg's
#              plane), so no clip slides a planted foot; a `walk` carries its
#              root one stride a cycle at the moves file's walking speed.
import json
import math
import os

import bmesh
import bpy
from mathutils import Euler, Matrix, Vector

lib = zigame.lib
character = zigame.params.get("character", "")
if not character:
    raise ValueError("give the character: --params '{\"character\": \"rei\"}'")
with open(os.path.join(zigame.project, "art", character + ".json"), "r", encoding="utf-8") as handle:
    spec = json.load(handle)

FPS = 60


def require(answer, stage):
    if not isinstance(answer, dict) or not answer.get("ok", False):
        raise RuntimeError("stage %s failed: %r" % (stage, answer))
    return answer


# --- dress: solids joined onto the body ---------------------------------------


def landmark(landmarks, key):
    if key not in landmarks:
        raise ValueError("no landmark %r (have %s)" % (key, ", ".join(sorted(landmarks))))
    return Vector(landmarks[key])


def place(landmarks, spec_point):
    """A point: [x, y, z] metres, or {"at": landmark, "offset": [x, y, z]}."""
    if isinstance(spec_point, dict):
        base = landmark(landmarks, spec_point["at"]) if "at" in spec_point else Vector((0, 0, 0))
        return base + Vector(spec_point.get("offset", (0, 0, 0)))
    return Vector(spec_point)


def mirrored(point, side):
    return Vector((point.x * side, point.y, point.z))


def new_object(name, bm):
    mesh = bpy.data.meshes.new(name)
    bm.to_mesh(mesh)
    bm.free()
    obj = bpy.data.objects.new(name, mesh)
    bpy.context.scene.collection.objects.link(obj)
    return obj


def ellipsoid(name, centre, radii, segments=16, rings=10):
    bm = bmesh.new()
    bmesh.ops.create_uvsphere(bm, u_segments=segments, v_segments=rings, radius=1.0)
    for vert in bm.verts:
        vert.co = Vector((vert.co.x * radii[0], vert.co.y * radii[1], vert.co.z * radii[2])) + centre
    return new_object(name, bm)


def tube(name, start, end, radius_start, radius_end, segments=12):
    """A capped cylinder (a cone when the radii differ) from `start` to `end`."""
    axis = end - start
    length = axis.length
    bm = bmesh.new()
    bmesh.ops.create_cone(bm, cap_ends=True, cap_tris=False, segments=segments,
                          radius1=radius_start, radius2=radius_end, depth=length)
    # create_cone is centred on the origin along +Z: radius1 at -Z.
    rotation = Vector((0, 0, 1)).rotation_difference(axis.normalized()).to_matrix().to_4x4()
    matrix = Matrix.Translation((start + end) * 0.5) @ rotation
    bmesh.ops.transform(bm, matrix=matrix, verts=bm.verts)
    return new_object(name, bm)


def box(name, centre, size):
    bm = bmesh.new()
    bmesh.ops.create_cube(bm, size=1.0)
    for vert in bm.verts:
        vert.co = Vector((vert.co.x * size[0], vert.co.y * size[1], vert.co.z * size[2])) + centre
    return new_object(name, bm)


def skirt(name, profile, arc_degrees, thickness, centre_y=0.0, segments=20):
    """Coat tails: a thick shell round the legs through `profile` (rings of
    (z, radius), top first), `arc_degrees` wide and centred behind (+Y,
    Blender's back), open at the front. Closed on every side, so it is a
    solid the boolean can join."""
    bm = bmesh.new()
    half = math.radians(arc_degrees) * 0.5
    outer = []
    inner = []
    rings = len(profile) - 1
    for ring in range(rings + 1):
        z, radius = profile[ring]
        outer_row = []
        inner_row = []
        for segment in range(segments + 1):
            angle = -half + 2 * half * segment / segments
            direction = Vector((math.sin(angle), math.cos(angle), 0))
            outer_row.append(bm.verts.new(Vector((0, centre_y, z)) + direction * radius))
            inner_row.append(bm.verts.new(Vector((0, centre_y, z)) + direction * (radius - thickness)))
        outer.append(outer_row)
        inner.append(inner_row)
    for ring in range(rings):
        for segment in range(segments):
            bm.faces.new((outer[ring][segment], outer[ring + 1][segment], outer[ring + 1][segment + 1], outer[ring][segment + 1]))
            bm.faces.new((inner[ring][segment + 1], inner[ring + 1][segment + 1], inner[ring + 1][segment], inner[ring][segment]))
    for segment in range(segments):
        # top and bottom rims
        bm.faces.new((outer[0][segment], outer[0][segment + 1], inner[0][segment + 1], inner[0][segment]))
        bm.faces.new((inner[rings][segment], inner[rings][segment + 1], outer[rings][segment + 1], outer[rings][segment]))
    for ring in range(rings):
        # the two front edges
        bm.faces.new((inner[ring][0], inner[ring + 1][0], outer[ring + 1][0], outer[ring][0]))
        bm.faces.new((outer[ring][segments], outer[ring + 1][segments], inner[ring + 1][segments], inner[ring][segments]))
    bmesh.ops.recalc_face_normals(bm, faces=bm.faces)
    return new_object(name, bm)


def build_piece(piece, landmarks, side):
    kind = piece["kind"]
    name = piece.get("name", kind) + ("" if side == 0 else (".L" if side > 0 else ".R"))
    sign = 1.0 if side >= 0 else -1.0
    if kind == "ellipsoid":
        return ellipsoid(name, mirrored(place(landmarks, piece["centre"]), sign), piece["radii"],
                         piece.get("segments", 16), piece.get("rings", 10))
    if kind == "tube":
        start = mirrored(place(landmarks, piece["from"]), sign)
        end = mirrored(place(landmarks, piece["to"]), sign)
        return tube(name, start, end, piece["radius"][0], piece["radius"][1], piece.get("segments", 12))
    if kind == "box":
        return box(name, mirrored(place(landmarks, piece["centre"]), sign), piece["size"])
    if kind == "skirt":
        # "profile": [[height, radius], ...], a height a number or
        # {"at": landmark, "offset": metres up}; subdivided `per_span` rings apart.
        points = []
        for height, radius in piece["profile"]:
            z = landmark(landmarks, height["at"]).z + height.get("offset", 0.0) if isinstance(height, dict) else float(height)
            points.append((z, float(radius)))
        per_span = int(piece.get("per_span", 2))
        profile = []
        for index in range(len(points) - 1):
            (z0, r0), (z1, r1) = points[index], points[index + 1]
            for step in range(per_span):
                t = step / per_span
                profile.append((z0 + (z1 - z0) * t, r0 + (r1 - r0) * t))
        profile.append(points[-1])
        return skirt(name, profile, piece["arc"], piece["thickness"], piece.get("centre_y", 0.0), piece.get("segments", 20))
    raise ValueError("no piece kind %r (ellipsoid, tube, box, skirt)" % kind)


PART_ATTRIBUTE = "zigame_part"


def tag_faces(obj, part):
    attribute = obj.data.attributes.get(PART_ATTRIBUTE)
    if attribute is None:
        attribute = obj.data.attributes.new(PART_ATTRIBUTE, "INT", "FACE")
    for item in attribute.data:
        item.value = part


def clean(obj):
    """What an exact boolean needs of its operand: no lone vertices or edges
    (the skin modifier leaves some at a chain vertex, the clavicle) and no
    doubled vertices -- one of them near the neck broke the union there."""
    bm = bmesh.new()
    bm.from_mesh(obj.data)
    bmesh.ops.remove_doubles(bm, verts=bm.verts, dist=0.0005)
    loose_edges = [edge for edge in bm.edges if not edge.link_faces]
    bmesh.ops.delete(bm, geom=loose_edges, context="EDGES")
    loose_verts = [vert for vert in bm.verts if not vert.link_faces]
    bmesh.ops.delete(bm, geom=loose_verts, context="VERTS")
    bmesh.ops.recalc_face_normals(bm, faces=bm.faces)
    bm.to_mesh(obj.data)
    bm.free()
    obj.data.update()


def dress(body, pieces):
    lib.ensure_object_mode()
    landmarks = dict(body.get("zigame_landmarks") or {})
    clean(body)
    tag_faces(body, 0)
    joined = []
    parts = {"body": 0}
    for index, piece in enumerate(pieces):
        part = index + 1
        parts[piece.get("name", piece["kind"])] = part
        sides = (1, -1) if piece.get("mirror", False) else (0,)
        for side in sides:
            obj = build_piece(piece, landmarks, side)
            tag_faces(obj, part)
            joined.append(obj)
    before = len(body.data.polygons)
    if joined:
        collection = bpy.data.collections.new("zigame_dress")
        bpy.context.scene.collection.children.link(collection)
        for obj in joined:
            bpy.context.scene.collection.objects.unlink(obj)
            collection.objects.link(obj)
        lib.set_active(body)
        union = body.modifiers.new("Dress", "BOOLEAN")
        union.operation = "UNION"
        union.solver = "EXACT"
        union.operand_type = "COLLECTION"
        union.collection = collection
        bpy.ops.object.modifier_apply(modifier=union.name)
        for obj in joined:
            mesh = obj.data
            bpy.data.objects.remove(obj, do_unlink=True)
            bpy.data.meshes.remove(mesh)
        bpy.data.collections.remove(collection)
        # The union's cut is not exactly mirrored (a centimetre here and
        # there where an intersection lands beside a vertex): make the left
        # half the right's mirror, and split the cut's n-gons into triangles.
        lib.set_active(body)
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
    # The part names ride on the object for the paint step.
    body["zigame_parts"] = parts
    counts = {}
    attribute = body.data.attributes.get(PART_ATTRIBUTE)
    if attribute is not None:
        for item in attribute.data:
            counts[item.value] = counts.get(item.value, 0) + 1
    return {"ok": True, "object": body.name, "pieces": len(joined), "faces_before": before,
            "faces": len(body.data.polygons), "faces_per_part": {str(k): v for k, v in sorted(counts.items())}, "parts": parts}


# --- paint: regions past the materials stage's five ---------------------------


def paint(body, rules):
    """Each rule: {"name", "color": [r,g,b], "alpha": 1.0, and what it covers:
    "part": a dress piece's name, and/or "region": the materials stage's
    region ("skin", "top", ...), and/or a box of landmarks: "above"/"below"
    (a landmark or z), "outside_x"/"inside_x" (metres from the middle),
    "front"/"back" (y beyond a value)}. Later rules win."""
    lib.ensure_object_mode()
    mesh = body.data
    landmarks = {key: Vector(value) for key, value in (body.get("zigame_landmarks") or {}).items()}
    parts = dict(body.get("zigame_parts") or {})
    attribute = mesh.attributes.get(PART_ATTRIBUTE)
    part_of = [item.value for item in attribute.data] if attribute is not None else [0] * len(mesh.polygons)
    region_names = [slot.material.name.split("_", 1)[-1] if slot.material else "" for slot in body.material_slots]

    def height(value):
        if isinstance(value, str):
            return landmarks[value].z
        if isinstance(value, dict):
            return landmarks[value["at"]].z + value.get("offset", 0.0)
        return float(value)

    materials = {}
    for rule in rules:
        material = bpy.data.materials.get(body.name + "_" + rule["name"]) or bpy.data.materials.new(body.name + "_" + rule["name"])
        material.use_nodes = True
        rgb = rule["color"]
        principled = next((node for node in material.node_tree.nodes if node.type == "BSDF_PRINCIPLED"), None)
        if principled is not None:
            principled.inputs["Base Color"].default_value = (rgb[0], rgb[1], rgb[2], 1.0)
            if "Roughness" in principled.inputs:
                principled.inputs["Roughness"].default_value = rule.get("roughness", 0.8)
            if "Metallic" in principled.inputs:
                principled.inputs["Metallic"].default_value = rule.get("metallic", 0.0)
        material.diffuse_color = (rgb[0], rgb[1], rgb[2], 1.0)
        if material.name not in [slot.material.name for slot in body.material_slots if slot.material]:
            mesh.materials.append(material)
        materials[rule["name"]] = [slot.material.name for slot in body.material_slots].index(material.name)

    color_layer = mesh.color_attributes.get("Col")
    if color_layer is None:
        color_layer = mesh.color_attributes.new(name="Col", type="BYTE_COLOR", domain="CORNER")
    counts = {rule["name"]: 0 for rule in rules}
    for poly in mesh.polygons:
        centre = body.matrix_world @ poly.center
        region = region_names[poly.material_index] if poly.material_index < len(region_names) else ""
        chosen = None
        for rule in rules:
            if "part" in rule and part_of[poly.index] != parts.get(rule["part"], -1):
                continue
            if "region" in rule and region != rule["region"]:
                continue
            if "above" in rule and centre.z <= height(rule["above"]):
                continue
            if "below" in rule and centre.z >= height(rule["below"]):
                continue
            if "outside_x" in rule and abs(centre.x) <= rule["outside_x"]:
                continue
            if "inside_x" in rule and abs(centre.x) >= rule["inside_x"]:
                continue
            if "front" in rule and centre.y >= rule["front"]:
                continue
            if "back" in rule and centre.y <= rule["back"]:
                continue
            chosen = rule
        if chosen is None:
            continue
        poly.material_index = materials[chosen["name"]]
        counts[chosen["name"]] += 1
        rgb = chosen["color"]
        alpha = chosen.get("alpha", 1.0)
        for loop_index in poly.loop_indices:
            color_layer.data[loop_index].color = (rgb[0], rgb[1], rgb[2], alpha)
    mesh.update()
    return {"ok": True, "object": body.name, "faces_per_rule": counts, "materials": [slot.material.name for slot in body.material_slots]}


# --- weights: what each dress piece follows -----------------------------------


def skin_dress(body, pieces):
    """After the rig stage's automatic weights: a piece that says which
    `bones` it follows keeps only those (renormalised; its heaviest if none
    is left); `"skin": "coat"` weights coat tails by height -- the hips at
    the waist, more and more the thigh on the same side toward the hem -- so
    tails hanging by the hands never follow the arms. At most 3 influences,
    each vertex summing to 1 (the rig check's rules)."""
    lib.ensure_object_mode()
    mesh = body.data
    attribute = mesh.attributes.get(PART_ATTRIBUTE)
    parts = dict(body.get("zigame_parts") or {})
    if attribute is None:
        return {"ok": True, "pieces": 0}
    landmarks = {key: Vector(value) for key, value in (body.get("zigame_landmarks") or {}).items()}
    group_index = {group.name: group.index for group in body.vertex_groups}
    vertex_part = {}
    for poly in mesh.polygons:
        part = attribute.data[poly.index].value
        if part == 0:
            continue
        for vertex in poly.vertices:
            vertex_part.setdefault(vertex, part)
    changed = {}
    for piece in pieces:
        part = parts.get(piece.get("name", piece["kind"]))
        if part is None or ("bones" not in piece and piece.get("skin") != "coat"):
            continue
        count = 0
        members = [index for index, vertex_piece in vertex_part.items() if vertex_piece == part]
        hem = min((body.matrix_world @ mesh.vertices[index].co).z for index in members) if members else 0.0
        waist = landmarks["pelvis"].z if "pelvis" in landmarks else hem + 0.5
        for vertex_index in members:
            vertex = mesh.vertices[vertex_index]
            if piece.get("skin") == "coat":
                world = body.matrix_world @ vertex.co
                down = max(0.0, min(1.0, (waist - world.z) / max(waist - hem, 1e-4)))
                left = max(0.0, min(1.0, 0.5 + world.x / 0.3))
                wanted = {"hips": 1.0 - 0.75 * down, "thigh.L": 0.75 * down * left, "thigh.R": 0.75 * down * (1.0 - left)}
            else:
                # A mirrored piece names its left side's bones: the right
                # side's vertices follow the `.R` twins.
                bones = piece["bones"]
                if (body.matrix_world @ vertex.co).x < 0:
                    bones = [name.replace(".L", ".R") for name in bones]
                current = {body.vertex_groups[g.group].name: g.weight for g in vertex.groups}
                wanted = {name: current.get(name, 0.0) for name in bones}
                if sum(wanted.values()) <= 1e-6:
                    wanted = {bones[0]: 1.0}
            wanted = {name: weight for name, weight in wanted.items() if weight > 1e-4}
            total = sum(wanted.values())
            for group in list(vertex.groups):
                body.vertex_groups[group.group].remove([vertex_index])
            for name, weight in wanted.items():
                body.vertex_groups[group_index[name]].add([vertex_index], weight / total, "REPLACE")
            count += 1
        changed[piece.get("name", piece["kind"])] = count
    most = max((sum(1 for g in v.groups if g.weight > 0) for v in mesh.vertices), default=0)
    return {"ok": most <= 4, "vertices_per_piece": changed, "max_influences": most}


# --- clips: poses keyed at 60 frames a second ---------------------------------


class Rig:
    def __init__(self, armature):
        self.armature = armature
        self.bones = armature.pose.bones
        for bone in self.bones:
            bone.rotation_mode = "XYZ"
        self.rest()
        self.update()
        self.rest_ankles = {side: self.world_head("foot." + side) for side in ("L", "R")}
        self.thigh = self.bones["thigh.L"].bone.length
        self.shin = self.bones["shin.L"].bone.length

    def update(self):
        bpy.context.view_layer.update()

    def world_head(self, name):
        return (self.armature.matrix_world @ self.bones[name].head).copy()

    def rest(self):
        for bone in self.bones:
            bone.rotation_euler = Euler((0, 0, 0))
            bone.location = (0, 0, 0)
            bone.scale = (1, 1, 1)

    def hips_location(self, world_offset):
        hips = self.bones["hips"]
        hips.location = hips.bone.matrix_local.to_3x3().inverted() @ Vector(world_offset)

    def solve_leg(self, side, target, hips_pitch, toe_pitch=0.0):
        """Two-bone IK in the leg's (Y, Z) plane: the ankle onto `target`, the
        knee forward, the foot level (plus `toe_pitch` degrees). A bone's
        world X angle `a` points a downward bone at (sin a, -cos a)."""
        hip = self.world_head("thigh." + side)
        delta = target - hip
        planar = Vector((delta.y, delta.z))
        reach = max(min(planar.length, (self.thigh + self.shin) * 0.9995), 1e-4)
        direction = math.atan2(delta.y, -delta.z)
        cos_hip = (self.thigh ** 2 + reach ** 2 - self.shin ** 2) / (2 * self.thigh * reach)
        cos_knee = (self.shin ** 2 + reach ** 2 - self.thigh ** 2) / (2 * self.shin * reach)
        hip_angle = math.acos(max(-1.0, min(1.0, cos_hip)))
        knee_angle = math.acos(max(-1.0, min(1.0, cos_knee)))
        thigh_world = direction - hip_angle
        shin_world = direction + knee_angle
        self.bones["thigh." + side].rotation_euler = Euler((thigh_world - hips_pitch, 0, 0))
        self.bones["shin." + side].rotation_euler = Euler((shin_world - thigh_world, 0, 0))
        self.bones["foot." + side].rotation_euler = Euler((-shin_world + math.radians(toe_pitch), 0, 0))


def merged_pose(poses, key):
    """A key's pose: its base pose, then `bones` replacing, `add` adding
    degrees, and `hips`, `hips_rot`, `feet`, `toes` replacing."""
    pose = json.loads(json.dumps(poses[key.get("pose", "rest")])) if key.get("pose", "rest") in poses else {}
    pose.setdefault("bones", {})
    pose.setdefault("feet", {})
    for name, value in (key.get("bones") or {}).items():
        pose["bones"][name] = value
    for name, value in (key.get("add") or {}).items():
        base = pose["bones"].get(name, [0, 0, 0])
        pose["bones"][name] = [base[axis] + value[axis] for axis in range(3)]
    for field in ("hips", "hips_rot", "toes"):
        if field in key:
            pose[field] = key[field]
    for side, value in (key.get("feet") or {}).items():
        if value is None:
            pose["feet"].pop(side, None)
        else:
            pose["feet"][side] = value
    return pose


def apply_pose(rig, pose, root=(0.0, 0.0, 0.0)):
    rig.rest()
    for name, degrees in pose.get("bones", {}).items():
        rig.bones[name].rotation_euler = Euler([math.radians(value) for value in degrees], "XYZ")
    hips_rot = pose.get("hips_rot", [0, 0, 0])
    rig.bones["hips"].rotation_euler = Euler([math.radians(value) for value in hips_rot], "XYZ")
    hips = pose.get("hips", [0, 0, 0])
    rig.hips_location((hips[0] + root[0], hips[1] + root[1], hips[2] + root[2]))
    rig.update()
    toes = pose.get("toes", {})
    for side, offset in pose.get("feet", {}).items():
        if hips_rot[1] != 0 or hips_rot[2] != 0:
            raise ValueError("a planted foot needs the hips turned about X only")
        target = rig.rest_ankles[side] + Vector(offset) + Vector((0, root[1], 0))
        rig.solve_leg(side, target, math.radians(hips_rot[0]), toes.get(side, 0.0) if isinstance(toes, dict) else 0.0)
    rig.update()


def key_all(rig, frame):
    for bone in rig.bones:
        bone.keyframe_insert(data_path="rotation_euler", frame=frame)
        bone.keyframe_insert(data_path="location", frame=frame)


def new_action(armature, name):
    old = bpy.data.actions.get(name)
    if old is not None:
        bpy.data.actions.remove(old)
    action = bpy.data.actions.new(name)
    action.use_fake_user = True
    lib.assign_action(armature, action)
    return action


def set_interpolation(armature, action, mode):
    lib.assign_action(armature, action)
    for fcurve in lib.action_fcurves(action):
        for point in fcurve.keyframe_points:
            point.interpolation = mode
        fcurve.update()


def resolved(rig, pose):
    """Every bone's Euler (radians) once the pose's planted feet are solved,
    and each foot's ankle (world) and pitch (degrees from level) as posed."""
    apply_pose(rig, pose)
    bones = {bone.name: list(bone.rotation_euler) for bone in rig.bones}
    ankles = {side: rig.world_head("foot." + side) for side in ("L", "R")}
    pitch = {}
    for side in ("L", "R"):
        # The leg chain turns about X only: the foot's pitch is the sum.
        total = bones["hips"][0] + bones["thigh." + side][0] + bones["shin." + side][0] + bones["foot." + side][0]
        pitch[side] = math.degrees(total)
    return bones, ankles, pitch


def eased(t, ease):
    if ease == "hold":
        return 0.0
    if ease == "in":
        return t * t
    if ease == "out":
        return 1.0 - (1.0 - t) * (1.0 - t)
    if ease == "smooth":
        return t * t * (3.0 - 2.0 * t)
    return t


def lerp_list(first, second, t):
    return [first[axis] + (second[axis] - first[axis]) * t for axis in range(len(first))]


def keyed_clip(rig, poses, clip):
    """Key poses, baked to EVERY frame: between two keys the bones and the
    hips are interpolated (`ease` on the later key: linear, in, out, smooth
    or hold), and a foot either key plants travels in a straight line from
    where it is to where it goes -- solved again on every frame -- so a
    standing foot never drifts and a foot coming down never swings through
    the floor on the way (interpolated leg angles did, by 15 cm)."""
    keys = sorted(clip["keys"], key=lambda key: key["frame"])
    if keys[0]["frame"] != 0 or keys[-1]["frame"] != clip["frames"]:
        raise ValueError("%s: keys must start on frame 0 and end on frame %d" % (clip["name"], clip["frames"]))
    merged = [merged_pose(poses, key) for key in keys]
    answers = [resolved(rig, pose) for pose in merged]
    solved = [answer[0] for answer in answers]
    ankles = [answer[1] for answer in answers]
    pitches = [answer[2] for answer in answers]
    action = new_action(rig.armature, clip["name"])
    for frame in range(int(clip["frames"]) + 1):
        index = max(i for i, key in enumerate(keys) if key["frame"] <= frame)
        if keys[index]["frame"] == frame or index == len(keys) - 1:
            apply_pose(rig, merged[index])
            key_all(rig, frame)
            continue
        after = index + 1
        span = keys[after]["frame"] - keys[index]["frame"]
        t = eased((frame - keys[index]["frame"]) / span, keys[after].get("ease", "linear"))
        first, second = merged[index], merged[after]
        pose = {"bones": {}, "feet": {}}
        for name in solved[index]:
            pose["bones"][name] = [math.degrees(value) for value in lerp_list(solved[index][name], solved[after][name], t)]
        pose["hips"] = lerp_list(first.get("hips", [0, 0, 0]), second.get("hips", [0, 0, 0]), t)
        pose["hips_rot"] = lerp_list(first.get("hips_rot", [0, 0, 0]), second.get("hips_rot", [0, 0, 0]), t)
        pose["bones"]["hips"] = pose["hips_rot"]
        pose["toes"] = {}
        for side in ("L", "R"):
            if side in first.get("feet", {}) or side in second.get("feet", {}):
                ankle = ankles[index][side].lerp(ankles[after][side], t)
                offset = ankle - rig.rest_ankles[side]
                pose["feet"][side] = [offset.x, offset.y, offset.z]
                pose["toes"][side] = pitches[index][side] + (pitches[after][side] - pitches[index][side]) * t
        apply_pose(rig, pose)
        key_all(rig, frame)
    set_interpolation(rig.armature, action, "LINEAR")
    lib.set_action_frame_range(action, 0, clip["frames"])
    return {"name": clip["name"], "frames": clip["frames"], "keys": len(keys)}


def walk_clip(rig, poses, clip):
    """A walk in the fighting stance: each foot planted half the cycle
    (moving back under the body at the walking speed) and swinging forward
    the other half, lifted `lift` metres; the root carried so the planted
    foot stands still in the world -- `speed` metres a frame, the moves
    file's walk speed, `direction` -1 forward (Blender's -Y), +1 back."""
    frames = int(clip["frames"])
    speed = float(clip["speed"])
    direction = float(clip.get("direction", -1))
    lift = float(clip.get("lift", 0.05))
    bob = float(clip.get("bob", 0.012))
    base = merged_pose(poses, clip)
    stride = speed * frames * 0.5  # a foot's travel under the body per half cycle
    action = new_action(rig.armature, clip["name"])
    feet = base.get("feet", {})
    for frame in range(frames + 1):
        phase = frame / frames
        pose = json.loads(json.dumps(base))
        # Arms and chest swing a little against the legs.
        swing = math.sin(2 * math.pi * phase)
        for name, value in (clip.get("sway") or {}).items():
            current = pose["bones"].get(name, [0, 0, 0])
            pose["bones"][name] = [current[axis] + value[axis] * swing for axis in range(3)]
        offsets = {}
        for side, lag in (("L", 0.0), ("R", 0.5)):
            local = (phase + lag) % 1.0
            base_offset = Vector(feet.get(side, [0, 0, 0]))
            if local < 0.5:
                # planted: from half a stride ahead to half a stride behind (in the walking direction)
                travel = stride * (0.5 - local * 2.0)
                height = 0.0
            else:
                # swinging forward: off the floor at once (a foot within
                # 2 cm of the floor counts as planted to the animation
                # check), then forward, then down
                t = (local - 0.5) * 2.0
                travel = stride * (-0.5 + t * t * (3.0 - 2.0 * t))
                height = lift * min(1.0, 3.0 * math.sin(math.pi * t))
            offsets[side] = base_offset + Vector((0, direction * travel, height))
        # The root: the planted foot's travel undone. Frame 0 has the L foot
        # half a stride ahead, so the root starts at 0 and advances.
        root_y = direction * speed * frame
        hips = list(pose.get("hips", [0, 0, 0]))
        hips[2] += -bob * (1 - math.cos(4 * math.pi * phase)) * 0.5
        pose["hips"] = hips
        pose["feet"] = {side: [offsets[side].x, offsets[side].y, offsets[side].z] for side in offsets}
        apply_pose(rig, pose, root=(0.0, root_y, 0.0))
        key_all(rig, frame)
    set_interpolation(rig.armature, action, "LINEAR")
    lib.set_action_frame_range(action, 0, frames)
    return {"name": clip["name"], "frames": frames, "root_motion": round(speed * frames, 4), "stride": round(stride, 4)}


def clips(armature, spec_clips, poses):
    lib.ensure_object_mode()
    scene = bpy.context.scene
    scene.render.fps = FPS
    scene.render.fps_base = 1.0
    for action in list(bpy.data.actions):
        bpy.data.actions.remove(action)
    if armature.animation_data is None:
        armature.animation_data_create()
    lib.set_active(armature)
    rig = Rig(armature)
    made = []
    for clip in spec_clips:
        if clip.get("walk"):
            made.append(walk_clip(rig, poses, clip))
        else:
            made.append(keyed_clip(rig, poses, clip))
    # A foot under the floor is a pose to fix (a leg swung through the
    # ground between two keys): every frame of every clip is looked at.
    floor = min(rig.rest_ankles[side].z for side in ("L", "R")) - 0.04
    under = []
    for clip in spec_clips:
        action = bpy.data.actions[clip["name"]]
        lib.assign_action(armature, action)
        for frame in range(int(clip["frames"]) + 1):
            scene.frame_set(frame)
            rig.update()
            for side in ("L", "R"):
                height = rig.world_head("foot." + side).z
                if height < floor:
                    under.append([clip["name"], frame, side, round(height, 3)])
    # The file rests in its bind pose with no clip on the rig: the mesh
    # check measures the mesh as modelled (symmetric), the exporter writes
    # every action by name, and each check poses what it needs.
    armature.animation_data.action = None
    rig.rest()
    rig.update()
    scene.frame_start = 0
    scene.frame_end = int(spec_clips[0]["frames"])
    scene.frame_set(0)
    return {"ok": not under, "armature": armature.name, "fps": FPS, "clips": made, "feet_under_floor": under[:40]}


# --- the character ------------------------------------------------------------

results = {}
body_params = dict(spec["body"])
body_params["name"] = spec["name"]
results["base_mesh"] = require(zigame.stage("base_mesh", body_params), "base_mesh")
body = lib.find_mesh(spec["name"])
results["dress"] = dress(body, spec.get("dress", []))
results["retopo"] = require(zigame.stage("retopo", {"object": spec["name"], "triangle_budget": spec.get("triangle_budget", 9000)}), "retopo")
results["uvs"] = require(zigame.stage("uvs", {"object": spec["name"]}), "uvs")
results["materials"] = require(zigame.stage("materials", {"object": spec["name"], "colors": spec.get("colors", {})}), "materials")
results["paint"] = paint(lib.find_mesh(spec["name"]), spec.get("paint", []))
results["rig"] = require(zigame.stage("rig", {"object": spec["name"], "rig_name": spec["name"] + "Rig"}), "rig")
results["weights"] = skin_dress(lib.find_mesh(spec["name"]), spec.get("dress", []))
results["clips"] = clips(lib.find_armature(spec["name"] + "Rig"), spec.get("clips", []), spec.get("poses", {}))
zigame.result({"ok": all(isinstance(value, dict) and value.get("ok") for value in results.values()), "character": spec["name"], "stages": results})
