#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"

usage() {
    cat <<'EOF'
Usage: ./Build-DMG.sh [options]

Builds a Universal (arm64 + x86_64) Release PhoneLinkMac.app bundle and packages
a minimal read-only UDZO .dmg (.build/dist/PhoneLinkMac-<version>-universal.dmg)
with a matching .sha256 file.

Options:
  --identity <ID>   Code-signing identity name or SHA-1 (default: $PHONELINK_SIGNING_IDENTITY or "-")
  --release         Upload the built DMG and .sha256 as a Draft GitHub Release via gh CLI
  --repo <O/R>      GitHub repository in OWNER/REPO format (default: derived from origin remote)
  --allow-adhoc     Allow --release even when signing identity is "-" (ad-hoc)
  --skip-tests      Skip swift run PhoneLinkKitTests (local DMG builds only; ignored with --release)
  --version <VER>   Verify expected version against Info.plist CFBundleShortVersionString
  -h, --help        Show this help
EOF
}

identity="${PHONELINK_SIGNING_IDENTITY:--}"
do_release=0
allow_adhoc=0
skip_tests=0
repo="${PHONELINK_GH_REPO:-}"
expected_version=""
bundle_id="dev.seokjong.PhoneLinkMac"

while [ "$#" -gt 0 ]; do
    case "$1" in
        --identity)
            [ "$#" -ge 2 ] || { printf 'Missing value for --identity\n' >&2; exit 2; }
            identity="$2"
            shift 2
            ;;
        --release)
            do_release=1
            shift
            ;;
        --repo)
            [ "$#" -ge 2 ] || { printf 'Missing value for --repo\n' >&2; exit 2; }
            repo="$2"
            shift 2
            ;;
        --allow-adhoc)
            allow_adhoc=1
            shift
            ;;
        --skip-tests)
            skip_tests=1
            shift
            ;;
        --version)
            [ "$#" -ge 2 ] || { printf 'Missing value for --version\n' >&2; exit 2; }
            expected_version="$2"
            shift 2
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            printf 'Unknown option: %s\n' "$1" >&2
            usage >&2
            exit 2
            ;;
    esac
done

version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$PWD/Info.plist")"
if [ -n "$expected_version" ] && [ "$version" != "$expected_version" ]; then
    printf 'Version mismatch: Info.plist has %s, expected %s\n' "$version" "$expected_version" >&2
    exit 1
fi
tag="v$version"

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

verify_l10n() {
    local target_app="$1"
    local rel
    for rel in "${l10n_files[@]}"; do
        if [ ! -f "$target_app/Contents/Resources/$rel" ]; then
            printf 'Missing bundled localization file: %s\n' "$target_app/Contents/Resources/$rel" >&2
            return 1
        fi
        plutil -lint "$target_app/Contents/Resources/$rel" >/dev/null
    done
    local dev_region
    dev_region="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleDevelopmentRegion' "$target_app/Contents/Info.plist")"
    if [ "$dev_region" != "en" ]; then
        printf 'Unexpected CFBundleDevelopmentRegion in %s: %s (expected en)\n' "$target_app" "$dev_region" >&2
        return 1
    fi
}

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

resolve_repo() {
    if [ -n "$repo" ]; then
        printf '%s\n' "$repo"
        return 0
    fi
    local remote_url
    remote_url="$(git remote get-url origin 2>/dev/null || true)"
    case "$remote_url" in
        https://github.com/*)
            remote_url="${remote_url#https://github.com/}"
            remote_url="${remote_url%.git}"
            printf '%s\n' "$remote_url"
            ;;
        git@github.com:*)
            remote_url="${remote_url#git@github.com:}"
            remote_url="${remote_url%.git}"
            printf '%s\n' "$remote_url"
            ;;
        *)
            printf 'Unable to derive GitHub OWNER/REPO from origin remote; pass --repo OWNER/REPO\n' >&2
            return 1
            ;;
    esac
}

if [ "$do_release" -eq 1 ]; then
    skip_tests=0
    command -v gh >/dev/null 2>&1 || {
        printf 'gh CLI is required for --release\n' >&2
        exit 1
    }
    if [ "$identity" = "-" ] && [ "$allow_adhoc" -ne 1 ]; then
        printf 'Refusing to publish an ad-hoc release. Set PHONELINK_SIGNING_IDENTITY / --identity, or pass --allow-adhoc.\n' >&2
        exit 1
    fi
    if [ -n "$(git status --porcelain)" ]; then
        printf 'Working tree is dirty. Commit or stash changes before --release.\n' >&2
        exit 1
    fi
    repo="$(resolve_repo)"
    head_sha="$(git rev-parse HEAD)"
    remote_peeled="$(git ls-remote origin "refs/tags/${tag}^{}" | awk '{print $1}')"
    remote_direct="$(git ls-remote origin "refs/tags/${tag}" | awk '{print $1}')"
    remote_sha="${remote_peeled:-$remote_direct}"
    if [ -z "$remote_sha" ]; then
        printf 'Remote tag %s does not exist on origin. Create and push tag %s at HEAD (%s) first.\n' "$tag" "$tag" "$head_sha" >&2
        exit 1
    fi
    if [ "$remote_sha" != "$head_sha" ]; then
        printf 'Remote tag %s points to %s, but HEAD is %s.\n' "$tag" "$remote_sha" "$head_sha" >&2
        exit 1
    fi
    if gh release view "$tag" --repo "$repo" >/dev/null 2>&1; then
        printf 'A release or draft already exists for tag %s in %s.\n' "$tag" "$repo" >&2
        exit 1
    fi
fi

if [ "$skip_tests" -ne 1 ]; then
    printf '==> Running PhoneLinkKitTests...\n'
    swift run PhoneLinkKitTests
fi

min_os="$(/usr/libexec/PlistBuddy -c 'Print :LSMinimumSystemVersion' "$PWD/Info.plist")"
sdk_version="$(xcrun --show-sdk-version --sdk macosx)"
if [ -z "$min_os" ] || [ -z "$sdk_version" ]; then
    printf 'Could not determine LSMinimumSystemVersion (%s) or macOS SDK version (%s)\n' "$min_os" "$sdk_version" >&2
    exit 1
fi

build_flags=(-c release --arch arm64 --arch x86_64)
linker_flags=(
    -Xlinker -platform_version -Xlinker macos -Xlinker "$min_os" -Xlinker "$sdk_version"
    -Xlinker -oso_prefix -Xlinker "$PWD/"
)
printf '==> Building Universal Release binary (arm64 + x86_64, minos %s, sdk %s)...\n' "$min_os" "$sdk_version"
swift build "${build_flags[@]}" "${linker_flags[@]}" --product PhoneLinkMac
products="$(swift build "${build_flags[@]}" --show-bin-path)"
binary="$products/PhoneLinkMac"

if [ ! -x "$binary" ]; then
    printf 'Built binary not found at %s\n' "$binary" >&2
    exit 1
fi
verify_universal_arch() {
    local target="$1"
    local archs
    archs="$(lipo -archs "$target")"
    case " $archs " in
        *" arm64 "*) ;;
        *) printf 'Missing arm64 slice in %s (got: %s)\n' "$target" "$archs" >&2; return 1 ;;
    esac
    case " $archs " in
        *" x86_64 "*) ;;
        *) printf 'Missing x86_64 slice in %s (got: %s)\n' "$target" "$archs" >&2; return 1 ;;
    esac
}

verify_sdk_version() {
    local target="$1"
    local expected_sdk="$2"
    local found_count=0
    local found_sdk
    while IFS= read -r found_sdk; do
        [ -n "$found_sdk" ] || continue
        found_count=$((found_count + 1))
        if [ "$found_sdk" != "$expected_sdk" ]; then
            printf 'Unexpected Mach-O SDK version in %s: expected %s, got %s\n' "$target" "$expected_sdk" "$found_sdk" >&2
            return 1
        fi
    done < <(vtool -show-build "$target" | awk '/^[[:space:]]*sdk[[:space:]]+/ { print $2 }')
    if [ "$found_count" -ne 2 ]; then
        printf 'Expected 2 Mach-O slices with LC_BUILD_VERSION in %s (found %d)\n' "$target" "$found_count" >&2
        return 1
    fi
}

verify_universal_arch "$binary"
verify_sdk_version "$binary" "$sdk_version"

verify_no_local_paths() {
    local target="$1"
    if nm -pa "$target" 2>/dev/null | grep -F -e "$PWD" -e "/Users/" >/dev/null; then
        printf 'Unexpected local build paths in symbol table of %s\n' "$target" >&2
        return 1
    fi
    if strings "$target" | grep -F -e "$PWD" -e "/Users/" >/dev/null; then
        printf 'Unexpected local build paths in strings of %s\n' "$target" >&2
        return 1
    fi
}

stage="$(mktemp -d "${TMPDIR:-/tmp}/phonelink-dmg.XXXXXX")"
mnt="$stage/mnt"
mounted=0
cleanup() {
    if [ "$mounted" -eq 1 ]; then
        hdiutil detach "$mnt" -quiet 2>/dev/null || hdiutil detach "$mnt" -force -quiet 2>/dev/null || true
    fi
    rm -rf "$stage"
}
trap cleanup EXIT

dmg_src="$stage/dmg-root"
staged_app="$dmg_src/PhoneLinkMac.app"
install -d "$staged_app/Contents/MacOS" "$staged_app/Contents/Resources/en.lproj" "$staged_app/Contents/Resources/ko.lproj"
install -m 755 "$binary" "$staged_app/Contents/MacOS/PhoneLinkMac"
strip -S -x "$staged_app/Contents/MacOS/PhoneLinkMac"
verify_universal_arch "$staged_app/Contents/MacOS/PhoneLinkMac"
verify_sdk_version "$staged_app/Contents/MacOS/PhoneLinkMac" "$sdk_version"
verify_no_local_paths "$staged_app/Contents/MacOS/PhoneLinkMac"
install -m 644 "$PWD/Info.plist" "$staged_app/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier $bundle_id" "$staged_app/Contents/Info.plist"
plutil -lint "$staged_app/Contents/Info.plist" >/dev/null
install -m 644 "$PWD/Resources/AppIcon.icns" "$staged_app/Contents/Resources/AppIcon.icns"
for rel in "${l10n_files[@]}"; do
    install -m 644 "$PWD/Resources/$rel" "$staged_app/Contents/Resources/$rel"
done
verify_l10n "$staged_app"

sign_args=(--force --sign "$identity")
if [ "$identity" != "-" ] && [ "${PHONELINK_CODESIGN_TIMESTAMP:-0}" != "1" ]; then
    sign_args+=(--timestamp=none)
fi

printf '==> Signing PhoneLinkMac.app with identity: %s\n' "$identity"
codesign "${sign_args[@]}" "$staged_app"
codesign --verify --strict --all-architectures "$staged_app"

if [ "$identity" != "-" ]; then
    for arch in arm64 x86_64; do
        dr="$(codesign -d -r- --arch="$arch" "$staged_app" 2>&1)"
        printf '    [%s] %s\n' "$arch" "$(printf '%s\n' "$dr" | grep '^designated =>' || true)"
        if printf '%s\n' "$dr" | grep -F 'anchor trusted' >/dev/null; then
            printf 'Unexpected "anchor trusted" in designated requirement for %s; this breaks verification on untrusted Macs.\n' "$arch" >&2
            exit 1
        fi
    done
fi

entitlements_out="$(codesign -d --entitlements :- "$staged_app" 2>/dev/null || true)"
if [ -n "$entitlements_out" ]; then
    printf 'Unexpected entitlements embedded in DMG app bundle:\n%s\n' "$entitlements_out" >&2
    exit 1
fi

ln -s /Applications "$dmg_src/Applications"

dist_dir="$PWD/.build/dist"
install -d "$dist_dir"
dmg_name="PhoneLinkMac-${version}-universal.dmg"
dmg_path="$dist_dir/$dmg_name"
sha_path="${dmg_path}.sha256"
rm -f "$dmg_path" "$sha_path"

printf '==> Creating %s...\n' "$dmg_name"
hdiutil create \
    -srcfolder "$dmg_src" \
    -volname "PhoneLinkMac" \
    -fs HFS+ \
    -format UDZO \
    -imagekey zlib-level=9 \
    -ov \
    "$dmg_path" >/dev/null

printf '==> Verifying DMG integrity and mounted contents...\n'
hdiutil verify "$dmg_path" >/dev/null
mkdir -p "$mnt"
hdiutil attach "$dmg_path" -readonly -nobrowse -mountpoint "$mnt" >/dev/null
mounted=1

[ -d "$mnt/PhoneLinkMac.app" ] || { printf 'Mounted DMG missing PhoneLinkMac.app\n' >&2; exit 1; }
[ "$(readlink "$mnt/Applications")" = "/Applications" ] || { printf 'Mounted DMG Applications symlink invalid\n' >&2; exit 1; }
[ ! -e "$mnt/.DS_Store" ] || { printf 'Mounted DMG contains stray .DS_Store\n' >&2; exit 1; }
[ ! -e "$mnt/PhoneLinkMac.app/Contents/Resources/Assets.car" ] || { printf 'Mounted app contains stale Assets.car\n' >&2; exit 1; }
verify_universal_arch "$mnt/PhoneLinkMac.app/Contents/MacOS/PhoneLinkMac"
verify_sdk_version "$mnt/PhoneLinkMac.app/Contents/MacOS/PhoneLinkMac" "$sdk_version"
verify_no_local_paths "$mnt/PhoneLinkMac.app/Contents/MacOS/PhoneLinkMac"
verify_l10n "$mnt/PhoneLinkMac.app"
codesign --verify --strict --all-architectures "$mnt/PhoneLinkMac.app"

hdiutil detach "$mnt" -quiet
mounted=0

(cd "$dist_dir" && shasum -a 256 "$dmg_name" > "${dmg_name}.sha256")
sha256_value="$(awk '{print $1}' "$sha_path")"

printf '==> Built:\n    %s\n    %s (%s)\n' "$dmg_path" "$sha_path" "$sha256_value"

if [ "$do_release" -eq 1 ]; then
    notes_file="$stage/release-notes.md"
    cat > "$notes_file" <<EOF
## PhoneLinkMac ${version} (Universal — Apple Silicon & Intel)

### Installation
1. Download \`${dmg_name}\` and \`${dmg_name}.sha256\`, then verify the checksum:
   \`\`\`sh
   shasum -a 256 -c ${dmg_name}.sha256
   \`\`\`
2. Open \`${dmg_name}\` and drag \`PhoneLinkMac.app\` into \`Applications\`.
3. Open \`/Applications/PhoneLinkMac.app\` from Finder.

### Gatekeeper Notice (Unnotarized Build)
This release is not notarized with Apple, so macOS Gatekeeper may block the app on first launch or after replacing it with a new version:
- Open **System Settings → Privacy & Security**, scroll down, and click **Open Anyway**.
- Or remove only the quarantine attribute from Terminal:
  \`\`\`sh
  xattr -d com.apple.quarantine /Applications/PhoneLinkMac.app
  \`\`\`

### Notes
- This DMG build uses the macOS **login keychain**. If you previously paired using a self-built Xcode app (which uses the data protection keychain), you may need to pair your phone again when switching to the DMG build.
- **SHA-256**: \`${sha256_value}\`
EOF

    printf '==> Creating Draft GitHub Release %s on %s...\n' "$tag" "$repo"
    gh release create "$tag" "$dmg_path" "$sha_path" \
        --repo "$repo" \
        --title "PhoneLinkMac $version" \
        --draft \
        --verify-tag \
        --notes-file "$notes_file"
fi
