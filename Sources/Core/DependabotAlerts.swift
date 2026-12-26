import Foundation

/// A validated github.com owner and repository pair.
internal struct GitHubRepository: Equatable, Sendable {
    internal let name: String

    /// Accepts a GitHub HTTPS link or the GitHub SSH remote form used by Git.
    /// - Parameter remote: Register link or local Git remote.
    /// - Returns: A validated repository identity, or nil for any other address.
    internal init?(remote: String) {
        let path: String
        if remote.hasPrefix(ControlConstants.gitHubSSH) {
            path = String(remote.dropFirst(ControlConstants.gitHubSSH.count))
        } else {
            guard let url = URLComponents(string: remote), url.scheme == "https",
                  url.host?.lowercased() == ControlConstants.gitHubHost, url.user == nil, url.password == nil,
                  url.port == nil, url.query == nil, url.fragment == nil else { return nil }
            path = url.path.trimmingCharacters(in: CharacterSet(charactersIn: ControlConstants.slash))
        }
        let identifier = path.hasSuffix(".git") ? String(path.dropLast(4)) : path
        guard ReadmeParser.match(identifier, ControlConstants.gitHubRepositoryPattern, group: 0) != nil,
              !identifier.hasSuffix("/.") && !identifier.hasSuffix("/..") else { return nil }
        name = identifier
    }

    internal var url: URL? { URL(string: "https://\(ControlConstants.gitHubHost)/\(name)") }
    internal var alertsURL: URL? { url?.appendingPathComponent("security/dependabot") }
}

/// A repository-wide or project-folder-scoped alert source.
internal struct DependabotSource: Equatable, Sendable {
    internal let repository: GitHubRepository
    internal let folder: String?

    /// Picks exactly one source. A listed repository takes precedence over a shared checkout.
    /// - Parameters:
    ///   - listed: Project's repository from the register.
    ///   - folder: Top-level project folder, or nil for the checkout's own screen.
    ///   - shared: A deferred lookup of the selected checkout's repository.
    /// - Returns: The chosen repository and optional manifest prefix, or nil when neither source exists.
    internal static func resolve(listed: GitHubRepository?, folder: String?,
                                 shared: () -> GitHubRepository?) -> DependabotSource? {
        if let listed { return DependabotSource(repository: listed, folder: nil) }
        return shared().map { DependabotSource(repository: $0, folder: folder) }
    }
}

/// Display fields from the Dependabot repository-alert response.
internal struct DependabotAlert: Decodable, Identifiable, Sendable {
    internal struct Dependency: Decodable, Sendable {
        internal struct Package: Decodable, Sendable {
            internal let ecosystem: String
            internal let name: String
        }
        internal let package: Package
        internal let manifestPath: String?
        internal let relationship: String?
        internal let versionRequirement: String?
    }

    internal struct Advisory: Decodable, Sendable {
        internal let summary: String
        internal let severity: String
    }

    internal struct AffectedVersion: Decodable, Sendable {
        internal struct PatchedVersion: Decodable, Sendable {
            internal let identifier: String
        }
        internal let severity: String
        internal let firstPatchedVersion: PatchedVersion?
    }

    internal let number: Int
    internal let state: String
    internal let dependency: Dependency
    internal let securityAdvisory: Advisory
    internal let securityVulnerability: AffectedVersion?
    internal var id: Int { number }

    internal var severity: VulnerabilitySeverity {
        let word = securityVulnerability?.severity ?? securityAdvisory.severity
        return VulnerabilitySeverity(rawValue: word) ?? .unrated
    }

    internal var severityLabel: String { severity.label }

    internal var installedVersion: String? {
        guard let version = dependency.versionRequirement?.trimmingCharacters(in: .whitespaces), !version.isEmpty else {
            return nil
        }
        return version.hasPrefix("=") ? version.dropFirst().trimmingCharacters(in: .whitespaces) : version
    }
}

/// Reads alerts using the user's existing GitHub CLI sign-in and a fixed, read-only API request.
internal enum DependabotAlerts {
    /// Fetches every page for the one selected repository, then applies project scoping.
    /// - Parameter source: Validated source and optional folder scope.
    /// - Returns: A complete alert list for the scope, or throws a user-safe error when unavailable.
    internal static func load(_ source: DependabotSource) throws -> [DependabotAlert] {
        guard let executable = ControlConstants.gitHubCLIPaths.first(where: FileManager.default.isExecutableFile(atPath:)) else {
            throw ControlFailure(message: ControlConstants.alertsCLIUnavailable, recovery: ControlConstants.alertsCLIRecovery)
        }
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = ["api", "--hostname", ControlConstants.gitHubHost, "--method", "GET",
            "--header", "Accept: application/vnd.github+json", "--header", "X-GitHub-Api-Version: 2022-11-28",
            "--paginate", "--slurp", "repos/\(source.repository.name)/dependabot/alerts?per_page=100"]
        var environment = ProcessInfo.processInfo.environment
        environment["GH_PROMPT_DISABLED"] = "1"
        environment["GH_TELEMETRY"] = "false"
        environment["GH_NO_UPDATE_NOTIFIER"] = "1"
        environment["GH_NO_EXTENSION_UPDATE_NOTIFIER"] = "1"
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { throw failure(status: 1, answer: Data(), timedOut: false) }
        let timeout = DispatchWorkItem { if process.isRunning { process.terminate() } }
        let deadline = DispatchTime.now() + ControlConstants.alertFetchTimeout
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: deadline, execute: timeout)
        defer {
            timeout.cancel()
            if process.isRunning { process.terminate() }
            process.waitUntilExit()
        }
        var data = Data()
        do {
            while let chunk = try pipe.fileHandleForReading.read(upToCount: 64 * 1024), !chunk.isEmpty {
                data.append(chunk)
                if data.count > ControlConstants.alertResponseLimit { throw unreadable }
            }
        } catch { throw unreadable }
        process.waitUntilExit()
        return try response(status: process.terminationStatus, answer: data,
                            timedOut: DispatchTime.now() >= deadline, source: source)
    }

    private static let unreadable = ControlFailure(message: ControlConstants.alertsUnreadable,
                                                    recovery: ControlConstants.alertsUnreadableRecovery)

    /// Adopts a result only when the entire request succeeded within its limits.
    /// - Parameters:
    ///   - status: Process exit code.
    ///   - answer: The captured standard output.
    ///   - timedOut: Whether the process reached its deadline.
    ///   - source: The repository and manifest scope.
    /// - Returns: The complete list, or throws the corresponding user-facing failure.
    internal static func response(status: Int32, answer: Data, timedOut: Bool,
                                  source: DependabotSource) throws -> [DependabotAlert] {
        if timedOut || status != 0 { throw failure(status: status, answer: answer, timedOut: timedOut) }
        guard answer.count <= ControlConstants.alertResponseLimit else { throw unreadable }
        do { return try decode(answer, for: source) } catch { throw unreadable }
    }

    private struct APIError {
        internal let status: String
        internal let message: String?
    }

    /// Classifies CLI and HTTP failures without adopting any successful pages in the answer.
    /// - Parameters:
    ///   - status: Process exit code.
    ///   - answer: Slurped JSON from standard output.
    ///   - timedOut: Whether the process reached its deadline.
    /// - Returns: The first applicable user-facing failure.
    internal static func failure(status: Int32, answer: Data, timedOut: Bool) -> ControlFailure {
        if timedOut {
            return ControlFailure(message: ControlConstants.alertsTimeout,
                recovery: String(format: ControlConstants.alertsTimeoutRecovery, Int(ControlConstants.alertFetchTimeout)))
        }
        let objects = (try? JSONSerialization.jsonObject(with: answer)) as? [Any]
        let details = objects?.reversed().compactMap { object -> APIError? in
            guard let fields = object as? [String: Any], let status = fields["status"] as? String else { return nil }
            return APIError(status: status, message: fields["message"] as? String)
        }.first
        let http = details?.status
        let message = details?.message?.lowercased() ?? ""
        if status == 4 || http == "401" {
            return ControlFailure(message: ControlConstants.alertsSignedOut,
                recovery: ControlConstants.alertsSignedOutRecovery, command: ControlConstants.alertsSignInCommand)
        }
        if (http == "403" || http == "429") && message.contains("rate limit") {
            return ControlFailure(message: ControlConstants.alertsLimit, recovery: ControlConstants.alertsLimitRecovery)
        }
        switch http {
        case "403":
            if message.contains("disabled") {
                return ControlFailure(message: ControlConstants.alertsDisabled, recovery: ControlConstants.alertsDisabledRecovery)
            }
            return ControlFailure(message: ControlConstants.alertsNoAccess, recovery: ControlConstants.alertsNoAccessRecovery)
        case "404":
            return ControlFailure(message: ControlConstants.alertsNotFound, recovery: ControlConstants.alertsNotFoundRecovery)
        case nil:
            return ControlFailure(message: ControlConstants.alertsUnreachable, recovery: ControlConstants.alertsUnreachableRecovery)
        default:
            return ControlFailure(message: ControlConstants.alertsUnavailable, recovery: ControlConstants.alertsUnavailableRecovery)
        }
    }

    /// Adopts only complete GitHub page arrays and keeps alerts belonging to the chosen project.
    /// - Parameters:
    ///   - data: The paginated GitHub CLI JSON response.
    ///   - source: A standalone repository or the exact folder scope of a shared one.
    /// - Returns: Unique alerts in GitHub's order; throws if the response is malformed.
    internal static func decode(_ data: Data, for source: DependabotSource) throws -> [DependabotAlert] {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let pages = try decoder.decode([[DependabotAlert]].self, from: data)
        var seen: Set<Int> = []
        return pages.flatMap { $0 }.filter { alert in
            if let folder = source.folder {
                guard let path = alert.dependency.manifestPath, path.hasPrefix(folder + ControlConstants.slash) else {
                    return false
                }
            }
            return seen.insert(alert.number).inserted
        }
    }
}
