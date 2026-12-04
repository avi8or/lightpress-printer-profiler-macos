#!/bin/bash
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
product=$(plutil -extract CFBundleExecutable raw "$root/Resources/Info.plist")
bundle="$root/.build/$product.app"
mode=${1:-run}
case "$mode" in
  run|--build|--verify|--verify-home|--verify-windows|--verify-proof|--verify-guide) ;;
  *) echo "Usage: $0 [--build|--verify|--verify-home|--verify-windows|--verify-proof|--verify-guide]" >&2; exit 2 ;;
esac
if [[ "$mode" == "--verify-proof" || "$mode" == "--verify-guide" ]]; then
  : "${LIGHTPRESS_VERIFY_ICC:?Set LIGHTPRESS_VERIFY_ICC to a readable RGB printer output ICC.}"
  [[ -r "$LIGHTPRESS_VERIFY_ICC" ]] || { echo "Cannot read the specified printer ICC." >&2; exit 1; }
fi

work=$(mktemp -d "${TMPDIR:-/tmp}/LightpressPrinterProfiler-build.XXXXXX")
minimum=$(plutil -extract LSMinimumSystemVersion raw "$root/Resources/Info.plist")
for arch in arm64 x86_64; do
  xcrun swiftc -O -module-name LightpressPrinterProfiler -target "$arch-apple-macosx$minimum" -module-cache-path "${TMPDIR:-/tmp}/LightpressPrinterProfiler-swift-modules" "$root"/Sources/*.swift -o "$work/$product-$arch"
done
xcrun lipo -create "$work/$product-arm64" "$work/$product-x86_64" -output "$work/$product"
rm "$work/$product-arm64" "$work/$product-x86_64"
mkdir -p "$bundle/Contents/MacOS" "$bundle/Contents/Resources"
cp "$root/Resources/Info.plist" "$bundle/Contents/"
cp "$root/Resources/preview-reference.cgats" "$root/Resources/AppIcon.icns" "$root"/Resources/quality-*.png "$bundle/Contents/Resources/"
cp "$root/script/mock-chartread.sh" "$root/script/mock-spotread.sh" "$root/script/mock-instruments.tsv" "$bundle/Contents/Resources/"
mkdir -p "$bundle/Contents/Resources/Help"
cp "$root"/Resources/Help/* "$bundle/Contents/Resources/Help/"
mv "$work/$product" "$bundle/Contents/MacOS/$product"
codesign --force --sign - --timestamp=none "$bundle"
echo "Built $bundle"
if [[ "$mode" == "--build" ]]; then exit 0; fi
if [[ "$mode" == "run" ]]; then exec open -n "$bundle"; fi

echo "Verification output: $work"
verify() {
  local name=$1 success=$2
  shift 2
  local launch=(-n -g -W)
  # Guide images need the active toolbar and selection colors.
  if [[ "$name" == "guide" ]]; then launch=(-n -W); fi
  open "${launch[@]}" --stdout "$work/$name.log" --stderr "$work/$name.err" "$bundle" --args "$@"
  cat "$work/$name.log"
  if ! grep -Fq "$success" "$work/$name.log"; then
    cat "$work/$name.err" >&2
    echo "$name did not complete" >&2
    exit 1
  fi
}
if [[ "$mode" == "--verify" || "$mode" == "--verify-home" ]]; then
  verify home "Verified project search" --verify --home-check --verification-directory "$work/Home-${work##*.}"
  if [[ "$mode" == "--verify-home" ]]; then exit 0; fi
fi
if [[ "$mode" == "--verify" || "$mode" == "--verify-windows" ]]; then
  verify windows "Verified workspace, auxiliary windows and inspector sizing." --verify --window-check --verification-directory "$work/Windows-${work##*.}"
  if [[ "$mode" == "--verify-windows" ]]; then exit 0; fi
fi
if [[ "$mode" == "--verify-proof" ]]; then
  verify proof "Verified matched intent pixels" --verify --proof-check --verify-icc "$LIGHTPRESS_VERIFY_ICC" --verification-directory "$work"
  exit 0
fi
if [[ "$mode" == "--verify-guide" ]]; then
  verify guide "Verified printed-sheet guide sequence." --verify --guide-check --verify-icc "$LIGHTPRESS_VERIFY_ICC" --verification-directory "$work/Guide"
  exit 0
fi
fixture="${LIGHTPRESS_VERIFY_ICC:-/System/Library/ColorSync/Profiles/Generic CMYK Profile.icc}"
[[ -r "$fixture" ]] || { echo "Set LIGHTPRESS_VERIFY_ICC to a readable printer ICC." >&2; exit 1; }
verify workflow "Verified 48 slots, 12 replacements" --verify --verify-icc "$fixture" --preview "$work/preview.png" --verification-directory "$work"
verify relaunch "Verified workspace frame" --verify --relaunch-check --verification-directory "$work"
verify layout "Verified 45, 90 and 150 dpi TIFFs" --layout --layout-proof "$work" --target-io-proof --verification-directory "$work/Layout"
verify profiling "Verified profiling workflows" --verify --profiling-check --verification-directory "$work/Profiling verification"
