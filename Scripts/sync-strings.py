#!/usr/bin/env python3
"""Gleicht Localizable.xcstrings mit den vom Compiler extrahierten Texten ab.

xcodebuild schreibt neue UI-Texte nicht in den Katalog (das tut nur Xcode
bzw. -exportLocalizations, das hier an der Entwicklungsregion scheitert).
Dieses Skript liest die .stringsdata-Dateien des letzten macOS-Debug-Builds
UND des letzten iOS-Simulator-Debug-Builds (Texte in `#if os(iOS)` kennt nur
dieser), legt fehlende Schlüssel an (Deutsch = Schlüssel) und übernimmt
englische Übersetzungen aus einer optionalen JSON-Datei {"Schlüssel": "English"}.

Aufruf:  Scripts/sync-strings.py [--translations en.json] [--check] [--build-ios]
--check: nichts schreiben, nur melden; Exit 1, wenn Texte fehlen oder ohne
Englisch sind (für release.sh / release-ios.sh).
--build-ios: vorher den iOS-Simulator-Debug-Build aktualisieren, damit auch
iOS-only-Texte aktuell sind. Ohne ihn wird ein vorhandener iOS-Build gelesen,
ein fehlender nur gemeldet.
"""
import argparse, glob, json, os, subprocess, sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
CATALOG = os.path.join(ROOT, "FinanceTracker/Resources/Localizable.xcstrings")


def build_dir():
    out = subprocess.run(
        ["xcodebuild", "-project", os.path.join(ROOT, "FinanceTracker.xcodeproj"), "-scheme", "FinanceTracker",
         "-destination", "platform=macOS", "-showBuildSettings"],
        capture_output=True, text=True, check=True).stdout
    for line in out.splitlines():
        if line.strip().startswith("OBJROOT ="):
            return line.split("=", 1)[1].strip()
    sys.exit("OBJROOT nicht gefunden")


MACOS_STRINGSDATA = [
    f"FinanceTracker.build/Debug/{target}.build/Objects-normal/*/*.stringsdata"
    for target in ("FinanceTracker_macOS", "FinanceTrackerWidgets_macOS")
]
IOS_STRINGSDATA = "FinanceTracker.build/Debug-iphonesimulator/FinanceTracker_iOS.build/Objects-normal/*/*.stringsdata"


def build_ios():
    print("→ iOS-Simulator-Build für die Textextraktion …", file=sys.stderr)
    subprocess.run(
        ["xcodebuild", "build", "-project", os.path.join(ROOT, "FinanceTracker.xcodeproj"),
         "-scheme", "FinanceTracker-iOS", "-destination", "generic/platform=iOS Simulator",
         "-configuration", "Debug"],
        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=True)


def extracted_keys():
    objroot = build_dir()
    paths = [path for pattern in MACOS_STRINGSDATA for path in glob.glob(os.path.join(objroot, pattern))]
    ios_paths = glob.glob(os.path.join(objroot, IOS_STRINGSDATA))
    if not ios_paths:
        print("Hinweis: kein iOS-Simulator-Build gefunden, iOS-only-Texte ungeprüft (--build-ios).", file=sys.stderr)
    keys = set()
    for path in paths + ios_paths:
        data = json.load(open(path))
        if not os.path.exists(data.get("source", "")):
            continue
        for entry in data.get("tables", {}).get("Localizable", []):
            keys.add(entry["key"])
    return keys


def sort_rec(value):
    if isinstance(value, dict):
        return {k: sort_rec(value[k]) for k in sorted(value)}
    if isinstance(value, list):
        return [sort_rec(v) for v in value]
    return value


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--translations")
    parser.add_argument("--check", action="store_true")
    parser.add_argument("--build-ios", action="store_true")
    args = parser.parse_args()
    if args.build_ios:
        build_ios()
    translations = json.load(open(args.translations)) if args.translations else {}

    catalog = json.load(open(CATALOG))
    strings = catalog["strings"]
    added = [k for k in sorted(extracted_keys()) if k and k not in strings]
    for key in added:
        strings[key] = {"localizations": {}}
    for key, value in translations.items():
        if key in strings:
            strings[key].setdefault("localizations", {})["en"] = {"stringUnit": {"state": "translated", "value": value}}
    without_en = [k for k, v in strings.items()
                  if k and v.get("shouldTranslate", True) and v.get("extractionState") != "stale"
                  and "en" not in v.get("localizations", {})]

    if args.check:
        for key in added:
            print("fehlt im Katalog:", key)
        for key in without_en:
            print("ohne Englisch:", key)
        sys.exit(1 if added or without_en else 0)

    text = json.dumps(sort_rec(catalog), ensure_ascii=False, indent=2, separators=(",", " : "))
    open(CATALOG, "w").write(text.replace('"" : {\n\n    }', '"" : {}') + "\n")
    print(f"{len(added)} Schlüssel ergänzt, {len(without_en)} noch ohne Englisch")
    for key in without_en:
        print("ohne Englisch:", key)


if __name__ == "__main__":
    main()
