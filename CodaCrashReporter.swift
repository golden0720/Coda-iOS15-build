import Foundation
import Darwin
#if os(iOS)
import UIKit
#endif

// MARK: - Async-signal-safe breadcrumb ring
//
// A crash handler cannot allocate, take locks or touch Swift Strings. The
// breadcrumb trail therefore lives in a preallocated C byte buffer that is
// only ever appended to, and the signal handler writes it out with POSIX
// open/write. The buffers are primed at install time so a signal arriving
// during lazy initialisation cannot deadlock inside `swift_once`.

private let codaBreadcrumbCapacity = 24 * 1024
private var codaBreadcrumbBuffer = [CChar](repeating: 0, count: codaBreadcrumbCapacity)
private var codaBreadcrumbLength = 0

// Preallocated paths, built once at install and read verbatim from the signal
// handler (no String allocation is allowed there).
private var codaCrashPath = [CChar](repeating: 0, count: 1024)
private var codaTrailPath = [CChar](repeating: 0, count: 1024)

/// Appends bytes to the breadcrumb buffer, dropping the oldest half when full.
private func codaTrailAppend(_ bytes: UnsafeBufferPointer<UInt8>) {
    guard let source = bytes.baseAddress else { return }
    for index in 0..<bytes.count {
        if codaBreadcrumbLength >= codaBreadcrumbCapacity - 2 {
            let keep = codaBreadcrumbCapacity / 2
            codaBreadcrumbBuffer.withUnsafeMutableBufferPointer { buffer in
                guard let base = buffer.baseAddress else { return }
                memmove(base, base.advanced(by: keep), codaBreadcrumbCapacity - keep)
            }
            codaBreadcrumbLength = codaBreadcrumbCapacity - keep - 2
        }
        codaBreadcrumbBuffer[codaBreadcrumbLength] = CChar(bitPattern: source[index])
        codaBreadcrumbLength += 1
    }
    codaBreadcrumbBuffer[codaBreadcrumbLength] = 0
}

/// Raw C-string append used by the signal handler only.
private func codaTrailAppendSymbol(_ pointer: UnsafePointer<CChar>?) {
    guard let pointer else { return }
    var index = 0
    while index < 256 {
        let character = pointer[index]
        if character == 0 { break }
        if codaBreadcrumbLength >= codaBreadcrumbCapacity - 2 {
            codaBreadcrumbLength = codaBreadcrumbCapacity - 2
            break
        }
        codaBreadcrumbBuffer[codaBreadcrumbLength] = character
        codaBreadcrumbLength += 1
        index += 1
    }
    codaBreadcrumbBuffer[codaBreadcrumbLength] = 0
}

private func codaOpen(_ path: [CChar], truncate: Bool) -> Int32 {
    path.withUnsafeBufferPointer { buffer -> Int32 in
        guard let base = buffer.baseAddress else { return -1 }
        let flags = O_WRONLY | O_CREAT | (truncate ? O_TRUNC : O_APPEND)
        return open(base, flags, 0o644)
    }
}

private func codaWriteBuffer(_ fd: Int32) {
    guard fd >= 0 else { return }
    codaBreadcrumbBuffer.withUnsafeBufferPointer { buffer in
        guard let base = buffer.baseAddress else { return }
        _ = write(fd, UnsafeRawPointer(base), codaBreadcrumbLength)
    }
}

private func codaWriteText(_ fd: Int32, _ text: StaticString) {
    guard fd >= 0 else { return }
    _ = write(fd, text.utf8Start, text.utf8CodeUnitCount)
}

/// Writes pre-rendered ASCII digits straight to a descriptor. It never touches
/// the breadcrumb ring — build 2 used the ring as scratch space here and wiped
/// the whole trail before the crash file could be written.
private func codaWriteDigits(_ fd: Int32, _ digits: [CChar], _ count: Int) {
    digits.withUnsafeBufferPointer { buffer in
        guard let base = buffer.baseAddress else { return }
        _ = write(fd, UnsafeRawPointer(base), count)
    }
}

/// Installed through `signal()`. Must stay C-callable and allocation free.
private func codaSignalHandler(_ sig: Int32) {
    // 0. Detach immediately: if the code below faults (it runs on a stack that
    //    just overflowed or on corrupted state), the default action must fire
    //    instead of re-entering this handler forever.
    signal(sig, SIG_DFL)

    // Render the signal number into a *local* array and reverse it in place.
    var digits = [CChar](repeating: 0, count: 8)
    var value = Int32(abs(sig))
    var count = 0
    repeat {
        digits[count] = CChar(bitPattern: UInt8(48 + value % 10))
        count += 1
        value /= 10
    } while value > 0
    for i in 0..<(count / 2) {
        let swap = digits[i]
        digits[i] = digits[count - 1 - i]
        digits[count - 1 - i] = swap
    }

    // 1. Flush the complete in-memory trail to the log file FIRST, while the
    //    ring is still intact.
    let trailFD = codaOpen(codaTrailPath, truncate: false)
    codaWriteText(trailFD, "\n===== signal ")
    codaWriteDigits(trailFD, digits, count)
    codaWriteText(trailFD, " =====\n")
    codaWriteBuffer(trailFD)
    close(trailFD)

    // 2. Address backtrace, prefixed with the trail. `backtrace` is reached
    //    through dlsym so this file needs no execinfo.h at compile time.
    typealias BacktraceFunction = @convention(c) (UnsafeMutablePointer<UnsafeMutableRawPointer?>?, Int32) -> Int32
    if let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "backtrace") {
        let backtrace = unsafeBitCast(symbol, to: BacktraceFunction.self)
        var frames = [UnsafeMutableRawPointer?](repeating: nil, count: 48)
        let depth = frames.withUnsafeMutableBufferPointer { buffer in
            backtrace(buffer.baseAddress, Int32(buffer.count))
        }
        let crashFD = codaOpen(codaCrashPath, truncate: true)
        if crashFD >= 0 {
            // The frames alone cannot tell "died while pushing" from "died
            // while rendering", so the trail travels with the trace.
            codaWriteText(crashFD, "--- breadcrumbs ---\n")
            codaWriteBuffer(crashFD)
            codaWriteText(crashFD, "\n--- backtrace ---\n")
        }
        if crashFD >= 0, depth > 0 {
            var info = Dl_info()
            for index in 0..<Int(depth) {
                guard let frame = frames[index] else { continue }
                if dladdr(UnsafeRawPointer(frame), &info) != 0, let name = info.dli_sname {
                    var cursor = 0
                    while name[cursor] != 0, cursor < 200 {
                        codaBreadcrumbBuffer[cursor] = name[cursor]
                        cursor += 1
                    }
                    codaBreadcrumbLength = cursor
                    codaBreadcrumbBuffer[cursor] = 0
                    codaWriteBuffer(crashFD)
                }
                codaWriteText(crashFD, "\n")
                codaBreadcrumbLength = 0
            }
        }
        close(crashFD)
    }

    // 3. Let the system write its own .ips as usual, then die.
    signal(sig, SIG_DFL)
    raise(sig)
}

// MARK: - Public reporter

/// Records breadcrumbs into `Documents/coda-log.txt` and crash traces into
/// `Documents/coda-crash.txt`.
///
/// Both files sit at the top of the app's Documents folder, which the Files
/// app exposes when `UIFileSharingEnabled` is present in Info.plist (the iOS 15
/// build sets it), so a crash on a device can be diagnosed without a Mac.
public enum CodaCrashReporter {
    private static let lock = NSRecursiveLock()
    private static var installed = false
    private static var lastFlush: TimeInterval = 0

    public static var documentsDirectory: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
    }

    public static var logURL: URL { documentsDirectory.appendingPathComponent("coda-log.txt") }
    public static var crashURL: URL { documentsDirectory.appendingPathComponent("coda-crash.txt") }
    public static var stderrURL: URL { documentsDirectory.appendingPathComponent("coda-stderr.txt") }

    /// Swift's `_assertionFailure` / `fatalError` prints its message to stderr
    /// before trapping. On a device that output normally only reaches the
    /// system log; dup2 it into Documents so the *text of the assertion* can be
    /// pasted out together with the stack.
    private static func redirectStderr() {
        let path = stderrURL.path
        path.withCString { cPath in
            let fd = open(cPath, O_WRONLY | O_CREAT | O_APPEND, 0o644)
            guard fd >= 0 else { return }
            _ = dup2(fd, STDERR_FILENO)
            if fd != STDERR_FILENO { close(fd) }
        }
    }

    private static func tail(_ url: URL, limit: Int) -> String {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return "" }
        return String(text.suffix(limit))
    }

    /// Call once, as early as possible (the app's `init`).
    public static func install() {
        lock.lock()
        defer { lock.unlock() }
        guard !installed else { return }
        installed = true

        // Prime every global before installing handlers.
        codaBreadcrumbBuffer[0] = 0
        codaBreadcrumbLength = 0
        buildPath(crashURL.path, into: &codaCrashPath)
        buildPath(logURL.path, into: &codaTrailPath)
        redirectStderr()

        writeSessionHeader()

        NSSetUncaughtExceptionHandler { exception in
            CodaCrashReporter.record(exception: exception)
        }
        for sig in [SIGABRT, SIGILL, SIGSEGV, SIGFPE, SIGBUS, SIGTRAP] {
            signal(sig, codaSignalHandler)
        }

        breadcrumb("session start")

        #if os(iOS)
        replayPreviousCrash()
        #endif
    }

    /// Appends a timestamped line, in memory and to the log file.
    public static func breadcrumb(_ text: String) {
        lock.lock()
        defer { lock.unlock() }
        let line = String(format: "[%.3f] %@\n", Date().timeIntervalSince1970, text)
        line.utf8.withContiguousStorageIfAvailable { bytes -> Void in
            codaTrailAppend(UnsafeBufferPointer(start: bytes.baseAddress, count: bytes.count))
        }
        // View bodies append often; mirror to disk at most every 100 ms. The
        // in-memory ring is flushed by the signal handler regardless.
        let now = Date().timeIntervalSince1970
        if now - lastFlush >= 0.1 {
            lastFlush = now
            appendToLog(line)
        }
    }

    /// Contents of the in-memory trail, for on-demand diagnostics.
    public static func currentTrail() -> String {
        lock.lock()
        defer { lock.unlock() }
        return String(cString: codaBreadcrumbBuffer)
    }

    // MARK: private

    #if os(iOS)
    /// A crash report left by the previous run is copied to the clipboard and
    /// announced, so the user can paste it into a chat instead of digging
    /// through the Files app. The file is renamed afterwards so the alert
    /// shows exactly once per crash.
    private static func replayPreviousCrash() {
        let url = crashURL
        guard let crash = try? String(contentsOf: url, encoding: .utf8), !crash.isEmpty else { return }
        try? FileManager.default.removeItem(at: documentsDirectory
            .appendingPathComponent("coda-crash-sent.txt"))
        try? FileManager.default.moveItem(at: url, to: documentsDirectory
            .appendingPathComponent("coda-crash-sent.txt"))

        let bundle = Bundle.main
        let version = bundle.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        let build = bundle.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        let report = """
        ===== Coda crash report =====
        version \(version) (\(build))  os \(ProcessInfo.processInfo.operatingSystemVersionString)

        --- crash trace (breadcrumbs + backtrace) ---
        \(crash)

        --- stderr (Swift fatal error message, if any) ---
        \(tail(stderrURL, limit: 4000))

        --- log tail ---
        \(tail(logURL, limit: 4000))
        """
        UIPasteboard.general.string = report
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            guard let scene = UIApplication.shared.connectedScenes
                    .compactMap({ $0 as? UIWindowScene }).first,
                  let window = scene.windows.first(where: { $0.isKeyWindow }) ?? scene.windows.first,
                  let root = window.rootViewController else { return }
            var top = root
            while let presented = top.presentedViewController { top = presented }
            let alert = UIAlertController(
                title: "上次崩溃报告已复制",
                message: "直接在对话里粘贴发送即可（长按输入框 → 粘贴）。",
                preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "好", style: .default))
            top.present(alert, animated: true)
        }
    }
    #endif

    private static func buildPath(_ path: String, into buffer: inout [CChar]) {
        let bytes = Array(path.utf8.prefix(buffer.count - 1))
        for (index, byte) in bytes.enumerated() {
            buffer[index] = CChar(bitPattern: byte)
        }
        buffer[bytes.count] = 0
    }

    private static func appendToLog(_ text: String) {
        guard let data = text.data(using: .utf8) else { return }
        let url = logURL
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        } else {
            try? data.write(to: url, options: .atomic)
        }
    }

    private static func writeSessionHeader() {
        let bundle = Bundle.main
        let version = bundle.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        let build = bundle.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        let os = ProcessInfo.processInfo.operatingSystemVersionString
        appendToLog("""

        ===== session \(Date()) =====
        version \(version) (\(build))  os \(os)
        ------------------------------------------------------------
        """)
    }

    private static func record(exception: NSException) {
        let symbols = exception.callStackSymbols.joined(separator: "\n")
        let report = """
        ===== NSException =====
        name: \(exception.name.rawValue)
        reason: \(exception.reason ?? "-")
        date: \(Date())
        --- call stack ---
        \(symbols)

        --- breadcrumbs ---
        \(currentTrail())
        """
        try? report.data(using: .utf8)?.write(to: crashURL, options: .atomic)
    }
}
