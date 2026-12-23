import Darwin
import Foundation

/// One child process in its own process group, driven by dispatch sources (no polling).
package final class CLIProcess: @unchecked Sendable {
    package enum Reply: Sendable {
        /// The first stdout line the matcher accepted.
        case answer(String, isError: Bool)
        /// The process ended without an accepted line.
        case exited(status: Int32, stdout: String, stderr: String)
        case timedOut
        case cancelled
    }

    package typealias Matcher = @Sendable (Data) -> (String, Bool)?

    private static let outputLimit = 1 << 20
    private static let grace: TimeInterval = 0.3

    private let pid: pid_t
    private let queue = DispatchQueue(label: "voiceinput.cli")
    private let lock = NSLock()
    private let killLock = NSLock()
    private let matcher: Matcher?
    private var sources: [any DispatchSourceProtocol] = []
    private var stdinFD: Int32 = -1
    private var stdoutFD: Int32 = -1
    private var stderrFD: Int32 = -1
    private var writer: (any DispatchSourceWrite)?
    private var stdout = Data()
    private var stderr = Data()
    private var reply: Reply?
    private var continuation: CheckedContinuation<Reply, Never>?
    private var killed = false

    package init(executable: String, arguments: [String], environment: [String: String], directory: String, matcher: Matcher?) throws {
        self.matcher = matcher
        var input: [Int32] = [-1, -1], output: [Int32] = [-1, -1], error: [Int32] = [-1, -1]
        func closeAll() {
            for fd in input + output + error where fd >= 0 { close(fd) }
        }
        guard pipe(&input) == 0, pipe(&output) == 0, pipe(&error) == 0 else {
            closeAll()
            throw POSIXError(.EMFILE)
        }
        // Other spawns in the app must not inherit these ends, or EOF would never arrive.
        for fd in input + output + error { _ = fcntl(fd, F_SETFD, FD_CLOEXEC) }

        var actions: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?
        posix_spawn_file_actions_init(&actions)
        posix_spawnattr_init(&attributes)
        defer {
            posix_spawn_file_actions_destroy(&actions)
            posix_spawnattr_destroy(&attributes)
        }
        posix_spawn_file_actions_adddup2(&actions, input[0], 0)
        posix_spawn_file_actions_adddup2(&actions, output[1], 1)
        posix_spawn_file_actions_adddup2(&actions, error[1], 2)
        posix_spawn_file_actions_addchdir(&actions, directory)

        var none = sigset_t(), all = sigset_t()
        sigemptyset(&none)
        sigfillset(&all)
        posix_spawnattr_setsigmask(&attributes, &none)
        posix_spawnattr_setsigdefault(&attributes, &all)
        posix_spawnattr_setpgroup(&attributes, 0)
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_CLOEXEC_DEFAULT))

        let argv = ([executable] + arguments).map { strdup($0) } + [nil]
        let envp = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { (argv + envp).forEach { free($0) } }

        var child: pid_t = 0
        let code = posix_spawn(&child, executable, &actions, &attributes, argv, envp)
        guard code == 0 else {
            closeAll()
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .ENOENT)
        }
        pid = child
        close(input[0])
        close(output[1])
        close(error[1])
        stdinFD = input[1]
        stdoutFD = output[0]
        stderrFD = error[0]
        _ = fcntl(stdinFD, F_SETNOSIGPIPE, 1)
        for fd in [stdinFD, stdoutFD, stderrFD] { _ = fcntl(fd, F_SETFL, O_NONBLOCK) }

        watch(stdoutFD, isStdout: true)
        watch(stderrFD, isStdout: false)
        let exit = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: queue)
        exit.setEventHandler { [weak self] in self?.didExit() }
        sources.append(exit)
        exit.resume()
    }

    deinit { terminate() }

    private func watch(_ fd: Int32, isStdout: Bool) {
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self, weak source] in
            guard let self else { return }
            if self.locked({ self.drain(fd, isStdout: isStdout) }) { source?.cancel() }
        }
        source.setCancelHandler { close(fd) }
        sources.append(source)
        source.resume()
    }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    /// Reads everything available. Returns true at end of file. Call with `lock` held.
    private func drain(_ fd: Int32, isStdout: Bool) -> Bool {
        guard !killed else { return true }
        var chunk = [UInt8](repeating: 0, count: 16384)
        while true {
            let count = read(fd, &chunk, chunk.count)
            if count == 0 { return true }
            if count < 0 { return errno != EAGAIN && errno != EINTR }
            if isStdout {
                stdout.append(contentsOf: chunk[0..<count])
                matchLines(final: false)
                if stdout.count > Self.outputLimit {
                    stdout.removeAll()
                    finish(.exited(status: -1, stdout: "", stderr: "output too large"))
                    return true
                }
            } else {
                stderr.append(contentsOf: chunk[0..<count])
                if stderr.count > 16384 { stderr = stderr.suffix(8192) }
            }
        }
    }

    /// Call with `lock` held.
    private func matchLines(final: Bool) {
        guard let matcher else { return }
        while let newline = stdout.firstIndex(of: 0x0A) {
            let line = stdout[stdout.startIndex..<newline]
            if let (text, isError) = matcher(Data(line)) { finish(.answer(text, isError: isError)) }
            stdout.removeSubrange(stdout.startIndex...newline)
        }
        if final, let (text, isError) = matcher(stdout) { finish(.answer(text, isError: isError)) }
    }

    private func didExit() {
        locked {
            guard !killed else { return }
            // A grandchild may still hold the pipes, so take what is there instead of waiting for EOF.
            _ = drain(stdoutFD, isStdout: true)
            _ = drain(stderrFD, isStdout: false)
            matchLines(final: true)
            var info = siginfo_t()
            // WNOWAIT: the zombie keeps the group id reserved until terminate() has signalled the group.
            waitid(P_PID, id_t(pid), &info, WEXITED | WNOHANG | WNOWAIT)
            finish(.exited(status: info.si_code == CLD_EXITED ? info.si_status : -1,
                           stdout: String(decoding: stdout, as: UTF8.self),
                           stderr: String(decoding: stderr, as: UTF8.self)))
        }
    }

    /// Call with `lock` held. The first reply wins.
    private func finish(_ value: Reply) {
        guard reply == nil else { return }
        reply = value
        continuation?.resume(returning: value)
        continuation = nil
    }

    /// Writes `data` to stdin without ever blocking the caller.
    package func send(_ data: Data, closeInput: Bool) {
        locked {
            guard !killed, stdinFD >= 0, writer == nil else { return }
            var offset = 0
            if write(data, from: &offset) {
                if closeInput { closeStdin() }
                return
            }
            // The source gets its own descriptor, which only its cancel handler closes.
            let fd = fcntl(stdinFD, F_DUPFD_CLOEXEC, 0)
            guard fd >= 0 else { return }
            let source = DispatchSource.makeWriteSource(fileDescriptor: fd, queue: queue)
            source.setEventHandler { [weak self] in
                guard let self else { return }
                self.locked {
                    guard !self.killed, self.writer != nil, self.write(data, from: &offset) else { return }
                    self.stopWriter()
                    if closeInput { self.closeStdin() }
                }
            }
            source.setCancelHandler { close(fd) }
            writer = source
            source.resume()
        }
    }

    /// Returns true when nothing is left to write (or writing is impossible).
    private func write(_ data: Data, from offset: inout Int) -> Bool {
        data.withUnsafeBytes { buffer in
            while offset < buffer.count {
                let count = Darwin.write(stdinFD, buffer.baseAddress! + offset, buffer.count - offset)
                if count < 0 { return errno != EAGAIN && errno != EINTR }
                offset += count
            }
            return true
        }
    }

    /// Call with `lock` held.
    private func stopWriter() {
        writer?.cancel()
        writer = nil
    }

    /// Call with `lock` held.
    private func closeStdin() {
        stopWriter()
        if stdinFD >= 0 { close(stdinFD) }
        stdinFD = -1
    }

    func waitForReply(until deadline: DispatchTime) async -> Reply {
        let timeout = DispatchWorkItem { [weak self] in self?.locked { self?.finish(.timedOut) } }
        queue.asyncAfter(deadline: deadline, execute: timeout)
        defer { timeout.cancel() }
        return await withCheckedContinuation { continuation in
            locked {
                if let reply { continuation.resume(returning: reply) } else { self.continuation = continuation }
            }
        }
    }

    /// One question to a process that stays alive between answers. Ask one at a time.
    package func ask(_ data: Data, until deadline: DispatchTime) async -> Reply {
        locked {
            // An exit, a timeout or a kill is final; only an answer makes room for the next one.
            if case .answer = reply { reply = nil }
        }
        send(data, closeInput: false)
        return await waitForReply(until: deadline)
    }

    /// Kills the whole group, reaps the child and closes the pipes. Blocks until the child is gone.
    package func terminate() {
        killLock.lock()
        defer { killLock.unlock() }
        let alreadyKilled: Bool = locked {
            if killed { return true }
            killed = true
            finish(.cancelled)
            closeStdin()
            return false
        }
        guard !alreadyKilled else { return }
        // SIGTERM first so a CLI that is refreshing its login can finish writing it.
        kill(-pid, SIGTERM)
        waitForExit(Self.grace)
        kill(-pid, SIGKILL)
        var status: Int32 = 0
        while waitpid(pid, &status, 0) == -1 && errno == EINTR {}
        sources.forEach { $0.cancel() }
        sources.removeAll()
    }

    private func waitForExit(_ seconds: TimeInterval) {
        let kq = kqueue()
        guard kq >= 0 else { return }
        defer { close(kq) }
        var change = kevent(ident: UInt(pid), filter: Int16(EVFILT_PROC), flags: UInt16(EV_ADD), fflags: NOTE_EXIT, data: 0, udata: nil)
        var event = kevent()
        var limit = timespec(tv_sec: 0, tv_nsec: Int(seconds * 1e9))
        // Registration fails with ESRCH when the child has already exited.
        _ = kevent(kq, &change, 1, &event, 1, &limit)
    }
}
