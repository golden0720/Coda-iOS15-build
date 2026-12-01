// CodaIOS15Core.swift
//
// Second half of the iOS 15 compatibility layer: the *language and runtime*
// APIs the first pass missed, plus the remaining SwiftUI odds and ends.
//
// The upstream project targets iOS 16, so it freely uses things that only
// shipped in iOS 16: Swift Concurrency's Clock/Duration, OSAllocatedUnfairLock,
// Regex literals, LabeledContent, onGeometryChange (iOS 18!), formStyle and
// friends. None of those can be reached on iOS 15, so this file provides
// stand-ins with identical call shapes, and apply_ios15.py rewrites the call
// sites onto them.
//
// Everything here is deliberately dumb: no clever generics, no SPI, no
// underscored APIs. Where behaviour cannot be reproduced (ViewThatFits,
// NavigationStack) it is NOT faked here — those call sites are rewritten by
// hand in the patcher instead.

import Foundation
import SwiftUI

// MARK: - Clock / Duration  (ContinuousClock and Duration are iOS 16+)

/// Stand-in for `Swift.Duration` on iOS 15: just a double-precision second
/// count, which is all the app ever needs (it uses these for sleep and for
/// measuring elapsed work, never for wall-clock formatting).
public struct CodaDuration: Comparable, Sendable {
    /// Seconds, possibly fractional.
    public let rawSeconds: Double

    public init(rawSeconds: Double) {
        self.rawSeconds = rawSeconds
    }

    public static let zero = CodaDuration(rawSeconds: 0)

    public static func seconds<T: BinaryInteger>(_ value: T) -> CodaDuration {
        CodaDuration(rawSeconds: Double(value))
    }

    public static func seconds<T: BinaryFloatingPoint>(_ value: T) -> CodaDuration {
        CodaDuration(rawSeconds: Double(value))
    }

    public static func milliseconds<T: BinaryInteger>(_ value: T) -> CodaDuration {
        CodaDuration(rawSeconds: Double(value) / 1000)
    }

    public static func milliseconds<T: BinaryFloatingPoint>(_ value: T) -> CodaDuration {
        CodaDuration(rawSeconds: Double(value) / 1000)
    }

    /// `Task.sleep(nanoseconds:)` takes an unsigned count; clamp at zero so a
    /// negative remaining interval (deadline already passed) simply sleeps 0.
    public var inNanoseconds: UInt64 {
        guard rawSeconds > 0 else { return 0 }
        return UInt64(rawSeconds * 1_000_000_000)
    }

    /// Mirrors `Duration.components` for the two call sites that split a
    /// duration into seconds + attoseconds.
    public var components: (seconds: Int64, attoseconds: Int64) {
        let whole = Int64(rawSeconds)
        let fraction = Int64((rawSeconds - Double(whole)) * 1_000_000_000_000_000_000)
        return (whole, fraction)
    }

    public static func == (lhs: CodaDuration, rhs: CodaDuration) -> Bool {
        lhs.rawSeconds == rhs.rawSeconds
    }

    public static func < (lhs: CodaDuration, rhs: CodaDuration) -> Bool {
        lhs.rawSeconds < rhs.rawSeconds
    }
}

/// Stand-in for `ContinuousClock`. Monotonic, keeps running while the device
/// is asleep — `DispatchTime.uptimeNanoseconds` gives exactly that.
public struct CodaClock: Sendable {
    public init() {}

    public struct Instant: Comparable, Sendable {
        public let uptime: Double

        public init(uptime: Double) {
            self.uptime = uptime
        }

        public static var now: Instant {
            Instant(uptime: Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000_000)
        }

        public static func == (lhs: Instant, rhs: Instant) -> Bool {
            lhs.uptime == rhs.uptime
        }

        public static func < (lhs: Instant, rhs: Instant) -> Bool {
            lhs.uptime < rhs.uptime
        }

        public static func + (lhs: Instant, rhs: CodaDuration) -> Instant {
            Instant(uptime: lhs.uptime + rhs.rawSeconds)
        }

        public static func - (lhs: Instant, rhs: Instant) -> CodaDuration {
            CodaDuration(rawSeconds: lhs.uptime - rhs.uptime)
        }

        public func duration(to other: Instant) -> CodaDuration {
            CodaDuration(rawSeconds: other.uptime - uptime)
        }

        /// Matches `Duration`/`Instant.advanced(by:)` from the iOS 16 Clock API.
        public func advanced(by duration: CodaDuration) -> Instant {
            Instant(uptime: uptime + duration.rawSeconds)
        }
    }

    public var now: Instant { Instant.now }
    public static var now: Instant { Instant.now }
}

/// Replaces `try await Task.sleep(for: <duration>)`.
public func codaSleep(_ duration: CodaDuration) async throws {
    try await Task.sleep(nanoseconds: duration.inNanoseconds)
}

/// Replaces `try await Task.sleep(until: <instant>, clock: .continuous)`.
public func codaSleep(until instant: CodaClock.Instant) async throws {
    let remaining = CodaClock.Instant.now.duration(to: instant)
    if remaining.rawSeconds > 0 {
        try await Task.sleep(nanoseconds: remaining.inNanoseconds)
    }
}

/// Replaces `(ContinuousClock.now - start).milliseconds`.
public func codaElapsedMillis(since start: CodaClock.Instant) -> Double {
    (CodaClock.Instant.now - start).rawSeconds * 1000
}

// MARK: - OSAllocatedUnfairLock  (iOS 16+)

/// Stand-in for `OSAllocatedUnfairLock<State>`. `NSLock` is a fair-less mutex
/// backed by pthread; the performance difference is irrelevant here because
/// every call site protects a tiny value, never a hot render path.
public final class CodaLock<State>: @unchecked Sendable {
    private var state: State
    private let lock = NSLock()

    public init(initialState: State) {
        self.state = initialState
    }

    public func withLock<R>(_ body: (inout State) throws -> R) rethrows -> R {
        lock.lock()
        defer { lock.unlock() }
        return try body(&state)
    }

    public func withLockUnchecked<R>(_ body: (inout State) throws -> R) rethrows -> R {
        lock.lock()
        defer { lock.unlock() }
        return try body(&state)
    }

    /// Returns nil instead of blocking when the lock is already held.
    public func withLockIfAvailable<R>(_ body: (inout State) throws -> R) rethrows -> R? {
        guard lock.try() else { return nil }
        defer { lock.unlock() }
        return try body(&state)
    }
}

// MARK: - LabeledContent  (iOS 16+)

/// Stand-in for `LabeledContent`. Lays out exactly like the system version:
/// label on the leading edge, content pushed trailing.
public struct CodaLabeledContent<Label: View, Content: View>: View {
    private let label: Label
    private let content: Content

    public init(@ViewBuilder content: () -> Content,
                @ViewBuilder label: () -> Label) {
        self.content = content()
        self.label = label()
    }

    public var body: some View {
        HStack(alignment: .firstTextBaseline) {
            label
            Spacer(minLength: 12)
            content
                .multilineTextAlignment(.trailing)
        }
    }
}

// MARK: - onGeometryChange  (iOS 18+, back-deployed via preference)

/// Collects a value measured from a GeometryProxy and reports changes.
private struct CodaGeometryValueKey<Value: Equatable>: PreferenceKey {
    static var defaultValue: Value? { nil }

    static func reduce(value: inout Value?, nextValue: () -> Value?) {
        if let next = nextValue() { value = next }
    }
}

/// Mutable, non-observable memo. It deliberately lives outside SwiftUI state:
/// remembering "the value we already reported" must never schedule another
/// view update, otherwise a measurement whose action feeds layout becomes a
/// self-sustaining loop (the classic AttributeGraph cycle on iOS 15).
private final class CodaGeometryMemo {
    var last: Any?
    var pending: Any?
    var scheduled = false
}

private struct CodaGeometryObserver<Value: Equatable>: ViewModifier {
    let transform: (GeometryProxy) -> Value
    let action: (Value) -> Void

    @State private var memo = CodaGeometryMemo()

    func body(content: Content) -> some View {
        content
            .background(
                GeometryReader { proxy in
                    Color.clear.preference(
                        key: CodaGeometryValueKey<Value>.self,
                        value: transform(proxy)
                    )
                }
            )
            .onPreferenceChange(CodaGeometryValueKey<Value>.self) { newValue in
                guard let newValue else { return }
                if let previous = memo.last as? Value, previous == newValue { return }
                memo.last = newValue
                // Deliver on the next runloop turn. `onPreferenceChange` fires
                // inside a layout pass; letting the action write @State right
                // there is what makes SwiftUI re-enter the same attribute and
                // assert ("... updated multiple times per frame"). One frame of
                // latency is invisible for scroll offsets and sizes.
                // Values arriving while a delivery is queued are coalesced to
                // the newest one, so nothing is dropped and layout storms do
                // not turn into a queue of state writes.
                memo.pending = newValue
                guard !memo.scheduled else { return }
                memo.scheduled = true
                let box = memo
                DispatchQueue.main.async {
                    box.scheduled = false
                    defer { box.pending = nil }
                    guard let pending = box.pending as? Value else { return }
                    action(pending)
                }
            }
    }
}

public extension View {
    /// Replaces `.onGeometryChange(for: T.self) { proxy in ... } action: { ... }`.
    /// Implemented with a zero-size GeometryReader + preference, which is how
    /// this API was commonly back-ported before iOS 18 shipped it.
    func codaOnGeometryChange<Value: Equatable>(
        for type: Value.Type,
        of transform: @escaping (GeometryProxy) -> Value,
        action: @escaping (Value) -> Void
    ) -> some View {
        modifier(CodaGeometryObserver(transform: transform, action: action))
    }
}

// MARK: - No-op replacements for cosmetic iOS 16/18 modifiers

public extension View {
    /// Replaces `.formStyle(.grouped)`. A bare `Form` already renders grouped
    /// on iOS 15, so dropping the modifier keeps the intended look.
    func codaFormStyleGrouped() -> some View { self }

    /// Replaces `.menuOrder(.fixed)`.
    func codaMenuOrderFixed() -> some View { self }

    /// Replaces `.toolbarBackground(.hidden, for: .navigationBar)`.
    func codaHiddenToolbarBackground() -> some View {
        #if os(iOS)
        if #available(iOS 16.0, *) {
            return AnyView(self.toolbarBackground(.hidden, for: .navigationBar))
        } else {
            return AnyView(self)
        }
        #else
        return AnyView(self)
        #endif
    }
}

// MARK: - Small helpers used by the call-site rewrites

public extension View {
    /// `.lineLimit(2, reservesSpace: true)` has no iOS 15 equivalent; plain
    /// line limiting is visually identical unless the text is one line.
    func codaLineLimit(_ limit: Int) -> some View {
        lineLimit(limit)
    }

    /// Replaces `.toolbar(.hidden/.visible, for: .navigationBar)`.
    func codaToolbarVisibility(_ visible: Bool) -> some View {
        #if os(iOS)
        if #available(iOS 16.0, *) {
            return AnyView(self.toolbar(visible ? .visible : .hidden, for: .navigationBar))
        } else {
            return AnyView(self)
        }
        #else
        return AnyView(self)
        #endif
    }
}

// MARK: - ViewThatFits  (iOS 16+)

/// Stand-in for `ViewThatFits(in: .horizontal) { wide; compact }`.
///
/// The real type measures each child and picks the first one that fits. On
/// iOS 15 there is no way to measure a child without the `Layout` protocol,
/// so this picks by size class instead: the compact alternative is used when
/// the horizontal size class is compact, which is exactly where the wide
/// layout would have overflowed on iPhone.
public struct CodaViewThatFits<Wide: View, Compact: View>: View {
    private let horizontal: Bool
    private let wide: Wide
    private let compact: Compact
    @Environment(\.horizontalSizeClass) private var sizeClass

    public init(horizontal: Bool,
                @ViewBuilder content: () -> TupleView<(Wide, Compact)>) {
        self.horizontal = horizontal
        let pair = content().value
        self.wide = pair.0
        self.compact = pair.1
    }

    public var body: some View {
        if horizontal && sizeClass == .compact {
            compact
        } else {
            wide
        }
    }
}

// MARK: - Regex  (regex literals and `Regex` are iOS 16+)

/// Result shape mirroring `Regex.Match`: `.output` is a tuple whose element 0
/// is the whole match and elements 1... are the capture groups, and `.range`
/// is the whole-match range.
public struct CodaRegexMatch<Output> {
    public let output: Output
    public let range: Range<String.Index>
}

private func codaRegEx(_ pattern: String) -> NSRegularExpression? {
    try? NSRegularExpression(pattern: pattern)
}

private func codaFirstResult(_ string: String, _ pattern: String) -> NSTextCheckingResult? {
    guard let re = codaRegEx(pattern) else { return nil }
    return re.firstMatch(in: string,
                         range: NSRange(string.startIndex..<string.endIndex, in: string))
}

private func codaAllResults(_ string: String, _ pattern: String) -> [NSTextCheckingResult] {
    guard let re = codaRegEx(pattern) else { return [] }
    return re.matches(in: string,
                      range: NSRange(string.startIndex..<string.endIndex, in: string))
}

private func codaGroup(_ string: String, _ result: NSTextCheckingResult, _ index: Int) -> Substring {
    guard index < result.numberOfRanges,
          let range = Range(result.range(at: index), in: string) else {
        return Substring()
    }
    return string[range]
}

/// `text.firstMatch(of: pattern) != nil` — no capture groups.
public func codaFirstMatch0(_ string: String, _ pattern: String) -> CodaRegexMatch<()>? {
    guard let result = codaFirstResult(string, pattern),
          let range = Range(result.range, in: string) else { return nil }
    return CodaRegexMatch(output: (), range: range)
}

public func codaFirstMatch1(_ string: String, _ pattern: String)
    -> CodaRegexMatch<(Substring, Substring)>? {
    guard let result = codaFirstResult(string, pattern), result.numberOfRanges >= 2,
          let range = Range(result.range, in: string) else { return nil }
    return CodaRegexMatch(
        output: (codaGroup(string, result, 0), codaGroup(string, result, 1)),
        range: range)
}

public func codaFirstMatch2(_ string: String, _ pattern: String)
    -> CodaRegexMatch<(Substring, Substring, Substring)>? {
    guard let result = codaFirstResult(string, pattern), result.numberOfRanges >= 3,
          let range = Range(result.range, in: string) else { return nil }
    return CodaRegexMatch(
        output: (codaGroup(string, result, 0),
                 codaGroup(string, result, 1),
                 codaGroup(string, result, 2)),
        range: range)
}

public func codaFirstMatch3(_ string: String, _ pattern: String)
    -> CodaRegexMatch<(Substring, Substring, Substring, Substring)>? {
    guard let result = codaFirstResult(string, pattern), result.numberOfRanges >= 4,
          let range = Range(result.range, in: string) else { return nil }
    return CodaRegexMatch(
        output: (codaGroup(string, result, 0),
                 codaGroup(string, result, 1),
                 codaGroup(string, result, 2),
                 codaGroup(string, result, 3)),
        range: range)
}

public func codaAllMatches3(_ string: String, _ pattern: String)
    -> [CodaRegexMatch<(Substring, Substring, Substring, Substring)>] {
    codaAllResults(string, pattern).compactMap { result in
        guard result.numberOfRanges >= 4, let range = Range(result.range, in: string) else {
            return nil
        }
        return CodaRegexMatch(
            output: (codaGroup(string, result, 0),
                     codaGroup(string, result, 1),
                     codaGroup(string, result, 2),
                     codaGroup(string, result, 3)),
            range: range)
    }
}

// MARK: - Navigation (NavigationStack / NavigationSplitView are iOS 16+)
//
// The stack is emulated with NavigationView plus a chain of hidden
// `NavigationLink(isActive:)` links, one per path element: pushing appends to
// the path, which activates the next level. This is the standard pre-iOS-16
// way to drive a navigation stack from state, and it keeps the existing
// `[Destination]` path model intact.
//
// Behaviour on iOS 15 differs from iOS 16 in two visible ways:
//   * the large-title / toolbar collapsing animation is the old NavigationView
//     one, not the new stack transition;
//   * `Destination` values pushed via NavigationLink work, but anything that
//     relied on `navigationDestination(for:)` inside a nested stack (the
//     settings sub-pages) is inert.

private struct CodaNavPathKey: EnvironmentKey {
    static let defaultValue: Binding<[Destination]>? = nil
}

extension EnvironmentValues {
    /// Set by `CodaAppNavigationStack` so `CodaNavigationLink` can push.
    var codaNavPath: Binding<[Destination]>? {
        get { self[CodaNavPathKey.self] }
        set { self[CodaNavPathKey.self] = newValue }
    }
}

/// Replaces `NavigationStack(path: <[Destination]>) { ... }`.
public struct CodaAppNavigationStack<Root: View>: View {
    @Binding private var path: [Destination]
    private let root: Root

    init(path: Binding<[Destination]>, @ViewBuilder root: () -> Root) {
        self._path = path
        self.root = root()
    }

    public var body: some View {
        #if os(iOS)
        if #available(iOS 16.0, *) {
            NavigationStack(path: $path) { root }
        } else {
            CodaLegacyNavigationStack(path: $path, root: AnyView(root))
        }
        #else
        NavigationStack(path: $path) { root }
        #endif
    }
}

/// Replaces a plain `NavigationStack { ... }` (no path).
public struct CodaPlainNavigationStack<Content: View>: View {
    private let content: Content

    public init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    public var body: some View {
        #if os(iOS)
        NavigationView {
            content
        }
        .navigationViewStyle(.stack)
        #else
        NavigationStack {
            content
        }
        #endif
    }
}

/// Replaces `NavigationLink(value: <Destination>) { label }`.
public struct CodaNavigationLink<Value: Hashable, Label: View>: View {
    private let value: Value
    private let label: Label
    @Environment(\.codaNavPath) private var path

    init(value: Value, @ViewBuilder label: () -> Label) {
        self.value = value
        self.label = label()
    }

    public var body: some View {
        #if os(iOS)
        if #available(iOS 16.0, *) {
            NavigationLink(value: value) { label }
        } else {
            // Resolve the environment binding once, while this view is being
            // updated, and let the closure work on that copy.
            let binding = path
            Button {
                CodaCrashReporter.breadcrumb("tap link \(String(describing: value))")
                // Only Destination values can live in the path; links that
                // carry another hashable type (settings pages, licences) are
                // inert on iOS 15 rather than a compile error.
                guard let destination = value as? Destination else { return }
                // Push on the next runloop turn rather than inside the tap
                // handler: the append changes the path binding that the
                // emulated stack's NavigationLink(isActive:) is reading, and
                // doing that synchronously makes iOS 15's navigation authority
                // observe two path updates in one frame (hard assertion).
                DispatchQueue.main.async {
                    guard var current = binding?.wrappedValue else { return }
                    guard current.last != destination else { return }
                    current.append(destination)
                    binding?.wrappedValue = current
                }
            } label: {
                label
            }
            .buttonStyle(.plain)
        }
        #else
        NavigationLink(value: value) { label }
        #endif
    }
}

/// Replaces `NavigationSplitView(columnVisibility: .constant(.all)) { sidebar } detail: { detail }`.
public struct CodaNavigationSplitView<Sidebar: View, Detail: View>: View {
    private let sidebar: Sidebar
    private let detail: Detail

    public init(@ViewBuilder sidebar: () -> Sidebar,
                @ViewBuilder detail: () -> Detail) {
        self.sidebar = sidebar()
        self.detail = detail()
    }

    public var body: some View {
        #if os(iOS)
        if #available(iOS 16.0, *) {
            NavigationSplitView(columnVisibility: .constant(.all)) {
                sidebar
            } detail: {
                detail
            }
        } else {
            NavigationView {
                sidebar
                detail
            }
            .navigationViewStyle(.columns)
        }
        #else
        NavigationSplitView {
            sidebar
        } detail: {
            detail
        }
        #endif
    }
}

/// Sizing fallback for `RubyTextLayout`: the iOS 16 version sized a Canvas
/// through the Layout protocol. Here the Canvas fills the proposed width and
/// the height is measured from the typeset string, then applied as a frame.
public struct CodaRubyTextFitted<Content: View>: View {
    private let attributed: NSAttributedString
    private let content: Content
    @State private var measuredHeight: CGFloat = 0

    public init(attributed: NSAttributedString, @ViewBuilder content: () -> Content) {
        self.attributed = attributed
        self.content = content()
    }

    public var body: some View {
        content
            .frame(height: measuredHeight > 0 ? measuredHeight : nil)
            .background(
                GeometryReader { proxy in
                    Color.clear
                        .onAppear { update(width: proxy.size.width) }
                        .onChange(of: proxy.size.width) { newWidth in
                            update(width: newWidth)
                        }
                }
            )
    }

    private func update(width: CGFloat) {
        guard width > 0 else { return }
        let fitted = RubyAttributedString.fittedSize(attributed, width: width)
        let newHeight = ceil(fitted.height)
        if abs(newHeight - measuredHeight) > 0.5 {
            measuredHeight = newHeight
        }
    }
}

/// Row fallback for `PlaylistActionLayout`, which spread children across the
/// bar with flexible widths. A plain HStack keeps the same order and spacing.
public struct CodaActionRow<Content: View>: View {
    private let spacing: CGFloat
    private let content: Content

    public init(spacing: CGFloat, @ViewBuilder content: () -> Content) {
        self.spacing = spacing
        self.content = content()
    }

    public var body: some View {
        HStack(spacing: spacing) { content }
    }
}

#if os(iOS)
private struct CodaLegacyNavigationStack: View {
    @Binding var path: [Destination]
    let root: AnyView

    var body: some View {
        NavigationView {
            CodaLegacyLevel(path: $path, root: root)
        }
        .navigationViewStyle(.stack)
    }
}

/// iOS 15 stand-in for a programmatic `NavigationStack`.
///
/// Build 1/2 emulated the stack with a chain of hidden
/// `NavigationLink(isActive:)` links. On iOS 15 that is exactly the shape that
/// aborts inside AttributeGraph while a destination body is being evaluated:
/// either the navigation authority sees two path updates in one frame, or the
/// UIKit hosting boundary the link creates drops an `@EnvironmentObject` and
/// SwiftUI's "No ObservableObject of type X found" fatalError fires. Both show
/// up as `_assertionFailure` under `AGGraphGetValue`.
///
/// There is no NavigationLink here at all: the whole stack lives in ONE SwiftUI
/// view tree inside a single NavigationView. The topmost destination simply
/// replaces the root while `path` is non-empty. That keeps every environment
/// value/object intact (no hosting boundary), keeps `.navigationTitle` and
/// `.toolbar` working, and removes the assertion-prone authority entirely.
///
/// Trade-offs versus iOS 16: no system push animation and no swipe-back (a
/// leading toolbar button and `\.popDestination` cover going back); the root
/// is rebuilt when returning to it, so its scroll position is not preserved.
private struct CodaLegacyLevel: View {
    @Binding var path: [Destination]
    let root: AnyView

    var body: some View {
        // `popDestination` is what the app's own iPad back button uses; on a
        // ZStack-style stack `dismiss()` cannot pop, so wire it to the path.
        // Only override while a page is pushed — when the stack is at its root
        // the outer layout may have installed its own pop action (closing a
        // sidebar, for instance), and passing nil here would erase it.
        let pop: (() -> Void)? = path.isEmpty ? nil : { path.removeLast() }
        return content
            .environment(\.codaNavPath, $path)
            .modifier(CodaPopDestinationInjection(pop: pop))
            .onAppear {
                CodaCrashReporter.breadcrumb("stack appear count=\(path.count)")
            }
    }

    /// Conditional environment injection: a plain `.environment(_, nil)` would
    /// replace an inherited value with the default.
    private struct CodaPopDestinationInjection: ViewModifier {
        let pop: (() -> Void)?

        @ViewBuilder
        func body(content: Content) -> some View {
            if let pop {
                content.environment(\.popDestination, pop)
            } else {
                content
            }
        }
    }

    @ViewBuilder
    private var content: some View {
        if path.isEmpty {
            root
        } else {
            // Body-level breadcrumb (not onAppear): the crash we are chasing
            // happens *while a body is evaluated*, so appearance is too late.
            let _ = CodaCrashReporter.breadcrumb(
                "body destination \(String(describing: path[path.count - 1]))")
            destinationPage
                .toolbar {
                    ToolbarItem(placement: .navigationBarLeading) {
                        Button {
                            CodaCrashReporter.breadcrumb("back tap count=\(path.count)")
                            path.removeLast()
                        } label: {
                            Image(systemName: "chevron.left")
                        }
                        .accessibilityLabel("返回")
                    }
                }
        }
    }

    @ViewBuilder
    private var destinationPage: some View {
        if let fixed = path.last {
            Color.clear.modifier(DestinationsModifier(fixed: fixed))
        }
    }
}
#endif
