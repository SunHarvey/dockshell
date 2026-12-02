#!/bin/sh
# Shared paths are derived from this checkout, including paths containing spaces.
# Callers set DOCKSHELL_ROOT before sourcing this file.
set -eu

export CLANG_MODULE_CACHE_PATH="$DOCKSHELL_ROOT/.build/clang-module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$DOCKSHELL_ROOT/.build/swift-module-cache"

swift_build() {
    if [ "${DOCKSHELL_DISABLE_SPM_SANDBOX:-0}" = "1" ]; then
        set -- --disable-sandbox "$@"
    fi
    # Retain CLT-compatible resource handling until the default engine is revalidated.
    # Its deprecation notice is intentionally visible (user decision, 2026-11-02).
    xcrun swift build \
        --build-system native \
        --package-path "$DOCKSHELL_ROOT" \
        --scratch-path "$DOCKSHELL_ROOT/.build/app" \
        --cache-path "$DOCKSHELL_ROOT/.build/cache" \
        --config-path "$DOCKSHELL_ROOT/.build/configuration" \
        --security-path "$DOCKSHELL_ROOT/.build/security" \
        --disable-keychain --disable-netrc "$@"
}

check_configuration() {
    case "$1" in
        debug|release) ;;
        *) printf '%s\n' 'Configuration must be debug or release.' >&2; exit 2 ;;
    esac
}

# Verification is opt-in; application builds never pull in diagnostic targets.
build_verifier() {
    check_configuration "$1"
    swift_build -c "$1" --product dockshell-verify
}

prepare_verification() {
    if [ -n "${DOCKSHELL_TEST_BIN_PATH:-}" ]; then
        bin_path=$DOCKSHELL_TEST_BIN_PATH
        test -x "$bin_path/dockshell-verify"
    else
        sh "$DOCKSHELL_ROOT/Scripts/build.sh" "$1"
        build_verifier "$1"
        bin_path=$(swift_build -c "$1" --show-bin-path)
    fi
}
