import Foundation

struct GitOutput {
    let stdout: Data
    let stderr: Data
    let status: Int32
    var text: String { String(decoding: stdout, as: UTF8.self) }
}

struct GitProcess {
    let directory: URL
    let environment: [String: String]
    /// Status may refresh the index to persist Git's filesystem monitor and untracked cache.
    var largeRepository = false
    var refreshMonitorIndex = true

    private static let executable = GitExecutable {
        guard let result = try? ProcessExecutor.run(executable: URL(fileURLWithPath: "/usr/bin/xcrun"),
                                                    arguments: ["-f", "git"], directory: URL(fileURLWithPath: "/"),
                                                    environment: baseEnvironment, timeout: 5), result.status == 0 else { return nil }
        let path = String(decoding: result.stdout, as: UTF8.self).trimmingCharacters(in: .newlines)
        guard path.hasPrefix("/"), FileManager.default.isExecutableFile(atPath: path) else { return nil }
        return URL(fileURLWithPath: path)
    }

    private static let baseEnvironment: [String: String] = {
        var env = ProcessInfo.processInfo.environment
        for key in ["GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_COMMON_DIR", "GIT_OBJECT_DIRECTORY", "GIT_ALTERNATE_OBJECT_DIRECTORIES"] {
            env.removeValue(forKey: key)
        }
        return env
    }()

    private let normalEnvironment: [String: String]
    private let monitorEnvironment: [String: String]

    init(directory: URL, environment: [String: String]) {
        self.directory = directory
        self.environment = environment
        var env = Self.baseEnvironment.merging(environment) { _, override in override }
        env["GIT_TERMINAL_PROMPT"] = "0"
        env.removeValue(forKey: "GIT_GLOB_PATHSPECS")
        env.removeValue(forKey: "GIT_NOGLOB_PATHSPECS")
        env["GIT_LITERAL_PATHSPECS"] = "1"
        monitorEnvironment = env
        env["GIT_OPTIONAL_LOCKS"] = "0"
        normalEnvironment = env
    }

    /// `literalPathspecs: false` only for commands that take no paths of ours: `git stash push -u` passes its own
    /// pathspecs to the clean step, which literal mode breaks (untracked files would be stashed but left in place).
    func run(_ arguments: [String], input: Data? = nil, allowFailure: Bool = false, timeout: TimeInterval = 60,
             literalPathspecs: Bool = true, stdoutLimit: Int = 16 * 1_024 * 1_024) throws -> GitOutput {
        let fastStatus = largeRepository && arguments.first == "status"
        var env = fastStatus && refreshMonitorIndex ? monitorEnvironment : normalEnvironment
        if !literalPathspecs { env.removeValue(forKey: "GIT_LITERAL_PATHSPECS") }
        let execution: ProcessExecutionResult
        do {
            execution = try ProcessExecutor.run(
                executable: Self.executable.current(),
                arguments: (fastStatus ? ["-c", "core.fsmonitor=true", "-c", "core.untrackedCache=true", "-c", "color.ui=false"]
                            : ["--no-optional-locks", "-c", "core.fsmonitor=false", "-c", "color.ui=false"]) + arguments,
                directory: directory, environment: env, input: input, timeout: timeout, stdoutLimit: stdoutLimit
            )
        } catch let error as ProcessExecutionError {
            switch error {
            case let .workingDirectoryUnavailable(path, message): throw FolmiError.projectDirectoryUnavailable(path: path, message: message)
            case let .launch(executable, message): throw FolmiError.processLaunch(executable: executable, message: message)
            case .timeout: throw FolmiError.timedOut
            case .outputLimit: throw FolmiError.outputLimit
            case let .io(message): throw FolmiError.processIO(message)
            }
        }
        let result = GitOutput(stdout: execution.stdout, stderr: execution.stderr, status: execution.status)
        if result.status != 0 && !allowFailure {
            let message = String(decoding: result.stderr.isEmpty ? result.stdout : result.stderr, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            throw FolmiError.git(exitCode: result.status, message: message)
        }
        return result
    }
}

/// The first commands can use Apple's shim while xcrun resolves the direct path.
final class GitExecutable: @unchecked Sendable {
    private let lock = NSLock()
    private let resolve: @Sendable () -> URL?
    private var path = URL(fileURLWithPath: "/usr/bin/git")
    private var started = false

    init(resolve: @escaping @Sendable () -> URL?) {
        self.resolve = resolve
    }

    func current() -> URL {
        lock.withLock {
            if !started {
                started = true
                DispatchQueue.global(qos: .utility).async {
                    if let result = self.resolve() {
                        self.lock.withLock { self.path = result }
                    }
                }
            }
            return path
        }
    }
}
