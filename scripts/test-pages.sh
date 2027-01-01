#!/bin/zsh
# Opens every page of the app with sample data, off screen, and checks what can be read on it.
# Never runs RamClean itself or touches its data. KEEP_PAGES=<folder> also saves a picture of each page there.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build
xcodegen generate --quiet
log=build/test-pages.log
[[ -n ${KEEP_PAGES:-} ]] && export TEST_RUNNER_KEEP_PAGES="$KEEP_PAGES"
failed=0
xcodebuild test -project RamClean.xcodeproj -scheme PageTests -destination "platform=macOS,arch=$(uname -m)" \
  -derivedDataPath build/DerivedData > "$log" 2>&1 || failed=$?
grep -E "error: |Executed [0-9]+ test|\*\* TEST" "$log" | grep -v "xctest\[" | sort -u || tail -20 "$log"
exit $failed
