#!/bin/bash
# Mac-Bedientests mit Demo-Daten. Übernimmt Maus und Tastatur.
#
# Aufruf:  Scripts/mac-ui-tests.sh [xcodebuild-Argumente, z. B. -only-testing:…]
#
# Getestet wird eine Kopie des Debug-Builds unter eigener Kennung: Die
# installierte App kann weiterlaufen und wird weder beendet noch bedient. Das
# Skript startet die Kopie über LaunchServices, weil macOS 27 einer von
# XCUITest gestarteten App kein Fenster gibt (siehe UITestLaunchHelper).
set -euo pipefail
cd "$(dirname "$0")/.."

DERIVED="${FT_DERIVED_DATA:-$PWD/build/mac-ui-tests}"
ID="de.klabautter.FinanceTracker.uitest"
APP="$DERIVED/uitest/FinanceTracker.app"
REQUEST="$HOME/Library/Containers/de.klabautter.FinanceTrackerUITests.xctrunner/Data/tmp/ft-ui-launch-request"
LSREGISTER=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
XCODE=(xcodebuild -project FinanceTracker.xcodeproj -scheme FinanceTracker-UITests
    -destination 'platform=macOS' -derivedDataPath "$DERIVED")

xcodegen generate >/dev/null
"${XCODE[@]}" build-for-testing -quiet

rm -rf "$DERIVED/uitest"
mkdir -p "$DERIVED/uitest"
ditto "$DERIVED/Build/Products/Debug/FinanceTracker.app" "$APP"
rm -rf "$APP/Contents/PlugIns"
PLIST="$APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier $ID" "$PLIST"
# Die Kopie darf weder Bank-Rücksprünge noch Dateien der echten App annehmen.
for key in CFBundleURLTypes CFBundleDocumentTypes SUFeedURL; do
    /usr/libexec/PlistBuddy -c "Delete :$key" "$PLIST" 2>/dev/null || true
done
codesign --force --sign - --entitlements Config/FinanceTracker.macOS.Debug.entitlements "$APP" 2>/dev/null

stop_app() { pkill -f "$APP/Contents/MacOS/" 2>/dev/null || true; }

serve_launches() {
    while true; do
        if [ -f "$REQUEST" ]; then
            local lines=()
            while IFS= read -r line || [ -n "$line" ]; do lines+=("$line"); done < "$REQUEST"
            rm -f "$REQUEST"
            stop_app
            while pgrep -f "$APP/Contents/MacOS/" >/dev/null; do sleep 0.1; done
            open -n "$APP" --args "${lines[@]:1}"
            touch "$(dirname "$REQUEST")/${lines[0]}"
        fi
        sleep 0.1
    done
}

rm -f "$REQUEST"
serve_launches &
SERVER=$!
cleanup() {
    kill "$SERVER" 2>/dev/null || true
    wait "$SERVER" 2>/dev/null || true
    stop_app
    rm -f "$(dirname "$REQUEST")"/ft-ui-launch-*
    "$LSREGISTER" -u "$APP" 2>/dev/null || true
    defaults delete "$ID" >/dev/null 2>&1 || true
}
trap cleanup EXIT

# Leistungsmessungen gehören nicht zu den Bedientests, sie starten zudem die
# echte App-Kennung. Die README-Bilder entstehen nur auf ausdrücklichen Aufruf.
SKIP=(-skip-testing:FinanceTrackerUITests_macOS/TransactionScrollPerfUITests
    -skip-testing:FinanceTrackerUITests_macOS/UIPerformanceMetricsUITests)
case "$*" in
    *testCaptureReadmeScreenshots*) ;;
    *) SKIP+=(-skip-testing:FinanceTrackerUITests_macOS/VisualQAUITests/testCaptureReadmeScreenshots) ;;
esac
TEST_RUNNER_FT_UITEST_BUNDLE_ID="$ID" TEST_RUNNER_FT_UITEST_APP="$APP" "${XCODE[@]}" test-without-building \
    "${SKIP[@]}" "$@"
