# zigame's startup script: written into Blender's user `scripts/startup/` by
# the engine's setup, imported by Blender at every start, it enables the
# zigame add-on (`scripts/addons/zigame/`) so a Blender window the person opens
# themselves can be driven by the editor too.
import bpy


def _enable():
    try:
        import addon_utils
        enabled, _loaded = addon_utils.check("zigame")
        if not enabled:
            bpy.ops.preferences.addon_enable(module="zigame")
    except Exception as error:  # noqa: BLE001 - said once, never fatal
        print("zigame_startup: could not enable the zigame add-on: %s" % error)
    return None


def register():
    if bpy.app.background:
        return
    # `persistent`: the file Blender was started on loads right after
    # start-up and drops every timer that is not.
    bpy.app.timers.register(_enable, first_interval=0.5, persistent=True)


def unregister():
    pass
