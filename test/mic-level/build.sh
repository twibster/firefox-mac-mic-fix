#!/bin/bash
# Build MicMatrix.app (ad-hoc signed) next to this script.
set -euo pipefail
cd "$(dirname "$0")"
APP=MicMatrix.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
cp Info.plist "$APP/Contents/Info.plist"
swiftc -O -o "$APP/Contents/MacOS/MicMatrix" MicMatrix.swift
codesign --force --sign - "$APP"
echo "built $(pwd)/$APP"
