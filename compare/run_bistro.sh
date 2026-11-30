#!/bin/sh
# Renders the full Bistro comparison (interior and exterior) at 1920x1080.
# Needs the Bistro unpacked into compare/scenes/Bistro_v5_2 (see README).
GODOT="${GODOT:-godot}"
cd "$(dirname "$0")/.." || exit 1
for part in interior exterior; do
  case $part in interior) fbx=BistroInterior;; exterior) fbx=BistroExterior;; esac
  "$GODOT" --path . -s res://compare/compare.gd -- \
    "res://compare/scenes/Bistro_v5_2/$fbx.fbx" "res://compare/views_bistro_$part.json" \
    "res://compare/out/bistro_$part" 1920 1080
done
