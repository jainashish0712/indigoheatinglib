#!/usr/bin/env bash
# Builds both dylibs into <repo>/lut-dist/ with release notes. Needs macOS + Xcode; GitHub runs it through build.yml.
# One dylib failing does not hold back the other. Works wherever the folder sits in the repo.
set -uo pipefail
OUT="${GITHUB_WORKSPACE:-$PWD}/lut-dist"
cd "$(dirname "$0")" || exit 1
mkdir -p "$OUT"

# Stops here on a LUT the dylibs could not use.
cc -O1 -Wall -Wextra test_lut.c -o test_lut && ./test_lut LUT.cube || {
  echo "::error::LUT.cube is not usable, nothing was built"
  exit 1
}

build() { # name, extra linker flags
  local name="$1" commands
  shift
  xcrun -sdk iphoneos clang -arch arm64 -dynamiclib -O2 -fobjc-arc -Wall -Wextra -miphoneos-version-min=15.0 \
    -framework Foundation -framework CoreFoundation -framework UIKit -framework QuartzCore -framework CoreGraphics "$@" \
    -Wl,-sectcreate,__TEXT,__lut,LUT.cube \
    -install_name "@rpath/$name.dylib" "$name.m" -o "$name.dylib" || return 1
  codesign -f -s - "$name.dylib" || return 1
  commands="$(otool -l "$name.dylib")" # captured first: with pipefail, grep -q could stop otool early and hide a match
  grep -q __lut <<<"$commands" || return 1
  mv "$name.dylib" "$OUT/"
}

# Runs the dylibs' own code on this Mac. Only reported: this Mac is not an iPhone, so a failure does not hold back files.
check() { # source, extra linker flags
  local name="$1"
  shift
  clang -fobjc-arc -Wall -framework Foundation "$@" "$name.m" -o "$name" && "./$name" LUT.cube
}

result() { if "$@"; then echo passed; else echo FAILED; fi; }

photos="$(result build IndigoLUT -framework Photos -framework ImageIO 2>&1 | tee /dev/stderr | tail -n 1)"
preview="$(result build IndigoLUTPreview -framework Metal 2>&1 | tee /dev/stderr | tail -n 1)"
check_photo="$(result check test_photo -framework CoreGraphics -framework ImageIO 2>&1 | tee /dev/stderr | tail -n 1)"
check_preview="$(result check test_gpu -framework Metal 2>&1 | tee /dev/stderr | tail -n 1)"

cat >"$OUT/notes.md" <<EOF
- **IndigoLUT.dylib** (build: $photos): saves photos without HDR and with the LUT baked in while the "LUT" button is on.
- **IndigoLUTPreview.dylib** (build: $preview): shows the LUT in the viewfinder. Button "VIEW".

Checks on the build Mac: photo conversion $check_photo, preview colours $check_preview.
EOF
cat "$OUT/notes.md"
[ "$photos" = passed ] || echo "::error::IndigoLUT.dylib did not build"
[ "$preview" = passed ] || echo "::error::IndigoLUTPreview.dylib did not build"
[ "$photos" = passed ] || [ "$preview" = passed ]
