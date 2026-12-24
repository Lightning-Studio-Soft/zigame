# Stage: retopology. Bring the mesh under a triangle budget (Decimate, collapse,
# symmetric) and clean it: doubles merged, normals recalculated, smooth shading.
# A mesh already under budget is only cleaned.
#
# params:
#   object: string = "" -- the mesh to reduce; empty takes the largest mesh
#   triangle_budget: integer(>0) = 12000 -- the most triangles to keep
#   method: "decimate" | "remesh" = "decimate" -- how to bring it under the budget
#
import math

import bpy

lib = zigame.lib
p = zigame.params
budget = int(p.get("triangle_budget", 12000))

lib.ensure_object_mode()
obj = lib.find_mesh(p.get("object", ""))
lib.set_active(obj)


def triangles_of(mesh_obj):
    return sum(len(poly.vertices) - 2 for poly in mesh_obj.data.polygons)


before = triangles_of(obj)
if p.get("method", "decimate") == "remesh":
    remesh = obj.modifiers.new("Remesh", "REMESH")
    remesh.mode = "VOXEL"
    low, high = lib.world_bounds(obj)
    remesh.voxel_size = max((high.z - low.z) / 120.0, 0.005)
    remesh.use_smooth_shade = True
    bpy.ops.object.modifier_apply(modifier=remesh.name)
if triangles_of(obj) > budget:
    decimate = obj.modifiers.new("Decimate", "DECIMATE")
    decimate.decimate_type = "COLLAPSE"
    decimate.ratio = max(min(budget / float(triangles_of(obj)), 1.0), 0.02)
    decimate.use_symmetry = True
    decimate.symmetry_axis = "X"
    bpy.ops.object.modifier_apply(modifier=decimate.name)

bpy.ops.object.mode_set(mode="EDIT")
bpy.ops.mesh.select_all(action="SELECT")
bpy.ops.mesh.remove_doubles(threshold=0.0005)
# Lone vertices and edges (the skin modifier leaves one at a chain vertex
# such as the clavicle): a loose part each, and off the symmetry.
bpy.ops.mesh.select_all(action="SELECT")
bpy.ops.mesh.delete_loose(use_verts=True, use_edges=True, use_faces=False)
bpy.ops.mesh.select_all(action="SELECT")
bpy.ops.mesh.normals_make_consistent(inside=False)
bpy.ops.mesh.select_all(action="DESELECT")
bpy.ops.object.mode_set(mode="OBJECT")
bpy.ops.object.shade_smooth()
after = triangles_of(obj)
zigame.result({"ok": after <= budget, "object": obj.name, "triangles_before": before, "triangles": after, "budget": budget})
