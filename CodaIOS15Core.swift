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

public extension View {
    /// Replaces `.onGeometryChange(for: T.self) { proxy in ... } action: { ... }`.
    /// Implemented with a zero-size GeometryReader + preference, which is how
    /// this API was commonly back-ported before iOS 18 shipped it.
    func codaOnGeometryChange<Value: Equatable>(
        for type: Value.Type,
        of transform: @escaping (GeometryProxy) -> Value,
        action: @escaping (Value) -> Void
    ) -> some View {
        background(
            GeometryReader { proxy in
                Color.clear.preference(
                    key: CodaGeometryValueKey<Value>.self,
                    value: transform(proxy)
                )
            }
        )
        .onPreferenceChange(CodaGeometryValueKey<Value>.self) { newValue in
            if let newValue { action(newValue) }
        }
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
