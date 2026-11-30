"""Builds the comparison video from two flythrough recordings (see flythrough.gd).

    python make_video.py <ssao.mp4> <xegtao.mp4> <out.mp4> [seconds]

Each recording starts with the camera holding still while ffmpeg starts. The first frame
where the picture moves is the sync point: both recordings are cut there, so they line up
frame for frame. The video is a title card, Godot's SSAO, XeGTAO, then both side by side.
Needs ffmpeg on PATH (or FFMPEG set to its path), numpy and Pillow.
"""

import os
import subprocess
import sys

import numpy as np

FFMPEG = os.environ.get("FFMPEG", "ffmpeg")
FPS = 60
FONT = "C\\:/Windows/Fonts/segoeui.ttf"
FONT_BOLD = "C\\:/Windows/Fonts/segoeuib.ttf"
CREDIT = "by Sunwards"


def motion_start(path: str) -> float:
    """Seconds to the first frame that differs clearly from the still start."""
    raw = subprocess.run(
        [FFMPEG, "-v", "error", "-i", path, "-vf", f"fps={FPS},scale=160:90,format=gray",
         "-f", "rawvideo", "-"], capture_output=True, check=True).stdout
    frames = np.frombuffer(raw, np.uint8).reshape(-1, 90, 160).astype(float)
    diff = np.abs(np.diff(frames, axis=0)).mean(axis=(1, 2))
    still = diff[: FPS // 2]  # the first half second is always still
    threshold = still.max() * 3.0 + 0.05
    for i in range(len(diff) - 5):
        if (diff[i:i + 5] > threshold).all():
            return i / FPS
    raise SystemExit(f"no motion found in {path}")


def label(text: str, size: int, y: str, bold: bool = False) -> str:
    """Centred text on a dark box. No apostrophes: they break ffmpeg's filter quoting."""
    font = FONT_BOLD if bold else FONT
    return (f"drawtext=fontfile='{font}':text='{text}':fontsize={size}:fontcolor=white:"
            f"x=(w-tw)/2:y={y}:box=1:boxcolor=black@0.55:boxborderw=14")


def corner_credit() -> str:
    return (f"drawtext=fontfile='{FONT}':text='{CREDIT}':fontsize=26:fontcolor=white@0.85:"
            "x=w-tw-28:y=h-th-24:box=1:boxcolor=black@0.4:boxborderw=8")


def main() -> None:
    ssao, xegtao, out = sys.argv[1], sys.argv[2], sys.argv[3]
    seconds = float(sys.argv[4]) if len(sys.argv) > 4 else 25.0
    t_ssao, t_xe = motion_start(ssao), motion_start(xegtao)
    print(f"motion starts at {t_ssao:.3f} s (SSAO) and {t_xe:.3f} s (XeGTAO)")

    title_s = 3.0
    graph = ";".join([
        # Title card
        f"color=c=0x111111:s=1920x1080:r={FPS}:d={title_s},"
        + label("XeGTAO for Godot", 84, "(h/2)-150", bold=True) + ","
        + label("Ambient occlusion only, compared with the SSAO built into Godot", 40, "(h/2)-10") + ","
        + label("Amazon Lumberyard Bistro (Godot port)  -  Godot 4.7  -  1080p", 30, "(h/2)+60") + ","
        + label(CREDIT, 34, "(h/2)+150") + ",format=yuv420p[title]",
        # The two recordings, cut at the sync point, constant frame rate
        f"[0:v]trim=start={t_ssao}:duration={seconds},setpts=PTS-STARTPTS,fps={FPS},scale=1920:1080,split[s1][s2]",
        f"[1:v]trim=start={t_xe}:duration={seconds},setpts=PTS-STARTPTS,fps={FPS},scale=1920:1080,split[x1][x2]",
        # Full screen, one after the other
        "[s1]" + label("Godot SSAO (Medium)", 44, "36") + "," + corner_credit() + ",format=yuv420p[full_ssao]",
        "[x1]" + label("XeGTAO (High)", 44, "36") + "," + corner_credit() + ",format=yuv420p[full_xe]",
        # Side by side
        "[s2]scale=960:540:flags=lanczos," + label("Godot SSAO (Medium)", 30, "18") + "[half_ssao]",
        "[x2]scale=960:540:flags=lanczos," + label("XeGTAO (High)", 30, "18") + "[half_xe]",
        "[half_ssao][half_xe]hstack=inputs=2,pad=1920:1080:0:270:color=0x111111,"
        + corner_credit() + ",format=yuv420p[sbs]",
        "[title][full_ssao][full_xe][sbs]concat=n=4:v=1:a=0[v]",
    ])
    subprocess.run(
        [FFMPEG, "-v", "error", "-y", "-i", ssao, "-i", xegtao, "-filter_complex", graph,
         "-map", "[v]", "-c:v", "libx264", "-preset", "slow", "-crf", "18", "-pix_fmt", "yuv420p",
         "-movflags", "+faststart", out], check=True)
    print(f"saved {out}")


if __name__ == "__main__":
    main()
