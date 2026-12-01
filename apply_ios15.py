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
SHIM_FILES = ["CodaIOS15Compat.swift", "CodaIOS15Core.swift", "CodaCrashReporter.swift"]
WORKFLOW_DEST = ".github/workflows/ios15-ipa.yml"

CONFIG_EDITS = [
    (XCCONFIG, "IPHONEOS_DEPLOYMENT_TARGET = 16.0",
     "IPHONEOS_DEPLOYMENT_TARGET = 15.0"),
    (PROJECT_YML, 'iOS: "16.0"', 'iOS: "15.0"'),
    (PACKAGE_SWIFT, '.iOS("16.0")', '.iOS("15.0")'),
]

# Literal token swaps. Order matters only for readability of the report.
LITERAL_SWAPS = [
    # --- iOS 15 AttributeGraph crash: DetailArtworkBackground ----------------
    # Confirmed from the device's stderr:
    #   AttributeGraph/Attribute.swift:474: Fatal error: attempting to create
    #   attribute with no subgraph: CachedView<... ZStack<TupleView<(Color,
    #   Optional<... Image, _AspectRatioLayout, _FrameLayout, _OpacityEffect>>,
    #   LinearGradient)>, _FrameLayout>, _ClipEffect<Rectangle>>, Int>
    # That is exactly artworkLayer() wrapped in .id(backgroundID) +
    # .transition() inside a GeometryReader. iOS 15's AttributeGraph cannot
    # create that CachedView attribute and aborts while the page body is being
    # evaluated — which is why every build crashed at the same stack, right
    # after "body daily", with no network load involved.
    # Falling back to the plain color/gradient background on iOS 15 removes
    # the whole structure; iOS 16+ keeps the artwork dissolve untouched.
    ("""    private var usesArtworkBackground: Bool {
        enabled && phoneLayout.isEnabled
    }""",
     """    private var usesArtworkBackground: Bool {
        // iOS 15 AttributeGraph abort (Attribute.swift:474, "attempting to
        // create attribute with no subgraph") when CachedView (.id + .transition)
        // wraps artworkLayer's optional resizable Image. Use the plain color
        // background there; iOS 16+ keeps the full artwork dissolve.
        if #available(iOS 16.0, *) { return enabled && phoneLayout.isEnabled }
        return false
    }"""),

    # --- Diagnostics -----------------------------------------------------
    # Install the breadcrumb/crash recorder before anything else runs. The
    # resulting Documents/coda-log.txt and coda-crash.txt are reachable from
    # the Files app because the build also sets UIFileSharingEnabled.
    # Include the following `var body` line in the match so a second pass no
    # longer sees the old prefix (otherwise every rerun stacks another init()).
    ("""@main
struct CodaIOSApp: App {
    @UIApplicationDelegateAdaptor(DownloadAppDelegate.self) private var downloadDelegate
    var body: some Scene {
""",
     """@main
struct CodaIOSApp: App {
    @UIApplicationDelegateAdaptor(DownloadAppDelegate.self) private var downloadDelegate

    init() {
        CodaCrashReporter.install()
    }

    var body: some Scene {
"""),

    # --- Diagnostics: daily recommendations page -------------------------
    # Splits "crash while pushing", "crash while rendering" and "crash while
    # loading" apart; the trail lands in Documents/coda-log.txt.
    ("""    var body: some View {
        let displayed = isLoading || errorMessage != nil ? [] : sort.tracks(tracks, matching: filter)""",
     """    var body: some View {
        let _ = CodaCrashReporter.breadcrumb("body daily")
        let displayed = isLoading || errorMessage != nil ? [] : sort.tracks(tracks, matching: filter)"""),
    # Include the following modifier line in the match so the replacement is
    # idempotent: a plain "append after this line" rule matches again on a
    # second run and stacks duplicate .onAppear blocks.
    ("""        .modifier(DetailArtworkBackground(artworkURL: tracks.first?.album.picUrl))
        .musicLibraryNavigationTitle(pageTitle,""",
     """        .modifier(DetailArtworkBackground(artworkURL: tracks.first?.album.picUrl))
        .onAppear {
            CodaCrashReporter.breadcrumb("daily appeared tracks=\\(tracks.count) loading=\\(isLoading)")
        }
        .musicLibraryNavigationTitle(pageTitle,"""),
    ("""    private func load(force: Bool = true, afresh: Bool = false) async {
        let binding = MusicProviderContext.shared.authenticationKey""",
     """    private func load(force: Bool = true, afresh: Bool = false) async {
        CodaCrashReporter.breadcrumb("daily load start force=\\(force)")
        let binding = MusicProviderContext.shared.authenticationKey"""),
    ("""            return try await NeteaseAPI.dailyRecommendSongs(afresh: afresh)
        }
        if afresh, !Task.isCancelled, resource.error == nil,""",
     """            return try await NeteaseAPI.dailyRecommendSongs(afresh: afresh)
        }
        CodaCrashReporter.breadcrumb("daily load done count=\\(resource.value.count) error=\\(resource.error ?? "-")")
        if afresh, !Task.isCancelled, resource.error == nil,"""),

    # --- SwiftUI modifiers, round 1 -------------------------------------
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

    # --- Concurrency clocks and Duration (iOS 16+) -----------------------
    # Task.sleep(for:) / Task.sleep(until:) are static members of Task and
    # cannot be shadowed, so the call sites move to free functions instead.
    ("Task.sleep(for:", "codaSleep("),
    ("ContinuousClock.Instant", "CodaClock.Instant"),
    ("ContinuousClock", "CodaClock"),

    # --- OSAllocatedUnfairLock (iOS 16+) --------------------------------
    ("OSAllocatedUnfairLock", "CodaLock"),

    # --- Cosmetic modifiers that have no iOS 15 counterpart --------------
    # Dropping them leaves an empty line, which Swift tolerates inside a
    # member-access chain. A bare Form already looks grouped on iOS 15.
    (".formStyle(.grouped)", ""),
    (".menuOrder(.fixed)", ""),
    (".contentTransition(reduceMotion ? .identity : .symbolEffect(.replace, options: .speed(1.6)))", ""),
    (".contentTransition(reduceMotion ? .identity : .opacity)", ""),
    (".contentTransition(.opacity)", ""),
    # Theme.swift calls this without a leading dot (implicit self in a
    # View extension), so the swap has to match the bare name.
    ("toolbarBackground(.hidden, for: .navigationBar)",
     "codaHiddenToolbarBackground()"),
    (".lineLimit(2, reservesSpace: reservesTitleSpace)", ".lineLimit(2)"),
    (".lineLimit(1...4)", ".lineLimit(4)"),

    # --- ViewThatFits ---------------------------------------------------
    ("ViewThatFits(in: .horizontal)", "CodaViewThatFits(horizontal: true)"),

    # --- TextField axis (iOS 16 multi-line text field) -------------------
    ('TextField("写下你的感受…", text: $model.draft, axis: .vertical)',
     'TextField("写下你的感受…", text: $model.draft)'),

    # --- .toolbar(_:for:) ------------------------------------------------
    (".toolbar(phoneLayout.isEnabled ? .visible : .hidden, for: .navigationBar)",
     ".codaToolbarVisibility(phoneLayout.isEnabled)"),

    # --- Duration type positions (iOS 16) --------------------------------
    # Deliberately NOT a blanket \bDuration\b swap: the provider APIs use
    # "Duration" as a JSON dictionary key (raw["Duration"]), and rewriting
    # those would silently break response parsing. Only type positions and
    # the one extension declaration are touched.
    ("extension Duration", "extension CodaDuration"),
    (": Duration", ": CodaDuration"),
    ("(Duration)", "(CodaDuration)"),
    ("[Duration]", "[CodaDuration]"),

    # --- Navigation -----------------------------------------------------
    # CodaAppNavigationStack emulates the iOS 16 stack with NavigationView +
    # a chain of hidden NavigationLink(isActive:) links driven by the path.
    (".navigationSplitViewStyle(.balanced)", ""),
    (".navigationSplitViewColumnWidth(min: 300, ideal: 332, max: 360)",
     ".frame(minWidth: 300, idealWidth: 332, maxWidth: 360)"),
    ("NavigationSplitView(columnVisibility: .constant(.all)) {",
     "CodaNavigationSplitView {"),

    # UIBarButtonItem.isHidden is iOS 16; leaving the button visible is the
    # pre-16 behaviour on iPad and harmless.
    ("        split.displayModeButtonItem.isHidden = true\n", ""),

    # ToolbarContentBuilder.buildIf is iOS 16: a conditional inside
    # `.toolbar { }` does not compile on 15. The refresh button is always
    # shown instead (it is useful on every album page anyway).
    ("""        .toolbar {
            if errorMessage != nil, downloads.network.connected, album != nil || savedCollectionID != nil {
                ToolbarItem(placement: .primaryAction) {
                    Button { Task { await load() } } label: { Image(systemName: "arrow.clockwise") }
                        .accessibilityLabel("重试")
                        .help("重试")
                }
            }
        }""",
     """        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button { Task { await load() } } label: { Image(systemName: "arrow.clockwise") }
                    .accessibilityLabel("重试")
                    .help("重试")
            }
        }"""),

    # DestinationsModifier gains a `fixed` mode so the emulated stack can
    # render one destination with the app's own chrome, and stops registering
    # navigationDestination on iOS 15 (where the type does not exist).
    ("""    func body(content: Content) -> some View {
        content.navigationDestination(for: Destination.self) { destination in""",
     """    @ViewBuilder
    func body(content: Content) -> some View {
        if let fixed {
            // Body-level breadcrumb: the iOS 15 assertion fires *while a body
            // is being evaluated*, so onAppear alone would never show up.
            let _ = CodaCrashReporter.breadcrumb("body fixed \\(String(describing: fixed))")
            // Must mirror the navigationDestination registration below: the
            // emulated stack renders destinations through this branch, so
            // anything omitted here is missing at runtime for every pushed
            // page (identity, scroll-page registration, player clearance,
            // navigation bar background).
            sizedDestinationView(for: fixed)
                .id(fixed)
                .onAppear { CodaCrashReporter.breadcrumb("render appeared \\(String(describing: fixed))") }
                #if os(iOS)
                .environment(\\.sceneScrollPage, .init(section: scrollPage?.section ?? .home,
                                                    path: [fixed]))
                #endif
                .playerContentInset()
                .appNavigationBarBackground()
        } else if #available(iOS 16.0, macOS 13.0, *) {
            content.navigationDestination(for: Destination.self) { destination in"""),
    ("""                .playerContentInset()
                .appNavigationBarBackground()
        }
    }

    @ViewBuilder
    private func sizedDestinationView""",
     """                .playerContentInset()
                .appNavigationBarBackground()
            }
        } else {
            content
        }
    }

    @ViewBuilder
    private func sizedDestinationView"""),
    ("""struct DestinationsModifier: ViewModifier {
    @Environment(\\.compactWindowLayout) private var compactWindowLayout""",
     """struct DestinationsModifier: ViewModifier {
    /// When set, render exactly this destination instead of registering a
    /// navigationDestination handler (used by the iOS 15 stack emulation).
    var fixed: Destination? = nil
    @Environment(\\.compactWindowLayout) private var compactWindowLayout"""),

    # --- Custom Layout conformances (iOS 16) -----------------------------
    ("RubyTextLayout(attributed: attributed) {",
     "CodaRubyTextFitted(attributed: attributed) {"),
    ("PlaylistActionLayout(spacing: Theme.Spacing.small)",
     "CodaActionRow(spacing: Theme.Spacing.small)"),

    # --- ToolbarContentBuilder.buildIf (iOS 16) --------------------------
    # A conditional *inside* `.toolbar { }` does not compile on iOS 15. Moving
    # the condition inside the ToolbarItem works, because the item's content
    # is a plain ViewBuilder.
    ("""        .toolbar {
            if !trackLayout.usesPanel || isSelecting {
                ToolbarItem(placement: .primaryAction) {
                    Button(isSelecting ? String(localized: "完成") : String(localized: "选择")) {
                        selectedIDs = []
                        isSelecting.toggle()
                    }
                    .disabled(isRemoving || (!isSelecting && displayed.isEmpty))
                    .accessibilityIdentifier("select-downloads")
                }
            }
        }""",
     """        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                if !trackLayout.usesPanel || isSelecting {
                    Button(isSelecting ? String(localized: "完成") : String(localized: "选择")) {
                        selectedIDs = []
                        isSelecting.toggle()
                    }
                    .disabled(isRemoving || (!isSelecting && displayed.isEmpty))
                    .accessibilityIdentifier("select-downloads")
                }
            }
        }"""),

    # --- UIViewRepresentable.sizeThatFits(_:uiView:context:) (iOS 16) ----
    # Optional protocol requirement; removing it falls back to the UIKit
    # intrinsic size, which is what MPVolumeView already reports.
    ("""        func sizeThatFits(_ proposal: ProposedViewSize, uiView: CompactVolumeView,
                         context: Context) -> CGSize? {
            CGSize(width: proposal.width ?? 200, height: proposal.height ?? 44)
        }
""", ""),

    # --- navigationDestination(for: SettingsPage.self) -------------------
    # SettingsPage is a private nested enum, so no shim can name it. Dropping
    # the registration leaves the settings sub-pages inert on iOS 15 instead
    # of failing the build.
    ("""        .navigationDestination(for: SettingsPage.self) { page in
            switch page {
            case .licenses:
                OpenSourceLicensesView()
            }
        }
""", ""),

    # --- UIViewRepresentable.sizeThatFits(_:uiView:context:) in lyrics ----
    ("""    func sizeThatFits(_ proposal: ProposedViewSize, uiView: KaraokeLineView, context: Context) -> CGSize? {
        KaraokeLineView.fittedSize(line: line, size: size, weight: weight,
                                   alignment: alignment, rounded: rounded,
                                   width: proposal.width)
    }
""", ""),

    # --- Regex literals (iOS 16) ----------------------------------------
    # Rewritten to NSRegularExpression helpers that return the same
    # `.output.1 / .output.2 / .range` shape, so the surrounding logic is
    # untouched. Patterns are kept byte-for-byte equivalent.
    (r"line.firstMatch(of: #/^\[(\d+),(\d+)\]/#)",
     r'codaFirstMatch2(line, "^\\[(\\d+),(\\d+)\\]")'),
    (r"line.matches(of: #/<(\d+),(\d+),\d+>(.*?)(?=<\d+,\d+,\d+>|$)/#)",
     r'codaAllMatches3(line, "<(\\d+),(\\d+),\\d+>(.*?)(?=<\\d+,\\d+,\\d+>|$)")'),
    (r"content.firstMatch(of: #/\[kuwo:([0-7]+)\]/#)",
     r'codaFirstMatch1(content, "\\[kuwo:([0-7]+)\\]")'),
    (r"line.firstMatch(of: #/^\[(\d+):(\d+(?:\.\d+)?)\]/#)",
     r'codaFirstMatch2(line, "^\\[(\\d+):(\\d+(?:\\.\\d+)?)\\]")'),
    (r"body.matches(of: #/<(-?\d+),(-?\d+)>([^<]*)/#)",
     r'codaAllMatches3(body, "<(-?\\d+),(-?\\d+)>([^<]*)")'),
    (r"text.firstMatch(of: #/^http://[\w-]+\.kuwo\.cn//#)",
     r'codaFirstMatch0(text, "^http://[\\w-]+\\.kuwo\\.cn/")'),

    # --- Foundation -----------------------------------------------------
    # Locale.Language is iOS 16; the deprecated accessor still works on 15.
    ("Locale.current.language.languageCode?.identifier",
     "Locale.current.languageCode"),
]

# Regex swaps for calls with computed arguments.
# These run BEFORE the literal swaps so they can still see the original
# ContinuousClock spelling.
REGEX_SWAPS = [
    # (ContinuousClock.now - start).milliseconds  ->  Double
    (re.compile(r"\((?:ContinuousClock|CodaClock)\.now - (\w+)\)\.milliseconds"),
     r"codaElapsedMillis(since: \1)"),
    # try await Task.sleep(until: deadline, clock: .continuous)
    (re.compile(r"Task\.sleep\(until: ([^,]+), clock: \.continuous\)"),
     r"codaSleep(until: \1)"),
    # .onGeometryChange(for:of:action:)  (iOS 18)
    (re.compile(r"\.onGeometryChange\("), ".codaOnGeometryChange("),
    # LabeledContent -> CodaLabeledContent (skip our own prefixed type)
    (re.compile(r"(?<!Coda)\bLabeledContent\b"), "CodaLabeledContent"),
    (re.compile(r"\.toolbarColorScheme\((.+?), for: \.navigationBar, \.tabBar\)"),
     r".codaToolbarColorScheme(\1)"),
    # Navigation types. The lookbehind keeps these idempotent: once rewritten
    # the name is preceded by a letter (CodaAppNavigationStack, ...).
    (re.compile(r"(?<![A-Za-z])NavigationStack\(path:"),
     "CodaAppNavigationStack(path:"),
    (re.compile(r"(?<![A-Za-z])NavigationStack \{"),
     "CodaPlainNavigationStack {"),
    (re.compile(r"(?<![A-Za-z])NavigationLink\(value:"),
     "CodaNavigationLink(value:"),
]

# Declarations removed entirely: the two custom `Layout` conformances and the
# LayoutValueKey they use only exist on iOS 16, and their call sites now use
# the Coda* fallbacks.
STRIP_DECLS = [
    "private struct RubyTextLayout: Layout",
    "struct PlaylistActionLayout: Layout",
    "struct PlaylistSearchActionKey: LayoutValueKey",
]

# Files left untouched by the rewrites. Lock.swift is already gated behind
# `@available(iOS 16.0, *)`, so its native OSAllocatedUnfairLock is fine and
# `CodaLock()` there would not compile (CodaLock needs an initial state).
SKIP_FILES = {
    "Sources/Coda/Core/Player/Streaming/Support/Helpers/Lock.swift",
}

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
    print("\n[2/4] Compatibility shims")
    for name in SHIM_FILES:
        src = asset(name)
        dst = os.path.join(ROOT, "Sources/Coda", name)
        if not src:
            print(f"  !! {name} not found next to the script or in cwd")
            continue
        if os.path.isfile(dst) and read(dst) == read(src):
            print(f"  ok  already installed   Sources/Coda/{name}")
            continue
        # Always restore from the pristine bundled copy. If a previous run
        # ever rewrote a shim (it contains intentional calls to the native
        # APIs), copying over it repairs the infinite recursion.
        action = "restore" if os.path.isfile(dst) else "copy"
        print(f"  ->  {action} {name} => Sources/Coda/{name}")
        if not check:
            shutil.copyfile(src, dst)


def strip_decl(src, header):
    """Remove a declaration (and its body) found by its header text."""
    i = src.find(header)
    if i < 0:
        return src, 0
    j = src.find("{", i)
    if j < 0:
        return src, 0
    depth = 0
    k = j
    while k < len(src):
        c = src[k]
        if c == "{":
            depth += 1
        elif c == "}":
            depth -= 1
            if depth == 0:
                break
        k += 1
    end = k + 1
    while end < len(src) and src[end] in "\r\n":
        end += 1
    return src[:i] + src[end:], 1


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
                if rel(p) in SKIP_FILES:
                    continue
                s = read(p)
                orig = s
                hits = []
                # Regex rules first: several of them key off the original
                # ContinuousClock / LabeledContent spelling, which the
                # literal table rewrites later in the same pass.
                for rx, repl in REGEX_SWAPS:
                    s, n = rx.subn(repl, s)
                    if n:
                        hits.append((rx.pattern, n))
                for old, new in LITERAL_SWAPS:
                    n = s.count(old)
                    if n:
                        hits.append((old, n))
                        s = s.replace(old, new)
                for header in STRIP_DECLS:
                    s, n = strip_decl(s, header)
                    if n:
                        hits.append(("remove " + header, n))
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
