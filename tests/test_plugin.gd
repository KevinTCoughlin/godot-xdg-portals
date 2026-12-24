# SPDX-FileCopyrightText: 2026 Kevin Coughlin
#
# SPDX-License-Identifier: MIT
extends DesktopServicesTestCase

## Editor plugin lifecycle: autoload registration belongs in _enable_plugin and
## _disable_plugin, not _enter_tree and _exit_tree.


func test_editor_plugin_manages_autoload_on_enable_and_disable() -> void:
	var script: Script = load("res://addons/xdg_portals/plugin.gd")
	assert_not_null(script, "plugin.gd must load cleanly")
	var methods := {}
	for method: Dictionary in script.get_script_method_list():
		methods[method["name"]] = true
	assert_true(methods.has("_enable_plugin"), "plugin.gd must add autoload in _enable_plugin")
	assert_true(methods.has("_disable_plugin"), "plugin.gd must remove autoload in _disable_plugin")
	assert_false(methods.has("_enter_tree"), "plugin.gd must not touch autoloads in _enter_tree")
	assert_false(methods.has("_exit_tree"), "plugin.gd must not touch autoloads in _exit_tree")
