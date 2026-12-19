#!/bin/bash
# build.sh: package the app into build/homepad/ (resources.rcc + manifest + icon).
# Needs Qt's rcc. Easiest: pip install PySide6 (it ships one).
set -e
HERE=$(cd "$(dirname "$0")" && pwd)
RCC=${RCC:-$(python3 -c 'import PySide6,os;print(os.path.join(os.path.dirname(PySide6.__file__),"Qt/libexec/rcc"))' 2>/dev/null || command -v rcc)}
[ -x "$RCC" ] || { echo "rcc not found: pip install PySide6, or set RCC=/path/to/rcc"; exit 1; }
O=$HERE/build/homepad; rm -rf "$O"; mkdir -p "$O"
(cd "$HERE/app" && "$RCC" --binary --no-compress --format-version 2 -o "$O/resources.rcc" application.qrc)
cp "$HERE/app/manifest.json" "$HERE/app/icon.png" "$O/"
echo "built -> $O"
