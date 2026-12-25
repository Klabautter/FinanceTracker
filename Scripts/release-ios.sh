#!/bin/bash
# Baut, archiviert und lädt die iOS-App für internes TestFlight hoch.
#
# Aufruf:  Scripts/release-ios.sh [--dry-run | --from-dry-run] [--yes]
#
# Ablauf:
#   1. Vorprüfung: Arbeitsbaum sauber, XcodeGen-Version passend, Team-ID
#      ermittelt (FT_TEAM_ID oder Developer-ID-/Distribution-Zertifikat).
#   2. Projekt erzeugen, Lokalisierung prüfen, iOS-Release archivieren
#      (Scheme FinanceTracker-iOS, generic/platform=iOS).
#   3. Archive prüfen (Version, Build, iCloud-Entitlements).
#   4. Rückfrage (mit --yes überspringbar), dann Upload via
#      `xcodebuild -exportArchive` (TestFlight Internal Only).
#
# Authentifizierung:
#   Standardmäßig nutzt `-allowProvisioningUpdates` das in Xcode angemeldete
#   Apple-Konto. Optional für Headless-Läufe (ohne Secrets im Repo):
#     ASC_KEY_PATH=/pfad/AuthKey_XXXX.p8 ASC_KEY_ID=XXXX ASC_ISSUER_ID=YYYY
#
# --dry-run: Projekt, Lokalisierung und vollständiges iOS-Release-Archive
# laufen echt; der Upload nach App Store Connect wird nur angezeigt.
#
# --from-dry-run: lädt genau das Archive des letzten Trockenlaufs hoch, statt
# dasselbe noch einmal zu archivieren. Geht nur für denselben Stand (appcast.xml
# darf neuer sein, der Mac-Release schreibt es). Signatur, Version, Build und
# iCloud-Entitlements werden erneut geprüft.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

DRY_RUN=0
FROM_DRY_RUN=0
ASSUME_YES=0
for arg in "$@"; do
    case "$arg" in
        --dry-run) DRY_RUN=1 ;;
        --from-dry-run) FROM_DRY_RUN=1 ;;
        --yes|-y) ASSUME_YES=1 ;;
        *)
            echo "Unbekanntes Argument: $arg" >&2
            echo "Aufruf: Scripts/release-ios.sh [--dry-run | --from-dry-run] [--yes]" >&2
            exit 2 ;;
    esac
done
[ "$DRY_RUN$FROM_DRY_RUN" != 11 ] || { echo "--dry-run und --from-dry-run schließen sich aus." >&2; exit 2; }

WORK_DIR="$ROOT/build/ios-release"
ARCHIVE="$WORK_DIR/FinanceTracker-iOS.xcarchive"
EXPORT_DIR="$WORK_DIR/export"
EXPORT_PLIST="$WORK_DIR/ExportOptions.plist"
# Archive des letzten Trockenlaufs. .noindex: Spotlight soll es nicht finden.
KEPT_DIR="$ROOT/build/dry-run.noindex/ios"
ARCHIVE_LOG="$ROOT/build/release-ios-archive.log"
EXPORT_LOG="$ROOT/build/release-ios-export.log"

cleanup() {
    rm -rf "$WORK_DIR"
}
trap cleanup EXIT

# --- 1. Vorprüfung ----------------------------------------------------------

echo "→ Vorprüfung (iOS / TestFlight) …"

if [ -n "$(git status --porcelain --untracked-files=no)" ]; then
    echo "Arbeitsbaum ist nicht sauber. Erst committen, damit der TestFlight-Build auf HEAD zeigt:" >&2
    git status --short --untracked-files=no >&2
    exit 1
fi

command -v xcodegen >/dev/null || { echo "xcodegen fehlt: brew install xcodegen" >&2; exit 1; }
XCODEGEN_PINNED=$(sed -n 's/^ *XCODEGEN_VERSION: *//p' .github/workflows/ci.yml | head -1)
XCODEGEN_INSTALLED=$(xcodegen --version | sed 's/^Version: *//')
if [ -z "$XCODEGEN_PINNED" ] || [ "$XCODEGEN_INSTALLED" != "$XCODEGEN_PINNED" ]; then
    echo "XcodeGen $XCODEGEN_INSTALLED ist installiert, festgelegt ist ${XCODEGEN_PINNED:-keine Version} (.github/workflows/ci.yml)." >&2
    exit 1
fi

VERSION="$(awk '/MARKETING_VERSION:/ {gsub(/"/, "", $2); print $2; exit}' project.yml)"
BUILD="$(awk '/CURRENT_PROJECT_VERSION:/ {gsub(/"/, "", $2); print $2; exit}' project.yml)"
[ -n "$VERSION" ] && [ -n "$BUILD" ] || {
    echo "MARKETING_VERSION oder CURRENT_PROJECT_VERSION in project.yml nicht lesbar." >&2
    exit 1
}

TEAM_ID="${FT_TEAM_ID:-}"
if [ -z "$TEAM_ID" ]; then
    IDENTITY="$(security find-identity -v -p codesigning \
        | sed -n 's/.*"\(Apple Distribution: .*\)"$/\1/p' | head -1)"
    if [ -z "$IDENTITY" ]; then
        IDENTITY="$(security find-identity -v -p codesigning \
            | sed -n 's/.*"\(Developer ID Application: .*\)"$/\1/p' | head -1)"
    fi
    if [[ "$IDENTITY" == *"("*")"* ]]; then
        TEAM_ID="${IDENTITY##*(}"
        TEAM_ID="${TEAM_ID%)}"
    fi
fi
[ -n "$TEAM_ID" ] || {
    echo "Keine Team-ID gefunden. Bitte FT_TEAM_ID=<TEAM_ID> setzen oder Signing-Zertifikat in Xcode anlegen." >&2
    exit 1
}

echo "   Version $VERSION (Build $BUILD), Team-ID: $TEAM_ID"

# --- 2. Projekt erzeugen & prüfen -------------------------------------------

AUTH_ARGS=(-allowProvisioningUpdates)
if [ -n "${ASC_KEY_PATH:-}" ] && [ -n "${ASC_KEY_ID:-}" ] && [ -n "${ASC_ISSUER_ID:-}" ]; then
    AUTH_ARGS+=(
        -authenticationKeyPath "$ASC_KEY_PATH"
        -authenticationKeyID "$ASC_KEY_ID"
        -authenticationKeyIssuerID "$ASC_ISSUER_ID"
    )
fi

archive_app() {
echo "→ Erzeuge Projekt …"
xcodegen generate >/dev/null

echo "→ Prüfe Lokalisierung …"
if ! python3 "$ROOT/Scripts/sync-strings.py" --check --build-ios; then
    echo "Texte fehlen im Katalog oder haben kein Englisch: Scripts/sync-strings.py ausführen." >&2
    exit 1
fi

# --- 3. iOS-Release archivieren ---------------------------------------------

mkdir -p "$WORK_DIR" "$ROOT/build"
rm -rf "$ARCHIVE" "$EXPORT_DIR"

echo "→ Archiviere FinanceTracker-iOS ($VERSION, Build $BUILD) …"
if ! xcodebuild archive \
    -project FinanceTracker.xcodeproj \
    -scheme FinanceTracker-iOS \
    -configuration Release \
    -destination "generic/platform=iOS" \
    -archivePath "$ARCHIVE" \
    CODE_SIGN_STYLE=Automatic \
    "DEVELOPMENT_TEAM=$TEAM_ID" \
    "${AUTH_ARGS[@]}" \
    >"$ARCHIVE_LOG" 2>&1; then
    grep -E " error: " "$ARCHIVE_LOG" | head -20 >&2 || true
    echo "iOS-Archive fehlgeschlagen. Ausgabe: $ARCHIVE_LOG" >&2
    exit 1
fi
}

if [ "$FROM_DRY_RUN" = 1 ]; then
    echo "→ Übernehme das Archive des Trockenlaufs …"
    ARCHIVE="$KEPT_DIR/FinanceTracker-iOS.xcarchive"
    [ -f "$KEPT_DIR/commit" ] && [ -d "$ARCHIVE" ] || {
        echo "Kein Trockenlauf gefunden: erst Scripts/release-ios.sh --dry-run." >&2; exit 1; }
    # Der Mac-Release committet dazwischen appcast.xml; die iOS-App enthält es nicht.
    git diff --quiet "$(cat "$KEPT_DIR/commit")" HEAD -- . ':(exclude)appcast.xml' || {
        echo "Seit dem Trockenlauf hat sich der Stand geändert: neu ausführen." >&2; exit 1; }
    mkdir -p "$WORK_DIR"
    codesign --verify --deep --strict "$ARCHIVE/Products/Applications/FinanceTracker.app"
else
    archive_app
fi

APP="$ARCHIVE/Products/Applications/FinanceTracker.app"
[ -d "$APP" ] || { echo "Archive unvollständig: $APP fehlt." >&2; exit 1; }

INFO_PLIST="$APP/Info.plist"
[ -f "$INFO_PLIST" ] || { echo "Info.plist fehlt im Archive: $INFO_PLIST" >&2; exit 1; }
BUILT_VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$INFO_PLIST")"
BUILT_BUILD="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$INFO_PLIST")"
[ "$BUILT_VERSION" = "$VERSION" ] && [ "$BUILT_BUILD" = "$BUILD" ] || {
    echo "Gebaute Version $BUILT_VERSION ($BUILT_BUILD) ≠ Projektversion $VERSION ($BUILD)." >&2
    exit 1
}

APP_ENTITLEMENTS="$(codesign -d --entitlements - --xml "$APP" 2>/dev/null || true)"
[[ "$APP_ENTITLEMENTS" == *"iCloud.de.klabautter.FinanceTracker"* ]] || {
    echo "iCloud-Container fehlt in den signierten iOS-Entitlements." >&2
    exit 1
}
echo "   Archive erstellt und geprüft ($BUILT_VERSION, Build $BUILT_BUILD, iCloud-Entitlements vorhanden)."

if [ "$DRY_RUN" = 1 ]; then
    rm -rf "$KEPT_DIR"
    mkdir -p "$KEPT_DIR"
    mv "$ARCHIVE" "$KEPT_DIR/"
    git rev-parse HEAD >"$KEPT_DIR/commit"
fi

# --- 4. Export & Upload nach TestFlight -------------------------------------

cat > "$EXPORT_PLIST" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>destination</key>
	<string>upload</string>
	<key>manageAppVersionAndBuildNumber</key>
	<false/>
	<key>method</key>
	<string>app-store-connect</string>
	<key>signingStyle</key>
	<string>automatic</string>
	<key>teamID</key>
	<string>$TEAM_ID</string>
	<key>testFlightInternalTestingOnly</key>
	<true/>
	<key>uploadSymbols</key>
	<true/>
</dict>
</plist>
PLIST

if [ "$DRY_RUN" = 1 ]; then
    echo
    echo "Trockenlauf beendet. Folgender Upload würde ausgeführt:"
    echo "   xcodebuild -exportArchive -archivePath <Archive> -exportOptionsPlist <ExportOptions.plist> -exportPath <ExportDir> (TestFlight Internal Only)"
    echo "   Nichts hochgeladen."
    echo "   Genau dieses Archive hochladen: Scripts/release-ios.sh --from-dry-run"
    exit 0
fi

if [ "$ASSUME_YES" = 0 ]; then
    printf 'FinanceTracker-iOS %s (Build %s) für internes TestFlight hochladen? [j/N] ' "$VERSION" "$BUILD"
    read -r answer
    case "$answer" in
        j|J|ja|Ja|y|Y) ;;
        *) echo "Abgebrochen. Nichts hochgeladen."; exit 0 ;;
    esac
fi

echo "→ Lade nach App Store Connect (TestFlight Internal Only) hoch …"
if ! xcodebuild -exportArchive \
    -archivePath "$ARCHIVE" \
    -exportOptionsPlist "$EXPORT_PLIST" \
    -exportPath "$EXPORT_DIR" \
    "${AUTH_ARGS[@]}" \
    >"$EXPORT_LOG" 2>&1; then
    grep -E " error: |Error Domain=|Upload failed" "$EXPORT_LOG" | head -20 >&2 || true
    echo "Upload nach TestFlight fehlgeschlagen. Ausgabe: $EXPORT_LOG" >&2
    exit 1
fi

# Hochgeladen: Das Archive des Trockenlaufs wird nicht mehr gebraucht.
rm -rf "$KEPT_DIR"

echo
echo "Fertig: FinanceTracker-iOS $VERSION (Build $BUILD) wurde nach TestFlight hochgeladen."
echo "Nach Apples Verarbeitung (~5–15 Min.) erscheint das Update automatisch in der TestFlight-App."
