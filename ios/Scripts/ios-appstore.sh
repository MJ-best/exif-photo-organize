#!/usr/bin/env bash
# Build "LOUPE" for the iOS / iPadOS App Store: Release arm64 static XCFramework + SwiftUI app,
# verified against App Store Connect ITMS checks (PrivacyInfo.xcprivacy, opaque AppIcon, dSYM,
# zero embedded static frameworks), signed as an .ipa, and optionally uploaded via altool.
#
# Needs macOS with Xcode 16+, XcodeGen, rustup target aarch64-apple-ios, and:
#   TEAM_ID             10-character Apple Developer Team ID
#   APP_IDENTITY        "Apple Distribution: <name> (<TEAM_ID>)" in keychain (for manual signing)
#
# Signing modes (auto-selected in order):
#   1. Manual: set PROFILE=/path/to/LOUPE_iOS_AppStore.mobileprovision
#   2. Automatic via App Store Connect API Key (for CI):
#        ASC_KEY_ID, ASC_ISSUER_ID, and ~/.appstoreconnect/private_keys/AuthKey_<ASC_KEY_ID>.p8
#   3. Local Mac Xcode Automatic (default when neither PROFILE nor ASC_* is set):
#        uses the Apple Developer account already signed into Xcode on this Mac,
#        auto-detecting TEAM_ID from the local keychain when TEAM_ID is omitted.
#
# Optional:
#   TEAM_ID     10-character Apple Developer Team ID (auto-detected on local Mac if omitted)
#   BUNDLE_ID   default io.github.mj-best.loupe (Universal Purchase with Mac App Store; override
#               with io.github.mj-best.loupe.ios if selling iOS/iPadOS separately)
#   VERSION     override marketing version (default: Cargo.toml workspace version)
#   BUILD       build number, strictly increasing per upload (default: YYMMDDHHMM)
#
# Flags (combinable):
#   --dry-run      unsigned Release arm64 .xcarchive + ITMS preflight audit
#   --upload       validate and upload signed .ipa via altool (requires ASC_KEY_ID + ASC_ISSUER_ID)
#   --skip-rust    reuse existing ios/Generated/LoupeCore.xcframework when already built
#   --transporter  open the exported .ipa in Apple Transporter when finished

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$ROOT"

DRY_RUN=false
DO_UPLOAD=false
SKIP_RUST=false
OPEN_TRANSPORTER=false

for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY_RUN=true ;;
    --upload) DO_UPLOAD=true ;;
    --skip-rust) SKIP_RUST=true ;;
    --transporter) OPEN_TRANSPORTER=true ;;
    *)
      echo "ERROR: Unknown option: $arg" >&2
      exit 2
      ;;
  esac
done

BUNDLE_ID="${BUNDLE_ID:-io.github.mj-best.loupe}"
BUILD="${BUILD:-$(date +%y%m%d%H%M)}"
VERSION="${VERSION:-$(grep -m1 '^version' Cargo.toml | sed -E 's/.*"(.*)".*/\1/')}"
OUT="$ROOT/dist-ios-appstore"
ARCHIVE="$OUT/LOUPE.xcarchive"
EXPORT_DIR="$OUT/export"

rm -rf "$OUT"
mkdir -p "$OUT"

MODE_LABEL="signed-ipa"
if [[ "$DRY_RUN" == "true" ]]; then
  MODE_LABEL="dry-run"
elif [[ "$DO_UPLOAD" == "true" ]]; then
  MODE_LABEL="upload"
fi
echo "==> LOUPE iOS/iPadOS $VERSION ($BUILD), bundle=$BUNDLE_ID, mode=$MODE_LABEL"

# 0. Pre-flight check on source AppIcon (ITMS-90717 forbids alpha channel in iOS App Store icon).
ICON_PATH="$ROOT/ios/Loupe/Resources/Assets.xcassets/AppIcon.appiconset/AppIcon-1024.png"
if [[ ! -f "$ICON_PATH" ]]; then
  echo "ERROR: Missing iOS AppIcon at $ICON_PATH" >&2
  exit 1
fi
if command -v sips >/dev/null 2>&1; then
  HAS_ALPHA="$(sips -g hasAlpha "$ICON_PATH" | awk '/hasAlpha:/{print $2}')"
  if [[ "$HAS_ALPHA" != "no" ]]; then
    echo "ERROR: AppIcon-1024.png has an alpha channel ($HAS_ALPHA); run ios/Scripts/sync-assets.sh" >&2
    exit 1
  fi
fi

# 1. Build Release arm64 Rust static library + Swift UniFFI bindings + LoupeCore.xcframework.
if [[ "$SKIP_RUST" == "true" && -d "$ROOT/ios/Generated/LoupeCore.xcframework" && -f "$ROOT/ios/Generated/photoorg_ios.swift" ]]; then
  echo "==> Reusing existing ios/Generated/LoupeCore.xcframework (--skip-rust)"
else
  "$ROOT/ios/Scripts/build-rust-ios.sh" --device-only
fi

# 2. Generate Xcode project from ios/project.yml.
echo "==> Generating ios/Loupe.xcodeproj via XcodeGen…"
(cd "$ROOT/ios" && xcodegen generate)

# 3. Archive Release build for generic iOS device (arm64).
XCODE_VERSION="$(xcodebuild -version | awk '/^Xcode/{print $2}')"
IOS_SDK_VERSION="$(xcrun --sdk iphoneos --show-sdk-version)"
echo "==> Archiving with Xcode $XCODE_VERSION (iOS SDK $IOS_SDK_VERSION)…"

ARCHIVE_ARGS=(
  -project "$ROOT/ios/Loupe.xcodeproj"
  -scheme Loupe
  -configuration Release
  -destination "generic/platform=iOS"
  -archivePath "$ARCHIVE"
  PRODUCT_BUNDLE_IDENTIFIER="$BUNDLE_ID"
  MARKETING_VERSION="$VERSION"
  CURRENT_PROJECT_VERSION="$BUILD"
)

SIGNING_MODE="dry-run"
PROFILE_NAME=""
ASC_KEY_PATH=""

if [[ "$DRY_RUN" == "true" ]]; then
  ARCHIVE_ARGS+=(
    CODE_SIGNING_ALLOWED=NO
    CODE_SIGNING_REQUIRED=NO
    CODE_SIGN_IDENTITY=""
  )
else
  if [[ -z "${TEAM_ID:-}" ]]; then
    DETECTED_ID="$(security find-identity -v -p codesigning 2>/dev/null | sed -n 's/.*"\(Apple Distribution:[^"]*\)".*/\1/p' | head -n 1 || true)"
    if [[ -z "$DETECTED_ID" ]]; then
      DETECTED_ID="$(security find-identity -v -p codesigning 2>/dev/null | sed -n 's/.*"\(Apple Development:[^"]*\)".*/\1/p' | head -n 1 || true)"
    fi
    TEAM_ID="$(printf '%s' "$DETECTED_ID" | sed -n 's/.*(\([A-Z0-9]\{10\}\)).*/\1/p' || true)"
    if [[ -z "$TEAM_ID" && -f "$HOME/Library/Preferences/com.apple.dt.Xcode.plist" ]]; then
      TEAM_ID="$(python3 -c '
import plistlib, os
p = os.path.expanduser("~/Library/Preferences/com.apple.dt.Xcode.plist")
with open(p, "rb") as f:
    d = plistlib.load(f)
for teams in (d.get("IDEProvisioningTeams") or {}).values():
    if isinstance(teams, list):
        for t in teams:
            tid = t.get("teamID") if isinstance(t, dict) else None
            if tid and not t.get("isFreeProvisioningTeam", False):
                print(tid); raise SystemExit(0)
        for t in teams:
            tid = t.get("teamID") if isinstance(t, dict) else None
            if tid:
                print(tid); raise SystemExit(0)
' 2>/dev/null || true)"
    fi
    if [[ -n "$TEAM_ID" ]]; then
      echo "==> Auto-detected TEAM_ID=$TEAM_ID"
    fi
  fi
  : "${TEAM_ID:?TEAM_ID 를 찾지 못했습니다. Xcode 설정 → Accounts 로그인 후 다시 실행하거나 TEAM_ID=<10자리팀ID> 를 지정해 주세요.}"
  ARCHIVE_ARGS+=(DEVELOPMENT_TEAM="$TEAM_ID")

  if [[ -n "${PROFILE:-}" ]]; then
    SIGNING_MODE="manual"
    if [[ ! -f "$PROFILE" ]]; then
      echo "ERROR: Provisioning profile not found at $PROFILE" >&2
      exit 1
    fi
    DECODED_PLIST="$OUT/profile.plist"
    security cms -D -i "$PROFILE" > "$DECODED_PLIST"
    PROFILE_UUID="$(/usr/libexec/PlistBuddy -c 'Print :UUID' "$DECODED_PLIST")"
    PROFILE_NAME="$(/usr/libexec/PlistBuddy -c 'Print :Name' "$DECODED_PLIST")"
    rm -f "$DECODED_PLIST"

    PROFILES_DIR="$HOME/Library/MobileDevice/Provisioning Profiles"
    mkdir -p "$PROFILES_DIR"
    cp "$PROFILE" "$PROFILES_DIR/${PROFILE_UUID}.mobileprovision"
    xattr -c "$PROFILES_DIR/${PROFILE_UUID}.mobileprovision" 2>/dev/null || true
    echo "==> Installed provisioning profile: $PROFILE_NAME ($PROFILE_UUID)"

    APP_IDENTITY="${APP_IDENTITY:-Apple Distribution}"
    ARCHIVE_ARGS+=(
      CODE_SIGN_STYLE=Manual
      CODE_SIGN_IDENTITY="$APP_IDENTITY"
      PROVISIONING_PROFILE_SPECIFIER="$PROFILE_NAME"
    )
  elif [[ -n "${ASC_KEY_ID:-}" || -n "${ASC_ISSUER_ID:-}" ]]; then
    SIGNING_MODE="automatic-api"
    : "${ASC_KEY_ID:?set ASC_KEY_ID}"
    : "${ASC_ISSUER_ID:?set ASC_ISSUER_ID}"
    ASC_KEY_PATH="${ASC_KEY_PATH:-$HOME/.appstoreconnect/private_keys/AuthKey_${ASC_KEY_ID}.p8}"
    if [[ ! -f "$ASC_KEY_PATH" ]]; then
      echo "ERROR: App Store Connect API key not found at $ASC_KEY_PATH" >&2
      exit 1
    fi
    echo "==> Using Xcode automatic distribution signing via App Store Connect API key ($ASC_KEY_ID)"
    ARCHIVE_ARGS+=(
      CODE_SIGN_STYLE=Automatic
      -allowProvisioningUpdates
      -authenticationKeyPath "$ASC_KEY_PATH"
      -authenticationKeyID "$ASC_KEY_ID"
      -authenticationKeyIssuerID "$ASC_ISSUER_ID"
    )
  else
    SIGNING_MODE="automatic-local"
    echo "==> Using local Mac Xcode automatic signing (TEAM_ID=$TEAM_ID, no .mobileprovision or .p8 key required)"
    ARCHIVE_ARGS+=(
      CODE_SIGN_STYLE=Automatic
      -allowProvisioningUpdates
    )
  fi
fi

xcodebuild archive "${ARCHIVE_ARGS[@]}"

# 4. ITMS pre-flight verification on the archived .app bundle.
APP_BUNDLE="$ARCHIVE/Products/Applications/Loupe.app"
if [[ ! -d "$APP_BUNDLE" ]]; then
  echo "ERROR: Archived app bundle missing at $APP_BUNDLE" >&2
  exit 1
fi

echo "==> Running App Store ITMS pre-flight checks on Loupe.app…"
if [[ ! -f "$APP_BUNDLE/PrivacyInfo.xcprivacy" ]]; then
  echo "ERROR: PrivacyInfo.xcprivacy missing from Loupe.app bundle (ITMS-91053 risk)" >&2
  exit 1
fi
plutil -lint "$APP_BUNDLE/PrivacyInfo.xcprivacy"

BUILT_BUNDLE_ID="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$APP_BUNDLE/Info.plist")"
BUILT_VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP_BUNDLE/Info.plist")"
BUILT_BUILD="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$APP_BUNDLE/Info.plist")"
BUILT_ENC="$(/usr/libexec/PlistBuddy -c 'Print :ITSAppUsesNonExemptEncryption' "$APP_BUNDLE/Info.plist")"
echo "   Bundle ID : $BUILT_BUNDLE_ID"
echo "   Version   : $BUILT_VERSION ($BUILT_BUILD)"
echo "   NonExempt : $BUILT_ENC"

if [[ "$BUILT_BUNDLE_ID" != "$BUNDLE_ID" ]]; then
  echo "ERROR: CFBundleIdentifier mismatch ($BUILT_BUNDLE_ID != $BUNDLE_ID)" >&2
  exit 1
fi
if [[ -d "$APP_BUNDLE/Frameworks/LoupeCore.xcframework" ]]; then
  echo "ERROR: Static LoupeCore.xcframework must NOT be embedded in Frameworks/" >&2
  exit 1
fi
if [[ ! -d "$ARCHIVE/dSYMs/Loupe.app.dSYM" ]]; then
  echo "ERROR: Missing dSYM bundle in archive ($ARCHIVE/dSYMs/Loupe.app.dSYM)" >&2
  exit 1
fi

echo "==> Linked dynamic libraries (verifying zero unexpected private frameworks):"
otool -L "$APP_BUNDLE/Loupe"

if [[ "$DRY_RUN" == "true" ]]; then
  ZIP_PATH="$OUT/LOUPE-iOS-${VERSION}-${BUILD}-dry-run.xcarchive.zip"
  ditto -c -k --sequesterRsrc --keepParent "$ARCHIVE" "$ZIP_PATH"
  echo "==> Dry run succeeded! Unsigned archive verified: $ZIP_PATH"
  exit 0
fi

# 5. Export signed App Store .ipa.
EXPORT_OPTIONS="$OUT/ExportOptions.plist"
if [[ "$SIGNING_MODE" == "manual" ]]; then
  cat > "$EXPORT_OPTIONS" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>method</key>
    <string>app-store-connect</string>
    <key>destination</key>
    <string>export</string>
    <key>signingStyle</key>
    <string>manual</string>
    <key>signingCertificate</key>
    <string>Apple Distribution</string>
    <key>teamID</key>
    <string>${TEAM_ID}</string>
    <key>provisioningProfiles</key>
    <dict>
        <key>${BUNDLE_ID}</key>
        <string>${PROFILE_NAME}</string>
    </dict>
    <key>stripSwiftSymbols</key>
    <true/>
    <key>uploadSymbols</key>
    <true/>
</dict>
</plist>
EOF
else
  cat > "$EXPORT_OPTIONS" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>method</key>
    <string>app-store-connect</string>
    <key>destination</key>
    <string>export</string>
    <key>signingStyle</key>
    <string>automatic</string>
    <key>teamID</key>
    <string>${TEAM_ID}</string>
    <key>stripSwiftSymbols</key>
    <true/>
    <key>uploadSymbols</key>
    <true/>
</dict>
</plist>
EOF
fi

EXPORT_ARGS=(
  -exportArchive
  -archivePath "$ARCHIVE"
  -exportPath "$EXPORT_DIR"
  -exportOptionsPlist "$EXPORT_OPTIONS"
)
if [[ "$SIGNING_MODE" == "automatic-api" ]]; then
  EXPORT_ARGS+=(
    -allowProvisioningUpdates
    -authenticationKeyPath "$ASC_KEY_PATH"
    -authenticationKeyID "$ASC_KEY_ID"
    -authenticationKeyIssuerID "$ASC_ISSUER_ID"
  )
elif [[ "$SIGNING_MODE" == "automatic-local" ]]; then
  EXPORT_ARGS+=(
    -allowProvisioningUpdates
  )
fi

echo "==> Exporting signed App Store .ipa…"
xcodebuild "${EXPORT_ARGS[@]}"

RAW_IPA="$(find "$EXPORT_DIR" -maxdepth 1 -name '*.ipa' | head -n 1)"
if [[ -z "$RAW_IPA" || ! -f "$RAW_IPA" ]]; then
  echo "ERROR: xcodebuild -exportArchive did not produce an .ipa in $EXPORT_DIR" >&2
  exit 1
fi

IPA="$OUT/LOUPE-iOS-${VERSION}-${BUILD}.ipa"
mv "$RAW_IPA" "$IPA"
echo "==> Signed App Store IPA ready: $IPA ($(du -h "$IPA" | awk '{print $1}'))"

if [[ "$OPEN_TRANSPORTER" == "true" ]]; then
  echo "==> Opening in Apple Transporter…"
  open -a Transporter "$IPA" || open -R "$IPA"
fi

# 6. Validate and upload to App Store Connect when --upload is requested.
if [[ "$DO_UPLOAD" == "true" ]]; then
  : "${ASC_KEY_ID:?set ASC_KEY_ID}" "${ASC_ISSUER_ID:?set ASC_ISSUER_ID}"
  echo "==> Validating IPA with App Store Connect…"
  xcrun altool --validate-app --type ios --file "$IPA" --apiKey "$ASC_KEY_ID" --apiIssuer "$ASC_ISSUER_ID"
  echo "==> Uploading IPA to App Store Connect…"
  xcrun altool --upload-app --type ios --file "$IPA" --apiKey "$ASC_KEY_ID" --apiIssuer "$ASC_ISSUER_ID"
  echo "==> Uploaded! Select build $BUILD for version $VERSION in App Store Connect (TestFlight / App Store)."
fi
