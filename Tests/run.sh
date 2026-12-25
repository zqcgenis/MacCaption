#!/bin/bash
# 不需要模型的核心测试。macOS 和 Linux 都能运行。
set -euo pipefail
cd -- "$(dirname -- "$0")/.."
make -s -C Vendor -j4
mkdir -p .build/tests
SWIFTC=(swiftc)
FLAGS=(-lstdc++ -lm)
if [ "$(uname -s)" = Darwin ]; then
  SWIFTC=(xcrun swiftc -target arm64-apple-macosx14.0)
  FLAGS=(-lc++ -framework Accelerate -framework Foundation -framework Metal -framework MetalKit)
fi
cp Tests/CoreTests.swift .build/tests/main.swift
"${SWIFTC[@]}" -swift-version 5 -O Sources/Core/*.swift .build/tests/main.swift \
  -I Vendor/CWhisper -Xcc -IVendor/whisper.cpp/ggml/include \
  -L .build/whisper -lwhisper "${FLAGS[@]}" -o .build/tests/core-tests
.build/tests/core-tests
