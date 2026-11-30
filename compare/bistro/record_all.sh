#!/bin/sh
# Real-time flythrough per AO mode, recorded by ffmpeg (h264_nvenc). Keep the screen's
# top-left 1920x1080 uncovered while it runs.
cd "$(dirname "$0")/.." || exit 1
for mode in no_ao godot_ssao_medium xegtao_high; do
  "$GODOT" --audio-driver Dummy --path . -s res://xegtao_compare/flythrough.gd -- \
    res://MainScene.tscn res://xegtao_compare/views_bistro.json "$mode" 25 \
    "res://xegtao_compare/out/rec_$mode.mp4"
  echo "recorded $mode"
done
