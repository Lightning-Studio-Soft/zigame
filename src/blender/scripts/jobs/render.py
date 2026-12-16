# blender_render: named views (or a turntable) of the file to PNGs.
# params: {"views": [...], "width": 512, "height": 512, "object": "", "turntable_frames": 8}
lib = zigame.lib
params = zigame.params
views = params.get("views") or ["front", "three_quarter"]
objects = None
if params.get("object"):
    objects = [lib.find_mesh(params["object"])]
paths = lib.render_views(zigame.out, views, int(params.get("width", 512)), int(params.get("height", 512)),
                         objects=objects, turntable_frames=int(params.get("turntable_frames", 8)))
zigame.result({"ok": True, "rendered": views, "paths": paths})
