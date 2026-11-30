// CodaIOS15Compat.swift
//
// iOS 15 compatibility shim for Coda.
//
// INSTALL: copy this file into  Sources/Coda/  of the Coda repository.
// SwiftPM compiles every .swift file under that path into the CodaCore
// target automatically, so Package.swift and the .xcodeproj do NOT need
// to be touched. CodaCore is compiled for both iOS and macOS, which is why
// every wrapper below is cross-platform.
//
// WHY THE coda* PREFIX: defining a method with the same name as a system
// SwiftUI modifier causes ambiguous-overload / infinite-recursion problems.
// Each wrapper has its own name, takes no iOS-16-only type in its signature,
// and calls the native API only inside `if #available(iOS 16.0, *)`.
// On iOS 15 the wrapper degrades to `self` (a no-op), which keeps the app
// compiling and running with a slightly simpler appearance.
//
// COVERAGE: 14 call sites (see IOS15_API_审计报告.md). NavigationStack /
// navigationDestination / NavigationSplitView / ViewThatFits / the Layout
// protocol are NOT covered here — they need real source changes and are
// meant to be fixed iteratively against xcodebuild output.

import SwiftUI
#if canImport(AppKit)
import AppKit
#endif

public extension View {

    /// Replaces  .scrollContentBackground(.hidden)
    @ViewBuilder
    func codaScrollContentBackgroundHidden() -> some View {
        #if os(iOS)
        if #available(iOS 16.0, *) {
            self.scrollContentBackground(.hidden)
        } else {
            self
        }
        #else
        self
        #endif
    }

    /// Replaces  .scrollDismissesKeyboard(.interactively)
    @ViewBuilder
    func codaScrollDismissesKeyboardInteractively() -> some View {
        #if os(iOS)
        if #available(iOS 16.0, *) {
            self.scrollDismissesKeyboard(.interactively)
        } else {
            self
        }
        #else
        self
        #endif
    }

    /// Replaces  .presentationDetents([.medium, .large])
    @ViewBuilder
    func codaPresentationDetentsMediumLarge() -> some View {
        #if os(iOS)
        if #available(iOS 16.0, *) {
            self.presentationDetents([.medium, .large])
        } else {
            self
        }
        #else
        self
        #endif
    }

    /// Replaces  .presentationDetents([.height(N)])
    @ViewBuilder
    func codaPresentationDetentsHeight(_ height: CGFloat) -> some View {
        #if os(iOS)
        if #available(iOS 16.0, *) {
            self.presentationDetents([.height(height)])
        } else {
            self
        }
        #else
        self
        #endif
    }

    /// Replaces  .presentationDragIndicator(.visible)
    @ViewBuilder
    func codaPresentationDragIndicatorVisible() -> some View {
        #if os(iOS)
        if #available(iOS 16.0, *) {
            self.presentationDragIndicator(.visible)
        } else {
            self
        }
        #else
        self
        #endif
    }

    /// Replaces  .toolbarRole(.navigationStack)
    @ViewBuilder
    func codaToolbarRoleNavigationStack() -> some View {
        #if os(iOS)
        if #available(iOS 16.0, *) {
            self.toolbarRole(.navigationStack)
        } else {
            self
        }
        #else
        self
        #endif
    }

    /// Replaces  .toolbarColorScheme(X, for: .navigationBar, .tabBar)
    @ViewBuilder
    func codaToolbarColorScheme(_ scheme: ColorScheme) -> some View {
        #if os(iOS)
        if #available(iOS 16.0, *) {
            self.toolbarColorScheme(scheme, for: .navigationBar, .tabBar)
        } else {
            self
        }
        #else
        self
        #endif
    }
}

// MARK: - ShareLink replacement (works on every iOS version)

/// Replaces  ShareLink(item: url) { ... }
/// On iOS 15 there is no ShareLink; we present the same system share sheet
/// via UIActivityViewController. On macOS we copy the link to the pasteboard.
public struct CodaShareLink<Label: View>: View {
    let url: URL
    let label: () -> Label
    @State private var isPresented = false

    public init(url: URL, @ViewBuilder label: @escaping () -> Label) {
        self.url = url
        self.label = label
    }

    public var body: some View {
        #if os(iOS)
        Button {
            isPresented = true
        } label: {
            label()
        }
        .sheet(isPresented: $isPresented) {
            CodaActivityView(url: url)
        }
        #else
        Button {
            #if canImport(AppKit)
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(url.absoluteString, forType: .string)
            #endif
        } label: {
            label()
        }
        #endif
    }
}

#if os(iOS)
private struct CodaActivityView: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
#endif
