# Stage: flat colour-ID materials for toon shading. One material per region
# (skin, top, bottom, shoes, hair) assigned by where a face sits against the
# landmarks, and the same colours written as the COLOR_0 vertex colours the
# engine reads as toon masks.
#
# params:
#   object: string = "" -- the mesh to colour; empty takes the largest mesh
#   colors: object{skin, top, bottom, shoes, hair} of colour -- region colours laid over the defaults: "#rrggbb",
#       or [r, g, b] from 0 to 1 as the material keeps them
#
import bpy
from mathutils import Vector

lib = zigame.lib
p = zigame.params
defaults = {
    "skin": [0.95, 0.76, 0.62],
    "top": [0.2, 0.35, 0.8],
    "bottom": [0.15, 0.15, 0.2],
    "shoes": [0.1, 0.1, 0.1],
    "hair": [0.25, 0.14, 0.08],
}


def rgb_of(value):
    """"#rrggbb", or [r, g, b] as the material keeps them."""
    if isinstance(value, dict):
        value = value["color"]
    return lib.srgb(value) if isinstance(value, str) else [float(channel) for channel in list(value)[:3]]


colors = dict(defaults)
colors.update({key: rgb_of(value) for key, value in (p.get("colors") or {}).items()})

lib.ensure_object_mode()
obj = lib.find_mesh(p.get("object", ""))
lib.set_active(obj)
landmarks = {key: Vector(value) for key, value in (obj.get("zigame_landmarks") or {}).items()}
low, high = lib.world_bounds(obj)
height = high.z - low.z


def z_of(key, fallback):
    return landmarks[key].z if key in landmarks else low.z + fallback * height


neck_z = z_of("neck", 0.84)
head_z = z_of("head", 0.9)
chest_z = z_of("chest", 0.72)
pelvis_z = z_of("pelvis", 0.52)
knee_z = z_of("knee.L", 0.28)
ankle_z = z_of("ankle.L", 0.05)
shoulder_x = landmarks["shoulder.L"].x if "shoulder.L" in landmarks else 0.22


def region_of(centre):
    z = centre.z
    if z > head_z + (high.z - head_z) * 0.35:
        return "hair"
    if z > neck_z:
        return "skin"
    if abs(centre.x) > shoulder_x * 0.98 and z > pelvis_z:
        # An arm: sleeve above the elbow, skin below.
        elbow_z = landmarks["elbow.L"].z if "elbow.L" in landmarks else pelvis_z + 0.1 * height
        return "top" if z > elbow_z else "skin"
    if z > pelvis_z - 0.03 * height:
        return "top"
    if z > ankle_z + 0.02 * height:
        return "bottom"
    return "shoes"


order = ["skin", "top", "bottom", "shoes", "hair"]
obj.data.materials.clear()
materials = {}
for key in order:
    material = bpy.data.materials.get(obj.name + "_" + key) or bpy.data.materials.new(obj.name + "_" + key)
    material.use_nodes = True
    rgb = list(colors[key])[:3]
    principled = next((node for node in material.node_tree.nodes if node.type == "BSDF_PRINCIPLED"), None)
    if principled is not None:
        principled.inputs["Base Color"].default_value = (rgb[0], rgb[1], rgb[2], 1.0)
        if "Roughness" in principled.inputs:
            principled.inputs["Roughness"].default_value = 0.9
    material.diffuse_color = (rgb[0], rgb[1], rgb[2], 1.0)
    obj.data.materials.append(material)
    materials[key] = len(obj.data.materials) - 1

mesh = obj.data
color_layer = mesh.color_attributes.get("Col")
if color_layer is None:
    color_layer = mesh.color_attributes.new(name="Col", type="BYTE_COLOR", domain="CORNER")
mesh.color_attributes.active_color = color_layer
counts = {key: 0 for key in order}
for poly in mesh.polygons:
    centre = obj.matrix_world @ poly.center
    key = region_of(centre)
    poly.material_index = materials[key]
    counts[key] += 1
    rgb = list(colors[key])[:3]
    for loop_index in poly.loop_indices:
        color_layer.data[loop_index].color = (rgb[0], rgb[1], rgb[2], 1.0)
mesh.update()
zigame.result({"ok": True, "object": obj.name, "materials": order, "faces_per_material": counts, "vertex_color_layer": "Col"})
