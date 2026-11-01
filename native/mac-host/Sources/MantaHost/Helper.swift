import Foundation

/// Runs the existing manta-sensors helper and keeps its newest NDJSON line.
///
/// Deliberately the same binary the Electron build shipped: it is already
/// validated on hardware (SMC key discovery, IOReport power and DVFS clocks,
/// fan, battery, display FPS) and none of that work needs redoing. Folding its
/// source into this executable later would remove the subprocess entirely —
/// and with it the EACCES / EBADARCH spawn failures that bit the Electron
/// build — but that is a refactor, not a port.
final class Helper {
    private let path: String?
    private var proc: Process?
    private var pipe: Pipe?
    private var buffer = Data()
    private let lock = NSLock()
    private var _latest: [String: Any] = [:]
    private var stamp = Date.distantPast
    private var scheduled = false
    /// Set by stop(), at quit: no launch or restart after it.
    private var stopped = false

    /// Values go stale rather than freezing on screen if the helper dies.
    private let staleAfter: TimeInterval = 5

    init(path: String?) { self.path = path }

    var latest: [String: Any] {
        lock.lock(); defer { lock.unlock() }
        return Date().timeIntervalSince(stamp) > staleAfter ? [:] : _latest
    }
    var fresh: Bool {
        lock.lock(); defer { lock.unlock() }
        return Date().timeIntervalSince(stamp) <= staleAfter
    }

    func start() {
        guard let path, FileManager.default.fileExists(atPath: path) else {
            writeStderr("manta-sensors not found — temps/power will show —\n")
            return
        }
        // Packagers do not reliably preserve the exec bit through zip/DMG round
        // trips; without this the launch below fails EACCES.
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)

        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        pipe.fileHandleForReading.readabilityHandler = { [weak self] fh in
            let d = fh.availableData
            if !d.isEmpty { self?.consume(d) }
        }
        p.terminationHandler = { [weak self] _ in self?.restart(after: 5) }
        // Launched under the lock that stop() takes, so a quit that lands
        // while a restart is under way either finds this process in `proc`
        // or stops it from being launched at all.
        lock.lock()
        if stopped {
            lock.unlock()
            pipe.fileHandleForReading.readabilityHandler = nil
            return
        }
        self.pipe = pipe
        do {
            // launch() throws synchronously for a wrong-architecture binary
            // (EBADARCH) — the termination handler never runs, so this must be
            // caught or the host dies at startup with sensors permanently dead.
            try p.run()
            proc = p
            lock.unlock()
        } catch {
            lock.unlock()
            writeStderr("manta-sensors launch failed: \(error)\n")
            restart(after: 60)
        }
    }

    private func restart(after: TimeInterval) {
        lock.lock()
        // a failed launch can signal twice; after stop() nothing restarts
        guard !scheduled, !stopped else { lock.unlock(); return }
        scheduled = true
        let old = pipe
        pipe = nil
        proc = nil
        lock.unlock()
        // The old pipe keeps its readability handler — and through it a strong
        // reference to the dispatch source — alive for the life of the process.
        // Every restart leaked one; over a day of a crash-looping helper that is
        // thousands of file descriptors.
        old?.fileHandleForReading.readabilityHandler = nil
        buffer.removeAll()               // a half-line from the dead process
        DispatchQueue.global().asyncAfter(deadline: .now() + after) { [weak self] in
            guard let self else { return }
            self.lock.lock(); self.scheduled = false; self.lock.unlock()
            self.start()
        }
    }

    private func consume(_ d: Data) {
        buffer.append(d)
        while let nl = buffer.firstIndex(of: 0x0A) {
            let line = buffer[buffer.startIndex..<nl]
            buffer = buffer[buffer.index(after: nl)...]
            if let obj = (try? JSONSerialization.jsonObject(with: Data(line))) as? [String: Any] {
                lock.lock(); _latest = obj; stamp = Date(); lock.unlock()
            }
        }
        if buffer.count > 1 << 16 { buffer.removeAll() }   // runaway guard
    }

    /// Ends the helper for good, at quit. SIGTERM, then SIGKILL if it is still
    /// there half a second later: a helper stuck in an IOKit call never
    /// writes the line that would end it with SIGPIPE once the host's end of
    /// the pipe is gone, and used to run on as an orphan. Blocks the caller
    /// for at most that half second; a healthy helper is gone in
    /// milliseconds.
    func stop() {
        lock.lock()
        stopped = true
        let p = proc, out = pipe
        lock.unlock()
        out?.fileHandleForReading.readabilityHandler = nil
        guard let p, p.isRunning else { return }
        p.terminationHandler = nil           // no restart
        p.terminate()
        let deadline = Date().addingTimeInterval(0.5)
        while p.isRunning && Date() < deadline { usleep(10_000) }
        if p.isRunning {
            kill(p.processIdentifier, SIGKILL)
            hostLog("manta-sensors did not stop on SIGTERM; killed it")
        }
    }
}
