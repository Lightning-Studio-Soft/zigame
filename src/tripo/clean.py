# tripo_clean: a Tripo download (FBX or GLB) made into a clean GLB, in Blender.
# params: {"source": "<abs .fbx/.glb>", "weld": 0.00001, "height": 0, "turn": 0, "name": "<job>"}
#
# Free and local (D44 -> 3). In order:
#   1. import the download into an empty scene (FBX: Tripo sends a quad model so);
#   2. bake every transform into the meshes and drop whatever is not a mesh: the
#      file's own units become metres, Z up, and the object sits at the origin;
#   3. turn it `turn` degrees about the up axis (Tripo's models face -Y, glTF's
#      front, so 0 unless the person sees otherwise);
#   4. scale it to `height` metres tall when asked (0 keeps the file's size);
#   5. put the pivot at the feet: the bottom centre of its bounds at the origin;
#   6. weld vertices by position (`weld` metres): a GLB splits them at every UV
#      seam, and connectivity across a seam is what a later clean-up or
#      `art_check_mesh` counts parts and loops by (UVs are per corner in Blender,
#      so the weld loses none);
# then export to `zigame.out` as a binary glTF; the job saves the .blend beside it.
import math
import os

import bmesh
from mathutils import Matrix, Vector

lib = zigame.lib
params = zigame.params
source = params.get("source", "")
weld = float(params.get("weld", 0.00001))
height = float(params.get("height", 0) or 0)
turn = float(params.get("turn", 0) or 0)
name = params.get("name", "") or "tripo"

if not source or not os.path.isfile(source):
    zigame.finish({"ok": False, "refused": "the download to clean is not there: %s" % source})
extension = os.path.splitext(source)[1].lower()
lib.clear_scene()
before = set(bpy.data.objects)
if extension == ".fbx":
    bpy.ops.import_scene.fbx(filepath=source)
    source_format = "fbx"
elif extension in (".glb", ".gltf"):
    bpy.ops.import_scene.gltf(filepath=source)
    source_format = "glb"
else:
    zigame.finish({"ok": False, "refused": "%s is neither FBX nor GLB" % os.path.basename(source)})
lib.ensure_object_mode()
imported = [obj for obj in bpy.data.objects if obj not in before]
meshes = [obj for obj in imported if obj.type == "MESH"]
if not meshes:
    zigame.finish({"ok": False, "refused": "the download holds no mesh"})


def counts(objects):
    vertices = sum(len(obj.data.vertices) for obj in objects)
    faces = sum(len(obj.data.polygons) for obj in objects)
    quads = sum(1 for obj in objects for face in obj.data.polygons if len(face.vertices) == 4)
    return vertices, faces, quads


# 2. Bake the world transforms (the importer's unit scale and axis turn among them).
unit_scale = max(max(abs(v) for v in obj.matrix_world.to_scale()) for obj in meshes)
for obj in meshes:
    if obj.data.users > 1:
        obj.data = obj.data.copy()
    world = obj.matrix_world.copy()
    obj.parent = None
    obj.data.transform(world)
    obj.matrix_world = Matrix.Identity(4)
for obj in imported:
    if obj.type != "MESH":
        bpy.data.objects.remove(obj, do_unlink=True)

vertices_before, faces, quads = counts(meshes)


def transform_all(matrix):
    for obj in meshes:
        obj.data.transform(matrix)
        obj.data.update()


def bounds():
    """The meshes' bounds from their vertices (every transform is baked, and
    `bound_box` is stale until the scene next updates)."""
    points = [vertex.co for obj in meshes for vertex in obj.data.vertices]
    low = Vector((min(p.x for p in points), min(p.y for p in points), min(p.z for p in points)))
    high = Vector((max(p.x for p in points), max(p.y for p in points), max(p.z for p in points)))
    return low, high


# 3. Facing.
if turn:
    transform_all(Matrix.Rotation(math.radians(turn), 4, "Z"))

# 4. Size.
low, high = bounds()
scaled = 1.0
if height > 0 and high.z - low.z > 1e-9:
    scaled = height / (high.z - low.z)
    transform_all(Matrix.Scale(scaled, 4))
    low, high = bounds()

# 5. The pivot at the feet.
feet = Vector(((low.x + high.x) / 2, (low.y + high.y) / 2, low.z))
transform_all(Matrix.Translation(-feet))

# 6. Weld by position.
for obj in meshes:
    mesh = bmesh.new()
    mesh.from_mesh(obj.data)
    bmesh.ops.remove_doubles(mesh, verts=mesh.verts, dist=weld)
    mesh.to_mesh(obj.data)
    mesh.free()
    obj.data.update()
vertices_after, faces, quads = counts(meshes)

if len(meshes) == 1:
    meshes[0].name = name
    meshes[0].data.name = name
low, high = bounds()
summary = lib.export_gltf(zigame.out)
zigame.result({
    "ok": True,
    "source_format": source_format,
    "meshes": len(meshes),
    "vertices_before": vertices_before,
    "vertices": vertices_after,
    "welded": vertices_before - vertices_after,
    "faces": faces,
    "quads": quads,
    "unit_scale": unit_scale,
    "scaled": scaled,
    "turned": turn,
    "size": [high.x - low.x, high.y - low.y, high.z - low.z],
    "glb_bytes": summary["bytes"],
})
