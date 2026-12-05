#!/usr/bin/env bash
set -euo pipefail

export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"

REPO_ROOT="$(cd "$(dirname "$0")" && pwd)"
cd "$REPO_ROOT"

DEVECO_APP="/Applications/DevEco-Studio.app"
if [ ! -d "$DEVECO_APP" ]; then
    echo "Error: 未找到 $DEVECO_APP，请确认已将 DevEco Studio 安装到「应用程序」目录。" >&2
    exit 1
fi

export DEVECO_SDK_HOME="$DEVECO_APP/Contents/sdk"
if [ -d "$DEVECO_APP/Contents/jbr/Contents/Home" ]; then
    export JAVA_HOME="$DEVECO_APP/Contents/jbr/Contents/Home"
    export PATH="$JAVA_HOME/bin:$PATH"
fi
export PATH="$DEVECO_APP/Contents/tools/node/bin:$DEVECO_APP/Contents/tools/ohpm/bin:$DEVECO_APP/Contents/tools/hvigor/bin:$PATH"

if ! command -v hvigorw >/dev/null 2>&1; then
    echo "Error: 未在 DevEco Studio 中找到 hvigorw，请检查 DevEco Studio 版本。" >&2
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

echo "==> 3/5 提交鸿蒙代码、版本号、忽略规则与发布脚本并推送到 main（不提交 build-profile.json5 与 .sign/）..."
if [ -n "$(git status --porcelain .gitignore AppScope/app.json5 entry release_harmonyos.sh)" ]; then
    git add .gitignore AppScope/app.json5 entry release_harmonyos.sh
    git commit -m "Fix HarmonyOS ArkTS reserved-name warnings and release v${APP_VERSION}"
fi
git push origin main

echo "==> 4/5 创建并推送标签 ${TAG}..."
if git rev-parse "$TAG" >/dev/null 2>&1; then
    echo "标签 ${TAG} 已存在，跳过创建。"
else
    git tag -a "$TAG" -m "LanArk for HarmonyOS ${TAG}"
fi
git push origin "$TAG"

echo "==> 5/5 通过 gh 发布 GitHub Release (${TAG}，仅上传未签名 HAP)..."
NOTES_FILE="$RELEASE_TMP/notes.md"
cat > "$NOTES_FILE" << EOF
## LanArk for HarmonyOS ${TAG}

### 更新内容
- 全面美化书库、分类、详情页及阅读器界面，重构图片降采样管线并新增设为封面与实时阅读进度显示。
- 强化安全校验，修复懒加载、重复加载与缓存相关问题，进一步优化内存占用。
- 新增合集/收藏、阅读器概览面板及批量操作支持。
- 修复 ArkTS 保留名生命周期警告，并修复下拉通知栏/控制中心时隐私模糊闪烁的问题。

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
