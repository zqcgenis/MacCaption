#!/bin/bash
set -euo pipefail
cd -- "$(dirname -- "$0")"
CHECK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/maccaption-checks.XXXXXX")"
trap 'rm -rf "$CHECK_DIR"' EXIT
xcrun swiftc -swift-version 5 -parse-as-library Transcript.swift Tests/TranscriptChecks.swift -o "$CHECK_DIR/Checks"
"$CHECK_DIR/Checks"
