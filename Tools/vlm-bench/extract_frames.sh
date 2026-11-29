#!/bin/sh
# Extract 2 fps frames from a clip: frames/full (whole phone frame) and frames/tv (cropped to the TV).
# Usage: ./extract_frames.sh ~/Downloads/IMG_2662.MOV [crop]   (crop is ffmpeg w:h:x:y in source pixels)
# The default crop is the TV in IMG_2662.MOV (3840x2160, phone on a stand); change it for other clips.
set -e
clip="$1"
crop="${2:-1330:820:1475:25}"
cd "$(dirname "$0")"
mkdir -p frames/full frames/tv
ffmpeg -v error -y -i "$clip" -vf "fps=2,scale='if(gt(iw,ih),768,-2)':'if(gt(iw,ih),-2,768)'" -q:v 3 frames/full/f_%04d.jpg
ffmpeg -v error -y -i "$clip" -vf "fps=2,crop=$crop,scale=768:-2" -q:v 3 frames/tv/f_%04d.jpg
ls frames/tv | wc -l
