# Stage: UVs. Smart UV Project over the whole mesh: islands split at 66
# degrees, a small margin, packed. Enough for baked or flat-colour textures.
#
# params:
#   object: string = "" -- the mesh to unwrap; empty takes the largest mesh
#   angle_limit: number(0..180) = 66 -- the angle (degrees) at which islands split
#   island_margin: number(0..) = 0.02 -- the gap between packed islands (share of the sheet)
#
import math

import bpy

lib = zigame.lib
p = zigame.params

lib.ensure_object_mode()
obj = lib.find_mesh(p.get("object", ""))
lib.set_active(obj)
if not obj.data.uv_layers:
    obj.data.uv_layers.new(name="UVMap")
bpy.ops.object.mode_set(mode="EDIT")
bpy.ops.mesh.select_all(action="SELECT")
bpy.ops.uv.smart_project(angle_limit=math.radians(float(p.get("angle_limit", 66))),
                         island_margin=float(p.get("island_margin", 0.02)),
                         correct_aspect=True, scale_to_bounds=False)
bpy.ops.mesh.select_all(action="DESELECT")
bpy.ops.object.mode_set(mode="OBJECT")
zigame.result({"ok": True, "object": obj.name, "uv_layers": [layer.name for layer in obj.data.uv_layers]})
