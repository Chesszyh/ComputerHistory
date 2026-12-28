#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
version="$(cat VERSION)"
if [[ "$(uname -m)" != "arm64" ]]; then
    echo "只构建 Apple Silicon（arm64）包。" >&2
    exit 1
fi
arch="arm64"
skip_build=0
require_signing=0
build_dmg=0
for arg in "$@"; do
    case "$arg" in
        --skip-build) skip_build=1 ;;
        --require-signing) require_signing=1 ;;
        --dmg) build_dmg=1 ;;
        *) echo "Usage: $0 [--skip-build] [--require-signing] [--dmg]" >&2; exit 2 ;;
    esac
done
if [[ "$require_signing" -eq 1 && -z "${CODESIGN_IDENTITY:-}" ]]; then
    echo "错误：已指定 --require-signing，但未设置 CODESIGN_IDENTITY。" >&2
    exit 1
fi
if [[ "$skip_build" -eq 0 ]]; then
    bash scripts/build.sh -c release
fi
bin_dir="${COMPUTER_HISTORY_BIN_DIR:-$(swift build -c release --show-bin-path)}"
stage="$(mktemp -d)"
trap 'rm -rf "$stage"' EXIT
name="ComputerHistory-v${version}-macos-${arch}"
mkdir -p "$stage/$name" dist
for executable in computer-history computer-history-menubar; do
    cp "$bin_dir/$executable" "$stage/$name/$executable"
    strip -S "$stage/$name/$executable"
    if [[ -n "${CODESIGN_IDENTITY:-}" ]]; then
        case "$executable" in
            computer-history) suffix=cli;;
            computer-history-menubar) suffix=menubar;;
            computer-history-credentials) suffix=credentials;;
        esac
        codesign --force --sign "$CODESIGN_IDENTITY" --options runtime --timestamp --identifier "xyz.chesszyh.computer-history.$suffix" "$stage/$name/$executable"
    elif command -v local-codesign >/dev/null 2>&1; then
        local-codesign "$stage/$name/$executable"
    else
        codesign --force --sign - "$stage/$name/$executable"
    fi
    codesign --verify "$stage/$name/$executable"
done
python3 scripts/bundle-app.py --bin-dir "$bin_dir" --output "$stage/$name/ComputerHistory.app"
codesign --verify --deep --strict "$stage/$name/ComputerHistory.app"
cp "$stage/$name/ComputerHistory.app/Contents/MacOS/computer-history-credentials" "$stage/$name/computer-history-credentials"
cp scripts/manage-install.py "$stage/$name/manage-install.py"
cp LICENSE "$stage/$name/LICENSE"
cp docs/distribution.md "$stage/$name/README.md"
smoke_root="$stage/smoke-root"
mkdir -p "$smoke_root"
"$stage/$name/computer-history" --help >/dev/null
"$stage/$name/computer-history" --version | grep -q "$version"
"$stage/$name/ComputerHistory.app/Contents/MacOS/computer-history" --version | grep -q "$version"
"$stage/$name/computer-history" --schema-version >/dev/null
"$stage/$name/computer-history" diagnose --redact --out "$smoke_root" | grep -q "$version"
if [[ -n "${NOTARY_PROFILE:-}" ]]; then
    ditto -c -k --keepParent "$stage/$name/ComputerHistory.app" "$stage/notarize.zip"
    xcrun notarytool submit "$stage/notarize.zip" --keychain-profile "$NOTARY_PROFILE" --wait
    xcrun stapler staple "$stage/$name/ComputerHistory.app"
fi
COPYFILE_DISABLE=1 tar -czf "dist/$name.tar.gz" -C "$stage" "$name"
printf 'Created dist/%s.tar.gz\n' "$name"
if [[ "$build_dmg" -eq 1 ]]; then
    dmg_dir="$stage/dmg"
    mkdir -p "$dmg_dir"
    ditto "$stage/$name/ComputerHistory.app" "$dmg_dir/ComputerHistory.app"
    ln -s /Applications "$dmg_dir/Applications"
    hdiutil create -volname "ComputerHistory" -srcfolder "$dmg_dir" -ov -format UDZO "dist/$name.dmg" >/dev/null
    hdiutil verify "dist/$name.dmg" >/dev/null
    shasum -a 256 "dist/$name.dmg"
    printf 'Created and verified dist/%s.dmg\n' "$name"
fi
