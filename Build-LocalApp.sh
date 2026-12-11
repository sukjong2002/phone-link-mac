#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"

min_os="$(/usr/libexec/PlistBuddy -c 'Print :LSMinimumSystemVersion' "$PWD/Info.plist")"
sdk_version="$(xcrun --show-sdk-version --sdk macosx)"
swift build -Xlinker -platform_version -Xlinker macos -Xlinker "$min_os" -Xlinker "$sdk_version" --product PhoneLinkMac
products="$(swift build --show-bin-path)"
actual_sdk="$(vtool -show-build "$products/PhoneLinkMac" | awk '/^[[:space:]]*sdk[[:space:]]+/ { print $2; exit }')"
if [ "$actual_sdk" != "$sdk_version" ]; then
    printf 'Unexpected Mach-O SDK version: expected %s, got %s\n' "$sdk_version" "$actual_sdk" >&2
    exit 1
fi
app="$PWD/.build/PhoneLinkMac.app"
bundle_id="${PHONELINK_BUNDLE_ID:-dev.seokjong.PhoneLinkMac}"
identity="${PHONELINK_SIGNING_IDENTITY:--}"

if [ "$identity" != "-" ]; then
    match_line="$(security find-identity -p codesigning | grep -F -- "$identity" | head -n 1 || true)"
    if [ -z "$match_line" ]; then
        printf 'No code-signing identity matches %s\n' "$identity" >&2
        exit 1
    fi
    if printf '%s\n' "$match_line" | grep -E 'CSSMERR_TP_CERT_(EXPIRED|REVOKED)' >/dev/null; then
        printf 'Code-signing identity is expired or revoked: %s\n' "$match_line" >&2
        exit 1
    fi
fi

if [ ! -f "$PWD/Resources/AppIcon.icns" ]; then
    printf 'Missing icon file: %s\n' "$PWD/Resources/AppIcon.icns" >&2
    exit 1
fi

l10n_files=(
    "en.lproj/InfoPlist.strings"
    "en.lproj/Localizable.strings"
    "en.lproj/Localizable.stringsdict"
    "ko.lproj/InfoPlist.strings"
    "ko.lproj/Localizable.strings"
    "ko.lproj/Localizable.stringsdict"
)

for rel in "${l10n_files[@]}"; do
    if [ ! -f "$PWD/Resources/$rel" ]; then
        printf 'Missing localization file: %s\n' "$PWD/Resources/$rel" >&2
        exit 1
    fi
    plutil -lint "$PWD/Resources/$rel" >/dev/null
done

has_all_l10n() {
    local target_app="$1"
    local rel
    for rel in "${l10n_files[@]}"; do
        [ -f "$target_app/Contents/Resources/$rel" ] || return 1
        plutil -lint "$target_app/Contents/Resources/$rel" >/dev/null 2>&1 || return 1
    done
    return 0
}

fingerprint="$(
    shasum -a 256 "$products/PhoneLinkMac" Info.plist Resources/AppIcon.icns \
        Resources/en.lproj/InfoPlist.strings \
        Resources/en.lproj/Localizable.strings \
        Resources/en.lproj/Localizable.stringsdict \
        Resources/ko.lproj/InfoPlist.strings \
        Resources/ko.lproj/Localizable.strings \
        Resources/ko.lproj/Localizable.stringsdict
    printf '%s\n%s\n%s\n' "$bundle_id" "$identity" "${PHONELINK_CODESIGN_TIMESTAMP:-0}"
)"
stamp="$PWD/.build/PhoneLinkMac.signature-input"
if [ -f "$stamp" ] && [ "$(cat "$stamp")" = "$fingerprint" ] &&
    [ ! -e "$app/Contents/Resources/Assets.car" ] &&
    has_all_l10n "$app" &&
    codesign --verify --strict "$app" 2>/dev/null; then
    printf '%s\n' "$app"
    exit 0
fi

stage="$(mktemp -d "${TMPDIR:-/tmp}/phonelink-localapp.XXXXXX")"
trap 'rm -rf "$stage"' EXIT

staged_app="$stage/PhoneLinkMac.app"
install -d "$staged_app/Contents/MacOS" "$staged_app/Contents/Resources/en.lproj" "$staged_app/Contents/Resources/ko.lproj"
install -m 755 "$products/PhoneLinkMac" "$staged_app/Contents/MacOS/PhoneLinkMac"
install -m 644 "$PWD/Info.plist" "$staged_app/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier $bundle_id" "$staged_app/Contents/Info.plist"
plutil -lint "$staged_app/Contents/Info.plist" >/dev/null
install -m 644 "$PWD/Resources/AppIcon.icns" "$staged_app/Contents/Resources/AppIcon.icns"
for rel in "${l10n_files[@]}"; do
    install -m 644 "$PWD/Resources/$rel" "$staged_app/Contents/Resources/$rel"
done
has_all_l10n "$staged_app" || { printf 'Staged app missing localization resources\n' >&2; exit 1; }

sign_args=(--force --sign "$identity")
if [ "$identity" != "-" ] && [ "${PHONELINK_CODESIGN_TIMESTAMP:-0}" != "1" ]; then
    sign_args+=(--timestamp=none)
fi
codesign "${sign_args[@]}" "$staged_app"
codesign --verify --strict "$staged_app"

rm -rf "$app"
mv "$staged_app" "$app"
printf '%s\n' "$fingerprint" > "$stamp"
printf '%s\n' "$app"
