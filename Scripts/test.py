#!/usr/bin/env python3
"""Unit-Tests sparsam ausführen: standardmäßig nur, was die Änderung betrifft.

Aufruf:
  Scripts/test.py                 Tests zu den nicht committeten Änderungen
  Scripts/test.py --since REF     Tests zu allen Änderungen seit REF
  Scripts/test.py PocketsTests …  genau diese Testgruppen
  Scripts/test.py --all           alle Unit-Tests ohne Leistungsmessungen
  Scripts/test.py --perf          nur die Leistungsmessungen
  --list                          nur zeigen, was laufen würde
  --ios                           zusätzlich prüfen, ob die iPhone-App baut

Betroffen sind geänderte Testdateien und alle, die einen Typ aus einer
geänderten Quelldatei nennen. Das ist eine Näherung: Vor einem Release laufen
alle Tests (`release.sh`). Es gilt der normale DerivedData-Ordner, damit nichts
doppelt gebaut wird, und der Build lässt Kerne für andere Arbeit frei.

Läufe aus mehreren Terminals, Agenten oder Worktrees reihen sich ein: Es baut
immer nur einer, sonst teilen sie sich Kerne und Speicher und alle dauern länger.
"""
import argparse, contextlib, fcntl, glob, os, re, shutil, subprocess, sys, tempfile, time

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
TARGET = "FinanceTrackerTests_macOS"
# Gilt für alle Worktrees dieses Macs, deshalb nicht im Projektordner.
BUILD_LOCK = f"/tmp/financetracker-build-{os.getuid()}.lock"
PERFORMANCE = ["PerformanceBudgetTests", "PerformanceSmokeTests"]
# Prüfen den Quelltext selbst und nennen deshalb keine Typen.
SOURCE_GUARDS = ["DesignTokenGuardTests", "LocalizationCoverageTests"]
TEST_GUARDS = ["TestIsolationGuardTests"]
DECLARATION = re.compile(
    r"^(?:@\w+(?:\([^)]*\))?\s+)*(?:(?:private|fileprivate|public|final|nonisolated|indirect)\s+)*"
    r"(?:struct|class|enum|actor|protocol|extension)\s+(\w+)", re.M)


def git(*args):
    return subprocess.run(["git", *args], cwd=ROOT, capture_output=True, text=True, check=True).stdout.splitlines()


def read(path):
    with open(os.path.join(ROOT, path), encoding="utf8") as file:
        return file.read()


def suites_by_file():
    """Testdatei → Namen ihrer Testgruppen."""
    result = {}
    for path in git("ls-files", "-co", "--exclude-standard", "Tests/*.swift"):
        if not os.path.exists(os.path.join(ROOT, path)):
            continue
        text = read(path)
        found = list(DECLARATION.finditer(text))
        ends = [match.start() for match in found[1:]] + [len(text)]
        names = {match[1] for match, end in zip(found, ends)
                 if re.search(r"@Test\b|\bfunc test\w*\(", text[match.start():end])}
        if names:
            result[path] = names
    return result


def affected(since):
    changed = git("diff", "--name-only", since) + git("ls-files", "-o", "--exclude-standard")
    suites = suites_by_file()
    selected, types = set(), set()
    for path in changed:
        if path.startswith("Tests/") and path.endswith(".swift"):
            selected.update(TEST_GUARDS)
        if path in suites:
            selected |= suites[path]
        elif path.startswith("FinanceTracker/"):
            selected.update(SOURCE_GUARDS)
            if path.endswith(".swift"):
                exists = os.path.exists(os.path.join(ROOT, path))
                text = read(path) if exists else "\n".join(git("show", f"{since}:{path}"))
                types |= set(DECLARATION.findall(text))
    # Erweiterungen von Systemtypen träfen fast jede Datei.
    types -= {"View", "String", "Date", "Decimal", "Array", "Color", "Notification", "Scene"}
    if types:
        mentions = re.compile(r"\b(?:" + "|".join(map(re.escape, sorted(types))) + r")\b")
        for path, names in suites.items():
            if mentions.search(read(path)):
                selected |= names
    return sorted(selected - set(PERFORMANCE))


@contextlib.contextmanager
def build_turn():
    """Wartet, bis kein anderer Lauf baut. Das System gibt die Sperre frei,
    sobald der Prozess endet, auch nach einem Abbruch."""
    with open(BUILD_LOCK, "a+") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            lock.seek(0)
            print("Warte auf einen anderen Lauf:", lock.read().strip() or "unbekannt", flush=True)
            fcntl.flock(lock, fcntl.LOCK_EX)
        lock.truncate(0)
        lock.write(f"{ROOT}, Prozess {os.getpid()}")
        lock.flush()
        yield


@contextlib.contextmanager
def temporary_test_files():
    """Räumt die Ordner weg, die die Test-App in diesem Lauf angelegt hat
    (`AppDataDirectory.unitTestRoot`). Ordner anderer Läufe bleiben liegen."""
    pattern = os.path.join(tempfile.gettempdir(), "FinanceTrackerUnitTests-*")
    before = set(glob.glob(pattern))
    try:
        yield
    finally:
        for path in set(glob.glob(pattern)) - before:
            try:
                os.kill(int(path.rsplit("-", 1)[1]), 0)
            except ProcessLookupError:
                shutil.rmtree(path, ignore_errors=True)


def xcodebuild(action, scheme, destination, *extra):
    """Führt xcodebuild aus und liefert (erfolgreich, Protokollpfad)."""
    log = os.path.join(tempfile.gettempdir(), f"financetracker-{action}-{scheme}.log")
    jobs = max(2, (os.cpu_count() or 4) * 6 // 10)
    with open(log, "w") as file:
        code = subprocess.run(
            ["nice", "xcodebuild", action, "-project", "FinanceTracker.xcodeproj", "-scheme", scheme,
             "-destination", destination, "-jobs", str(jobs), *extra],
            cwd=ROOT, stdout=file, stderr=subprocess.STDOUT).returncode
    return code == 0, log


def report(log):
    lines = open(log, encoding="utf8", errors="replace").read().splitlines()
    shown = [line for line in lines if re.search(r"✘|\.swift:\d+:\d+: error|^error:|Test run with", line)]
    print("\n".join(dict.fromkeys(line[:300] for line in shown[:40])))
    counts = re.findall(r"Test run with (\d+) test", "\n".join(lines))
    return int(counts[-1]) if counts else 0


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("suites", nargs="*")
    parser.add_argument("--since", default="HEAD")
    parser.add_argument("--all", action="store_true")
    parser.add_argument("--perf", action="store_true")
    parser.add_argument("--list", action="store_true")
    parser.add_argument("--ios", action="store_true")
    args = parser.parse_args()

    if args.all:
        selected = None
    elif args.perf:
        selected = PERFORMANCE
    else:
        known = set().union(*suites_by_file().values())
        unknown = [name for name in args.suites if name not in known]
        if unknown:
            sys.exit("Unbekannte Testgruppe: " + ", ".join(unknown))
        selected = args.suites or affected(args.since)

    print("Alle Unit-Tests" if selected is None else f"{len(selected)} Testgruppen: {', '.join(selected) or 'keine'}")
    if args.list:
        return
    with build_turn(), temporary_test_files():
        run(args, selected)


def run(args, selected):
    subprocess.run(["xcodegen", "generate", "--quiet"], cwd=ROOT, check=True)
    start = time.time()
    passed = True
    if selected is None or selected:
        choice = ([f"-only-testing:{TARGET}"] + [f"-skip-testing:{TARGET}/{name}" for name in PERFORMANCE]
                  if selected is None else [f"-only-testing:{TARGET}/{name}" for name in selected])
        passed, log = xcodebuild("test", "FinanceTracker", "platform=macOS", *choice)
        # Ein grüner Lauf ohne einen einzigen Test beweist nichts.
        if report(log) == 0:
            print("Kein Test gelaufen.")
            passed = False
        if not passed:
            print("Protokoll:", log)
    if args.ios:
        built, log = xcodebuild("build", "FinanceTracker-iOS", "generic/platform=iOS Simulator")
        print("iPhone-Build:", "ok" if built else f"fehlgeschlagen, {log}")
        if not built:
            report(log)
        passed = passed and built
    print(f"{'Bestanden' if passed else 'FEHLGESCHLAGEN'} nach {time.time() - start:.0f} s")
    sys.exit(0 if passed else 1)


if __name__ == "__main__":
    main()
