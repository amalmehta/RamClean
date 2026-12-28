#!/bin/zsh
# Builds RamClean.app into build/ (Release). Needs Xcode 16+ and xcodegen (brew install xcodegen).
# --run: quit any RamClean that's running (an older copy may have opened at login) and open the new build.
# --install: also put it in /Applications (replacing the copy there) and open it with Always open on.
# --universal: build for Apple silicon and Intel. By default it builds only for this Mac's chip,
#   which compiles half as much; release.sh always builds both.
set -euo pipefail
run=false; install=false; archs=$(uname -m)
for arg in "$@"; do
  case $arg in
    --run) run=true ;;
    --install) install=true ;;
    --universal) archs="arm64 x86_64" ;;
    *) echo "Unknown option $arg (use --run, --install and/or --universal)" >&2; exit 2 ;;
  esac
done
cd "$(dirname "$0")/.."
mkdir -p build
xcodegen generate --quiet
log=build/xcodebuild.log
# Ad-hoc signing gives each build a new identity, so macOS forgets RamClean's Accessibility
# access every rebuild. A "RamClean Development" certificate in your keychain keeps it stable
# (docs/INSTRUCTIONS.md says how to make one).
sign=()
if security find-identity -v -p codesigning 2>/dev/null | grep -q '"RamClean Development"'; then
  sign=(CODE_SIGN_IDENTITY="RamClean Development")
  echo "Signing with RamClean Development"
elif identity=$(security find-identity -v -p codesigning 2>/dev/null | sed -n 's/.*"\(Apple Development: [^"]*\)".*/\1/p' | head -1) && [[ -n $identity ]]; then
  sign=(CODE_SIGN_IDENTITY="$identity")
  echo "Signing with your Apple Development certificate"
fi
if ! xcodebuild -project RamClean.xcodeproj -scheme RamClean -configuration Release \
  -destination 'generic/platform=macOS' ARCHS="$archs" ONLY_ACTIVE_ARCH=NO \
  -derivedDataPath build/DerivedData "${sign[@]}" build > "$log" 2>&1; then
  grep -E "error:" "$log" || tail -20 "$log"
  echo "Build failed; build/RamClean.app is unchanged. Full log: $log" >&2
  exit 1
fi
grep -E "BUILD" "$log" || true
rm -rf build/RamClean.app
cp -R build/DerivedData/Build/Products/Release/RamClean.app build/RamClean.app

echo "Built for $archs"
if $run || $install; then
  # By exact name: matching the path would also match any shell with that path in its command.
  running() { pgrep -x RamClean > /dev/null }
  # Tell RamClean Keeper this quit is on purpose, or it would open the old copy again.
  data="$HOME/Library/Application Support/RamClean"
  mkdir -p "$data" && print -n user > "$data/quit-intent"
  # Each quit reaches one copy, so keep asking until none are left (a Debug build may be running too).
  # A busy Mac can take a while to get to it.
  for _ in {1..120}; do
    running || break
    osascript -e 'tell application id "com.amalmehta.RamClean" to quit' > /dev/null 2>&1 || true
    sleep 0.5
  done
  if running; then
    # Not a quit on purpose after all: if it closes later, Keeper should open it again.
    rm -f "$data/quit-intent"
    echo "RamClean didn't quit; quit it yourself and run: open build/RamClean.app" >&2
    exit 1
  fi
  if $install; then
    # Copy next to the old one first, so a failed copy never leaves you without RamClean.
    new="/Applications/.RamClean-new.app"
    rm -rf "$new" && ditto build/RamClean.app "$new"
    rm -rf /Applications/RamClean.app && mv "$new" /Applications/RamClean.app
    open /Applications/RamClean.app --args --keep-open
    echo "Installed /Applications/RamClean.app and opened it; it now stays open"
  else
    open build/RamClean.app
    echo "Built and opened build/RamClean.app"
  fi
else
  echo "Built build/RamClean.app — open it with: open build/RamClean.app (or build with --run)"
fi
