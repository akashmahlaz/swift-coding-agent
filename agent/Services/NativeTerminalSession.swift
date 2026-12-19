//
//  NativeTerminalSession.swift
//  agent
//

import AppKit
import Darwin
import Foundation
import Observation
import os

// MARK: - Thread-Safe Terminal Output Bridge (Lets the Coding Agent Read Live ⌘J Terminal Output)

nonisolated final class TerminalBufferBridge: Sendable {
    static let shared = TerminalBufferBridge()

    private let lock = OSAllocatedUnfairLock<(cwd: String, text: String)>(initialState: ("", ""))

    private init() {}

    func update(cwd: String, plainText: String) {
        let lines = plainText.components(separatedBy: .newlines)
        let tail = lines.count > 120 ? lines.suffix(120).joined(separator: "\n") : plainText
        let capped = tail.count > 14_000 ? String(tail.suffix(14_000)) : tail
        lock.withLock { $0 = (cwd, capped) }
    }

    func readTail(maxLines: Int = 80) -> String {
        let state = lock.withLock { $0 }
        let trimmed = state.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return "Interactive terminal buffer is empty (open with ⌘J and run a command first)."
        }
        let lines = trimmed.components(separatedBy: .newlines)
        let clamped = max(10, min(maxLines, 120))
        let slice = lines.suffix(clamped).joined(separator: "\n")
        return "Interactive Terminal (cwd: \(state.cwd), last \(min(lines.count, clamped)) lines):\n\(slice)"
    }
}

// MARK: - Native Darwin POSIX PTY Interactive Terminal Session (Zero Dependencies)

/// Interactive macOS terminal session backed by a real Darwin POSIX PTY (`openpty` + `posix_spawn`
/// with `POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT`, zero unsafe `fork()` in multithreaded
/// SwiftUI/AppKit GUI processes), non-blocking `DispatchSourceRead`, `DispatchSourceProcess` reaping,
/// and a stateful ANSI/VT100 SGR + CSI parser rendering directly into an `NSMutableAttributedString`.
@Observable
final class NativeTerminalSession {
    var isRunning: Bool = false
    var currentDirectory: String
    var outputVersion: Int = 0
    var statusTitle: String = "zsh"

    /// Authoritative attributed scrollback buffer rendered by `NativeTerminalTextView`.
    let buffer = NSMutableAttributedString()

    private let ioQueue = DispatchQueue(label: "akash.agent.pty.io", qos: .userInteractive)
    private let parser = ANSITerminalParser()

    private var masterFD: Int32 = -1
    private var childPID: pid_t = 0
    private var readSource: (any DispatchSourceRead)?
    private var processSource: (any DispatchSourceProcess)?
    private var lastCols: UInt16 = 100
    private var lastRows: UInt16 = 24
    private var cursorLineStartOffset: Int = 0
    private var cursorOffset: Int = 0

    private static let maxBufferLength = 180_000

    init(initialDirectory: String? = nil) {
        let dir = initialDirectory ?? WorkspaceContextBridge.shared.activeWorkspacePath ?? NSHomeDirectory()
        self.currentDirectory = dir
    }

    deinit {
        stop()
    }

    // MARK: - Start / Restart / Stop

    func startIfNeeded(in directory: String? = nil) {
        if let directory, !directory.isEmpty {
            currentDirectory = directory
        }
        guard !isRunning else { return }
        start(in: currentDirectory)
    }

    func restart(in directory: String? = nil) {
        stop()
        clearScreen()
        let target = directory ?? WorkspaceContextBridge.shared.activeWorkspacePath ?? currentDirectory
        currentDirectory = target
        start(in: target)
    }

    func start(in directory: String) {
        stop()
        currentDirectory = directory

        var mFD: Int32 = -1
        var sFD: Int32 = -1
        var winSize = winsize(
            ws_row: lastRows,
            ws_col: lastCols,
            ws_xpixel: 0,
            ws_ypixel: 0
        )

        guard openpty(&mFD, &sFD, nil, nil, &winSize) == 0 else {
            appendSystemNotice("Failed to allocate POSIX PTY (errno \(errno)).\n")
            return
        }

        // Prevent FD leaks across concurrent spawns (openpty does not set O_CLOEXEC)
        _ = fcntl(mFD, F_SETFD, FD_CLOEXEC)
        _ = fcntl(sFD, F_SETFD, FD_CLOEXEC)

        // Set non-blocking reads on master FD
        let currentFlags = fcntl(mFD, F_GETFL)
        if currentFlags >= 0 {
            _ = fcntl(mFD, F_SETFL, currentFlags | O_NONBLOCK)
        }

        // Build real macOS login environment with full ANSI 256-color / truecolor support
        var env = CodingWorkspaceEngine.shared.resolvedLoginEnvironment()
        env["TERM"] = "xterm-256color"
        env["COLORTERM"] = "truecolor"
        env["CLICOLOR"] = "1"
        env["CLICOLOR_FORCE"] = "1"
        env["LANG"] = env["LANG"] ?? "en_US.UTF-8"
        env["LC_ALL"] = env["LC_ALL"] ?? "en_US.UTF-8"
        env["PWD"] = directory
        env.removeValue(forKey: "PAGER")
        env.removeValue(forKey: "GIT_PAGER")

        // Configure Darwin posix_spawn (100% fork-safe in multithreaded Swift/AppKit GUI)
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }

        posix_spawn_file_actions_adddup2(&actions, sFD, STDIN_FILENO)
        posix_spawn_file_actions_adddup2(&actions, sFD, STDOUT_FILENO)
        posix_spawn_file_actions_adddup2(&actions, sFD, STDERR_FILENO)
        posix_spawn_file_actions_addchdir(&actions, directory)

        var attr: posix_spawnattr_t?
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }

        let spawnFlags = Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF)
        posix_spawnattr_setflags(&attr, spawnFlags)

        var defaultSigSet = sigset_t()
        sigemptyset(&defaultSigSet)
        sigaddset(&defaultSigSet, SIGINT)
        sigaddset(&defaultSigSet, SIGQUIT)
        sigaddset(&defaultSigSet, SIGTERM)
        sigaddset(&defaultSigSet, SIGPIPE)
        posix_spawnattr_setsigdefault(&attr, &defaultSigSet)

        let shellPath = "/bin/zsh"
        let argvStrings = [shellPath, "-i", "-l"]
        let envStrings = env.map { "\($0.key)=\($0.value)" }

        let cArgv: [UnsafeMutablePointer<CChar>?] = argvStrings.map { strdup($0) } + [nil]
        let cEnvp: [UnsafeMutablePointer<CChar>?] = envStrings.map { strdup($0) } + [nil]
        defer {
            for ptr in cArgv { free(ptr) }
            for ptr in cEnvp { free(ptr) }
        }

        var pid: pid_t = 0
        let spawnStatus = posix_spawn(&pid, shellPath, &actions, &attr, cArgv, cEnvp)

        // Close slave FD in parent immediately so EOF is delivered cleanly when child exits
        Darwin.close(sFD)

        guard spawnStatus == 0, pid > 0 else {
            Darwin.close(mFD)
            appendSystemNotice("Failed to spawn /bin/zsh (posix_spawn error \(spawnStatus)).\n")
            return
        }

        self.masterFD = mFD
        self.childPID = pid
        self.isRunning = true
        self.statusTitle = "zsh"

        // Monitor master FD via non-blocking kqueue DispatchSourceRead
        let source = DispatchSource.makeReadSource(fileDescriptor: mFD, queue: ioQueue)
        source.setEventHandler { [weak self] in
            self?.drainMasterFD(mFD)
        }
        source.setCancelHandler {
            Darwin.close(mFD)
        }
        self.readSource = source
        source.resume()

        // Monitor child exit cleanly via DispatchSourceProcess (zero zombie processes)
        let procSource = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: ioQueue)
        procSource.setEventHandler { [weak self] in
            var status: Int32 = 0
            _ = waitpid(pid, &status, WNOHANG)
            Task { @MainActor [weak self] in
                guard let self, self.childPID == pid else { return }
                self.isRunning = false
                self.appendSystemNotice("\n[Process exited — click Restart or press ⌘R in terminal]\n")
            }
        }
        self.processSource = procSource
        procSource.resume()
    }

    func stop() {
        let pid = childPID
        childPID = 0
        isRunning = false

        if let procSource = processSource {
            procSource.cancel()
            processSource = nil
        }

        if pid > 0 {
            _ = kill(-pid, SIGHUP)
            _ = kill(pid, SIGHUP)
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.4) {
                var status: Int32 = 0
                if waitpid(pid, &status, WNOHANG) == 0 {
                    _ = kill(-pid, SIGTERM)
                    _ = kill(pid, SIGTERM)
                }
            }
        }

        if let source = readSource {
            readSource = nil
            masterFD = -1
            source.cancel() // Closes masterFD inside cancelHandler
        } else if masterFD >= 0 {
            let fd = masterFD
            masterFD = -1
            Darwin.close(fd)
        }
    }

    // MARK: - PTY I/O, Signals, Resize & Directory Sync

    func write(_ text: String) {
        guard !text.isEmpty else { return }
        writeBytes(Array(text.utf8))
    }

    func writeBytes(_ bytes: [UInt8]) {
        guard !bytes.isEmpty else { return }
        let fd = masterFD
        guard fd >= 0 else { return }
        ioQueue.async {
            bytes.withUnsafeBytes { rawBuf in
                guard let base = rawBuf.baseAddress else { return }
                var written = 0
                while written < rawBuf.count {
                    let n = Darwin.write(fd, base.advanced(by: written), rawBuf.count - written)
                    if n > 0 {
                        written += n
                    } else if errno == EINTR {
                        continue
                    } else {
                        break
                    }
                }
            }
        }
    }

    func sendInterrupt() {
        writeBytes([0x03]) // ETX (Ctrl+C)
        let pid = childPID
        if pid > 0 {
            let fgPgid = tcgetpgrp(masterFD)
            if fgPgid > 0 {
                _ = kill(-fgPgid, SIGINT)
            } else {
                _ = kill(-pid, SIGINT)
            }
        }
    }

    func resize(cols: Int, rows: Int) {
        let safeCols = UInt16(max(20, min(cols, 500)))
        let safeRows = UInt16(max(4, min(rows, 200)))
        guard safeCols != lastCols || safeRows != lastRows else { return }
        lastCols = safeCols
        lastRows = safeRows

        let fd = masterFD
        let pid = childPID
        guard fd >= 0 else { return }
        ioQueue.async {
            var ws = winsize(ws_row: safeRows, ws_col: safeCols, ws_xpixel: 0, ws_ypixel: 0)
            _ = ioctl(fd, TIOCSWINSZ, &ws)
            if pid > 0 {
                _ = kill(-pid, SIGWINCH)
            }
        }
    }

    func changeDirectory(_ path: String) {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        currentDirectory = trimmed
        guard isRunning else { return }
        let escaped = trimmed.replacingOccurrences(of: "'", with: "'\\''")
        write("cd '\(escaped)'\r")
    }

    func clearScreen() {
        buffer.setAttributedString(NSAttributedString())
        cursorLineStartOffset = 0
        cursorOffset = 0
        TerminalBufferBridge.shared.update(cwd: currentDirectory, plainText: "")
        outputVersion &+= 1
    }

    // MARK: - Non-Blocking Master FD Drain & Buffer Application

    private nonisolated func drainMasterFD(_ fd: Int32) {
        var collected = Data()
        var chunk = [UInt8](repeating: 0, count: 16_384)
        var reachedEOF = false

        while true {
            let n = Darwin.read(fd, &chunk, chunk.count)
            if n > 0 {
                collected.append(contentsOf: chunk[0..<n])
                if collected.count >= 65_536 { break }
            } else if n == 0 {
                reachedEOF = true
                break
            } else {
                if errno == EAGAIN || errno == EWOULDBLOCK {
                    break
                } else if errno == EINTR {
                    continue
                } else {
                    reachedEOF = true
                    break
                }
            }
        }

        let payload = collected
        let eof = reachedEOF
        if !payload.isEmpty || eof {
            Task { @MainActor [weak self] in
                guard let self else { return }
                if !payload.isEmpty {
                    let ops = self.parser.feed(payload)
                    self.applyTerminalOps(ops)
                }
                if eof {
                    self.readSource?.cancel()
                    self.readSource = nil
                    self.masterFD = -1
                    self.isRunning = false
                }
            }
        }
    }

    private func appendSystemNotice(_ message: String) {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 12, weight: .regular),
            .foregroundColor: NSColor.secondaryLabelColor,
        ]
        buffer.append(NSAttributedString(string: message, attributes: attrs))
        cursorOffset = buffer.length
        cursorLineStartOffset = cursorOffset
        outputVersion &+= 1
    }

    private func applyTerminalOps(_ ops: [ANSITerminalOp]) {
        guard !ops.isEmpty else { return }

        buffer.beginEditing()
        for op in ops {
            switch op {
            case .text(let str, let attrs):
                let attrStr = NSAttributedString(string: str, attributes: attrs)
                if cursorOffset < buffer.length {
                    let available = buffer.length - cursorOffset
                    let replaceLen = min(available, attrStr.length)
                    buffer.replaceCharacters(in: NSRange(location: cursorOffset, length: replaceLen), with: attrStr)
                    cursorOffset += attrStr.length
                } else {
                    buffer.append(attrStr)
                    cursorOffset = buffer.length
                }

            case .newline:
                let nl = NSAttributedString(string: "\n", attributes: parser.currentAttributes())
                buffer.append(nl)
                cursorOffset = buffer.length
                cursorLineStartOffset = cursorOffset

            case .carriageReturn:
                cursorOffset = cursorLineStartOffset

            case .backspace:
                if cursorOffset > cursorLineStartOffset {
                    cursorOffset -= 1
                }

            case .eraseToEndOfLine:
                if cursorOffset < buffer.length {
                    buffer.deleteCharacters(in: NSRange(location: cursorOffset, length: buffer.length - cursorOffset))
                }

            case .eraseEntireLine:
                if cursorLineStartOffset < buffer.length {
                    buffer.deleteCharacters(in: NSRange(location: cursorLineStartOffset, length: buffer.length - cursorLineStartOffset))
                }
                cursorOffset = cursorLineStartOffset

            case .clearScreen:
                buffer.setAttributedString(NSAttributedString())
                cursorLineStartOffset = 0
                cursorOffset = 0

            case .cursorLeft(let count):
                cursorOffset = max(cursorLineStartOffset, cursorOffset - count)

            case .cursorRight(let count):
                cursorOffset = min(buffer.length, cursorOffset + count)

            case .windowTitle(let title):
                let clean = title.trimmingCharacters(in: .whitespacesAndNewlines)
                if !clean.isEmpty {
                    statusTitle = clean
                }
            }
        }

        // Trim oldest scrollback smoothly to keep memory bounded during hours-long builds
        if buffer.length > Self.maxBufferLength {
            let excess = buffer.length - (Self.maxBufferLength - 30_000)
            let str = buffer.string as NSString
            let lineEnd = str.lineRange(for: NSRange(location: excess, length: 0))
            let dropLen = min(buffer.length, NSMaxRange(lineEnd))
            buffer.deleteCharacters(in: NSRange(location: 0, length: dropLen))
            cursorLineStartOffset = max(0, cursorLineStartOffset - dropLen)
            cursorOffset = max(0, cursorOffset - dropLen)
        }
        buffer.endEditing()
        TerminalBufferBridge.shared.update(cwd: currentDirectory, plainText: buffer.string)

        outputVersion &+= 1
    }
}

// MARK: - Stateful ANSI / VT100 SGR + CSI + OSC Parser

private enum ANSITerminalOp {
    case text(String, [NSAttributedString.Key: Any])
    case newline
    case carriageReturn
    case backspace
    case eraseToEndOfLine
    case eraseEntireLine
    case clearScreen
    case cursorLeft(Int)
    case cursorRight(Int)
    case windowTitle(String)
}

private final class ANSITerminalParser {
    private enum State {
        case ground
        case escape
        case csi
        case osc
        case oscEscape
    }

    private var state: State = .ground
    private var paramBuffer: String = ""
    private var oscBuffer: String = ""
    private var pendingUTF8: [UInt8] = []

    // Active SGR style state
    private var isBold = false
    private var isDim = false
    private var isItalic = false
    private var isUnderline = false
    private var fgColor: NSColor? = nil
    private var bgColor: NSColor? = nil

    private let baseFont = NSFont.monospacedSystemFont(ofSize: 12.5, weight: .regular)
    private let boldFont = NSFont.monospacedSystemFont(ofSize: 12.5, weight: .semibold)
    private let defaultFG = NSColor(calibratedWhite: 0.93, alpha: 1.0)

    func currentAttributes() -> [NSAttributedString.Key: Any] {
        var font = isBold ? boldFont : baseFont
        if isItalic {
            font = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask)
        }
        let baseColor = fgColor ?? defaultFG
        let resolvedFG = isDim ? baseColor.withAlphaComponent(0.62) : baseColor

        var attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: resolvedFG,
        ]
        if let bgColor {
            attrs[.backgroundColor] = bgColor
        }
        if isUnderline {
            attrs[.underlineStyle] = NSUnderlineStyle.single.rawValue
        }
        return attrs
    }

    func feed(_ data: Data) -> [ANSITerminalOp] {
        var bytes = pendingUTF8
        bytes.append(contentsOf: data)
        pendingUTF8.removeAll(keepingCapacity: true)

        // Preserve any trailing incomplete multi-byte UTF-8 sequence for next read()
        var validLength = bytes.count
        if validLength > 0 {
            var tailStart = validLength - 1
            while tailStart > max(0, validLength - 4) && (bytes[tailStart] & 0xC0) == 0x80 {
                tailStart -= 1
            }
            let lead = bytes[tailStart]
            let expected: Int
            if lead < 0x80 { expected = 1 }
            else if (lead & 0xE0) == 0xC0 { expected = 2 }
            else if (lead & 0xF0) == 0xE0 { expected = 3 }
            else if (lead & 0xF8) == 0xF0 { expected = 4 }
            else { expected = 1 }
            if tailStart + expected > validLength {
                pendingUTF8 = Array(bytes[tailStart..<validLength])
                validLength = tailStart
            }
        }

        let decoded = String(decoding: bytes[0..<validLength], as: UTF8.self)
        var ops: [ANSITerminalOp] = []
        var textAccum = ""

        func flushText() {
            if !textAccum.isEmpty {
                ops.append(.text(textAccum, currentAttributes()))
                textAccum.removeAll(keepingCapacity: true)
            }
        }

        for scalar in decoded.unicodeScalars {
            let val = scalar.value
            switch state {
            case .ground:
                if val == 0x1B { // ESC
                    flushText()
                    state = .escape
                } else if val == 0x0A { // LF
                    flushText()
                    ops.append(.newline)
                } else if val == 0x0D { // CR
                    flushText()
                    ops.append(.carriageReturn)
                } else if val == 0x08 { // BS
                    flushText()
                    ops.append(.backspace)
                } else if val == 0x07 { // BEL (ignore)
                    continue
                } else if val == 0x09 || val >= 0x20 {
                    textAccum.unicodeScalars.append(scalar)
                }

            case .escape:
                if scalar == "[" {
                    paramBuffer.removeAll(keepingCapacity: true)
                    state = .csi
                } else if scalar == "]" {
                    oscBuffer.removeAll(keepingCapacity: true)
                    state = .osc
                } else if scalar == "(" || scalar == ")" {
                    // Charset designation (skip next char silently)
                    state = .ground
                } else {
                    state = .ground
                }

            case .csi:
                if val >= 0x40 && val <= 0x7E {
                    handleCSI(final: scalar, params: paramBuffer, ops: &ops)
                    state = .ground
                } else {
                    paramBuffer.unicodeScalars.append(scalar)
                }

            case .osc:
                if val == 0x07 { // BEL terminates OSC
                    handleOSC(oscBuffer, ops: &ops)
                    state = .ground
                } else if val == 0x1B {
                    state = .oscEscape
                } else {
                    oscBuffer.unicodeScalars.append(scalar)
                }

            case .oscEscape:
                if scalar == "\\" { // ST (ESC \)
                    handleOSC(oscBuffer, ops: &ops)
                }
                state = .ground
            }
        }

        flushText()
        return ops
    }

    private func handleOSC(_ raw: String, ops: inout [ANSITerminalOp]) {
        // OSC 0 / 1 / 2 set window title: `0;title`
        if let semi = raw.firstIndex(of: ";") {
            let code = raw[..<semi]
            if code == "0" || code == "1" || code == "2" {
                let title = String(raw[raw.index(after: semi)...])
                ops.append(.windowTitle(title))
            }
        }
    }

    private func handleCSI(final: UnicodeScalar, params: String, ops: inout [ANSITerminalOp]) {
        let cleaned = params.hasPrefix("?") ? String(params.dropFirst()) : params
        let nums: [Int] = cleaned.isEmpty ? [] : cleaned.split(separator: ";", omittingEmptySubsequences: false).map { Int($0) ?? 0 }

        switch final {
        case "m":
            applySGR(nums.isEmpty ? [0] : nums)
        case "K":
            let mode = nums.first ?? 0
            if mode == 2 {
                ops.append(.eraseEntireLine)
            } else {
                ops.append(.eraseToEndOfLine)
            }
        case "J":
            let mode = nums.first ?? 0
            if mode == 2 || mode == 3 {
                ops.append(.clearScreen)
            }
        case "D":
            ops.append(.cursorLeft(max(1, nums.first ?? 1)))
        case "C":
            ops.append(.cursorRight(max(1, nums.first ?? 1)))
        default:
            break
        }
    }

    private func applySGR(_ codes: [Int]) {
        var i = 0
        while i < codes.count {
            let c = codes[i]
            switch c {
            case 0:
                isBold = false; isDim = false; isItalic = false; isUnderline = false
                fgColor = nil; bgColor = nil
            case 1: isBold = true
            case 2: isDim = true
            case 3: isItalic = true
            case 4: isUnderline = true
            case 22: isBold = false; isDim = false
            case 23: isItalic = false
            case 24: isUnderline = false
            case 30...37: fgColor = Self.ansi16Color(c - 30)
            case 39: fgColor = nil
            case 40...47: bgColor = Self.ansi16Color(c - 40)
            case 49: bgColor = nil
            case 90...97: fgColor = Self.ansi16Color(c - 90 + 8)
            case 100...107: bgColor = Self.ansi16Color(c - 100 + 8)
            case 38, 48:
                let isFG = (c == 38)
                if i + 2 < codes.count && codes[i + 1] == 5 {
                    let color = Self.ansi256Color(codes[i + 2])
                    if isFG { fgColor = color } else { bgColor = color }
                    i += 2
                } else if i + 4 < codes.count && codes[i + 1] == 2 {
                    let r = CGFloat(max(0, min(255, codes[i + 2]))) / 255.0
                    let g = CGFloat(max(0, min(255, codes[i + 3]))) / 255.0
                    let b = CGFloat(max(0, min(255, codes[i + 4]))) / 255.0
                    let color = NSColor(srgbRed: r, green: g, blue: b, alpha: 1.0)
                    if isFG { fgColor = color } else { bgColor = color }
                    i += 4
                }
            default:
                break
            }
            i += 1
        }
    }

    private static func ansi16Color(_ index: Int) -> NSColor {
        let palette: [(CGFloat, CGFloat, CGFloat)] = [
            (0.18, 0.19, 0.22), // 0 black
            (0.95, 0.36, 0.36), // 1 red
            (0.32, 0.84, 0.48), // 2 green
            (0.96, 0.78, 0.32), // 3 yellow
            (0.38, 0.68, 1.00), // 4 blue
            (0.84, 0.50, 0.98), // 5 magenta
            (0.32, 0.85, 0.92), // 6 cyan
            (0.88, 0.89, 0.92), // 7 white
            (0.46, 0.49, 0.54), // 8 bright black
            (1.00, 0.48, 0.48), // 9 bright red
            (0.45, 0.94, 0.58), // 10 bright green
            (1.00, 0.86, 0.44), // 11 bright yellow
            (0.52, 0.78, 1.00), // 12 bright blue
            (0.92, 0.62, 1.00), // 13 bright magenta
            (0.48, 0.94, 0.98), // 14 bright cyan
            (1.00, 1.00, 1.00), // 15 bright white
        ]
        let clamped = max(0, min(palette.count - 1, index))
        let rgb = palette[clamped]
        return NSColor(srgbRed: rgb.0, green: rgb.1, blue: rgb.2, alpha: 1.0)
    }

    private static func ansi256Color(_ n: Int) -> NSColor {
        if n < 16 { return ansi16Color(n) }
        if n < 232 {
            let idx = n - 16
            let r = idx / 36
            let g = (idx % 36) / 6
            let b = idx % 6
            let levels: [CGFloat] = [0, 95, 135, 175, 215, 255]
            return NSColor(srgbRed: levels[r] / 255, green: levels[g] / 255, blue: levels[b] / 255, alpha: 1.0)
        }
        let gray = CGFloat(8 + (n - 232) * 10) / 255.0
        return NSColor(srgbRed: gray, green: gray, blue: gray, alpha: 1.0)
    }
}
