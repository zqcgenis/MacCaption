#!/bin/bash
# 用真实录音检查完整流程。用法：Tests/audio.sh 模型.bin 录音.wav [en|de] [术语表.txt]
set -euo pipefail
ROOT="$(cd -- "$(dirname -- "$0")/.." && pwd)"
make -s -C "$ROOT/Vendor" -j4
mkdir -p "$ROOT/.build/tests"
SWIFTC=(swiftc)
FLAGS=(-lstdc++ -lm)
if [ "$(uname -s)" = Darwin ]; then
  SWIFTC=(xcrun swiftc -target arm64-apple-macosx14.0)
  FLAGS=(-lc++ -framework Accelerate -framework Foundation -framework Metal -framework MetalKit)
fi
cp "$ROOT/Tests/AudioTest.swift" "$ROOT/.build/tests/audio/main.swift" 2>/dev/null || { mkdir -p "$ROOT/.build/tests/audio"; cp "$ROOT/Tests/AudioTest.swift" "$ROOT/.build/tests/audio/main.swift"; }
"${SWIFTC[@]}" -swift-version 5 -O "$ROOT"/Sources/Core/*.swift "$ROOT/.build/tests/audio/main.swift" \
  -I "$ROOT/Vendor/CWhisper" -Xcc "-I$ROOT/Vendor/whisper.cpp/ggml/include" \
  -L "$ROOT/.build/whisper" -lwhisper "${FLAGS[@]}" -o "$ROOT/.build/tests/audio-test"
MODEL="$1"; WAV="$2"; shift 2
"$ROOT/.build/tests/audio-test" "$MODEL" "$ROOT/Resources/ggml-silero-v6.2.0.bin" "$WAV" "$@"
