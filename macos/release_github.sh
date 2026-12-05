#!/usr/bin/env bash
set -euo pipefail

export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
cd "$REPO_ROOT"

if ! command -v gh >/dev/null 2>&1; then
    echo "Error: 未找到 gh (GitHub CLI)，请先运行 brew install gh" >&2
    exit 1
fi

if ! gh auth status >/dev/null 2>&1; then
    echo "尚未登录 GitHub CLI，正在启动 gh auth login..."
    gh auth login
fi

# Read default APP_VERSION from build_app.sh so version stays single-source-of-truth
APP_VERSION="${APP_VERSION:-$(grep -E '^APP_VERSION=' "$SCRIPT_DIR/build_app.sh" | head -n 1 | sed -E 's/.*:-([^}]+)\}.*/\1/; s/"//g; s/APP_VERSION=//')}"
if [ -z "$APP_VERSION" ]; then
    echo "Error: 无法从 build_app.sh 读取 APP_VERSION" >&2
    exit 1
fi

TAG="macos-v${APP_VERSION}"
DMG_PATH="$SCRIPT_DIR/dist/LanArk-macOS-${APP_VERSION}.dmg"

echo "==> 1/4 编译并打包 LanArk-macOS-${APP_VERSION}.dmg..."
if [ "${1:-}" = "--dmg-only" ]; then
    "$SCRIPT_DIR/build_app.sh" --dmg-only
else
    "$SCRIPT_DIR/build_app.sh"
fi

if [ ! -f "$DMG_PATH" ]; then
    echo "Error: 未找到安装包 $DMG_PATH" >&2
    exit 1
fi

echo "==> 2/4 检查并推送最新代码到 main..."
if [ -n "$(git status --porcelain macos .gitignore)" ]; then
    git add .gitignore macos
    git commit -m "Release LanArk for macOS v${APP_VERSION}"
fi
git push origin main

echo "==> 3/4 创建并推送标签 ${TAG}..."
if git rev-parse "$TAG" >/dev/null 2>&1; then
    echo "标签 ${TAG} 已存在，跳过创建。"
else
    git tag -a "$TAG" -m "LanArk for macOS v${APP_VERSION}"
fi
git push origin "$TAG"

echo "==> 4/4 通过 gh 发布 GitHub Release (${TAG})..."
NOTES_FILE="$(mktemp "${TMPDIR:-/tmp}/lanark-notes.XXXXXX")"
trap 'rm -f "$NOTES_FILE"' EXIT
cat > "$NOTES_FILE" << EOF
## LanArk for macOS v${APP_VERSION}

原生 SwiftUI 打造的 LANraragi macOS 客户端（支持 macOS 14.0+，零第三方依赖）。

### 主要特性
- **多服务器与本地加密凭据**：支持多服务器配置切换，API Key 由应用通过 AES-256-GCM 加密保存在本地应用数据目录，不触发系统钥匙串弹窗。
- **书库浏览与护眼主题**：内置 5 套护眼主题配色、自动/2～12 列网格与列表切换、实时主页左右留白调节、封面悬停显示完整 Tag、阅读历史宫格视图与随机发现。
- **分类、收藏与合集（Tankoubon）**：支持静态/动态分类管理、一键收藏、合集卷次排序与阅读器内上下卷连读。
- **沉浸式桌面阅读器**：支持单页、无缝双页（含封面偏移）与瀑布流模式；支持键盘（方向键 / \`A\` / \`D\` / \`Space\` / \`Esc\` / \`T\`）与触控板双指翻页、居中捏合缩放、单指重压返回；内置可拉伸左侧缩略图栏、章节目录（ToC）与页面批注（Stamps）。
- **离线下载与应用内更新**：支持离线下载与零闪烁离线阅读；支持通过 GitHub Releases（\`macos-v*\` 独立版本通道）在应用内一键检查、下载并自动替换更新。

### 安装方式
1. 下载下方 \`LanArk-macOS-${APP_VERSION}.dmg\` 并双击打开。
2. 将 **LanArk** 图标拖入右侧 **Applications** 文件夹即可完成安装。
EOF

if gh release view "$TAG" >/dev/null 2>&1; then
    echo "Release ${TAG} 已存在，正在覆盖上传 DMG 附件..."
    gh release upload "$TAG" "$DMG_PATH" --clobber
    gh release edit "$TAG" --notes-file "$NOTES_FILE"
else
    gh release create "$TAG" "$DMG_PATH" \
        --title "LanArk for macOS v${APP_VERSION}" \
        --notes-file "$NOTES_FILE" \
        --latest=false
fi

echo "完成！已发布 macOS Release: ${TAG}"
