# blender_export: the file (or one object and what it needs) to a binary glTF.
# params: {"object": ""}
lib = zigame.lib
params = zigame.params
only = None
if params.get("object"):
    only = lib.find_mesh(params["object"])
summary = lib.export_gltf(zigame.out, only_object=only)
summary["ok"] = True
zigame.result(summary)
