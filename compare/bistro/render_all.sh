#!/bin/sh
# Stills, then one flythrough per AO mode, all at 1920x1080 with MSAA 4x and no TAA.
G="$GODOT"
cd "$(dirname "$0")/.." || exit 1
OUT=xegtao_compare/out
"$G" --audio-driver Dummy --path . -s res://xegtao_compare/compare.gd -- \
  res://MainScene.tscn res://xegtao_compare/views_bistro.json res://xegtao_compare/out/stills 1920 1080
for mode in no_ao godot_ssao_medium xegtao_high; do
  "$G" --audio-driver Dummy --path . --write-movie "$OUT/fly_$mode.avi" --fixed-fps 60 --resolution 1920x1080 \
    -s res://xegtao_compare/flythrough.gd -- res://MainScene.tscn res://xegtao_compare/views_bistro.json "$mode" 25
  echo "movie $mode done"
done
