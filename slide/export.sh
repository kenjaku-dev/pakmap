#!/usr/bin/env bash
#
# export.sh — render pakmap-deck.html to an MP4 video.
#
# Strategy (best practices, 2026):
#   * Use Playwright's built-in recordVideo (browser media recorder) instead of
#     per-frame screenshots: ~orders of magnitude faster, no screenshot encode
#     overhead, captures CSS/WAAPI animations in real time.
#   * Headless Chromium with anti-throttling flags so rAF keeps full speed.
#   * Convert the resulting WebM to MP4 (libx264, yuv420p, +faststart) via ffmpeg.
#
# Usage:
#   ./export.sh [--input FILE] [--output FILE] [--duration SECONDS]
#               [--fps N] [--width PX] [--height PX] [--crf N]
#               [--preset PRESET]
#
# Defaults: input=./pakmap-deck.html output=./pakmap-deck.mp4 duration=auto
#           (sum of scene data-dur + 2s) fps=30 size=1920x1080 crf=18 preset=medium
#
set -euo pipefail

INPUT="pakmap-deck.html"
OUTPUT="pakmap-deck.mp4"
DURATION="0"
FPS="30"
WIDTH="1920"
HEIGHT="1080"
CRF="18"
PRESET="medium"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --input)     INPUT="$2"; shift 2;;
    --output)    OUTPUT="$2"; shift 2;;
    --duration)  DURATION="$2"; shift 2;;
    --fps)       FPS="$2"; shift 2;;
    --width)     WIDTH="$2"; shift 2;;
    --height)    HEIGHT="$2"; shift 2;;
    --crf)       CRF="$2"; shift 2;;
    --preset)    PRESET="$2"; shift 2;;
    -h|--help)   sed -n '1,40p' "$0"; exit 0;;
    *) echo "Unknown arg: $1" >&2; exit 2;;
  esac
done

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"
if [[ ! -f "$INPUT" ]]; then echo "Input not found: $INPUT" >&2; exit 1; fi
INPUT_ABS="$(cd "$(dirname "$INPUT")" && pwd)/$(basename "$INPUT")"

need() { command -v "$1" >/dev/null 2>&1 || { echo "Missing dependency: $1" >&2; exit 1; }; }
need ffmpeg
need node

PLAYWRIGHT_DIR=""
for cand in \
  "$SCRIPT_DIR/../gui/node_modules/.pnpm/playwright@1.64.1/node_modules" \
  "/home/achraf/projects/pakmap/gui/node_modules/.pnpm/playwright@1.64.1/node_modules"; do
  if [[ -d "$cand/playwright" ]]; then PLAYWRIGHT_DIR="$cand"; break; fi
done
if [[ -z "$PLAYWRIGHT_DIR" ]]; then
  for cand in $(find / -path '*/playwright/package.json' -print 2>/dev/null | head -5); do
    d="$(dirname "$(dirname "$cand")")"
    if node -e "require('$d/playwright')" 2>/dev/null; then PLAYWRIGHT_DIR="$d"; break; fi
  done
fi
if [[ -z "$PLAYWRIGHT_DIR" ]]; then
  echo "Playwright not found. Install: npm i -D playwright && npx playwright install chromium" >&2
  exit 1
fi
export NODE_PATH="$PLAYWRIGHT_DIR${NODE_PATH:+:$NODE_PATH}"

WORK="$(mktemp -d /tmp/opencode/export.XXXXXX)"
VIDS="$WORK/vids"
mkdir -p "$VIDS"
trap 'rm -rf "$WORK"' EXIT

echo "Recording (duration=${DURATION:-auto} ${WIDTH}x${HEIGHT}) ..."
DURATION="$DURATION" WIDTH="$WIDTH" HEIGHT="$HEIGHT" INPUT_ABS="$INPUT_ABS" VIDS="$VIDS" \
NODE_PATH="$NODE_PATH" node - <<'NODE'
const { chromium } = require('playwright');
const fs = require('fs');

(async () => {
  const input = process.env.INPUT_ABS;
  const vids = process.env.VIDS;
  const width = Number(process.env.WIDTH) || 1920;
  const height = Number(process.env.HEIGHT) || 1080;
  let duration = Number(process.env.DURATION) || 0;
  if (duration <= 0) {
    const html = fs.readFileSync(input, 'utf8');
    const re = /data-dur="(\d+)"/g;
    let sum = 0, m;
    while ((m = re.exec(html)) !== null) sum += Number(m[1]);
    duration = sum / 1000 + 2;
    if (!sum) duration = 75;
  }
  console.log(`duration=${duration.toFixed(2)}s`);

  const browser = await chromium.launch({
    headless: true,
    args: [
      '--disable-background-timer-throttling',
      '--disable-backgrounding-occluded-windows',
      '--disable-renderer-backgrounding',
      '--disable-features=CalculateNativeWinOcclusion',
      '--autoplay-policy=no-user-gesture-required',
    ],
  });
  const ctx = await browser.newContext({
    viewport: { width, height },
    recordVideo: { dir: vids, size: { width, height } },
  });
  const page = await ctx.newPage();
  await page.goto('file://' + input, { waitUntil: 'load' });
  await page.waitForTimeout(Math.ceil(duration * 1000));
  await ctx.close();
  await browser.close();
  console.log('record done');
})();
NODE

WEBM="$(ls "$VIDS"/*.webm | head -1)"
if [[ -z "$WEBM" ]]; then echo "No webm produced" >&2; exit 1; fi

echo "Encoding MP4 ..."
ffmpeg -y -hide_banner -loglevel error \
  -i "$WEBM" -vf "fps=$FPS" \
  -c:v libx264 -preset "$PRESET" -crf "$CRF" -pix_fmt yuv420p \
  -movflags +faststart -r "$FPS" "$OUTPUT"

echo "Done: $OUTPUT"
ls -lh "$OUTPUT"