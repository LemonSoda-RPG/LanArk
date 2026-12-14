#!/usr/bin/env bash
set -euo pipefail

export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"

REPO_ROOT="$(cd "$(dirname "$0")" && pwd)"
cd "$REPO_ROOT"

CLI_TOOL_DIR="${COMMANDLINE_TOOL_DIR:-$HOME/Developer/command-line-tools}"
DEVECO_APP="/Applications/DevEco-Studio.app"

if [ -d "$CLI_TOOL_DIR/sdk" ]; then
    export DEVECO_SDK_HOME="$CLI_TOOL_DIR/sdk"
    export PATH="$CLI_TOOL_DIR/tool/node/bin:$CLI_TOOL_DIR/bin:$PATH"
elif [ -d "$DEVECO_APP" ]; then
    export DEVECO_SDK_HOME="$DEVECO_APP/Contents/sdk"
    if [ -d "$DEVECO_APP/Contents/jbr/Contents/Home" ]; then
        export JAVA_HOME="$DEVECO_APP/Contents/jbr/Contents/Home"
        export PATH="$JAVA_HOME/bin:$PATH"
    fi
    export PATH="$DEVECO_APP/Contents/tools/node/bin:$DEVECO_APP/Contents/tools/ohpm/bin:$DEVECO_APP/Contents/tools/hvigor/bin:$PATH"
else
    echo "Error: 未找到 HarmonyOS Command Line Tools ($CLI_TOOL_DIR) 或 DevEco Studio ($DEVECO_APP)。" >&2
    exit 1
fi

if ! command -v hvigorw >/dev/null 2>&1; then
    echo "Error: 未找到 hvigorw，请检查 Command Line Tools 或 DevEco Studio 环境变量配置。" >&2
    exit 1
fi

if ! command -v gh >/dev/null 2>&1; then
    echo "Error: 未找到 gh (GitHub CLI)，请先运行 brew install gh" >&2
    exit 1
fi

if ! gh auth status >/dev/null 2>&1; then
    echo "尚未登录 GitHub CLI，正在启动 gh auth login..."
    gh auth login
fi

# Read versionName from AppScope/app.json5
APP_VERSION="$(grep -E '"versionName"' "$REPO_ROOT/AppScope/app.json5" | head -n 1 | sed -E 's/.*"versionName"[[:space:]]*:[[:space:]]*"([^"]+)".*/\1/')"
if [ -z "$APP_VERSION" ]; then
    echo "Error: 无法从 AppScope/app.json5 读取 versionName" >&2
    exit 1
fi

TAG="v${APP_VERSION}"

RELEASE_TMP="$(mktemp -d "${TMPDIR:-/tmp}/lanark-harmony-release.XXXXXX")"
trap 'rm -rf "$RELEASE_TMP"' EXIT

echo "==> 1/5 安装依赖 (ohpm install)..."
ohpm install --all

echo "==> 2/5 使用 DevEco Studio 工具链编译 HarmonyOS Release HAP (v${APP_VERSION})..."
hvigorw clean --no-daemon
hvigorw assembleHap --mode module -p product=default -p buildMode=release --no-daemon

OUT_DIR="$REPO_ROOT/entry/build/default/outputs/default"
UNSIGNED_HAP="$OUT_DIR/entry-default-unsigned.hap"

if [ ! -f "$UNSIGNED_HAP" ]; then
    echo "Error: 未在 $OUT_DIR 找到未签名产物 entry-default-unsigned.hap。" >&2
    ls -la "$OUT_DIR" || true
    exit 1
fi

UNSIGNED_OUT="$RELEASE_TMP/LanArk-HarmonyOS-v${APP_VERSION}-unsigned.hap"
cp "$UNSIGNED_HAP" "$UNSIGNED_OUT"
echo "未签名发布包就绪："
ls -lh "$UNSIGNED_OUT"

echo "==> 3/5 提交鸿蒙代码、版本号与发布脚本并推送到 main（不提交 build-profile.json5、.sign/ 与 macos/）..."
if [ -n "$(git status --porcelain .gitignore AppScope/app.json5 entry oh-package.json5 oh-package-lock.json5 quantize_rfdetr_int8.py README.md README_EN.md release_harmonyos.sh)" ]; then
    git add .gitignore AppScope/app.json5 entry oh-package.json5 oh-package-lock.json5 quantize_rfdetr_int8.py README.md README_EN.md release_harmonyos.sh
    git commit -m "feat(harmonyos): add AI guided manga panel reading mode (v${APP_VERSION})"
fi
git push origin main

echo "==> 4/5 更新并推送标签 ${TAG}..."
git tag -f -a "$TAG" -m "LanArk for HarmonyOS ${TAG}"
git push origin "$TAG" --force

echo "==> 5/5 通过 gh 发布 GitHub Release (${TAG}，仅上传未签名 HAP)..."
NOTES_FILE="$RELEASE_TMP/notes.md"
cat > "$NOTES_FILE" << EOF
## LanArk for HarmonyOS ${TAG}

### 更新内容
- **新增 AI 漫画分镜阅读模式（Guided Panel Mode）**：内置量化版 RF-DETR-Medium（INT8 ONNX，36 MB，基于 \`@ohos/onnxruntime\` 在独立 Worker 线程本地离线推理）+ MAGI 拓扑阅读顺序排序，支持按分镜逐格自动缩放居中阅读、四向暗角遮罩与整页分镜编号预览跳转。
- **支持分镜多页后台预检测**：预检测页数自动跟随设置中的「预加载页数」，翻页前即完成分镜识别与镜头准备，实现零闪烁原子切页。
- **新增「分镜框选范围」设置**：支持在保持分镜中心不变的前提下，按 \`默认 / +5% / +10% / +15% / +20% / +30%\` 对识别框长宽等比外扩；可在全局设置页设定默认值，也可在阅读器快捷设置面板中实时调整。

### 安装包说明
- **未签名版本**：\`$(basename "$UNSIGNED_OUT")\`（需使用签名工具重签后安装）
EOF

if gh release view "$TAG" >/dev/null 2>&1; then
    echo "Release ${TAG} 已存在，正在覆盖上传未签名 HAP 附件..."
    gh release upload "$TAG" "$UNSIGNED_OUT" --clobber
    gh release edit "$TAG" --title "LanArk ${TAG}" --notes-file "$NOTES_FILE"
else
    gh release create "$TAG" "$UNSIGNED_OUT" \
        --title "LanArk ${TAG}" \
        --notes-file "$NOTES_FILE" \
        --latest
fi

echo "完成！已成功发布 HarmonyOS 未签名 Release: ${TAG}"
