# Stage: the rig. A game armature fitted to the mesh's landmarks (hips, spine,
# chest, neck, head, arms, legs, feet: 17 deform bones the engine's skinning
# and the animation stage both know by name), the mesh skinned to it with
# automatic weights, then every vertex limited to 4 influences and normalised.
#
# params:
#   object: string = "" -- the mesh to rig; empty takes the largest mesh
#   rig_name: string -- the armature's name; default the mesh's name plus "Rig"
#
import bpy
from mathutils import Vector

lib = zigame.lib
p = zigame.params

lib.ensure_object_mode()
mesh_obj = lib.find_mesh(p.get("object", ""))
landmarks = {key: Vector(value) for key, value in (mesh_obj.get("zigame_landmarks") or {}).items()}
if not landmarks:
    # No landmarks (a mesh from elsewhere): guess them from the bounds.
    low, high = lib.world_bounds(mesh_obj)
    height = high.z - low.z
    width = high.x - low.x

    def at(x, z):
        return Vector((x, 0, low.z + z * height))

    landmarks = {
        "pelvis": at(0, 0.52), "spine": at(0, 0.62), "chest": at(0, 0.72), "neck": at(0, 0.84),
        "head": at(0, 0.92), "head_top": at(0, 1.0),
    }
    for side, sign in (("L", 1), ("R", -1)):
        landmarks["shoulder." + side] = at(sign * width * 0.22, 0.80)
        landmarks["elbow." + side] = at(sign * width * 0.32, 0.62)
        landmarks["wrist." + side] = at(sign * width * 0.4, 0.45)
        landmarks["hand." + side] = at(sign * width * 0.42, 0.38)
        landmarks["hip." + side] = at(sign * width * 0.12, 0.47)
        landmarks["knee." + side] = at(sign * width * 0.12, 0.27)
        landmarks["ankle." + side] = at(sign * width * 0.12, 0.05)
        landmarks["toe." + side] = landmarks["ankle." + side] + Vector((0, -0.16, -0.03))

# `name` is the character's (the mesh's); the rig takes `rig_name`, else "<mesh>Rig".
rig_name = p.get("rig_name") or (mesh_obj.name + "Rig")
for old in [obj for obj in bpy.data.objects if obj.type == "ARMATURE" and obj.name == rig_name]:
    bpy.data.objects.remove(old, do_unlink=True)
armature = bpy.data.armatures.new(rig_name)
rig = bpy.data.objects.new(rig_name, armature)
bpy.context.scene.collection.objects.link(rig)
lib.set_active(rig)
bpy.ops.object.mode_set(mode="EDIT")

# (name, head landmark, tail landmark, parent, connected)
chain = [
    ("hips", "pelvis", "spine", None, False),
    ("spine", "spine", "chest", "hips", True),
    ("chest", "chest", "neck", "spine", True),
    ("neck", "neck", "head", "chest", True),
    ("head", "head", "head_top", "neck", True),
]
for side in ("L", "R"):
    chain += [
        ("upper_arm." + side, "shoulder." + side, "elbow." + side, "chest", False),
        ("forearm." + side, "elbow." + side, "wrist." + side, "upper_arm." + side, True),
        ("hand." + side, "wrist." + side, "hand." + side, "forearm." + side, True),
        ("thigh." + side, "hip." + side, "knee." + side, "hips", False),
        ("shin." + side, "knee." + side, "ankle." + side, "thigh." + side, True),
        ("foot." + side, "ankle." + side, "toe." + side, "shin." + side, True),
    ]
edit_bones = {}
for name, head_key, tail_key, parent, connected in chain:
    bone = armature.edit_bones.new(name)
    bone.head = landmarks[head_key]
    bone.tail = landmarks[tail_key]
    if (bone.tail - bone.head).length < 1e-4:
        bone.tail = bone.head + Vector((0, 0, 0.02))
    bone.use_deform = True
    if parent is not None:
        bone.parent = edit_bones[parent]
        bone.use_connect = connected
    edit_bones[name] = bone
bpy.ops.object.mode_set(mode="OBJECT")

# Skin the mesh: automatic weights, then the engine's limit.
bpy.ops.object.select_all(action="DESELECT")
mesh_obj.select_set(True)
rig.select_set(True)
bpy.context.view_layer.objects.active = rig
bpy.ops.object.parent_set(type="ARMATURE_AUTO")
lib.set_active(mesh_obj)
# Limit, clean, then normalise LAST: a clean after the normalise dropped a
# tiny weight and left one vertex summing to 0.999 (the 5.2.2 live drive's
# rig check: "1 vertices' weights do not sum to 1").
bpy.ops.object.vertex_group_limit_total(group_select_mode="ALL", limit=4)
bpy.ops.object.vertex_group_clean(group_select_mode="ALL", limit=0.001, keep_single=True)
bpy.ops.object.vertex_group_normalize_all(group_select_mode="ALL", lock_active=False)

max_influences = 0
unweighted = 0
for vertex in mesh_obj.data.vertices:
    count = sum(1 for g in vertex.groups if g.weight > 0.0)
    max_influences = max(max_influences, count)
    if count == 0:
        unweighted += 1
zigame.result({
    "ok": unweighted == 0 and max_influences <= 4,
    "armature": rig.name,
    "mesh": mesh_obj.name,
    "bones": len(armature.bones),
    "max_influences": max_influences,
    "unweighted_vertices": unweighted,
    "rigify": False,
})
