# SPDX-FileCopyrightText: 2026 Kevin Coughlin
#
# SPDX-License-Identifier: MIT
@tool
extends EditorPlugin

## Installs and removes the [code]DesktopServices[/code] autoload.
##
## The autoload is added and removed only when the plugin is enabled or
## disabled in Project Settings ([method _enable_plugin],
## [method _disable_plugin]). Doing it in [method _enter_tree] and
## [method _exit_tree] would mutate [code]ProjectSettings[/code] on every
## editor start, headless import, and export, and drop the autoload when the
## editor quits.

const AUTOLOAD_NAME := "DesktopServices"
const AUTOLOAD_PATH := "res://addons/xdg_portals/desktop_services.gd"


func _enable_plugin() -> void:
	add_autoload_singleton(AUTOLOAD_NAME, AUTOLOAD_PATH)


func _disable_plugin() -> void:
	remove_autoload_singleton(AUTOLOAD_NAME)
