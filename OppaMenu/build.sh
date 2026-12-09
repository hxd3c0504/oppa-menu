#!/bin/sh
set -eu
cd "$(dirname "$0")"
app=OppaMenu.app/Contents
mkdir -p "$app/MacOS" "$app/Resources"
cp Assets/* "$app/Resources/"
cp Info.plist "$app/Info.plist"
swiftc -O -module-cache-path "${TMPDIR:-/tmp}/oppa-menu-modules" Menu.swift OppaWindow.swift TunnelStatus.swift NodePanel.swift -o "$app/MacOS/OppaMenu"
xattr -dr com.apple.FinderInfo OppaMenu.app 2>/dev/null || true
codesign --force --sign - OppaMenu.app
codesign --verify --strict OppaMenu.app
