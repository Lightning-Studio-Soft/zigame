# The scene, described: what `blender_run` with the `report` stage answers.
# params: none
lib = zigame.lib
scene = lib.report_scene()
scene["ok"] = True
zigame.result(scene)
