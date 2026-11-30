#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
apply_ios15.py — turn a clean Coda checkout into an iOS 15 build.

Run it from the ROOT of your Coda fork:

    python3 apply_ios15.py            # apply the patch
    python3 apply_ios15.py --check    # show what would change, touch nothing

What it does
  1. Lowers the iOS deployment target from 16.0 to 15.0 in three places
     (Shared.xcconfig, ios/project.yml, Package.swift).
  2. Drops CodaIOS15Compat.swift into Sources/Coda/ — SwiftPM picks it up
     automatically, so no .xcodeproj / Package.swift editing is needed.
  3. Rewrites the 14 low-risk iOS 16+ SwiftUI call sites to the safe
     coda* wrappers defined in that shim.
  4. Installs .github/workflows/ios15-ipa.yml (unsigned IPA build on CI).

NOT handled here (needs real code changes, see IOS15_API_审计报告.md):
  NavigationStack(path:), navigationDestination, NavigationSplitView,
  ViewThatFits, and two custom `Layout` conformances. Expect xcodebuild to
  report those; fix them iteratively against the compiler output.

Idempotent: running it twice will not double-apply anything.
"""

import argparse
import os
import re
import shutil
import sys

ROOT = os.getcwd()
HERE = os.path.dirname(os.path.abspath(__file__))

XCCONFIG = "Sources/iOS&iPadOS/Config/Shared.xcconfig"
PROJECT_YML = "ios/project.yml"
PACKAGE_SWIFT = "Package.swift"
COMPAT_DEST = "Sources/Coda/CodaIOS15Compat.swift"
WORKFLOW_DEST = ".github/workflows/ios15-ipa.yml"

CONFIG_EDITS = [
    (XCCONFIG, "IPHONEOS_DEPLOYMENT_TARGET = 16.0",
     "IPHONEOS_DEPLOYMENT_TARGET = 15.0"),
    (PROJECT_YML, 'iOS: "16.0"', 'iOS: "15.0"'),
    (PACKAGE_SWIFT, '.iOS("16.0")', '.iOS("15.0")'),
]

# Literal token swaps. Order matters only for readability of the report.
LITERAL_SWAPS = [
    (".scrollContentBackground(.hidden)",
     ".codaScrollContentBackgroundHidden()"),
    (".scrollDismissesKeyboard(.interactively)",
     ".codaScrollDismissesKeyboardInteractively()"),
    (".presentationDetents([.medium, .large])",
     ".codaPresentationDetentsMediumLarge()"),
    (".presentationDetents([.height(360)])",
     ".codaPresentationDetentsHeight(360)"),
    (".presentationDragIndicator(.visible)",
     ".codaPresentationDragIndicatorVisible()"),
    (".toolbarRole(.navigationStack)",
     ".codaToolbarRoleNavigationStack()"),
    ("ShareLink(item: url)", "CodaShareLink(url: url)"),
]

# Regex swaps for calls with computed arguments.
REGEX_SWAPS = [
    (re.compile(r"\.toolbarColorScheme\((.+?), for: \.navigationBar, \.tabBar\)"),
     r".codaToolbarColorScheme(\1)"),
]

SWIFT_DIRS = ["Sources/Coda", "Sources/iOS&iPadOS"]


def asset(name):
    """Find a bundled asset next to this script or in the repo root."""
    for base in (HERE, ROOT):
        p = os.path.join(base, name)
        if os.path.isfile(p):
            return p
    return None


def rel(p):
    return os.path.relpath(p, ROOT).replace("\\", "/")


def read(p):
    with open(p, "r", encoding="utf-8") as f:
        return f.read()


def write(p, s):
    os.makedirs(os.path.dirname(p), exist_ok=True)
    with open(p, "w", encoding="utf-8", newline="\n") as f:
        f.write(s)


def edit_configs(check):
    print("\n[1/4] Deployment target")
    for path, old, new in CONFIG_EDITS:
        p = os.path.join(ROOT, path)
        if not os.path.isfile(p):
            print(f"  !! MISSING  {path}")
            continue
        s = read(p)
        if new in s:
            print(f"  ok  already 15.0   {path}")
        elif old in s:
            print(f"  ->  {old!r} => {new!r}   {path}")
            if not check:
                write(p, s.replace(old, new))
        else:
            print(f"  !! UNEXPECTED content in {path} (look for a version string)")


def install_compat(check):
    print("\n[2/4] Compatibility shim")
    src = asset("CodaIOS15Compat.swift")
    dst = os.path.join(ROOT, COMPAT_DEST)
    if not src:
        print("  !! CodaIOS15Compat.swift not found next to the script or in cwd")
        return
    if os.path.isfile(dst) and read(dst) == read(src):
        print(f"  ok  already installed   {COMPAT_DEST}")
        return
    # Always restore from the pristine bundled copy. If a previous run ever
    # rewrote this file (it contains intentional calls to the native APIs),
    # copying over it repairs the infinite recursion.
    action = "restore" if os.path.isfile(dst) else "copy"
    print(f"  ->  {action} CodaIOS15Compat.swift => {COMPAT_DEST}")
    if not check:
        shutil.copyfile(src, dst)


def rewrite_sources(check):
    print("\n[3/4] SwiftUI call-site rewrites")
    total = 0
    for d in SWIFT_DIRS:
        base = os.path.join(ROOT, d)
        if not os.path.isdir(base):
            print(f"  !! MISSING  {d}")
            continue
        for dp, _, fns in os.walk(base):
            for fn in fns:
                if not fn.endswith(".swift"):
                    continue
                # The shim deliberately calls the native iOS 16 APIs inside
                # #available blocks. Rewriting it would turn those calls into
                # infinite recursion, so never touch it.
                if fn.startswith("CodaIOS15"):
                    continue
                p = os.path.join(dp, fn)
                s = read(p)
                orig = s
                hits = []
                for old, new in LITERAL_SWAPS:
                    n = s.count(old)
                    if n:
                        hits.append((old, n))
                        s = s.replace(old, new)
                for rx, repl in REGEX_SWAPS:
                    s, n = rx.subn(repl, s)
                    if n:
                        hits.append((rx.pattern, n))
                if s != orig:
                    total += sum(n for _, n in hits)
                    for what, n in hits:
                        print(f"  ->  {n}x {what[:62]:62s} {rel(p)}")
                    if not check:
                        write(p, s)
    print(f"  total rewrites: {total}")


def install_workflow(check):
    print("\n[4/4] CI workflow")
    src = asset("ios15-ipa.yml")
    dst = os.path.join(ROOT, WORKFLOW_DEST)
    if not src:
        print("  !! ios15-ipa.yml not found next to the script or in cwd")
        return
    if os.path.isfile(dst) and read(dst) == read(src):
        print(f"  ok  already installed   {WORKFLOW_DEST}")
        return
    print(f"  ->  install {WORKFLOW_DEST}")
    if not check:
        shutil.copyfile(src, dst)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--check", action="store_true",
                    help="report planned changes without writing anything")
    args = ap.parse_args()

    if not os.path.isfile(os.path.join(ROOT, PACKAGE_SWIFT)):
        print("ERROR: run this from the root of a Coda checkout "
              "(Package.swift not found).", file=sys.stderr)
        return 2

    print("=" * 68)
    print("Coda iOS 15 patch" + ("  [DRY RUN]" if args.check else ""))
    print("=" * 68)
    edit_configs(args.check)
    install_compat(args.check)
    rewrite_sources(args.check)
    install_workflow(args.check)
    print("\n" + "=" * 68)
    if args.check:
        print("Dry run complete. Re-run without --check to apply.")
    else:
        print("Patch applied. Next:")
        print("  * GitHub Actions: commit + push, then run 'Build iOS 15 IPA'.")
        print("  * Local Mac:      bash build-local-ipa.sh")
        print("  * Expect xcodebuild errors for the 19 navigation/layout sites —")
        print("    send me the log and I will fix them iteratively.")
    print("=" * 68)
    return 0


if __name__ == "__main__":
    sys.exit(main())
