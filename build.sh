#!/bin/sh
# Build MacPlayer.app (Apple Silicon arm64 only, unsigned) with swiftc.
# Run scripts/build-deps.sh first so deps/lib/libmpv.dylib exists.
# No Xcode project is used: the app is a plain swiftc build over the
# system frameworks plus the LGPL libmpv built by build-deps.sh.
set -eu
cd "$(dirname "$0")"

# Minimum macOS for the whole app. swiftc without an explicit target
# defaults to the build machine's macOS, which made early binaries
# refuse to run on macOS 13.7.8. Pin it here; build-deps.sh pins the
# same for C, ObjC, C++, and mpv's Swift sources.
export MACOSX_DEPLOYMENT_TARGET=13.0

if [ ! -f deps/lib/libmpv.dylib ]; then
    echo "error: deps/lib/libmpv.dylib not found — run ./scripts/build-deps.sh first" >&2
    exit 1
fi

# Guard: the plural openFiles: [String] delegate method must never
# come back (v1.0.8 crash: AppKit passes NSURL objects on macOS 13,
# and the NSArray-to-[String] force-cast aborts before our code
# runs). Use application(_:open:) ([URL]) plus singular openFile:.
if grep -rn 'func application.*openFiles' Sources/; then
    echo "error: plural openFiles delegate method found — use application(_:open:) / singular openFile: instead" >&2
    exit 1
fi

APP="MacPlayer.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$APP/Contents/Frameworks"

# Compile all Swift sources targeting macOS 13.0 arm64.
# On macOS 10.14.4+ (including macOS 13.7.8), Swift is ABI-stable and
# lives in the OS dyld shared cache (/usr/lib/swift/). We MUST link
# against the system Swift runtime — NEVER bundle a second libswiftCore
# or stub out /usr/lib/swift/ overlays, which breaks AppKit/Foundation
# ObjC bridging ("-[__SwiftValue isEqualToString:]: unrecognized selector").
swiftc -O -whole-module-optimization \
    -target arm64-apple-macos13.0 \
    -I Sources \
    -Xcc -ISources \
    -Xcc -Ideps/include \
    -Xcc -ISources/CMPV \
    -L deps/lib -lmpv \
    -framework AppKit -framework AVFoundation -framework Metal \
    -framework QuartzCore -framework Security -framework CoreMedia \
    -Xlinker -rpath -Xlinker @executable_path/../Frameworks \
    Sources/MacPlayer/*.swift \
    -o "$APP/Contents/MacOS/MacPlayer"

cp Info.plist "$APP/Contents/Info.plist"

# Bundle libmpv and every non-system dylib it links against (from
# deps/lib or Homebrew), rewriting their install names to @rpath so
# the app never depends on Homebrew or build-machine paths at runtime.
copy_dylib() {
    src="$1"
    base="$(basename "$src")"
    # Never copy system Swift runtime libraries into Contents/Frameworks.
    case "$base" in
        libswift*.dylib) return 0 ;;
    esac
    if [ ! -f "$APP/Contents/Frameworks/$base" ]; then
        cp -f "$src" "$APP/Contents/Frameworks/$base" 2>/dev/null || true
        chmod +w "$APP/Contents/Frameworks/$base" 2>/dev/null || true
        install_name_tool -id "@rpath/$base" "$APP/Contents/Frameworks/$base" 2>/dev/null || true
    fi
}
for lib in deps/lib/*.dylib; do
    [ -e "$lib" ] || continue
    copy_dylib "$lib"
done

# Copy transitive Homebrew dylib dependencies to a fixpoint.
while :; do
    before="$(ls "$APP/Contents/Frameworks" | wc -l)"
    for bundled in "$APP"/Contents/Frameworks/*.dylib; do
        [ -e "$bundled" ] || continue
        otool -L "$bundled" 2>/dev/null | awk '{print $1}' | grep '^/opt/homebrew/.*\.dylib$' | while read -r dep; do
            copy_dylib "$dep"
        done
    done
    after="$(ls "$APP/Contents/Frameworks" | wc -l)"
    [ "$after" = "$before" ] && break
done

# MoltenVK ICD manifest: the Vulkan loader only finds the bundled
# MoltenVK driver if VK_ICD_FILENAMES points at this file (see
# MPVPlayer.pointVulkanAtBundledMoltenVK). It lives in Resources, NOT
# in Frameworks: Contents/Frameworks is a code location, and a loose
# .json there makes `codesign --verify --deep` fail ("code object is
# not signed at all"), which killed the 1.0.17 build at Guard 2.
# Resources files are sealed by the top-level bundle signature.
# The manifest's library_path is rewritten to point back at the
# dylib: "../Frameworks/libMoltenVK.dylib" (relative to this file —
# the loader resolves relative paths against the manifest's own
# directory). Without it, vo=gpu fails with
# VK_ERROR_INCOMPATIBLE_DRIVER on a clean Mac (the 1.0.13–1.0.16
# black screen).
test -f "$APP/Contents/Frameworks/libMoltenVK.dylib" \
    || { echo "error: libMoltenVK.dylib missing from Contents/Frameworks/ — run ./scripts/build-deps.sh first" >&2; exit 1; }
if [ -f deps/share/vulkan/icd.d/MoltenVK_icd.json ]; then
    sed 's#"library_path": "./libMoltenVK.dylib"#"library_path": "../Frameworks/libMoltenVK.dylib"#' \
        deps/share/vulkan/icd.d/MoltenVK_icd.json > "$APP/Contents/Resources/MoltenVK_icd.json"
else
    echo "error: MoltenVK_icd.json missing from deps — run ./scripts/build-deps.sh first" >&2
    exit 1
fi

# Rewrite non-system references inside bundled dylibs to @rpath/<basename>.
for bundled in "$APP"/Contents/Frameworks/*.dylib; do
    [ -e "$bundled" ] || continue
    otool -L "$bundled" 2>/dev/null | awk '{print $1}' | grep -E '^(@rpath/|/opt/homebrew/|/Users/|deps/lib/)' | while read -r dep; do
        base="$(basename "$dep")"
        case "$base" in
            libswift*.dylib) continue ;;
        esac
        install_name_tool -change "$dep" "@rpath/$base" "$bundled" 2>/dev/null || true
    done
done

# Rewrite the executable's own non-system load commands to @rpath/<basename>.
otool -L "$APP/Contents/MacOS/MacPlayer" | awk '{print $1}' | grep '\.dylib$' | grep -v -E '^(@rpath|/usr/lib/|/System/)' | while read -r dep; do
    base="$(basename "$dep")"
    install_name_tool -change "$dep" "@rpath/$base" "$APP/Contents/MacOS/MacPlayer"
done

# Clean LC_RPATH: remove any build-machine or Xcode toolchain paths
# (/Applications/, /Users/, /opt/homebrew/) while preserving
# @executable_path/../Frameworks, @loader_path, and /usr/lib/swift.
for binary in "$APP/Contents/MacOS/MacPlayer" "$APP"/Contents/Frameworks/*.dylib; do
    [ -e "$binary" ] || continue
    for rp in $(otool -l "$binary" 2>/dev/null | awk '/LC_RPATH/{p=1} p && /path/{print $2; p=0}' || true); do
        case "$rp" in
            @executable_path/../Frameworks|@loader_path|@loader_path/../Frameworks|/usr/lib/swift) ;;
            *)
                echo "removing build-machine RPATH $rp from $(basename "$binary")"
                install_name_tool -delete_rpath "$rp" "$binary" 2>/dev/null || true
                ;;
        esac
    done
done
if ! otool -l "$APP/Contents/MacOS/MacPlayer" | awk '/LC_RPATH/{p=1} p && /path/{print $2; p=0}' | grep -qx '@executable_path/../Frameworks'; then
    install_name_tool -add_rpath "@executable_path/../Frameworks" "$APP/Contents/MacOS/MacPlayer"
fi

# App icon: build MacPlayer.icns from assets/MacPlayer-icon-1024.png
# (1024x1024) with sips + iconutil, if the source PNG is present.
if [ -f assets/MacPlayer-icon-1024.png ]; then
    ICONSET="$(mktemp -d)/MacPlayer.iconset"
    mkdir -p "$ICONSET"
    sips -z 16 16     assets/MacPlayer-icon-1024.png --out "$ICONSET/icon_16x16.png" >/dev/null
    sips -z 32 32     assets/MacPlayer-icon-1024.png --out "$ICONSET/icon_16x16@2x.png" >/dev/null
    sips -z 32 32     assets/MacPlayer-icon-1024.png --out "$ICONSET/icon_32x32.png" >/dev/null
    sips -z 64 64     assets/MacPlayer-icon-1024.png --out "$ICONSET/icon_32x32@2x.png" >/dev/null
    sips -z 128 128   assets/MacPlayer-icon-1024.png --out "$ICONSET/icon_128x128.png" >/dev/null
    sips -z 256 256   assets/MacPlayer-icon-1024.png --out "$ICONSET/icon_128x128@2x.png" >/dev/null
    sips -z 256 256   assets/MacPlayer-icon-1024.png --out "$ICONSET/icon_256x256.png" >/dev/null
    sips -z 512 512   assets/MacPlayer-icon-1024.png --out "$ICONSET/icon_256x256@2x.png" >/dev/null
    sips -z 512 512   assets/MacPlayer-icon-1024.png --out "$ICONSET/icon_512x512.png" >/dev/null
    sips -z 1024 1024 assets/MacPlayer-icon-1024.png --out "$ICONSET/icon_512x512@2x.png" >/dev/null
    iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/MacPlayer.icns"
    rm -rf "$(dirname "$ICONSET")"
fi

# Bundle third-party licence texts (LGPL compliance) BEFORE signing so
# local builds and CI builds produce identical, signature-sealed bundles.
mkdir -p "$APP/Contents/Resources/LICENSES"
[ -f LICENSE ] && cp -f LICENSE "$APP/Contents/Resources/LICENSES/MacPlayer-MIT-LICENSE.txt"
for f in deps/share/doc/*/*LICENSE* deps/share/doc/*/*LICENCE* deps/share/doc/*/*COPYING* \
         deps/share/licenses/* deps/share/licenses/*/* \
         .deps-build/src/*/LICENSE* .deps-build/src/*/LICENCE* .deps-build/src/*/COPYING*; do
    # Prefix with the parent directory name so same-named files
    # (e.g. several packages' LICENSE) do not overwrite each other.
    # Many deps install no licence file at all (e.g. libjpeg-turbo only
    # installs LICENSE.md, meson deps install none), so also collect from
    # the downloaded source trees, which always carry the licence text.
    [ -f "$f" ] || continue
    dest="$(basename "$(dirname "$f")")-$(basename "$f")"
    cp -f "$f" "$APP/Contents/Resources/LICENSES/$dest" 2>/dev/null || true
done
cat > "$APP/Contents/Resources/LICENSES/README.txt" <<'LICEOF'
Third-party licences (LGPL)
-----------------------------
MacPlayer itself is MIT (see MacPlayer-MIT-LICENSE.txt).
The bundled playback engine is built from:
  - libmpv  (LGPLv2.1+, built with meson -Dgpl=false)
    https://github.com/mpv-player/mpv
  - FFmpeg  (LGPLv2.1+, built with --disable-gpl)
    https://ffmpeg.org
  - libplacebo, libass, dav1d, freetype, harfbuzz, fribidi, libunibreak,
    libjpeg-turbo, lcms2, uchardet, shaderc, Vulkan-Loader
The engine ships as separate dynamic libraries in Contents/Frameworks/
with @rpath install names, so a compatible library can be swapped in
(LGPL relinking). scripts/build-deps.sh reproduces the exact build.
LICEOF

# Ad-hoc re-sign (no paid certificate): install_name_tool edits above
# invalidate the dylibs' original signatures, and macOS 13 kills the
# app at launch with "Code Signature Invalid" when a dependent dylib
# fails validation. Re-sign every modified binary and the bundle itself.
for f in "$APP"/Contents/Frameworks/*.dylib; do
    [ -e "$f" ] || continue
    codesign --force --sign - --timestamp=none "$f"
done
codesign --force --sign - --timestamp=none "$APP/Contents/MacOS/MacPlayer"
codesign --force --sign - --timestamp=none "$APP"

echo "--- checks ---"
file "$APP/Contents/MacOS/MacPlayer"
lipo -info "$APP/Contents/MacOS/MacPlayer"

# Guard 1: the binary must declare minos 13.0.
otool -l "$APP/Contents/MacOS/MacPlayer" | grep -A3 LC_BUILD_VERSION | grep -q "minos 13.0" \
    || { echo "error: MacPlayer minos is not 13.0" >&2; otool -l "$APP/Contents/MacOS/MacPlayer" | grep -A3 LC_BUILD_VERSION >&2; exit 1; }

# Guard 2: the ad-hoc signature must verify.
codesign --verify --deep "$APP" || { echo "error: codesign verify failed" >&2; exit 1; }

# Guard 3: NEVER bundle any libswift*.dylib in Contents/Frameworks/
# (v1.0.4-v1.0.10 dual-runtime crash on macOS 13.7.8).
if ls "$APP/Contents/Frameworks"/libswift*.dylib >/dev/null 2>&1; then
    echo "error: Swift runtime dylibs must not be bundled in Contents/Frameworks/ (breaks macOS 13 ObjC bridging)" >&2
    ls -la "$APP/Contents/Frameworks"/libswift*.dylib >&2
    exit 1
fi

# Guard 4: no bundled binary may link macOS 26-only /usr/lib/libhvf.dylib
# or reference Swift 6.2 / macOS 14+ symbols missing on macOS 13.7.8.
for f in "$APP/Contents/MacOS/MacPlayer" "$APP"/Contents/Frameworks/*.dylib; do
    [ -e "$f" ] || continue
    if otool -L "$f" | grep -q '/usr/lib/libhvf\.dylib'; then
        echo "error: $f links /usr/lib/libhvf.dylib (macOS 26-only)" >&2
        exit 1
    fi
    if nm -u "$f" 2>/dev/null | grep -q '__StaticArrayStorageCN'; then
        echo "error: $f references Swift 6.2-only symbol __StaticArrayStorageCN (missing on macOS 13.7.8)" >&2
        exit 1
    fi
done

# Guard 5: no bundled binary may carry a build-machine LC_RPATH.
for f in "$APP/Contents/MacOS/MacPlayer" "$APP"/Contents/Frameworks/*.dylib; do
    [ -e "$f" ] || continue
    bad="$(otool -l "$f" 2>/dev/null | awk '/LC_RPATH/{p=1} p && /path/{print $2; p=0}' | grep -E '/Applications/|/Users/|/opt/homebrew/' || true)"
    if [ -n "$bad" ]; then
        echo "error: $f has build-machine RPATH: $bad" >&2
        exit 1
    fi
done
if ! otool -l "$APP/Contents/MacOS/MacPlayer" | awk '/LC_RPATH/{p=1} p && /path/{print $2; p=0}' | grep -qx '@executable_path/../Frameworks'; then
    echo "error: MacPlayer executable lacks @executable_path/../Frameworks RPATH" >&2
    exit 1
fi

# Guard 6: every bundled dylib must contain an arm64 slice.
for f in "$APP"/Contents/Frameworks/*.dylib; do
    [ -e "$f" ] || continue
    if ! lipo -archs "$f" 2>/dev/null | grep -qw arm64; then
        echo "error: $f has no arm64 slice: $(lipo -archs "$f" 2>/dev/null)" >&2
        exit 1
    fi
done

# Guard 7: every @rpath dependency referenced by the app or bundled
# dylibs must exist in Contents/Frameworks/.
for f in "$APP/Contents/MacOS/MacPlayer" "$APP"/Contents/Frameworks/*.dylib; do
    [ -e "$f" ] || continue
    for dep in $(otool -L "$f" 2>/dev/null | awk 'NR>1 {print $1}' | grep '^@rpath/' || true); do
        base="$(basename "$dep")"
        if [ ! -f "$APP/Contents/Frameworks/$base" ]; then
            echo "error: $(basename "$f") references $dep, which is missing from Contents/Frameworks/" >&2
            exit 1
        fi
    done
done

# Guard 8: every bundled binary must declare minimum macOS <= 13.0.
echo "--- bundled binaries: minimum macOS ---"
for f in "$APP/Contents/MacOS/MacPlayer" "$APP"/Contents/Frameworks/*.dylib; do
    [ -e "$f" ] || continue
    minos="$(otool -l "$f" | awk '/LC_BUILD_VERSION/{p=1} p&&/minos/{print $2; exit} /LC_VERSION_MIN_MACOSX/{q=1} q&&/version/{print $2; exit}')"
    echo "$(basename "$f"): minos ${minos:-unknown}"
    major="${minos%%.*}"
    case "$major" in
        ''|*[!0-9]*)
            echo "error: $(basename "$f") declares no minimum macOS" >&2
            exit 1
            ;;
        *)
            if [ "$major" -gt 13 ]; then
                echo "error: $(basename "$f") requires macOS $minos (> 13.0) — build it from source with -mmacosx-version-min=13.0" >&2
                exit 1
            fi
            ;;
    esac
done

# Guard 9: icon check.
if [ -f assets/MacPlayer-icon-1024.png ]; then
    test -f "$APP/Contents/Resources/MacPlayer.icns" || { echo "error: MacPlayer.icns missing" >&2; exit 1; }
fi

# Guard 10: no absolute build-machine or Homebrew path may remain.
for f in "$APP/Contents/MacOS/MacPlayer" "$APP"/Contents/Frameworks/*.dylib; do
    [ -e "$f" ] || continue
    if otool -L "$f" | grep -E '/Users/|/opt/homebrew/'; then
        echo "error: absolute dylib path remains in $f" >&2
        otool -L "$f" >&2
        exit 1
    fi
done

ls -lh "$APP/Contents/Frameworks/" | head -30
echo "Built: $APP"
