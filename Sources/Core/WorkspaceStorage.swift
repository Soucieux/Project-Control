import Foundation

/// Atomic local persistence; malformed existing data is never silently reset.
internal struct WorkspaceStorage {
    internal let file: URL

    /// Loads saved records and launch targets, returning an empty state only on first use.
    /// - Returns: The decoded state; throws and preserves the file when it cannot be read or has invalid records.
    internal func load() throws -> WorkspaceState {
        guard FileManager.default.fileExists(atPath: file.path) else { return WorkspaceState() }
        let state = try JSONDecoder().decode(WorkspaceState.self, from: Data(contentsOf: file))
        guard state.notes.values.allSatisfy({ Set($0.map(\.id)).count == $0.count }),
              state.vulnerabilities.values.allSatisfy({ findings in
                  Set(findings.map(\.id)).count == findings.count && findings.allSatisfy(\.isValid)
              }) else {
            throw ControlFailure(message: ControlConstants.stateFailure)
        }
        return state
    }

    /// Saves a full state atomically before the interface adopts a mutation.
    /// - Parameter state: Proposed local state.
    /// - Returns: Nothing; throws when the folder cannot be created or the state cannot be encoded or written.
    internal func save(_ state: WorkspaceState) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(state).write(to: file, options: .atomic)
    }
}
