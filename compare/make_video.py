"""Builds the comparison video from two flythrough recordings (see flythrough.gd).

    python make_video.py <ssao.mp4> <xegtao.mp4> <out.mp4> [seconds] [music file]

Each recording starts with the camera holding still while ffmpeg starts. The first frame
where the picture moves is the sync point: both recordings are cut there, so they line up
frame for frame. The video is a title card, both side by side, Godot's SSAO, XeGTAO, and
a credits card. Music, if given, plays quietly underneath and fades out.

Settings by environment variable:
  FFMPEG          ffmpeg executable (default: ffmpeg on PATH)
  VIDEO_FONT      regular font file (default: Segoe UI)
  VIDEO_FONT_BOLD bold font file   (default: Segoe UI Bold)
  VIDEO_CREDITS   credit lines for the last card, separated by "|"
  MUSIC_VOLUME    0..1 (default 0.15)
Needs numpy.
"""

import os
import subprocess
import sys

import numpy as np

FFMPEG = os.environ.get("FFMPEG", "ffmpeg")
FPS = 60
CREDIT = "by Sunwards"
TITLE_S = 3.0
END_S = 5.0


def ff_path(path: str) -> str:
    """A font path quoted for ffmpeg's filter syntax (the drive colon needs escaping)."""
    return path.replace("\\", "/").replace(":", "\\:")


FONT = ff_path(os.environ.get("VIDEO_FONT", "C:/Windows/Fonts/segoeui.ttf"))
FONT_BOLD = ff_path(os.environ.get("VIDEO_FONT_BOLD", "C:/Windows/Fonts/segoeuib.ttf"))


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


def label(text: str, size: int, y: str, bold: bool = False, box: bool = True) -> str:
    """Centred text, optionally on a dark box. No apostrophes: they break ffmpeg quoting."""
    font = FONT_BOLD if bold else FONT
    text = text.replace(":", "\\:")  # drawtext reads a bare colon as the next option
    boxed =":box=1:boxcolor=black@0.55:boxborderw=14" if box else ""
    return (f"drawtext=fontfile='{font}':text='{text}':fontsize={size}:fontcolor=white:"
            f"x=(w-tw)/2:y={y}{boxed}")


def corner_credit() -> str:
    return (f"drawtext=fontfile='{FONT}':text='{CREDIT}':fontsize=26:fontcolor=white@0.85:"
            "x=w-tw-28:y=h-th-24:box=1:boxcolor=black@0.4:boxborderw=8")


def card(seconds: float, lines: list[tuple[str, int, bool]], name: str) -> str:
    """A dark card with centred lines (text, size, bold), spaced around the middle."""
    chain = f"color=c=0x111111:s=1920x1080:r={FPS}:d={seconds}"
    spacing = [size * 1.9 for _, size, _ in lines]
    y = -sum(spacing) / 2
    for (text, size, bold), step in zip(lines, spacing):
        chain += "," + label(text, size, f"(h/2)+({y:.0f})", bold=bold, box=False)
        y += step
    return chain + f",format=yuv420p[{name}]"


def main() -> None:
    ssao, xegtao, out = sys.argv[1], sys.argv[2], sys.argv[3]
    seconds = float(sys.argv[4]) if len(sys.argv) > 4 else 25.0
    music = sys.argv[5] if len(sys.argv) > 5 else ""
    t_ssao, t_xe = motion_start(ssao), motion_start(xegtao)
    print(f"motion starts at {t_ssao:.3f} s (SSAO) and {t_xe:.3f} s (XeGTAO)")

    credits = [c for c in os.environ.get("VIDEO_CREDITS", "").split("|") if c]
    end_lines = [("XeGTAO for Godot", 60, True)] + [(c, 28, False) for c in credits] + [(CREDIT, 34, False)]
    graph = [
        card(TITLE_S, [("XeGTAO for Godot", 92, True),
                       ("Ambient occlusion only, compared with the SSAO built into Godot", 40, False),
                       ("Amazon Lumberyard Bistro  -  Godot 4.7  -  1080p", 30, False),
                       (CREDIT, 34, False)], "title"),
        # The two recordings, cut at the sync point, constant frame rate
        f"[0:v]trim=start={t_ssao}:duration={seconds},setpts=PTS-STARTPTS,fps={FPS},scale=1920:1080,split[s1][s2]",
        f"[1:v]trim=start={t_xe}:duration={seconds},setpts=PTS-STARTPTS,fps={FPS},scale=1920:1080,split[x1][x2]",
        # Side by side first
        "[s2]scale=960:540:flags=lanczos," + label("Godot SSAO (Medium)", 30, "18") + "[half_ssao]",
        "[x2]scale=960:540:flags=lanczos," + label("XeGTAO (High)", 30, "18") + "[half_xe]",
        "[half_ssao][half_xe]hstack=inputs=2,pad=1920:1080:0:270:color=0x111111,"
        + corner_credit() + ",format=yuv420p[sbs]",
        # Then each one full screen
        "[s1]" + label("Godot SSAO (Medium)", 44, "36") + "," + corner_credit() + ",format=yuv420p[full_ssao]",
        "[x1]" + label("XeGTAO (High)", 44, "36") + "," + corner_credit() + ",format=yuv420p[full_xe]",
        card(END_S, end_lines, "end"),
        "[title][sbs][full_ssao][full_xe][end]concat=n=5:v=1:a=0[v]",
    ]
    total = TITLE_S + 3 * seconds + END_S
    inputs = ["-i", ssao, "-i", xegtao]
    maps = ["-map", "[v]"]
    if music:
        volume = float(os.environ.get("MUSIC_VOLUME", "0.15"))
        inputs += ["-i", music]
        graph.append(f"[2:a]atrim=0:{total},asetpts=PTS-STARTPTS,volume={volume},"
                     f"afade=t=in:st=0:d=1.5,afade=t=out:st={total - 4.0}:d=4,aresample=48000[a]")
        maps += ["-map", "[a]", "-c:a", "aac", "-b:a", "192k"]
    subprocess.run(
        [FFMPEG, "-v", "error", "-y", *inputs, "-filter_complex", ";".join(graph), *maps,
         "-c:v", "libx264", "-preset", "slow", "-crf", "18", "-pix_fmt", "yuv420p",
         "-movflags", "+faststart", "-t", str(total), out], check=True)
    print(f"saved {out} ({total:.0f} s)")


if __name__ == "__main__":
    main()
