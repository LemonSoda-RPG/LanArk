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

echo "==> 3/5 提交鸿蒙代码、版本号、说明文档与发布脚本并推送到 main（不提交 build-profile.json5、.sign/ 与 macos/）..."
if [ -n "$(git status --porcelain .gitignore AppScope/app.json5 entry README.md README_EN.md release_harmonyos.sh)" ]; then
    git add .gitignore AppScope/app.json5 entry README.md README_EN.md release_harmonyos.sh
    git commit -m "perf(harmonyos): lazy-load tankoubon chapters on demand (v${APP_VERSION})"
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
- **完整支持 Tankoubon（单行本）浏览与阅读**（合并社区 PR #2，感谢 @Quin3328）：支持打开单行本连续阅读、同步单行本进度、展示单行本封面，以及在阅读器和档案信息页中按包含的子档案快速跳转。
- **优化多卷大单行本打开速度**：改为先拉取单行本分卷区间并仅加载当前阅读卷页面列表，首屏秒开；翻页、跳卷或拖动进度条时自动按需加载目标卷，并在后台静默预取相邻卷，同时为单档案页面列表增加会话级内存缓存。
- **新增「单行本」独立视图**：书库左上角分类下拉菜单新增「单行本」入口，可集中查看服务器上的全部单行本。
- **新增客户端单行本管理功能**：
  - 书库多选模式新增「加入单行本」按钮，支持将多个档案批量加入已有单行本或直接新建单行本并加入。
  - 普通档案信息页新增「单行本」管理卡片，可查看所属单行本并勾选加入/移出。
  - 单行本信息页的「包含档案」列表支持将指定子档案移出单行本（保留服务器原档案）。
- **修复单行本设为封面返回 400 的问题**：阅读单行本时「设为封面」自动路由至 \`PUT /api/tankoubons/{id}/thumbnail?page=N\`。
- **修复单行本阅读器缩略图仅显示当前页附近几张的问题**：缩略图面板按单行本子档案分段自动换算各子档案 ID 与局部页码，并批量触发子档案页面缩略图生成。
- **修复单行本分类页角标与进度显示，以及切回「全部」后无法继续懒加载的问题**。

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
