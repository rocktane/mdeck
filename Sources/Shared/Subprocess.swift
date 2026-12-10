import Foundation

/// A short-lived helper process (`/sbin/ping`, `/bin/ps`) with its output captured.
///
/// `Foundation.Process` costs about 3 ms of mdeck's CPU per launch — mostly closing every
/// descriptor up to the file limit and its run-loop machinery — against ~0.3 ms for a bare
/// `posix_spawn` with `POSIX_SPAWN_CLOEXEC_DEFAULT`, which lets the kernel drop every
/// descriptor the child is not given. Blocking: call it from a background queue.
final class Subprocess {
    enum Termination: Equatable {
        case exit(Int32)
        case signal(Int32)
    }

    private let lock = NSLock()
    private var pid: pid_t = 0

    /// Runs `path` with `arguments`; stdout and stderr together in the output, stdin empty.
    /// Nil when the process could not be started, or `shouldStart` said no. `shouldStart` is
    /// asked under the same lock as `terminate()`, so a cancellation cannot fall between the
    /// decision and the spawn.
    func run(_ path: String, _ arguments: [String],
             shouldStart: () -> Bool = { true }) -> (termination: Termination, output: Data)? {
        var pipe: [Int32] = [0, 0]
        guard Darwin.pipe(&pipe) == 0 else { return nil }
        let (readEnd, writeEnd) = (pipe[0], pipe[1])
        defer { close(readEnd) }

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&actions, writeEnd, 1)
        posix_spawn_file_actions_adddup2(&actions, writeEnd, 2)
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        // mdeck ignores SIGINT/TERM/HUP (main.swift turns them into a normal quit), and ignored
        // signals survive exec: give the child default handlers and an empty mask, as Process
        // does, or terminate() would not stop it.
        var all = sigset_t(), none = sigset_t()
        sigfillset(&all)
        sigemptyset(&none)
        posix_spawnattr_setsigdefault(&attributes, &all)
        posix_spawnattr_setsigmask(&attributes, &none)
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK))

        let argv: [UnsafeMutablePointer<CChar>?] = ([path] + arguments).map { strdup($0) } + [nil]
        defer { argv.forEach { free($0) } }
        var child: pid_t = 0
        lock.lock()
        let status = shouldStart() ? posix_spawn(&child, path, &actions, &attributes, argv, environ) : ECANCELED
        if status == 0 { pid = child }
        lock.unlock()
        close(writeEnd)
        guard status == 0 else { return nil }

        // Read before waiting: a full pipe would otherwise block the child forever.
        var output = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = read(readEnd, &buffer, buffer.count)
            if count > 0 { output.append(buffer, count: count); continue }
            if count < 0 && errno == EINTR { continue }
            break
        }
        var waitStatus: Int32 = 0
        while waitpid(child, &waitStatus, 0) < 0 && errno == EINTR {}
        // Reaped: from here the pid may be reused, so `terminate()` must no longer signal it.
        lock.lock()
        pid = 0
        lock.unlock()

        let signal = waitStatus & 0x7f
        return (signal == 0 ? .exit((waitStatus >> 8) & 0xff) : .signal(signal), output)
    }

    /// Sends SIGTERM to the running child, if any. Safe from any thread.
    func terminate() {
        lock.lock()
        if pid > 0 { kill(pid, SIGTERM) }
        lock.unlock()
    }

    var isRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return pid > 0
    }
}
