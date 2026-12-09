#!/usr/bin/env bash
#
# SMCAMDProcessor one-click local/CI packaging script
#
# Flow: dependency preparation -> build 4 schemes -> cleanup -> flattened archive -> zip -> artifact summary
#
# Usage: ./Scripts/build.sh [options]
# See --help for details
#
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

# macOS zip writes a __MACOSX resource fork directory by default; export this variable to disable it
export COPYFILE_DISABLE=1

PROJECT="SMCAMDProcessor.xcodeproj"
CONFIGURATION="Release"
ARCHS="x86_64"
DERIVED_DATA="$ROOT/build/DerivedData"
OUT_DIR="$ROOT/build/Release"
ZIP_FILE="$ROOT/build/Release.zip"
SKIP_DEPS=0
# 0.7.6 (FR-B2): Pinned dependencies, so a build is reproducible and a changed upstream
# artifact is noticed. VirtualSMC 1.3.8 is tag commit b15991dd; the Lilu checksum is the
# sha256 digest GitHub publishes for the Lilu-1.7.2-DEBUG.zip release asset.
VSMC_REF="1.3.8"
VSMC_PINNED_COMMIT="b15991dd87e36a102bf159ea56490e3126245590"
LILU_TAG="1.7.2"
LILU_SHA256="e95df95d82e8b151047abf359ecd9c853755c59293e19dfcc3907da8fbd8cf89"
DO_CLEAN=0
DO_ZIP=1
VERBOSE=0

log()  { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[warn]\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m[error]\033[0m %s\n' "$*" >&2; exit 1; }

usage() {
    cat <<'EOF'
Usage: ./Scripts/build.sh [options]

Options:
  --configuration <Release|Debug>  Build configuration (default: Release)
  --arch <arch[,arch...]>         Target architectures, comma separated (default: x86_64)
  --derived-data <dir>             DerivedData path (default: build/DerivedData)
  --out <dir>                      Archive directory (default: build/Release)
  --zip <file>                     Archive path (default: build/Release.zip)
  --vsmc-ref <ref>                 VirtualSMC branch/tag/commit (default: 1.3.8)
  --skip-deps                      Skip dependency preparation
  --clean                          Clear DerivedData and output directories before building
  --no-zip                         Produce the archive directory only, do not package
  --verbose                        Print the full xcodebuild log
  -h, --help                       Show this help

Artifact layout (root of the extracted build/Release.zip):
  AMDRyzenCPUPowerManagement.kext/
  SMCAMDProcessor.kext/
  AMD Power Gadget.app/     (contains Contents/Library/LoginItems/APGLaunchHelper.app)
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
        --configuration) CONFIGURATION="${2:?--configuration requires an argument}"; shift 2 ;;
        --arch)          ARCHS="${2:?--arch requires an argument}"; shift 2 ;;
        --derived-data)  DERIVED_DATA="${2:?--derived-data requires an argument}"; shift 2 ;;
        --out)           OUT_DIR="${2:?--out requires an argument}"; shift 2 ;;
        --zip)           ZIP_FILE="${2:?--zip requires an argument}"; shift 2 ;;
        --vsmc-ref)      VSMC_REF="${2:?--vsmc-ref requires an argument}"; shift 2 ;;
        --with-lilu)     die "--with-lilu has been removed: Lilu.kext is now a required dependency" ;;
        --skip-deps)     SKIP_DEPS=1; shift ;;
        --clean)         DO_CLEAN=1; shift ;;
        --no-zip)        DO_ZIP=0; shift ;;
        --verbose)       VERBOSE=1; shift ;;
        -h|--help)       usage; exit 0 ;;
        *)               die "Unknown argument: $1 (use --help for usage)" ;;
    esac
done

case "$CONFIGURATION" in
    Release|Debug) ;;
    *) die "Unsupported build configuration: $CONFIGURATION" ;;
esac

# Normalize to absolute paths: later steps involve cd, so relative paths would resolve to the wrong location
abspath() {
    case "$1" in
        /*) printf '%s\n' "$1" ;;
        *)  printf '%s\n' "$ROOT/$1" ;;
    esac
}
DERIVED_DATA="$(abspath "$DERIVED_DATA")"
OUT_DIR="$(abspath "$OUT_DIR")"
ZIP_FILE="$(abspath "$ZIP_FILE")"

# rm -rf target guard: reject empty paths and the root directory
for p in "$DERIVED_DATA" "$OUT_DIR" "$ZIP_FILE"; do
    case "$p" in
        ""|"/") die "Refusing to use a dangerous path: '$p'" ;;
    esac
done

# ------------------------------------------------------------ prerequisite checks --
command -v xcodebuild >/dev/null 2>&1 || die "xcodebuild not found, please install Xcode and run xcode-select"
command -v git        >/dev/null 2>&1 || die "git not found"
command -v ditto      >/dev/null 2>&1 || die "ditto not found"
[ -f "$ROOT/$PROJECT/project.pbxproj" ] || die "Project file missing: $PROJECT"

if [ "$DO_ZIP" -eq 1 ]; then
    command -v zip >/dev/null 2>&1 || die "zip not found"
fi

# Archive architecture arguments
ARCH_ARGS=()
OLDIFS=$IFS
IFS=','
for a in $ARCHS; do
    if [ -n "$a" ]; then
        ARCH_ARGS+=("-arch" "$a")
    fi
done
IFS=$OLDIFS
[ ${#ARCH_ARGS[@]} -gt 0 ] || die "--arch must not be empty"

PRODUCTS_DIR="$DERIVED_DATA/Build/Products/$CONFIGURATION"
# 0.7.7 (FR-B7): Xcode's "Custom" build location preference (Settings > Locations >
# Advanced, IDECustomBuildProductsPath) overrides -derivedDataPath, so the products
# went elsewhere and the archive step packaged stale ones from an earlier run. Build
# settings given on the command line take precedence over that preference.
BUILD_LOCATION_ARGS=(
    "SYMROOT=$DERIVED_DATA/Build/Products"
    "OBJROOT=$DERIVED_DATA/Build/Intermediates.noindex"
)
LOG_FILE="$ROOT/build/build.log"

# ------------------------------------------------------- dependency preparation --
# Local layout: prebuilt dependencies may live outside the repository under ../sdk
# (Lilu.kext / VirtualSMC.kext, see .gitignore). Xcode's HEADER_SEARCH_PATHS points to
# Lilu.kext / VirtualSMC.kext inside the repository, so we create symlinks here to
# avoid downloading over the network just to "collect the dependencies".
# CI has no ../sdk, so its behaviour is exactly as before.
link_local_sdk_dep() {
    local name="$1" target="../sdk/$1"
    [ -e "$ROOT/$target" ] || return 0
    if [ -e "$ROOT/$name" ]; then
        return 0
    fi
    # A broken symlink (target deleted) must be removed first, otherwise the check
    # below treats it as "already ready" while the file is unreachable, and we fall
    # back to the download branch.
    if [ -L "$ROOT/$name" ]; then
        rm -f "$ROOT/$name"
    fi
    ln -s "$target" "$ROOT/$name" && log "Created symlink $name -> $target"
}

prepare_mackernel_sdk() {
    if [ -f "$ROOT/MacKernelSDK/Library/universal/libkmod.a" ]; then
        log "MacKernelSDK is ready"
        return 0
    fi
    log "Initializing MacKernelSDK submodule"
    git -C "$ROOT" submodule update --init --recursive \
        || die "MacKernelSDK submodule initialization failed (network problem? run git submodule update --init --recursive manually)"
}

prepare_virtual_smc() {
    # Two ways to satisfy the dependency:
    #   a) source clone layout (VirtualSMC/ in the repository root) - used by CI
    #   b) prebuilt kext layout (VirtualSMC.kext/Contents/Resources/VirtualSMCSDK)
    #      - used by the local layout. Building the kext only needs b: Xcode's
    #      HEADER_SEARCH_PATHS points to ${PROJECT_DIR}/VirtualSMC.kext/Contents/Resources,
    #      while ${PROJECT_DIR}/VirtualSMC is only a redundant search path, and a
    #      non-existent directory does not affect the build.
    if [ -f "$ROOT/VirtualSMC/VirtualSMCSDK/kern_vsmcapi.hpp" ]; then
        log "VirtualSMC is ready (source layout)"
        return 0
    fi
    if [ -f "$ROOT/VirtualSMC.kext/Contents/Resources/VirtualSMCSDK/kern_vsmcapi.hpp" ]; then
        log "VirtualSMC is ready (prebuilt kext layout)"
        return 0
    fi
    log "Cloning VirtualSMC (ref: $VSMC_REF)"
    rm -rf "$ROOT/VirtualSMC"
    if ! git clone --depth 1 --branch "$VSMC_REF" \
            https://github.com/acidanthera/VirtualSMC.git "$ROOT/VirtualSMC" >/dev/null 2>&1; then
        # --branch does not accept a commit SHA, so fall back to a full clone followed by checkout
        warn "--branch clone failed, trying a full clone and then checking out $VSMC_REF"
        rm -rf "$ROOT/VirtualSMC"
        git clone https://github.com/acidanthera/VirtualSMC.git "$ROOT/VirtualSMC" >/dev/null 2>&1 \
            || die "VirtualSMC clone failed, please check the network or use --vsmc-ref to specify a branch/tag"
        git -C "$ROOT/VirtualSMC" checkout "$VSMC_REF" \
            || die "VirtualSMC checkout $VSMC_REF failed"
    fi
    [ -f "$ROOT/VirtualSMC/VirtualSMCSDK/kern_vsmcapi.hpp" ] \
        || die "VirtualSMC clone finished but VirtualSMCSDK/kern_vsmcapi.hpp was not found, the ref may be incompatible"
    if [ "$VSMC_REF" = "1.3.8" ]; then
        local head
        head="$(git -C "$ROOT/VirtualSMC" rev-parse HEAD)"
        [ "$head" = "$VSMC_PINNED_COMMIT" ] \
            || die "VirtualSMC tag $VSMC_REF resolved to $head, expected $VSMC_PINNED_COMMIT"
    fi
}

prepare_lilu() {
    # Lilu.kext provides kernel headers such as Headers/kern_efi.hpp; building the
    # kext depends on it strongly. Equivalent to the default (prebuilt) mode of the
    # official bootstrap.sh, but without eval'ing a remote script.
    if [ -f "$ROOT/Lilu.kext/Contents/Resources/Headers/kern_api.hpp" ]; then
        log "Lilu.kext is ready"
        return 0
    fi
    local tag url tmp actual
    # 0.7.6 (FR-B2): A pinned release with a checksum instead of "latest" from the API.
    tag="$LILU_TAG"

    url="https://github.com/acidanthera/Lilu/releases/download/${tag}/Lilu-${tag}-DEBUG.zip"
    tmp="$(mktemp -d)" || die "Failed to create a temporary directory"
    log "Downloading Lilu $tag"
    curl -Lfs -o "$tmp/lilu.zip" "$url" || { rm -rf "$tmp"; die "Lilu download failed: $url"; }
    actual="$(shasum -a 256 "$tmp/lilu.zip" | awk '{print $1}')"
    [ "$actual" = "$LILU_SHA256" ] \
        || { rm -rf "$tmp"; die "Lilu archive checksum mismatch: got $actual, expected $LILU_SHA256"; }
    unzip -q "$tmp/lilu.zip" -d "$tmp" || { rm -rf "$tmp"; die "Failed to extract the Lilu archive"; }
    [ -d "$tmp/Lilu.kext" ] || { rm -rf "$tmp"; die "Lilu.kext was not found in the archive"; }

    # If Lilu.kext is a symlink to a dependency outside the repository, remove only the
    # symlink itself - rm -rf does not follow symlinks, but we distinguish them
    # explicitly here to avoid deleting ../sdk/Lilu.kext by mistake.
    if [ -L "$ROOT/Lilu.kext" ]; then
        rm -f "$ROOT/Lilu.kext"
    else
        rm -rf "$ROOT/Lilu.kext"
    fi
    mv "$tmp/Lilu.kext" "$ROOT/Lilu.kext"
    rm -rf "$tmp"
    [ -f "$ROOT/Lilu.kext/Contents/Resources/Headers/kern_api.hpp" ] \
        || die "Unexpected Lilu.kext structure: Contents/Resources/Headers/kern_api.hpp is missing"
}

if [ "$SKIP_DEPS" -eq 1 ]; then
    warn "Dependency preparation skipped"
else
    # Local layout: when prebuilt dependencies already exist outside the repository
    # under ../sdk, create the in-repository symlinks first so the checks below
    # succeed without downloading over the network.
    link_local_sdk_dep Lilu.kext
    link_local_sdk_dep VirtualSMC.kext
    prepare_mackernel_sdk
    prepare_lilu
    prepare_virtual_smc
fi

# --------------------------------------------------------------------- build --
# 0.7.6 (FR-B1): One log for the whole run. Every scheme used to truncate it, so
# build/build.log only ever held the last scheme's output.
mkdir -p "$(dirname "$LOG_FILE")"
: >"$LOG_FILE"

build_scheme() {
    local scheme="$1"
    log "Building $scheme ($CONFIGURATION, ${ARCHS})"
    printf '\n===== %s =====\n' "$scheme" >>"$LOG_FILE"
    if [ "$VERBOSE" -eq 1 ]; then
        xcodebuild -scheme "$scheme" -jobs 1 "${ARCH_ARGS[@]}" \
            -configuration "$CONFIGURATION" -derivedDataPath "$DERIVED_DATA" \
            "${BUILD_LOCATION_ARGS[@]}" 2>&1 | tee -a "$LOG_FILE"
    else
        if ! xcodebuild -scheme "$scheme" -jobs 1 "${ARCH_ARGS[@]}" \
                -configuration "$CONFIGURATION" -derivedDataPath "$DERIVED_DATA" \
                "${BUILD_LOCATION_ARGS[@]}" >>"$LOG_FILE" 2>&1; then
            # 0.7.6 (FR-B5): The log tail is mostly the failing command line (thousands of
            # characters); print the compiler diagnostics themselves first. On GitHub Actions
            # they also become ::error annotations, so they show on the run page.
            printf '\033[1;31m[error]\033[0m %s failed to build, compiler errors:\n' "$scheme" >&2
            local section errors
            section="$(awk -v s="===== $scheme =====" '$0 == s {found=1} found' "$LOG_FILE")"
            errors="$(printf '%s\n' "$section" | grep -E '(^|: )(fatal )?error: ' | grep -v '^\*\*' | sort -u | head -n 40 || true)"
            if [ -n "$errors" ]; then
                printf '%s\n' "$errors" >&2
                if [ -n "${GITHUB_ACTIONS:-}" ]; then
                    printf '%s\n' "$errors" | while IFS= read -r line; do
                        if [[ "$line" =~ ^(/[^:]+):([0-9]+):([0-9]+):\ (fatal\ )?error:\ (.*)$ ]]; then
                            printf '::error file=%s,line=%s,col=%s::%s\n' "${BASH_REMATCH[1]#"$ROOT"/}" \
                                "${BASH_REMATCH[2]}" "${BASH_REMATCH[3]}" "${BASH_REMATCH[5]}"
                        else
                            printf '::error::%s\n' "$line"
                        fi
                    done
                fi
            else
                printf '(no "error:" lines found)\n' >&2
            fi
            printf '\033[1;31m[error]\033[0m log tail:\n' >&2
            tail -n 20 "$LOG_FILE" | cut -c1-400 >&2
            exit 1
        fi
    fi
}

if [ "$DO_CLEAN" -eq 1 ]; then
    log "Cleaning DerivedData and output directories"
    rm -rf "$DERIVED_DATA" "$OUT_DIR" "$ZIP_FILE"
fi

# 0.7.7 (FR-B7): Every product must come from this run (Xcode touches each bundle at the
# end of a build, even an incremental one); see the check before archiving.
BUILD_STAMP="$(mktemp -t apg-build-stamp)"
trap 'rm -f "$BUILD_STAMP"' EXIT

# Ordering requirement: APGLaunchHelper must be built before AMD Power Gadget,
# because the latter's CopyFiles phase takes APGLaunchHelper.app from BUILT_PRODUCTS_DIR
build_scheme "AMDRyzenCPUPowerManagement"
build_scheme "APGLaunchHelper"
build_scheme "AMD Power Gadget"
build_scheme "SMCAMDProcessor"

# ------------------------------------------------------------------- cleanup --
log "Cleaning intermediate products"
rm -rf "$PRODUCTS_DIR"/*.dSYM "$PRODUCTS_DIR"/*.swiftmodule
# Keep only the helper embedded in AMD Power Gadget.app, delete the standalone top-level copy
rm -rf "$PRODUCTS_DIR/APGLaunchHelper.app"

# ------------------------------------------------------------------- archive --
log "Archiving to $OUT_DIR"
rm -rf "$OUT_DIR"
mkdir -p "$OUT_DIR"

for product in "AMDRyzenCPUPowerManagement.kext" "SMCAMDProcessor.kext" "AMD Power Gadget.app"; do
    [ -e "$PRODUCTS_DIR/$product" ] || die "Build product missing: $PRODUCTS_DIR/$product"
    [ "$PRODUCTS_DIR/$product" -nt "$BUILD_STAMP" ] \
        || die "Stale build product (not built by this run): $PRODUCTS_DIR/$product. Check where build/build.log says it was linked."
    ditto "$PRODUCTS_DIR/$product" "$OUT_DIR/$product"
done

# Embedded helper verification
[ -d "$OUT_DIR/AMD Power Gadget.app/Contents/Library/LoginItems/APGLaunchHelper.app" ] \
    || die "APGLaunchHelper.app was not found inside AMD Power Gadget.app"

if [ "$DO_ZIP" -eq 1 ]; then
    log "Packaging $ZIP_FILE"
    mkdir -p "$(dirname "$ZIP_FILE")"
    rm -f "$ZIP_FILE"
    # Package inside the staging directory so the archive root is the product itself
    ( cd "$OUT_DIR" && zip -r -q -X "$ZIP_FILE" . -x '*.DS_Store' ) \
        || die "Packaging failed: $ZIP_FILE"
fi

# ------------------------------------------------------------------- summary --
plist_get() {
    /usr/libexec/PlistBuddy -c "Print :$2" "$1" 2>/dev/null || echo "N/A"
}

printf '\n'
log "Artifact summary"
printf '  %s\n' "--------------------------------------------------------------"

for bundle in "AMDRyzenCPUPowerManagement.kext" "SMCAMDProcessor.kext"; do
    path="$OUT_DIR/$bundle"
    plist="$path/Contents/Info.plist"
    bin="$path/Contents/MacOS/${bundle%.kext}"
    printf '  %s\n' "$bundle"
    printf '    CFBundleVersion          : %s\n' "$(plist_get "$plist" CFBundleVersion)"
    printf '    CFBundleShortVersionString: %s\n' "$(plist_get "$plist" CFBundleShortVersionString)"
    printf '    Architectures           : %s\n' "$(lipo -archs "$bin" 2>/dev/null || echo 'N/A')"
    printf '    Signature               : %s\n' \
        "$(codesign -dv "$path" 2>&1 | sed -n 's/^Signature=//p' | head -1)"
    printf '    Dependencies            : %s\n' \
        "$(plist_get "$plist" OSBundleLibraries | tr '\n' ' ')"
done

for app in "AMD Power Gadget.app"; do
    path="$OUT_DIR/$app"
    plist="$path/Contents/Info.plist"
    printf '  %s\n' "$app"
    printf '    CFBundleVersion          : %s\n' "$(plist_get "$plist" CFBundleVersion)"
    printf '    CFBundleShortVersionString: %s\n' "$(plist_get "$plist" CFBundleShortVersionString)"
    printf '    Embedded helper         : %s\n' \
        "$([ -d "$path/Contents/Library/LoginItems/APGLaunchHelper.app" ] && echo 'APGLaunchHelper.app (OK)' || echo 'missing')"
done

printf '  %s\n' "--------------------------------------------------------------"

if [ "$DO_ZIP" -eq 1 ]; then
    printf '  Archive: %s (%s)\n' "$ZIP_FILE" "$(du -h "$ZIP_FILE" | cut -f1 | tr -d ' ')"
    printf '  Contents:\n'
    unzip -l "$ZIP_FILE" | sed -n '4,$p' | sed 's/^/    /'
fi

printf '\n'
log "Done"
