#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
if [[ "$(uname -s)" != Darwin ]]; then echo '需要在 macOS 編譯；此腳本不會安裝系統元件。' >&2; exit 1; fi
if ! xcode-select -p >/dev/null 2>&1; then echo '需要 Xcode Command Line Tools（xcode-select --install）。' >&2; exit 1; fi
PY="$(command -v python3 || true)"
if [[ -z "$PY" ]]; then echo '需要 Python 3.10+。' >&2; exit 1; fi
"$PY" -c 'import sys; assert sys.version_info >= (3,10), "需要 Python 3.10+"'
fixture="$(mktemp -d -t aihub-tests)"
trap 'rm -rf "$fixture"' EXIT
AIHUB_HOME="$fixture/data" "$PY" -m unittest discover -s tests -v
xcrun swiftc -module-cache-path "$fixture/module-cache" -swift-version 5 -parse-as-library -D AIHUB_UPDATE_TEST -framework SwiftUI -framework AppKit macos/HubUpdater.swift -o "$fixture/update-policy-tests"
"$fixture/update-policy-tests"
APP="$PWD/dist/AI Hub.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp core/hub.py "$APP/Contents/Resources/hub.py"
SOURCE_COMMIT="$(git rev-parse --verify HEAD 2>/dev/null || printf unknown)"
"$PY" - "$APP/Contents/Info.plist" "$SOURCE_COMMIT" <<'PYCODE'
import pathlib, plistlib, re, sys
version = pathlib.Path('VERSION').read_text().strip()
if not re.fullmatch(r'[0-9]+\.[0-9]+\.[0-9]+', version): raise SystemExit('VERSION must use major.minor.patch')
major, minor, patch = map(int, version.split('.'))
data={"CFBundleName":"AI Hub","CFBundleDisplayName":"AI Hub","CFBundleIdentifier":"org.aihub.localbeta","CFBundlePackageType":"APPL","CFBundleExecutable":"AIHub","CFBundleVersion":str(1+major*1000000+minor*1000+patch),"CFBundleShortVersionString":version,"LSMinimumSystemVersion":"13.0","NSHighResolutionCapable":True,"AIHubPython":"/usr/bin/python3","AIHubSourceCommit":sys.argv[2]}
with open(sys.argv[1],"wb") as f: plistlib.dump(data,f)
PYCODE
xcrun swiftc -module-cache-path "$fixture/module-cache" -swift-version 5 -parse-as-library -O -framework SwiftUI -framework AppKit -framework Security macos/AIHub.swift macos/HubUpdater.swift -o "$APP/Contents/MacOS/AIHub"
codesign --force --sign - "$APP"
codesign --verify --deep --strict "$APP"
echo "已建立：$APP"
echo "本機開發版本，尚未 Apple 公證，不自動安裝。"
