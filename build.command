#!/bin/bash
# MacCaption 2.0：编译、下载模型、自检、安装。
# 可以重复运行，已经完成的步骤会自动跳过。
# 用法：bash build.command [--no-open | --build-only]
cd -- "$(dirname -- "$0")" || exit 1
LOG="$PWD/build.log"
NAME="MacCaption 2"
APP="$PWD/$NAME.app"
BIN="$APP/Contents/MacOS/MacCaption2"
SUPPORT="$HOME/Library/Application Support/MacCaption 2"
MODEL="$SUPPORT/ggml-large-v3-turbo.bin"
MODEL_URL="https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-large-v3-turbo.bin"
MODEL_SHA1="4af2b29d7ec73d781377bfd1758ca957a807e941"  # 来自 whisper.cpp 官方 models/README.md

step() { printf '\n==> %s\n' "$1"; }
fail() { printf '\n没有完成：%s\n' "$1"; exit 1; }

check_mac() {
  step "1/5 检查这台 Mac"
  [ "$(uname -s)" = Darwin ] && [ "$(uname -m)" = arm64 ] || fail "需要 Apple 芯片的 Mac。"
  local version major minor
  version="$(sw_vers -productVersion)"
  major="${version%%.*}"; minor="$(echo "$version" | cut -d. -f2)"
  if [ "$major" -lt 14 ] || { [ "$major" -eq 14 ] && [ "${minor:-0}" -lt 4 ]; }; then
    fail "需要 macOS 14.4 或更高版本，现在是 $version。"
  fi
  if ! xcrun --find swiftc >/dev/null 2>&1; then
    xcode-select --install 2>/dev/null
    fail "缺少 Apple 命令行工具。请在弹出的窗口里点安装，装好后再运行一次。"
  fi
  echo "macOS $version · $(sysctl -n machdep.cpu.brand_string) · $(($(sysctl -n hw.memsize) / 1073741824)) GB 内存"
  xcrun swiftc --version 2>&1 | head -1
  echo "SDK $(xcrun --sdk macosx --show-sdk-version)"
}

build_engine() {
  step "2/5 编译识别引擎（第一次大约 1 到 3 分钟）"
  make -C Vendor -j"$(sysctl -n hw.ncpu)" || fail "识别引擎编译出错。"
}

build_app() {
  step "3/5 编译 $NAME"
  rm -rf "$APP"
  mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/术语表"
  xcrun swiftc -swift-version 5 -parse-as-library -O -module-name MacCaption \
    -target arm64-apple-macosx14.4 Sources/Core/*.swift Sources/App/*.swift \
    -I Vendor/CWhisper -Xcc -IVendor/whisper.cpp/ggml/include \
    -L .build/whisper -lwhisper -lc++ \
    -framework Accelerate -framework Metal -framework MetalKit -framework Foundation \
    -framework AVFoundation -framework CoreAudio -framework AudioToolbox \
    -framework AppKit -framework SwiftUI \
    -o "$BIN" || fail "程序编译出错。"
  cp Info.plist "$APP/Contents/Info.plist"
  cp Resources/ggml-silero-v6.2.0.bin "$APP/Contents/Resources/"
  cp Resources/术语表/*.txt "$APP/Contents/Resources/术语表/"
  # 自己的术语表放在这个文件夹里就会一起装进去；它不会上传到 GitHub。
  if ls 我的术语表/*.txt >/dev/null 2>&1; then
    cp 我的术语表/*.txt "$APP/Contents/Resources/术语表/"
  fi
  codesign --force --sign - "$APP" || fail "签名出错。"
  echo "已生成 $NAME.app"
}

model_is_good() { [ -f "$1" ] && [ "$(shasum -a 1 "$1" | cut -d' ' -f1)" = "$MODEL_SHA1" ]; }

download_model() {
  step "4/5 准备识别模型 large-v3-turbo（约 1.6 GB，只需下载一次）"
  mkdir -p "$SUPPORT"
  if model_is_good "$MODEL"; then echo "模型已经在本机，校验通过"; return; fi
  local free; free="$(df -g "$SUPPORT" | awk 'NR==2 {print $4}')"
  [ "${free:-9}" -ge 4 ] || fail "磁盘剩余空间不足 4 GB。"
  # 断点续传：网络中断后再运行一次，会接着下载。
  local progress=(-sS); local screen=/dev/stderr
  if (: >/dev/tty) 2>/dev/null; then progress=(--progress-bar); screen=/dev/tty; fi
  curl -fL "${progress[@]}" --retry 5 --retry-delay 3 -C - -o "$MODEL.part" "$MODEL_URL" 2>"$screen"
  if ! model_is_good "$MODEL.part"; then
    if [ "$(stat -f %z "$MODEL.part" 2>/dev/null || echo 0)" -ge 1600000000 ]; then
      rm -f "$MODEL.part"
      fail "下载的模型不完整，已删除。请再运行一次。"
    fi
    fail "模型没有下载完。请检查网络后再运行一次，会接着下载。"
  fi
  mv "$MODEL.part" "$MODEL"
  echo "下载完成，校验通过"
}

self_test() {
  step "5/5 自检（识别一段 11 秒的英文录音）"
  local arguments=(--selftest "$MODEL" Resources/ggml-silero-v6.2.0.bin Resources/selftest-jfk.wav americans country)
  if "$BIN" "${arguments[@]}"; then
    rm -f "$SUPPORT/disable-metal-tensor"
    return
  fi
  echo "换用兼容模式再试一次…"
  if GGML_METAL_TENSOR_DISABLE=1 "$BIN" "${arguments[@]}"; then
    touch "$SUPPORT/disable-metal-tensor"
    echo "已记住使用兼容模式"
    return
  fi
  fail "自检没有通过。"
}

install_app() {
  local target="/Applications/$NAME.app"
  if pgrep -x MacCaption2 >/dev/null; then
    fail "$NAME 正在运行。请先退出它，再运行一次。"
  fi
  if ! { rm -rf "$target" && ditto "$APP" "$target"; } 2>/dev/null; then
    target="$HOME/Applications/$NAME.app"
    mkdir -p "$HOME/Applications" && rm -rf "$target" && ditto "$APP" "$target" || fail "安装出错。"
  fi
  printf '\n全部完成。已安装到 %s\n原来的 1.4 版没有改动。\n' "$target"
  [ "${1:-}" = "--no-open" ] || open "$target"
}

main() {
  date '+%Y-%m-%d %H:%M:%S'
  check_mac
  build_engine
  build_app
  [ "${1:-}" = "--build-only" ] && return
  download_model
  self_test
  install_app "${1:-}"
}

main "$@" 2>&1 | tee "$LOG"
exit "${PIPESTATUS[0]}"
