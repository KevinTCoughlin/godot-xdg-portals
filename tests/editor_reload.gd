# SPDX-FileCopyrightText: 2026 Kevin Coughlin
#
# SPDX-License-Identifier: MIT
extends SceneTree

## Headless editor check for GDExtension early-init after a reload.
##
## Godot PR #125122 / godot-cpp #2084: a hot-reloaded extension that skipped
## CORE initialisation never released its engine-singleton bindings, and the
## editor crashed at quit. Run this through scripts/run_editor_reload.sh,
## which starts the editor and temporarily marks the addon reloadable.
##
## The process exits 0 when the extension loads, instantiates, reloads, and
## instantiates again. A crash at quit is a non-zero exit from Godot itself.

const EXTENSION_PATH := "res://addons/xdg_portals/xdg_portals.gdextension"
const NATIVE_CLASS := "XdgPortalNative"


func _initialize() -> void:
	var failed := false
	if not Engine.is_editor_hint():
		push_error("This check must run in the editor (--editor).")
		failed = true
	if not GDExtensionManager.is_extension_loaded(EXTENSION_PATH):
		push_error("xdg_portals GDExtension is not loaded.")
		failed = true
	if not _native_class_ready("before reload"):
		failed = true

	var status: int = GDExtensionManager.reload_extension(EXTENSION_PATH)
	if status != GDExtensionManager.LOAD_STATUS_OK:
		push_error("reload_extension failed with status %d." % status)
		failed = true
	elif not GDExtensionManager.is_extension_loaded(EXTENSION_PATH):
		push_error("xdg_portals GDExtension is not loaded after reload.")
		failed = true
	elif not _native_class_ready("after reload"):
		failed = true

	if failed:
		print("editor reload: failed")
		quit(1)
		return
	print("editor reload: loaded, reloaded, and instantiated %s" % NATIVE_CLASS)
	quit(0)


func _native_class_ready(when: String) -> bool:
	if not ClassDB.class_exists(NATIVE_CLASS):
		push_error("%s is not registered %s." % [NATIVE_CLASS, when])
		return false
	if not ClassDB.can_instantiate(NATIVE_CLASS):
		push_error("%s cannot be instantiated %s." % [NATIVE_CLASS, when])
		return false
	var native: Object = ClassDB.instantiate(NATIVE_CLASS)
	if native == null:
		push_error("Failed to instantiate %s %s." % [NATIVE_CLASS, when])
		return false
	# Touch the instance so godot-cpp binds engine singletons, which is the
	# path godot-cpp#2084 crashed on at editor quit.
	if native.has_method("is_available"):
		native.call("is_available")
	return true
