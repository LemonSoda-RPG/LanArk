#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
WORK_DIR="/tmp/lanark_rfdetr_download"
APP_RES="$SCRIPT_DIR/dist/LanArk.app/Contents/Resources"
APP_SUPPORT_MODELS="$HOME/Library/Application Support/LanArk/Models"

mkdir -p "$WORK_DIR" "$APP_SUPPORT_MODELS"

echo "Downloading forkger/manga-panel-rfdetr CoreML FP16 (58 MB)..."
# Download the .mlpackage directory cleanly using uv + huggingface_hub (handles Xet/LFS pointers automatically).
if command -v uv >/dev/null 2>&1; then
  uv run --with huggingface_hub python3 - <<'PY'
from huggingface_hub import snapshot_download
path = snapshot_download(
    repo_id="forkger/manga-panel-rfdetr",
    allow_patterns=["manga-panel-rfdetr-med-576-fp16.mlpackage/*", "manga-panel-rfdetr-med-576-fp16.mlpackage/**/*", "NOTICE"],
    local_dir="/tmp/lanark_rfdetr_download/repo",
)
print("Downloaded to:", path)
PY
else
  python3 -m pip install -q huggingface_hub
  python3 - <<'PY'
from huggingface_hub import snapshot_download
path = snapshot_download(
    repo_id="forkger/manga-panel-rfdetr",
    allow_patterns=["manga-panel-rfdetr-med-576-fp16.mlpackage/*", "manga-panel-rfdetr-med-576-fp16.mlpackage/**/*", "NOTICE"],
    local_dir="/tmp/lanark_rfdetr_download/repo",
)
print("Downloaded to:", path)
PY
fi

SRC_PKG="$WORK_DIR/repo/manga-panel-rfdetr-med-576-fp16.mlpackage"
if [ ! -d "$SRC_PKG" ]; then
  echo "ERROR: $SRC_PKG not found after download."
  exit 1
fi

echo "Installing MangaPanelRFDETR.mlpackage into Application Support..."
rm -rf "$APP_SUPPORT_MODELS/MangaPanelRFDETR.mlpackage" "$APP_SUPPORT_MODELS/MangaPanelRFDETR.mlmodelc"
cp -R "$SRC_PKG" "$APP_SUPPORT_MODELS/MangaPanelRFDETR.mlpackage"

if [ -d "$APP_RES" ]; then
  echo "Bundling MangaPanelRFDETR.mlpackage into dist/LanArk.app..."
  rm -rf "$APP_RES/MangaPanelRFDETR.mlpackage" "$APP_RES/ComicPanelDetector.mlpackage"
  cp -R "$SRC_PKG" "$APP_RES/MangaPanelRFDETR.mlpackage"
  if [ -f "$WORK_DIR/repo/NOTICE" ]; then
    cp "$WORK_DIR/repo/NOTICE" "$APP_RES/MangaPanelRFDETR.NOTICE"
  fi
  codesign --force --deep --sign - "$SCRIPT_DIR/dist/LanArk.app"
fi

echo "Done! Relaunch $SCRIPT_DIR/dist/LanArk.app to test Manga109 RF-DETR + MAGI sorting."
