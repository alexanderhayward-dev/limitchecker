import Darwin
import Foundation

@_silgen_name("fork")
private func systemFork() -> pid_t

struct LimitWindow: Codable {
    let name: String
    let percentUsed: Int
    let percentLeft: Int
    let resets: String?

    enum CodingKeys: String, CodingKey {
        case name
        case percentUsed = "percent_used"
        case percentLeft = "percent_left"
        case resets
    }
}

struct ServiceUsage: Codable {
    let service: String
    let ok: Bool
    let windows: [LimitWindow]
    let error: String?
    let rawExcerpt: String?

    enum CodingKeys: String, CodingKey {
        case service, ok, windows, error
        case rawExcerpt = "raw_excerpt"
    }

    static func failure(service: String, error: String, raw: String? = nil) -> ServiceUsage {
        ServiceUsage(service: service, ok: false, windows: [], error: error, rawExcerpt: raw)
    }
}

struct ProbePayload: Codable {
    let generatedAt: String
    let results: [ServiceUsage]

    enum CodingKeys: String, CodingKey {
        case generatedAt = "generated_at"
        case results
    }
}

enum Terminal {
    static func clean(_ data: Data) -> String {
        let scalars = Array(String(decoding: data, as: UTF8.self).unicodeScalars)
        var result = String.UnicodeScalarView()
        var index = 0
        while index < scalars.count {
            let scalar = scalars[index]
            if scalar.value == 0x1B {
                index += 1
                guard index < scalars.count else { break }
                let kind = scalars[index].value
                index += 1
                if kind == 0x5B { // CSI
                    while index < scalars.count {
                        let value = scalars[index].value
                        index += 1
                        if (0x40...0x7E).contains(value) { break }
                    }
                } else if kind == 0x5D { // OSC
                    while index < scalars.count {
                        if scalars[index].value == 0x07 {
                            index += 1
                            break
                        }
                        if scalars[index].value == 0x1B,
                           index + 1 < scalars.count,
                           scalars[index + 1].value == 0x5C {
                            index += 2
                            break
                        }
                        index += 1
                    }
                } else if [0x50, 0x58, 0x5E, 0x5F].contains(kind) { // DCS, SOS, PM, APC
                    while index + 1 < scalars.count {
                        if scalars[index].value == 0x1B, scalars[index + 1].value == 0x5C {
                            index += 2
                            break
                        }
                        index += 1
                    }
                }
                continue
            }
            if scalar.value >= 0x20 || scalar.value == 0x0A {
                result.append(scalar)
            } else if scalar.value == 0x0D {
                result.append("\n")
            }
            index += 1
        }
        let text = String(result)
        return text.replacingOccurrences(of: "\n{3,}", with: "\n\n", options: .regularExpression)
    }

    static func compact(_ text: String) -> String {
        text.replacingOccurrences(of: "\\s+", with: "", options: .regularExpression).lowercased()
    }

    static func collapsed(_ text: String) -> String {
        text.split(separator: "\n")
            .map { $0.replacingOccurrences(of: "[ \\t]+", with: " ", options: .regularExpression).trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
    }
}

enum UsageFailure {
    static func authenticationMessage(service: String, output: String) -> String? {
        let compact = Terminal.compact(output)
        let indicators = [
            "notloggedin", "loginrequired", "pleaselogin", "signintocontinue",
            "authenticationrequired", "runclaudelogin", "runcodexlogin",
            // Claude Code's "OAuth token revoked · Please run /login" and its variants.
            "run/login",
        ]
        guard indicators.contains(where: { compact.contains($0) }) else { return nil }
        return "\(service) ist nicht angemeldet. Öffne \(service) im Terminal und melde dich an."
    }

    static func unrecognizedDataMessage(service: String, command: String, output: String) -> String {
        authenticationMessage(service: service, output: output)
            ?? "\(service) hat keine erkennbaren Nutzungsdaten geliefert. Prüfe \(command) im Terminal."
    }

    /// Codex answered, but with an error instead of limits.
    static func codexErrorMessage(_ problem: String) -> String {
        let compact = Terminal.compact(problem)
        let rejected = ["401unauthorized", "signinginagain", "signinagain"].contains { compact.contains($0) }
        return authenticationMessage(service: "Codex", output: rejected ? "login required" : problem)
            ?? "Codex konnte die Nutzungsdaten nicht abrufen. Prüfe deine Internetverbindung und /status im Terminal."
    }

    static func unresponsiveMessage(service: String, command: String, output: String, ended: Bool) -> String {
        authenticationMessage(service: service, output: output)
            ?? (ended
                ? "\(service) wurde beendet, bevor Nutzungsdaten geladen werden konnten. Prüfe \(command) im Terminal."
                : "\(service) hat nicht rechtzeitig reagiert. Prüfe \(command) im Terminal.")
    }
}

struct DialogHandler {
    let prompt: String
    let response: [[UInt8]]
}

#if false
enum PtyRunner {
    static func run(
        command: [String],
        slashCommand: String,
        readyPrompt: String,
        dialogs: [DialogHandler],
        timeout: TimeInterval = 28
    ) throws -> String {
        let workingDirectory = try probeDirectory()
        var master: Int32 = 0
        var slave: Int32 = 0
        var size = winsize(ws_row: 42, ws_col: 120, ws_xpixel: 0, ws_ypixel: 0)
        guard openpty(&master, &slave, nil, nil, &size) == 0 else {
            throw ProbeError.message("Pseudo-Terminal konnte nicht erstellt werden.")
        }
        let pid = systemFork()
        guard pid >= 0 else { throw ProbeError.message("Pseudo-Terminal konnte nicht erstellt werden.") }

        if pid == 0 {
            close(master)
            _ = setsid()
            _ = ioctl(slave, TIOCSCTTY, 0)
            _ = dup2(slave, STDIN_FILENO)
            _ = dup2(slave, STDOUT_FILENO)
            _ = dup2(slave, STDERR_FILENO)
            if slave > STDERR_FILENO { close(slave) }
            setenv("TERM", "xterm-256color", 1)
            setenv("COLORTERM", "truecolor", 1)
            setenv("NO_COLOR", "", 1)
            _ = chdir(workingDirectory.path)

            var argv = command.map { strdup($0) }
            argv.append(nil)
            argv.withUnsafeMutableBufferPointer { buffer in
                execvp(buffer[0]!, buffer.baseAddress)
            }
            _exit(127)
        }

        close(slave)

        let flags = fcntl(master, F_GETFL)
        _ = fcntl(master, F_SETFL, flags | O_NONBLOCK)
        defer {
            send("\u{001B}/exit\r", to: master)
            terminateProcessGroup(pid)
            var status: Int32 = 0
            let deadline = Date.now.addingTimeInterval(1)
            while Date.now < deadline && waitpid(pid, &status, WNOHANG) == 0 {
                usleep(50_000)
            }
            if waitpid(pid, &status, WNOHANG) == 0 {
                _ = kill(-pid, SIGKILL)
                _ = kill(pid, SIGKILL)
                _ = waitpid(pid, &status, 0)
            }
            close(master)
        }

        var plainOutput = ""
        var sentCommand = false
        var readyAt: Date?
        var activeDialog: (prompt: String, seenAt: Date)?
        var handledDialogs = Set<String>()
        let startedAt = Date.now
        var lastDataAt = startedAt

        while Date.now.timeIntervalSince(startedAt) < timeout {
            var buffer = [UInt8](repeating: 0, count: 65_536)
            let count = buffer.withUnsafeMutableBufferPointer { pointer in
                Darwin.read(master, pointer.baseAddress, pointer.count)
            }
            if count > 0 {
                let chunk = Data(buffer.prefix(Int(count)))
                plainOutput.append(Terminal.clean(chunk))
                if plainOutput.utf8.count > 256_000 {
                    plainOutput = String(plainOutput.suffix(128_000))
                }
                lastDataAt = .now
            }

            let plain = plainOutput
            let compact = Terminal.compact(plain)
            if let dialog = dialogs.first(where: {
                !handledDialogs.contains($0.prompt) && compact.contains(Terminal.compact($0.prompt))
            }) {
                if activeDialog?.prompt != dialog.prompt {
                    activeDialog = (dialog.prompt, .now)
                } else if let seenAt = activeDialog?.seenAt, Date.now.timeIntervalSince(seenAt) >= 0.8 {
                    for response in dialog.response {
                        send(response, to: master)
                        usleep(800_000)
                    }
                    handledDialogs.insert(dialog.prompt)
                    activeDialog = nil
                    readyAt = nil
                }
            } else if !sentCommand && plain.contains(readyPrompt) {
                if readyAt == nil {
                    readyAt = .now
                } else if let readyAt, Date.now.timeIntervalSince(readyAt) >= 2 {
                    send(slashCommand, to: master)
                    usleep(800_000)
                    send("\r", to: master)
                    sentCommand = true
                }
            }

            if sentCommand && Date.now.timeIntervalSince(lastDataAt) > 8 {
                break
            }
            var status: Int32 = 0
            if waitpid(pid, &status, WNOHANG) == pid {
                break
            }
            usleep(100_000)
        }
        return plainOutput
    }

    private static func probeDirectory() throws -> URL {
        let base = try FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        let directory = base.appendingPathComponent("LimitChecker/ProbeContext", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private static func send(_ text: String, to fd: Int32) {
        send(Array(text.utf8), to: fd)
    }

    private static func send(_ bytes: [UInt8], to fd: Int32) {
        bytes.withUnsafeBytes { pointer in
            _ = Darwin.write(fd, pointer.baseAddress, pointer.count)
        }
    }

    private static func terminateProcessGroup(_ pid: pid_t) {
        if kill(-pid, SIGTERM) != 0 {
            _ = kill(pid, SIGTERM)
        }
    }
}

#endif

enum ProbeError: Error {
    case message(String)
}

private final class OutputCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var chunks: [Data] = []

    func append(_ data: Data) {
        lock.lock()
        chunks.append(data)
        lock.unlock()
    }

    func take() -> [Data] {
        lock.lock()
        defer { lock.unlock() }
        let captured = chunks
        chunks.removeAll(keepingCapacity: true)
        return captured
    }
}

private final class ProbeResults: @unchecked Sendable {
    private let lock = NSLock()
    private var claudeResult: ServiceUsage?
    private var codexResult: ServiceUsage?

    func setClaude(_ result: ServiceUsage) {
        lock.lock()
        claudeResult = result
        lock.unlock()
    }

    func setCodex(_ result: ServiceUsage) {
        lock.lock()
        codexResult = result
        lock.unlock()
    }

    func values() -> [ServiceUsage] {
        lock.lock()
        defer { lock.unlock() }
        return [claudeResult!, codexResult!]
    }
}

/// The `script` wrappers this probe is running. On a termination signal they are ended
/// here: the `defer` in `ScriptRunner.run` never runs when the process is killed, and the
/// wrappers would otherwise be reparented to launchd and keep their CLI alive indefinitely.
private final class ChildRegistry: @unchecked Sendable {
    static let shared = ChildRegistry()

    private let lock = NSLock()
    private var running: Set<pid_t> = []
    private var closed = false

    /// Returns false once shutdown has begun; the caller must then end the process itself.
    func register(_ pid: pid_t) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !closed else { return false }
        running.insert(pid)
        return true
    }

    func unregister(_ pid: pid_t) {
        lock.lock()
        running.remove(pid)
        lock.unlock()
    }

    /// Ending `script` is enough: its CLI gets SIGHUP when the pseudo-terminal closes.
    func terminateAll() {
        lock.lock()
        closed = true
        let pids = running
        lock.unlock()

        for pid in pids { kill(pid, SIGTERM) }
        let deadline = ProcessInfo.processInfo.systemUptime + 1
        while ProcessInfo.processInfo.systemUptime < deadline, pids.contains(where: { kill($0, 0) == 0 }) {
            usleep(50_000)
        }
        for pid in pids where kill(pid, 0) == 0 { kill(pid, SIGKILL) }
    }
}

/// Ends `script` wrappers left behind by an earlier probe that died before cleaning up —
/// SIGKILL cannot be intercepted, and versions before 1.0.8 did not handle SIGTERM at all.
/// Matches only what this tool creates: `/usr/bin/script`, reparented to launchd, running
/// in the probe's private working directory. The executable check matters: Codex's
/// background daemon is also a launchd child and can inherit that directory.
enum OrphanReaper {
    static func reap(in directory: URL) {
        let target = directory.resolvingSymlinksInPath().path
        let orphans = orphanedWrappers(in: target)
        guard !orphans.isEmpty else { return }
        for pid in orphans { kill(pid, SIGTERM) }
        usleep(1_000_000)
        for pid in orphanedWrappers(in: target) { kill(pid, SIGKILL) }
    }

    private static func orphanedWrappers(in directory: String) -> [pid_t] {
        let estimate = proc_listallpids(nil, 0)
        guard estimate > 0 else { return [] }
        var pids = [pid_t](repeating: 0, count: Int(estimate) + 64)
        let count = pids.withUnsafeMutableBytes { buffer in
            proc_listallpids(buffer.baseAddress, Int32(buffer.count))
        }
        guard count > 0 else { return [] }
        return pids.prefix(Int(count)).filter { $0 > 0 && isOrphanedWrapper($0, in: directory) }
    }

    private static func isOrphanedWrapper(_ pid: pid_t, in directory: String) -> Bool {
        var info = proc_bsdinfo()
        let infoSize = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, infoSize) == infoSize, info.pbi_ppid == 1 else {
            return false
        }

        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        guard proc_pidpath(pid, &path, UInt32(path.count)) > 0,
              String(cString: path) == "/usr/bin/script"
        else { return false }

        var vnode = proc_vnodepathinfo()
        let vnodeSize = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &vnode, vnodeSize) == vnodeSize else { return false }
        let workingDirectory = withUnsafeBytes(of: vnode.pvi_cdir.vip_path) { raw in
            String(cString: raw.bindMemory(to: CChar.self).baseAddress!)
        }
        return workingDirectory == directory
    }
}

enum ScriptRunner {
    static func run(
        service: String,
        command: [String],
        slashCommand: String,
        readyPrompt: String,
        dialogs: [DialogHandler],
        timeout: TimeInterval = 28,
        silenceTimeout: TimeInterval = 8
    ) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/script")
        let commandLine = "stty rows 42 cols 120; exec " + command.map(shellQuote).joined(separator: " ")
        process.arguments = ["-q", "/dev/null", "/bin/sh", "-lc", commandLine]
        process.currentDirectoryURL = try probeDirectory()
        process.environment = ProcessInfo.processInfo.environment.merging([
            "TERM": "xterm-256color",
            "COLORTERM": "truecolor",
            "NO_COLOR": "",
        ], uniquingKeysWith: { _, new in new })

        let input = Pipe()
        let output = Pipe()
        let collector = OutputCollector()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = output
        output.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if !data.isEmpty { collector.append(data) }
        }

        try process.run()
        guard ChildRegistry.shared.register(process.processIdentifier) else {
            process.terminate()
            throw ProbeError.message("\(service): Abfrage wurde abgebrochen.")
        }
        defer {
            output.fileHandleForReading.readabilityHandler = nil
            input.fileHandleForWriting.closeFile()
            if process.isRunning {
                process.terminate()
                let deadline = Date.now.addingTimeInterval(1)
                while process.isRunning && Date.now < deadline { usleep(50_000) }
                if process.isRunning { _ = kill(process.processIdentifier, SIGKILL) }
            }
            ChildRegistry.shared.unregister(process.processIdentifier)
        }

        var plainOutput = ""
        var sentCommand = false
        var readyAt: Date?
        var activeDialog: (prompt: String, seenAt: Date)?
        var handledDialogs = Set<String>()
        let startedAt = Date.now
        var lastDataAt = startedAt

        func send(_ string: String) {
            input.fileHandleForWriting.write(Data(string.utf8))
        }

        while Date.now.timeIntervalSince(startedAt) < timeout {
            let chunks = collector.take()
            if !chunks.isEmpty {
                for chunk in chunks { plainOutput.append(Terminal.clean(chunk)) }
                if plainOutput.utf8.count > 256_000 {
                    plainOutput = String(plainOutput.suffix(128_000))
                }
                lastDataAt = .now
            }

            let compact = Terminal.compact(plainOutput)
            if let dialog = dialogs.first(where: {
                !handledDialogs.contains($0.prompt) && compact.contains(Terminal.compact($0.prompt))
            }) {
                if activeDialog?.prompt != dialog.prompt {
                    activeDialog = (dialog.prompt, .now)
                } else if let seenAt = activeDialog?.seenAt, Date.now.timeIntervalSince(seenAt) >= 0.8 {
                    for response in dialog.response {
                        input.fileHandleForWriting.write(Data(response))
                        usleep(800_000)
                    }
                    handledDialogs.insert(dialog.prompt)
                    activeDialog = nil
                    readyAt = nil
                }
            } else if !sentCommand && compact.contains(Terminal.compact(readyPrompt)) {
                if readyAt == nil {
                    readyAt = .now
                } else if let readyAt, Date.now.timeIntervalSince(readyAt) >= 2 {
                    send(slashCommand)
                    usleep(800_000)
                    send("\r")
                    sentCommand = true
                }
            }

            if sentCommand && Date.now.timeIntervalSince(lastDataAt) > silenceTimeout { break }
            if !process.isRunning { break }
            usleep(100_000)
        }
        for chunk in collector.take() { plainOutput.append(Terminal.clean(chunk)) }
        if !sentCommand {
            throw ProbeError.message(
                UsageFailure.unresponsiveMessage(
                    service: service,
                    command: slashCommand,
                    output: plainOutput,
                    ended: !process.isRunning
                )
            )
        }
        return plainOutput
    }

    static func probeDirectory() throws -> URL {
        let base = try FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        let directory = base.appendingPathComponent("LimitChecker/ProbeContext", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\\"'\\\"'") + "'"
    }
}

/// Asks Codex for its limits as data. `codex app-server` is the interface Codex's own
/// editor extensions use: JSON messages, one per line, over stdin and stdout. Reading the
/// limits off the terminal screen failed whenever Codex repainted only part of it.
enum CodexAppServer {
    static let rateLimitsRequest = 2
    private static let initializeRequest = 1

    /// The line that answers `account/rateLimits/read`.
    static func readRateLimits(executable: String, timeout: TimeInterval = 28) throws -> String {
        let process = Process()
        // The login shell supplies the PATH: Codex installed with npm needs `node`. The user's
        // profile runs in that shell, so it gets /dev/null; only Codex gets the real pipes.
        // Otherwise the profile could swallow a request or print into the first answer.
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [
            "-c",
            #"exec 3<&0 4>&1 </dev/null >/dev/null; exec /bin/sh -lc 'exec "$0" app-server <&3 >&4 3<&- 4>&-' "$0""#,
            executable,
        ]
        process.currentDirectoryURL = try ScriptRunner.probeDirectory()
        let input = Pipe()
        let output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        // Writing to a Codex that has already quit must fail, not kill this helper.
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)

        try process.run()
        guard ChildRegistry.shared.register(process.processIdentifier) else {
            process.terminate()
            throw ProbeError.message("Codex: Abfrage wurde abgebrochen.")
        }
        defer {
            // The app-server quits by itself once its input closes.
            try? input.fileHandleForWriting.close()
            if !waitForExit(process) {
                process.terminate()
                if !waitForExit(process) { _ = kill(process.processIdentifier, SIGKILL) }
            }
            ChildRegistry.shared.unregister(process.processIdentifier)
        }

        func send(_ message: [String: Any]) {
            guard var data = try? JSONSerialization.data(withJSONObject: message) else { return }
            data.append(0x0A)
            try? input.fileHandleForWriting.write(contentsOf: data)
        }

        send([
            "id": initializeRequest,
            "method": "initialize",
            "params": ["clientInfo": ["name": "limitchecker", "version": "1"]],
        ])

        let descriptor = output.fileHandleForReading.fileDescriptor
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        var pending = Data()
        var ended = false
        while !ended {
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0 else { break }
            var poller = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
            guard poll(&poller, 1, Int32(remaining * 1_000) + 1) > 0 else { continue }

            var buffer = [UInt8](repeating: 0, count: 65_536)
            let count = Darwin.read(descriptor, &buffer, buffer.count)
            if count > 0 { pending.append(contentsOf: buffer.prefix(count)) }
            ended = count == 0

            while let newline = pending.firstIndex(of: 0x0A) {
                let line = Data(pending[..<newline])
                pending = Data(pending[pending.index(after: newline)...])
                if answer(in: line, to: initializeRequest) != nil {
                    send(["method": "initialized"])
                    send(["id": rateLimitsRequest, "method": "account/rateLimits/read"])
                } else if answer(in: line, to: rateLimitsRequest) != nil {
                    return String(decoding: line, as: UTF8.self)
                }
            }
        }
        throw ProbeError.message(
            UsageFailure.unresponsiveMessage(service: "Codex", command: "/status", output: "", ended: ended)
        )
    }

    /// Nil for anything else on the stream: notifications, the server's own requests, and
    /// whatever a login script prints.
    static func answer(in line: Data, to request: Int) -> [String: Any]? {
        guard let message = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              message["method"] == nil,
              (message["id"] as? NSNumber)?.intValue == request
        else { return nil }
        return message
    }

    private static func waitForExit(_ process: Process) -> Bool {
        let deadline = ProcessInfo.processInfo.systemUptime + 1
        while process.isRunning && ProcessInfo.processInfo.systemUptime < deadline { usleep(20_000) }
        return !process.isRunning
    }
}

enum Executables {
    static func claude() -> String? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return find([
            "\(home)/.local/bin/claude",
            "\(home)/.local/share/claude/claude",
            "/opt/homebrew/bin/claude",
            "/usr/local/bin/claude",
        ], named: "claude")
    }

    static func codex() -> String? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return find([
            "/Applications/ChatGPT.app/Contents/Resources/codex-cli/bin/codex",
            "\(home)/Applications/ChatGPT.app/Contents/Resources/codex-cli/bin/codex",
            "/Applications/ChatGPT.app/Contents/Resources/codex",
            "\(home)/Applications/ChatGPT.app/Contents/Resources/codex",
            "/opt/homebrew/bin/codex",
            "/usr/local/bin/codex",
        ], named: "codex")
    }

    private static func find(_ candidates: [String], named name: String) -> String? {
        for path in candidates where FileManager.default.isExecutableFile(atPath: path) {
            return path
        }
        let pathEntries = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":")
        for entry in pathEntries {
            let candidate = "\(entry)/\(name)"
            if FileManager.default.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }
        return nil
    }
}

enum Parsers {
    static func claude(_ text: String) -> ServiceUsage {
        let clean = Terminal.collapsed(text)
        var windows: [LimitWindow] = []
        if let match = firstMatch(
            #"(?s)Current session\s+.*?(\d{1,3})%\s*used\s+Resets\s+(.+?)(?=\nCurrent week|\nWhat's|\z)"#,
            in: clean
        ), let used = Int(match[1]) {
            let percentUsed = boundedPercentage(used)
            windows.append(LimitWindow(name: "Current session", percentUsed: percentUsed, percentLeft: 100 - percentUsed, resets: match[2]))
        }
        if let match = firstMatch(
            #"(?s)Current week(?: \(all models\))?\s+.*?(\d{1,3})%\s*used\s+Resets\s+(.+?)(?=\n\+|\nWhat's|\z)"#,
            in: clean
        ), let used = Int(match[1]) {
            let percentUsed = boundedPercentage(used)
            windows.append(LimitWindow(name: "Current week", percentUsed: percentUsed, percentLeft: 100 - percentUsed, resets: match[2]))
        }
        return windows.isEmpty
            ? .failure(
                service: "claude",
                error: UsageFailure.unrecognizedDataMessage(service: "Claude Code", command: "/usage", output: clean),
                raw: String(clean.suffix(2_000))
            )
            : ServiceUsage(service: "claude", ok: true, windows: windows, error: nil, rawExcerpt: nil)
    }

    /// Reads the app-server's answer to `account/rateLimits/read`, one JSON message per line.
    static func codex(_ text: String) -> ServiceUsage {
        // Split at line feeds only: JSON strings may contain other Unicode line separators.
        let answer = Data(text.utf8).split(separator: 0x0A).lazy
            .compactMap { CodexAppServer.answer(in: Data($0), to: CodexAppServer.rateLimitsRequest) }
            .first
        // Only the error text is passed on: a full answer also names the account.
        if let problem = (answer?["error"] as? [String: Any])?["message"] as? String {
            return .failure(service: "codex", error: UsageFailure.codexErrorMessage(problem), raw: problem)
        }

        let limits = (answer?["result"] as? [String: Any])?["rateLimits"] as? [String: Any]
        var windows: [LimitWindow] = []
        for (key, usualMinutes) in [("primary", 300), ("secondary", 10_080)] {
            guard let values = limits?[key] as? [String: Any],
                  let window = codexWindow(values, usualMinutes: usualMinutes),
                  // The app tells windows apart by name.
                  !windows.contains(where: { $0.name == window.name })
            else { continue }
            windows.append(window)
        }
        return windows.isEmpty
            ? .failure(
                service: "codex",
                error: UsageFailure.unrecognizedDataMessage(service: "Codex", command: "/status", output: "")
            )
            : ServiceUsage(service: "codex", ok: true, windows: windows, error: nil, rawExcerpt: nil)
    }

    /// The length names the window, because a plan may have only a weekly one and report it
    /// first. It may be off by a few minutes; clearly different lengths are not shown.
    private static func codexWindow(_ window: [String: Any], usualMinutes: Int) -> LimitWindow? {
        guard let used = (window["usedPercent"] as? NSNumber)?.intValue else { return nil }
        let name: String
        switch (window["windowDurationMins"] as? NSNumber)?.intValue ?? usualMinutes {
        case 285...315: name = "5h limit"
        case 9_576...10_584: name = "Weekly limit"
        default: return nil
        }
        let percentUsed = boundedPercentage(used)
        return LimitWindow(
            name: name,
            percentUsed: percentUsed,
            percentLeft: 100 - percentUsed,
            resets: (window["resetsAt"] as? NSNumber).map { resetText(Date(timeIntervalSince1970: $0.doubleValue)) }
        )
    }

    /// "08:15 on 31 Dec (UTC)": the app reads wall-clock text. With date and zone it is one
    /// fixed instant, also on the night the clocks change.
    private static func resetText(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "HH:mm 'on' d MMM '(UTC)'"
        return formatter.string(from: date)
    }

    private static func firstMatch(_ pattern: String, in text: String) -> [String]? {
        guard let expression = try? NSRegularExpression(pattern: pattern),
              let match = expression.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else {
            return nil
        }
        return (0..<match.numberOfRanges).compactMap { index in
            guard let range = Range(match.range(at: index), in: text) else { return nil }
            return String(text[range])
        }
    }

    private static func boundedPercentage(_ value: Int) -> Int {
        min(max(value, 0), 100)
    }
}

func probeClaude() -> ServiceUsage {
    guard let executable = Executables.claude() else {
        return .failure(service: "claude", error: "Claude Code CLI wurde nicht gefunden. Installiere Claude Code und melde dich darin an.")
    }
    do {
        let text = try ScriptRunner.run(
            service: "Claude Code",
            command: [executable],
            slashCommand: "/usage",
            readyPrompt: "Claude Code",
            dialogs: [
                DialogHandler(prompt: "Quick safety check", response: [Array("\u{001B}[B".utf8), Array("\r".utf8)]),
                // Shown at startup when the Chrome extension is installed. Esc is the
                // dialog's explicit "keep browser tools off", independent of where the
                // cursor starts.
                DialogHandler(prompt: "Claude in Chrome extension detected", response: [Array("\u{001B}".utf8)]),
            ],
            silenceTimeout: 8
        )
        return Parsers.claude(text)
    } catch ProbeError.message(let message) {
        return .failure(service: "claude", error: message)
    } catch {
        return .failure(service: "claude", error: "Claude Code konnte nicht gestartet werden: \(error)")
    }
}

func probeCodex() -> ServiceUsage {
    guard let executable = Executables.codex() else {
        return .failure(service: "codex", error: "Codex CLI wurde nicht gefunden. Installiere die ChatGPT-App oder Codex CLI und melde dich darin an.")
    }
    do {
        let text = try CodexAppServer.readRateLimits(executable: executable)
        return Parsers.codex(text)
    } catch ProbeError.message(let message) {
        return .failure(service: "codex", error: message)
    } catch {
        return .failure(service: "codex", error: "Codex konnte nicht gestartet werden: \(error)")
    }
}

func argumentValue(_ name: String) -> String? {
    let arguments = CommandLine.arguments
    guard let index = arguments.firstIndex(of: name), index + 1 < arguments.count else { return nil }
    return arguments[index + 1]
}

func liveResults(for requestedService: String) -> [ServiceUsage] {
    switch requestedService {
    case "claude": return [probeClaude()]
    case "codex": return [probeCodex()]
    default:
        let group = DispatchGroup()
        let queue = DispatchQueue(label: "local.limitchecker.probe", attributes: .concurrent)
        let collected = ProbeResults()
        group.enter()
        queue.async { collected.setClaude(probeClaude()); group.leave() }
        group.enter()
        queue.async { collected.setCodex(probeCodex()); group.leave() }
        group.wait()
        return collected.values()
    }
}

func writePayload(_ results: [ServiceUsage]) {
    let formatter = ISO8601DateFormatter()
    let payload = ProbePayload(generatedAt: formatter.string(from: .now), results: results)
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    let data = try! encoder.encode(payload)
    FileHandle.standardOutput.write(data)
}

if let parseService = argumentValue("--parse-output") {
    let text = String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self)
    switch parseService {
    case "claude": writePayload([Parsers.claude(text)])
    case "codex": writePayload([Parsers.codex(text)])
    default: writePayload([.failure(service: parseService, error: "Unbekannter Testdienst.")])
    }
} else {
    // A no-op handler rather than SIG_IGN: ignored signals stay ignored in child processes,
    // which would make `script` ignore our SIGTERM and the CLI ignore its SIGHUP. Caught
    // signals reset to default on exec. The dispatch sources still see every delivery.
    let terminationSources = [SIGTERM, SIGINT, SIGHUP].map { signalNumber -> DispatchSourceSignal in
        signal(signalNumber) { _ in }
        let source = DispatchSource.makeSignalSource(signal: signalNumber, queue: .global(qos: .userInitiated))
        source.setEventHandler {
            ChildRegistry.shared.terminateAll()
            exit(128 + signalNumber)
        }
        source.resume()
        return source
    }
    if let directory = try? ScriptRunner.probeDirectory() {
        OrphanReaper.reap(in: directory)
    }
    writePayload(liveResults(for: argumentValue("--service") ?? "all"))
    withExtendedLifetime(terminationSources) {}
}
