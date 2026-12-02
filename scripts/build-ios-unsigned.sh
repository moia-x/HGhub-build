#!/usr/bin/env bash
set -euo pipefail

VERSION="${1:?Usage: build-ios-unsigned.sh VERSION}"
ROOT="$(pwd)"
LOG="$ROOT/ios-build-session.log"
ADDR_FILE="$(node -p "require('os').tmpdir() + '/' + require('./src-tauri/tauri.conf.json').identifier + '-server-addr'")"
GEN_ASSETS="$ROOT/src-tauri/gen/apple/build/assets"
mkdir -p artifacts
rm -f "$ADDR_FILE"

# 前端必须先同步构建好。后台的 tauri 会话与前台 xcodebuild 是并行的，
# 等它自己跑完 vite 再取产物会拿到空目录 -> WebView 白屏闪退。
pnpm build

# Xcode 工程把 gen/apple/build/assets 作为文件夹引用拷进 .app/assets/，提前喂给它。
mkdir -p "$(dirname "$GEN_ASSETS")"
rm -rf "$GEN_ASSETS"
cp -R "$ROOT/dist" "$GEN_ASSETS"
test -s "$GEN_ASSETS/index.html"

# Tauri 2.10.1 has no ios --no-sign flag. Keep its release options server
# alive for the generated Xcode 'Build Rust Code' phase instead.
pnpm tauri ios build --open --ci --features custom-protocol >"$LOG" 2>&1 &
SESSION_PID=$!
cleanup() {
  kill "$SESSION_PID" 2>/dev/null || true
  cat "$LOG"
}
trap cleanup EXIT
for ((attempt = 0; attempt < 180; attempt++)); do
  if ! kill -0 "$SESSION_PID" 2>/dev/null; then
    echo 'Tauri build session exited before becoming ready' >&2
    exit 1
  fi
  if [[ -s "$ADDR_FILE" ]]; then
    break
  fi
  sleep 1
done
if [[ ! -s "$ADDR_FILE" ]]; then
  echo 'Timed out waiting for the Tauri build options server' >&2
  exit 1
fi

# Tauri generates lowercase debug/release configurations. Using Release
# silently selected debug in the original workflow.
XCODE_TOOLCHAIN="$(xcode-select -p)/Toolchains/XcodeDefault.xctoolchain"
test -d "$XCODE_TOOLCHAIN/usr/lib/swift/iphoneos"
xcodebuild build \
  -toolchain com.apple.dt.toolchain.XcodeDefault \
  -project src-tauri/gen/apple/huangguo-client.xcodeproj \
  -scheme huangguo-client_iOS \
  -configuration release \
  -sdk iphoneos \
  -destination 'generic/platform=iOS' \
  -derivedDataPath "$ROOT/build_output" \
  TOOLCHAIN_DIR="$XCODE_TOOLCHAIN" \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY=""

APP="$ROOT/build_output/Build/Products/release-iphoneos/HGhub.app"
EXECUTABLE=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$APP/Info.plist")
test -s "$APP/$EXECUTABLE"
file "$APP/$EXECUTABLE" | grep 'Mach-O.*arm64'
# Avoid grep -q with pipefail: early pipe closure can hide a match.
strings "$APP/$EXECUTABLE" > "$ROOT/ios-binary-strings.txt"
if grep -F 'localhost:1420' "$ROOT/ios-binary-strings.txt"; then
  echo 'Refusing to package a development build' >&2
  exit 1
fi

# Tauri 的 iOS 打包会把前端资源复制进 .app/assets/。这里用 xcodebuild 直接产出 .app，
# 绕过了 tauri 的打包步骤，assets/ 会是空目录：WebView 取不到 index.html，
# 主线程在 run() 里 unwrap 失败 -> abort（表现为白屏闪退）。必须手动补齐。
if [[ ! -s "$APP/assets/index.html" ]]; then
  echo "[assets] bundle assets missing, restoring from tauri output or dist/"
  rm -rf "$APP/assets"
  mkdir -p "$APP/assets"
  cp -R "$ROOT/dist/." "$APP/assets/"
fi
test -s "$APP/assets/index.html"
# index.html 里的 /assets/xxx 是相对 web 根目录的，web 根 = .app/assets/
for ref in $(grep -o 'assets/[A-Za-z0-9._-]*\.(js|css)' -E "$APP/assets/index.html" | sort -u || true); do
  test -s "$APP/assets/$ref" || { echo "[assets] referenced file missing: $APP/assets/$ref" >&2; exit 1; }
done
ASSET_FILES=$(find "$APP/assets" -type f | wc -l)
echo "[assets] files=$ASSET_FILES size=$(du -sh "$APP/assets" | cut -f1)"
test "$ASSET_FILES" -ge 3 || { echo "[assets] too few asset files" >&2; exit 1; }

PACKAGE_DIR=$(mktemp -d)
mkdir -p "$PACKAGE_DIR/Payload"
cp -R "$APP" "$PACKAGE_DIR/Payload/"
IPA="$ROOT/artifacts/HGhub_${VERSION}_ios.ipa"
(cd "$PACKAGE_DIR" && zip -qr "$IPA" Payload)
unzip -tq "$IPA"
unzip -Z1 "$IPA" | grep -E '^Payload/HGhub\.app/assets/index\.html$' >/dev/null
unzip -Z1 "$IPA" | grep -E '^Payload/HGhub\.app/assets/assets/index-[A-Za-z0-9_-]+\.js$' >/dev/null
ls -lh "$IPA"
