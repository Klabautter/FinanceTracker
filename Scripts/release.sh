#!/bin/bash
# Veröffentlicht ein Release der macOS-App in einem Lauf: Release bauen, ZIP
# packen, Sparkle-Signatur, GitHub-Release mit ZIP, appcast.xml, in der
# Reihenfolge, in der der Update-Check der Nutzer nie auf eine fehlende ZIP
# zeigt. Aufbau wie in PDFdownsize.
#
# Aufruf:  Scripts/release.sh [--dry-run] [--from-dry-run]
#
# Ablauf:
#   1. Vorprüfung: RELEASE_NOTES.md vorhanden, Arbeitsbaum sauber, gh
#      installiert und angemeldet, Tag v<Version> noch nicht auf GitHub.
#   2. Projekt erzeugen, bauen, packen, signieren, appcast.xml schreiben.
#   3. Rückfrage. Dann: Code nach main pushen, Tag v<Version> anlegen und
#      pushen, GitHub-Release mit ZIP und Notizen anlegen.
#   4. ERST JETZT appcast.xml committen und pushen, ab da sehen die
#      installierten Apps das Update und finden die ZIP.
#
# RELEASE_NOTES.md: erste Zeile = ein Satz für den Update-Dialog, danach eine
# Leerzeile, danach die Notizen für die GitHub-Release-Seite (Markdown).
#
# Version: MARKETING_VERSION und CURRENT_PROJECT_VERSION in project.yml. Vor
# jedem Release beide erhöhen: Sparkle vergleicht die Build-Nummer
# (CFBundleVersion), sie muss mit jedem Release steigen.
#
# Signaturschlüssel: privat im macOS-Schlüsselbund (Konto "financetracker",
# angelegt mit Sparkles generate_keys), öffentlich als SUPublicEDKey in
# Config/FinanceTracker.macOS.Info.plist. Er verlässt den Mac nie.
#
# Code-Signatur: „Developer ID Application" aus dem Schlüsselbund (die erste
# gefundene, oder FT_SIGNING_IDENTITY="Developer ID Application: … (TEAM)").
# Der Build wird mit Hardened Runtime und sicherem Zeitstempel signiert, bei
# Apple notarisiert (notarytool, Schlüsselbund-Profil FT_NOTARY_PROFILE,
# Standard "financetracker-notary") und gestapelt. Danach startet
# Scripts/smoke-test-app.sh die fertige App mit leerem Store und jedem
# Fixture-Store isoliert im Container (das Skript selbst braucht keinen
# Zugriff auf den Container). Erst danach wird die ZIP gepackt und
# mit Sparkle signiert. Ohne Developer ID bricht das Script
# ab: Die Release-Entitlements erlauben keine fremden Bibliotheken mehr,
# eine selbst signierte App lüde Sparkle nicht.
#
# Notary-Profil einmalig anlegen (Passwort = App-spezifisches Passwort von
# appleid.apple.com, wird nur im Schlüsselbund gespeichert):
#   xcrun notarytool store-credentials financetracker-notary \
#       --apple-id <Apple-ID> --team-id <Team-ID>
#
# --dry-run: Build, Notarisierung, ZIP und Appcast laufen echt (im
# Arbeitsbaum), Push, Tag und Release werden nur angezeigt.
#
# --from-dry-run: veröffentlicht genau die ZIP des letzten vollständigen
# Trockenlaufs, statt alles noch einmal zu testen, zu bauen und zu
# notarisieren. Geht nur für denselben Commit und eine unveränderte ZIP;
# Signatur, Notarisierung und Version werden erneut geprüft.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
# Muss zu SUFeedURL in Config/FinanceTracker.macOS.Info.plist passen.
REPO="${FT_REPO:-Klabautter/FinanceTracker}"
SPARKLE_ACCOUNT="financetracker"
NOTARY_PROFILE="${FT_NOTARY_PROFILE:-financetracker-notary}"
# Developer-ID-Provisioning-Profil (Name im Developer-Portal). Es gibt der App
# ihre Kennung und die Schlüsselbund-Gruppe, ohne die macOS bei jedem Zugriff
# auf den Enable-Banking-Schlüssel fragt.
PROVISIONING_PROFILE="${FT_PROVISIONING_PROFILE:-FinanceTracker Developer ID}"
DERIVED="${FT_DERIVED_DATA:-$ROOT/build/release}"
NOTES_FILE="$ROOT/RELEASE_NOTES.md"
# .noindex: Spotlight soll hier nichts finden.
RECEIPT_DIR="$ROOT/build/dry-run.noindex/macos"
DRY_RUN=0
FROM_DRY_RUN=0
for arg in "$@"; do
    case "$arg" in
        --dry-run) DRY_RUN=1 ;;
        --from-dry-run) FROM_DRY_RUN=1 ;;
        *) echo "Unbekanntes Argument: $arg" >&2; echo "Aufruf: Scripts/release.sh [--dry-run] [--from-dry-run]" >&2; exit 2 ;;
    esac
done

run() {
    # Führt einen Schritt aus, der nach außen wirkt, im Trockenlauf nur anzeigen.
    if [ "$DRY_RUN" = 1 ]; then
        printf '   (dry-run) %q' "$1"; shift
        for a in "$@"; do printf ' %q' "$a"; done
        echo
    else
        "$@"
    fi
}

# --- 1. Vorprüfung ----------------------------------------------------------

echo "→ Vorprüfung …"
[ -s "$NOTES_FILE" ] || {
    echo "RELEASE_NOTES.md fehlt oder ist leer. Erste Zeile: ein Satz für den" >&2
    echo "Update-Dialog, dann Leerzeile, dann die Notizen für GitHub (Markdown)." >&2
    exit 1
}
SUMMARY="$(head -n 1 "$NOTES_FILE")"
[ -n "$SUMMARY" ] || { echo "RELEASE_NOTES.md: erste Zeile ist leer." >&2; exit 1; }

FEED="$(/usr/libexec/PlistBuddy -c 'Print :SUFeedURL' Config/FinanceTracker.macOS.Info.plist)"
[ "$FEED" = "https://raw.githubusercontent.com/$REPO/main/appcast.xml" ] || {
    echo "SUFeedURL ($FEED) passt nicht zu REPO=$REPO." >&2; exit 1; }

# Der Trockenlauf hat appcast.xml neu geschrieben. Ist es noch genau diese
# Fassung, darf sie weg: Sie kommt unten aus der Ablage zurück.
if [ "$FROM_DRY_RUN" = 1 ] && cmp -s appcast.xml "$RECEIPT_DIR/appcast.xml"; then
    git checkout -q -- appcast.xml
fi

if [ -n "$(git status --porcelain --untracked-files=no)" ]; then
    echo "Arbeitsbaum ist nicht sauber, erst committen, das Release zeigt auf HEAD:" >&2
    git status --short --untracked-files=no >&2
    exit 1
fi

command -v xcodegen >/dev/null || { echo "xcodegen fehlt: brew install xcodegen" >&2; exit 1; }
# Dieselbe XcodeGen-Version wie in der CI (dort gepinnt): Eine andere Version
# erzeugt eine andere Projektdatei als die, gegen die getestet wurde.
XCODEGEN_PINNED=$(sed -n 's/^ *XCODEGEN_VERSION: *//p' .github/workflows/ci.yml | head -1)
XCODEGEN_INSTALLED=$(xcodegen --version | sed 's/^Version: *//')
if [ -z "$XCODEGEN_PINNED" ] || [ "$XCODEGEN_INSTALLED" != "$XCODEGEN_PINNED" ]; then
    echo "XcodeGen $XCODEGEN_INSTALLED ist installiert, festgelegt ist ${XCODEGEN_PINNED:-keine Version} (.github/workflows/ci.yml)." >&2
    echo "Passende Version installieren oder die festgelegte Version dort bewusst anheben." >&2
    exit 1
fi
command -v gh >/dev/null || { echo "gh fehlt: brew install gh, dann gh auth login" >&2; exit 1; }
if [ "$DRY_RUN" = 0 ]; then
    gh auth status -h github.com >/dev/null 2>&1 || { echo "gh ist nicht angemeldet: gh auth login" >&2; exit 1; }
fi

VERSION="$(awk '/MARKETING_VERSION:/ {gsub(/"/, "", $2); print $2; exit}' project.yml)"
[ -n "$VERSION" ] || { echo "MARKETING_VERSION in project.yml nicht lesbar" >&2; exit 1; }
TAG="v$VERSION"
if [ "$DRY_RUN" = 0 ]; then
    if git ls-remote --exit-code --tags origin "refs/tags/$TAG" >/dev/null 2>&1; then
        echo "Tag $TAG liegt schon auf GitHub: Version in project.yml erhöhen." >&2
        exit 1
    fi
    if gh release view "$TAG" -R "$REPO" >/dev/null 2>&1; then
        echo "Release $TAG existiert schon auf GitHub." >&2
        exit 1
    fi
fi
echo "   Version $VERSION, Tag $TAG, Notizen: $SUMMARY"

# Prüft, baut, signiert, notarisiert und packt: setzt ZIP und BUILD, schreibt
# appcast.xml.
build_release() {
# Ab hier entsteht eine neue ZIP: Ein früherer Trockenlauf gilt nicht mehr.
rm -rf "$RECEIPT_DIR"
IDENTITY="${FT_SIGNING_IDENTITY:-}"
if [ -z "$IDENTITY" ]; then
    IDENTITY="$(security find-identity -v -p codesigning \
        | sed -n 's/.*"\(Developer ID Application: .*\)"$/\1/p' | head -1)"
fi
case "$IDENTITY" in
    "Developer ID Application: "*"("*")") ;;
    *)
        echo "Keine Developer-ID-Signatur gefunden (FT_SIGNING_IDENTITY=\"$IDENTITY\")." >&2
        echo "Xcode → Settings → Accounts → Manage Certificates → + → Developer ID Application." >&2
        exit 1 ;;
esac
TEAM_ID="${IDENTITY##*(}"; TEAM_ID="${TEAM_ID%)}"
xcrun notarytool history --keychain-profile "$NOTARY_PROFILE" >/dev/null 2>&1 || {
    echo "Notary-Profil \"$NOTARY_PROFILE\" fehlt oder ist ungültig. Einmalig anlegen:" >&2
    echo "  xcrun notarytool store-credentials $NOTARY_PROFILE --apple-id <Apple-ID> --team-id $TEAM_ID" >&2
    exit 1
}
PROFILE_DIR="$HOME/Library/Developer/Xcode/UserData/Provisioning Profiles"
PROFILE_FOUND=0
for profile in "$PROFILE_DIR"/*.provisionprofile; do
    [ -f "$profile" ] || continue
    name="$(security cms -D -i "$profile" 2>/dev/null | plutil -extract Name raw -o - - 2>/dev/null || true)"
    if [ "$name" = "$PROVISIONING_PROFILE" ]; then PROFILE_FOUND=1; break; fi
done
[ "$PROFILE_FOUND" = 1 ] || {
    echo "Provisioning-Profil \"$PROVISIONING_PROFILE\" fehlt in $PROFILE_DIR." >&2
    echo "developer.apple.com → Profiles → + → Developer ID → App-ID de.klabautter.FinanceTracker," >&2
    echo "herunterladen und als <UUID>.provisionprofile in diesen Ordner kopieren." >&2
    exit 1
}
echo "   Signatur: $IDENTITY, Profil: $PROVISIONING_PROFILE, Notary-Profil: $NOTARY_PROFILE"

# --- 2. Bauen, signieren, notarisieren, packen ------------------------------

echo "→ Erzeuge Projekt …"
xcodegen generate >/dev/null

# Ohne grüne Tests kein Release. Die UI-Tests bewegen die Maus und laufen
# deshalb nicht hier, sondern bewusst von Hand (VisualQAUITests).
if [ "${FT_SKIP_TESTS:-0}" = 1 ] && [ "$DRY_RUN" = 1 ]; then
    echo "   (dry-run) Tests übersprungen (FT_SKIP_TESTS=1)"
else
    echo "→ Führe Unit-Tests aus (dauert etwa zwei Minuten) …"
    TEST_LOG="$ROOT/build/release-tests.log"
    mkdir -p "$ROOT/build"
    if ! xcodebuild test -project FinanceTracker.xcodeproj -scheme FinanceTracker \
        -destination 'platform=macOS' -skip-testing:FinanceTrackerUITests_macOS \
        >"$TEST_LOG" 2>&1; then
        grep -E "recorded an issue| error: |Test run with" "$TEST_LOG" | tail -20 >&2 || true
        echo "Tests fehlgeschlagen, kein Release. Ausgabe: $TEST_LOG" >&2
        exit 1
    fi
    grep -E "Test run with" "$TEST_LOG" | tail -1 || true
    # Jeder UI-Text im Katalog und mit Englisch (nutzt den Test-Build).
    if ! python3 "$ROOT/Scripts/sync-strings.py" --check --build-ios; then
        echo "Texte fehlen im Katalog oder haben kein Englisch: Scripts/sync-strings.py ausführen und übersetzen." >&2
        exit 1
    fi
fi

echo "→ Baue Release …"
APP="$DERIVED/Build/Products/Release/FinanceTracker.app"
# Eine App aus einem früheren, abgebrochenen Lauf darf nie ausgeliefert werden.
rm -rf "$APP"
BUILD_LOG="$ROOT/build/release-build.log"
mkdir -p "$ROOT/build"
if ! xcodebuild build -project FinanceTracker.xcodeproj -scheme FinanceTracker \
    -configuration Release -derivedDataPath "$DERIVED" \
    CODE_SIGN_STYLE=Manual "CODE_SIGN_IDENTITY=$IDENTITY" "DEVELOPMENT_TEAM=$TEAM_ID" \
    "FT_APP_PROVISIONING_PROFILE=$PROVISIONING_PROFILE" \
    "OTHER_CODE_SIGN_FLAGS=--timestamp" CODE_SIGN_INJECT_BASE_ENTITLEMENTS=NO \
    >"$BUILD_LOG" 2>&1; then
    grep -E " error: " "$BUILD_LOG" | head -20 >&2 || true
    echo "Build fehlgeschlagen, kein Release. Ausgabe: $BUILD_LOG" >&2
    exit 1
fi
[ -d "$APP" ] || { echo "Build fehlgeschlagen: $APP fehlt" >&2; exit 1; }

# Abhängigkeiten exakt wie eingecheckt (Config/Package.resolved): eine
# andere Sparkle-Revision würde unbemerkt mit ausgeliefert.
RESOLVED="FinanceTracker.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved"
if ! diff -q <(grep '"revision"' "$RESOLVED") <(grep '"revision"' Config/Package.resolved) >/dev/null; then
    echo "Paket-Revisionen weichen von Config/Package.resolved ab:" >&2
    diff <(grep -E '"(identity|revision|version)"' Config/Package.resolved) <(grep -E '"(identity|revision|version)"' "$RESOLVED") >&2 || true
    echo "Absichtlich aktualisiert? Dann Config/Package.resolved ersetzen und committen." >&2
    exit 1
fi

# Sparkles Hilfsprogramme von innen nach außen mit der Developer ID neu
# signieren, sonst lehnt die Notarisierung sie ab
# (sparkle-project.org/documentation/sandboxing/#code-signing).
echo "→ Signiere Sparkle-Komponenten und App …"
FW="$APP/Contents/Frameworks/Sparkle.framework"
CS=(codesign --force --timestamp --options runtime --sign "$IDENTITY")
"${CS[@]}" "$FW/Versions/B/XPCServices/Installer.xpc"
"${CS[@]}" --preserve-metadata=entitlements "$FW/Versions/B/XPCServices/Downloader.xpc"
"${CS[@]}" "$FW/Versions/B/Autoupdate"
"${CS[@]}" "$FW/Versions/B/Updater.app"
"${CS[@]}" "$FW"
# App zuletzt; Entitlements (Sandbox usw.) bleiben wie von Xcode gesetzt.
"${CS[@]}" --preserve-metadata=entitlements,requirements,flags "$APP"
codesign --verify --deep --strict "$APP"
# Ausgaben erst einsammeln: grep -q in einer Pipe beendet sie vorzeitig,
# und mit pipefail gälte die Prüfung dann als fehlgeschlagen.
SIGN_INFO="$(codesign -dvv "$APP" 2>&1)"
[[ "$SIGN_INFO" == *"TeamIdentifier=$TEAM_ID"* ]] || {
    echo "App trägt nicht die Team-ID $TEAM_ID." >&2; exit 1; }
# Debug-Berechtigung: die Notarisierung lehnt sie ab.
APP_ENTITLEMENTS="$(codesign -d --entitlements - --xml "$APP" 2>/dev/null)"
if [[ "$APP_ENTITLEMENTS" == *"get-task-allow"* ]]; then
    echo "App enthält com.apple.security.get-task-allow, Notarisierung würde scheitern." >&2
    exit 1
fi
# Widget-Erweiterung: von uns signiert, mit Hardened Runtime und derselben
# App-Group wie die App (sonst sehen die Widgets keinen Stand).
WIDGETS="$APP/Contents/PlugIns/FinanceTrackerWidgets.appex"
[ -d "$WIDGETS" ] || { echo "Widget-Erweiterung fehlt in der App." >&2; exit 1; }
WIDGET_SIGN_INFO="$(codesign -dvv "$WIDGETS" 2>&1)"
[[ "$WIDGET_SIGN_INFO" == *"TeamIdentifier=$TEAM_ID"* && "$WIDGET_SIGN_INFO" == *"runtime"* ]] || {
    echo "Widget-Erweiterung ist nicht mit der Developer ID und Hardened Runtime signiert." >&2; exit 1; }
WIDGET_ENTITLEMENTS="$(codesign -d --entitlements - --xml "$WIDGETS" 2>/dev/null)"
[[ "$WIDGET_ENTITLEMENTS" == *"$TEAM_ID.de.klabautter.FinanceTracker"* \
    && "$APP_ENTITLEMENTS" == *"com.apple.security.application-groups"* ]] || {
    echo "App-Group fehlt in App oder Widget-Erweiterung." >&2; exit 1; }
# Ohne eingebettetes Profil startet eine App mit Schlüsselbund-Gruppe nicht.
[ -f "$APP/Contents/embedded.provisionprofile" ] \
    && [[ "$APP_ENTITLEMENTS" == *"$TEAM_ID.de.klabautter.FinanceTracker"* ]] || {
    echo "Provisioning-Profil oder App-Kennung fehlt in der App." >&2; exit 1; }

echo "→ Notarisiere bei Apple (dauert meist wenige Minuten) …"
NOTARY_ZIP="$ROOT/build/FinanceTracker-notarize.zip"
mkdir -p "$ROOT/build"
rm -f "$NOTARY_ZIP"
ditto -c -k --keepParent "$APP" "$NOTARY_ZIP"
NOTARY_OUT="$(xcrun notarytool submit "$NOTARY_ZIP" --keychain-profile "$NOTARY_PROFILE" --wait 2>&1)" || true
rm -f "$NOTARY_ZIP"
# notarytool meldet die ID bei jedem Zwischenstand erneut: nur einmal zeigen.
grep -E "^\s*(id|status):" <<<"$NOTARY_OUT" | sed 's/^ *//' | awk '!seen[$0]++' | sed 's/^/   /' || true
if ! grep -qE "^\s*status: Accepted" <<<"$NOTARY_OUT"; then
    SUBMISSION_ID="$(echo "$NOTARY_OUT" | sed -n 's/^ *id: //p' | head -1)"
    echo "Notarisierung nicht akzeptiert." >&2
    [ -n "$SUBMISSION_ID" ] && echo "Details: xcrun notarytool log $SUBMISSION_ID --keychain-profile $NOTARY_PROFILE" >&2
    echo "$NOTARY_OUT" >&2
    exit 1
fi
xcrun stapler staple "$APP" >/dev/null
xcrun stapler validate "$APP" >/dev/null
spctl --assess --type execute "$APP" || { echo "Gatekeeper lehnt die App ab." >&2; exit 1; }
echo "   Notarisiert, gestapelt, von Gatekeeper akzeptiert."

# Rauchtest der fertigen App: leerer Store und Fixture-Store jeder
# ausgelieferten Schema-Version, isoliert im Container (Roadmap 4.5).
echo "→ Rauchtest der notarisierten App …"
"$ROOT/Scripts/smoke-test-app.sh" "$APP" | sed 's/^/   /' || {
    echo "Die fertige App besteht den Rauchtest nicht." >&2; exit 1; }

BUILT_VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist")"
BUILD="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$APP/Contents/Info.plist")"
MINOS="$(/usr/libexec/PlistBuddy -c 'Print :LSMinimumSystemVersion' "$APP/Contents/Info.plist")"
[ "$BUILT_VERSION" = "$VERSION" ] || {
    echo "Gebaute Version $BUILT_VERSION ≠ Projektversion $VERSION" >&2; exit 1; }
ZIP="$ROOT/build/FinanceTracker-$VERSION.zip"

mkdir -p "$ROOT/build"
rm -f "$ZIP"
ditto -c -k --keepParent "$APP" "$ZIP"

SIGN="$(find "$DERIVED/SourcePackages/artifacts" -name sign_update -type f | head -1)"
[ -x "$SIGN" ] || { echo "sign_update nicht gefunden" >&2; exit 1; }
# Ausgabe: sparkle:edSignature="…" length="…"
SIGNATURE="$("$SIGN" --account "$SPARKLE_ACCOUNT" "$ZIP")"

cat > "$ROOT/appcast.xml" <<XML
<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <title>FinanceTracker</title>
    <link>https://github.com/$REPO</link>
    <item>
      <title>Version $VERSION</title>
      <pubDate>$(LC_ALL=C date -u "+%a, %d %b %Y %H:%M:%S +0000")</pubDate>
      <sparkle:version>$BUILD</sparkle:version>
      <sparkle:shortVersionString>$VERSION</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>$MINOS</sparkle:minimumSystemVersion>
      <description><![CDATA[$SUMMARY]]></description>
      <enclosure url="https://github.com/$REPO/releases/download/$TAG/FinanceTracker-$VERSION.zip"
                 $SIGNATURE type="application/octet-stream"/>
    </item>
  </channel>
</rss>
XML

# Die gebaute App steckt in der ZIP; eine zweite FinanceTracker.app im
# Projektordner tauchte sonst in Spotlight neben der installierten auf.
rm -rf "$APP"
}

# Merkt sich einen vollständigen Trockenlauf für --from-dry-run.
write_receipt() {
    mkdir -p "$RECEIPT_DIR"
    cp appcast.xml "$RECEIPT_DIR/appcast.xml"
    printf '%s\n' "$(git rev-parse HEAD)" "$(shasum -a 256 "$ZIP" | cut -d' ' -f1)" "$BUILD" \
        >"$RECEIPT_DIR/receipt"
}

# Übernimmt die ZIP des letzten Trockenlaufs, wenn sie zu HEAD gehört und
# unverändert, signiert und notarisiert ist: setzt ZIP und BUILD, schreibt
# appcast.xml.
reuse_dry_run() {
    ZIP="$ROOT/build/FinanceTracker-$VERSION.zip"
    [ -f "$RECEIPT_DIR/receipt" ] && [ -f "$ZIP" ] || {
        echo "Kein vollständiger Trockenlauf gefunden: erst Scripts/release.sh --dry-run." >&2; exit 1; }
    local commit sha unpacked app
    { read -r commit; read -r sha; read -r BUILD; } <"$RECEIPT_DIR/receipt"
    [ "$commit" = "$(git rev-parse HEAD)" ] || {
        echo "Der Trockenlauf gehört zu ${commit:0:7}, HEAD ist $(git rev-parse --short HEAD): neu ausführen." >&2; exit 1; }
    [ "$sha" = "$(shasum -a 256 "$ZIP" | cut -d' ' -f1)" ] || {
        echo "$ZIP ist nicht mehr die ZIP des Trockenlaufs: neu ausführen." >&2; exit 1; }

    unpacked="$(mktemp -d "${TMPDIR:-/tmp}/ft-release.XXXXXX")"
    # shellcheck disable=SC2064
    trap "rm -rf '$unpacked'" EXIT
    ditto -x -k "$ZIP" "$unpacked"
    app="$unpacked/FinanceTracker.app"
    codesign --verify --deep --strict "$app"
    xcrun stapler validate "$app" >/dev/null
    spctl --assess --type execute "$app" || { echo "Gatekeeper lehnt die App ab." >&2; exit 1; }
    [ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$app/Contents/Info.plist")" = "$VERSION" ] \
        && [ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$app/Contents/Info.plist")" = "$BUILD" ] || {
        echo "Die ZIP enthält nicht Version $VERSION (Build $BUILD)." >&2; exit 1; }

    sed "s|<pubDate>.*</pubDate>|<pubDate>$(LC_ALL=C date -u "+%a, %d %b %Y %H:%M:%S +0000")</pubDate>|" \
        "$RECEIPT_DIR/appcast.xml" >"$ROOT/appcast.xml"
}

if [ "$FROM_DRY_RUN" = 1 ]; then
    echo "→ Übernehme die geprüfte ZIP des Trockenlaufs …"
    reuse_dry_run
else
    build_release
    # Ein Trockenlauf ohne Tests taugt nicht als Vorlage.
    if [ "$DRY_RUN" = 1 ] && [ "${FT_SKIP_TESTS:-0}" != 1 ]; then write_receipt; fi
fi

echo
echo "Version $VERSION (Build $BUILD)"
echo "ZIP:     $ZIP"
echo "SHA-256: $(shasum -a 256 "$ZIP" | cut -d' ' -f1)"
echo

# --- 3. Veröffentlichen ----------------------------------------------------

if [ "$DRY_RUN" = 1 ]; then
    echo "Trockenlauf, diese Schritte würden folgen:"
else
    printf 'main und Tag %s pushen, Release mit ZIP anlegen, dann Appcast pushen? [j/N] ' "$TAG"
    read -r answer
    case "$answer" in
        j|J|ja|Ja|y|Y) ;;
        *) echo "Abgebrochen. ZIP und appcast.xml liegen im Arbeitsbaum (nicht committet)."; exit 0 ;;
    esac
fi

echo "→ Code pushen (das Release zeigt auf diesen Stand) …"
run git push origin HEAD:main
echo "→ Tag $TAG anlegen und pushen …"
run git tag -a "$TAG" -m "FinanceTracker $VERSION"
run git push origin "$TAG"
echo "→ GitHub-Release $TAG mit ZIP anlegen …"
run gh release create "$TAG" "$ZIP" -R "$REPO" --title "FinanceTracker $VERSION" \
    --notes-file "$NOTES_FILE" --verify-tag

# --- 4. Appcast live schalten ----------------------------------------------

echo "→ appcast.xml committen und pushen, ab jetzt sehen Nutzer das Update …"
run git add appcast.xml
run git commit -m "Update appcast for $VERSION"
run git push origin HEAD:main

echo
if [ "$DRY_RUN" = 1 ]; then
    echo "Trockenlauf beendet. Nichts gepusht, kein Tag, kein Release."
    echo "appcast.xml im Arbeitsbaum ist neu geschrieben: git checkout appcast.xml, falls unerwünscht."
    [ ! -f "$RECEIPT_DIR/receipt" ] || echo "Genau diese ZIP veröffentlichen: Scripts/release.sh --from-dry-run"
else
    echo "Fertig: https://github.com/$REPO/releases/tag/$TAG"
fi
