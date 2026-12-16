# Stage: export. The file to a binary glTF under the project's assets/ (the
# same exporter settings `blender_export` uses: skins, every action as a clip,
# morph targets, vertex colours).
#
# params:
#   to: string -- the .glb path, under the project; default assets/models/<file name>.glb
#   object: string -- the one object to export; empty exports everything
#
import os

lib = zigame.lib
p = zigame.params
to = p.get("to") or ""
if not to:
    stem = os.path.splitext(os.path.basename(zigame.file or "model.blend"))[0]
    to = "assets/models/" + stem + ".glb"
path = to if os.path.isabs(to) else os.path.join(zigame.project, to)
only = lib.find_mesh(p["object"]) if p.get("object") else None
summary = lib.export_gltf(path, only_object=only)
summary["ok"] = True
summary["to"] = to
zigame.result(summary)
