import Foundation

/// One Markdown section, without fenced source blocks.
internal struct ReadmeSection {
    internal let title: String
    internal let level: Int
    internal var lines: [String]
    internal var diagrams: [[String]] = []
    internal var mapping: ReadmeTopic? = nil
    internal var mappingInvalid = false
}

/// Allowed README destinations; comments select data, never executable instructions.
internal enum ReadmeTopic { case overview, architecture, models, workflows, history, projects, release, ignore }

/// A readable README block, never raw Markdown or source code.
internal struct ReadmeBlock: Identifiable {
    internal enum Kind { case paragraph, bullet, heading, table }
    internal let id = UUID()
    internal let kind: Kind
    internal let text: String
    internal var table: ReadmeTable? = nil

    /// Groups adjacent prose without enclosing standalone headings or already surfaced tables.
    /// - Parameter blocks: Display blocks in their original README order.
    /// - Returns: Nonempty groups, with each heading and table occupying its own group.
    internal static func contentGroups(_ blocks: [ReadmeBlock]) -> [[ReadmeBlock]] {
        var groups: [[ReadmeBlock]] = []
        for block in blocks {
            if (block.kind == .paragraph || block.kind == .bullet),
               let previous = groups.last?.last, previous.kind == .paragraph || previous.kind == .bullet {
                groups[groups.count - 1].append(block)
            } else {
                groups.append([block])
            }
        }
        return groups
    }

    /// Gives every heading a card to open: the prose group or table that follows it.
    /// - Parameter blocks: Display blocks in their original README order.
    /// - Returns: Cards in source order; headings with nothing after them share one last card.
    internal static func contentCards(_ blocks: [ReadmeBlock]) -> [ReadmeCard] {
        var cards: [ReadmeCard] = []
        var headings: [ReadmeBlock] = []
        for group in contentGroups(blocks) {
            if group.first?.kind == .heading { headings += group }
            else {
                cards.append(ReadmeCard(headings: headings, content: group))
                headings = []
            }
        }
        if !headings.isEmpty { cards.append(ReadmeCard(headings: headings, content: [])) }
        return cards
    }
}

/// One card of a README tab: the source headings that open it, then one prose group or one table.
internal struct ReadmeCard {
    internal let headings: [ReadmeBlock]
    internal let content: [ReadmeBlock]
}

/// Source column headings and data rows, kept separate from Markdown delimiters.
internal struct ReadmeTable {
    internal let headers: [String]
    internal let rows: [[String]]
}

/// Stable tab identities keep content ownership separate from presentation order.
internal enum ProjectTab: Int, CaseIterable, Identifiable {
    case overview, architecture, models, workflows, notes, vulnerabilities = 6, history = 5
    internal var id: Int { rawValue }
    internal var label: String {
        switch self {
        case .overview: ControlConstants.overview
        case .architecture: ControlConstants.architecture
        case .models: ControlConstants.models
        case .workflows: ControlConstants.workflow
        case .notes: ControlConstants.notes
        case .vulnerabilities: ControlConstants.vulnerabilities
        case .history: ControlConstants.history
        }
    }
}

/// Stable repository tab identities keep README content and Git activity visibly separate.
internal enum RepositoryTab: Int, CaseIterable, Identifiable {
    case overview, vulnerabilities = 3, history = 1, activity = 2
    internal var id: Int { rawValue }
    internal var label: String {
        switch self {
        case .overview: ControlConstants.overview
        case .vulnerabilities: ControlConstants.vulnerabilities
        case .history: ControlConstants.repositoryHistory
        case .activity: ControlConstants.commitActivity
        }
    }
}

/// One source-labelled node at an explicit depth in a workflow.
internal struct WorkflowNode: Identifiable {
    internal let id: Int
    internal let label: String
    internal let layer: Int
}

/// A directed connection between two source-defined workflow nodes.
internal struct WorkflowEdge: Equatable {
    internal let source: Int
    internal let target: Int
}

/// A labelled graph derived only from arrows written in a README.
internal struct WorkflowRoute: Identifiable {
    internal let id = UUID()
    internal let label: String
    internal let nodes: [WorkflowNode]
    internal let edges: [WorkflowEdge]
    internal var steps: [String] { nodes.map(\.label) }
}

/// A source-labelled release or changelog entry.
internal struct HistoryEntry: Identifiable {
    internal let id = UUID()
    internal let title: String
    /// The description in reading order: one line per source table cell, or a changelog entry's summary bullets.
    internal let lines: [String]
    internal var date: String? = nil
    /// A changelog entry's subsections, in source order; empty for a README table row.
    internal var sections: [HistorySection] = []
    internal var heading: String { title + (date.map { ControlConstants.joined + $0 } ?? ControlConstants.empty) }
}

/// One subsection of a changelog entry, such as Added or Checked, with its lines.
internal struct HistorySection: Identifiable {
    internal let id = UUID()
    internal let name: String
    internal let lines: [String]
}

/// One cell of the history strip: a month or a year, the entries it holds and its releases.
internal struct HistoryPeriod: Identifiable {
    internal let id: String
    /// The text above the cell: a month's abbreviation or a year.
    internal let label: String
    /// The calendar year shown over the first month cell and every January, else nil.
    internal let yearLabel: String?
    internal let isMonth: Bool
    internal let entries: Int
    internal let releases: Int
    internal let latestVersion: String?
}

/// The history strip drawn from a changelog: its cells and the summary beside them.
internal struct HistoryStrip {
    internal let periods: [HistoryPeriod]
    /// The dates the entries span, such as `2021 – 2026` or `Aug – Oct 2026`.
    internal let span: String
    internal let entries: Int
    internal let releases: Int
    /// The lowest and highest release versions, `v0.1 → v6.4`, or nil without a release.
    internal let versionRange: String?
}

/// Explicit register metadata, independent of a project's purpose, code, or runtime health.
internal struct ProjectClassification: Equatable {
    internal var category: String = ControlConstants.uncategorized
    internal var technicalScope: String? = nil
    internal var technologies: [String] = []
}

/// One source-ordered sidebar category; membership never changes a project's path identity.
internal struct ProjectCategory: Identifiable {
    internal let name: String
    internal var projects: [ProjectRecord]
    internal var id: String { name }
}

/// Twelve source-derived commit counts for one valid calendar year.
internal struct CommitActivityYear: Identifiable, Equatable {
    internal let year: Int
    internal let months: [Int]
    internal var projectCounts: [[String: Int]] = []
    internal var id: Int { year }
}

/// One local Git record containing only its timestamp and mapped project identities.
internal struct GitCommitMetadata: Equatable {
    internal let timestamp: String
    internal let projectIDs: Set<String>
}

/// Complete loaded Git activity; totals remain independent from valid monthly buckets.
internal struct CommitActivity: Equatable {
    internal let years: [CommitActivityYear]
    internal let totalCount: Int
    internal let available: Bool
    internal var yearCount: Int { years.count }
    internal static let unavailable = CommitActivity(years: [], totalCount: 0, available: false)
}

/// Read-only, display-ready information for a project in the root README register, or for a top-level
/// folder that carries a README but is not registered yet.
internal struct ProjectRecord: Identifiable {
    internal let id: String
    internal var name: String
    internal let folder: URL
    internal let readme: URL
    internal let introduction: String
    internal let version: String?
    internal let architecture: [ReadmeBlock]
    internal let workflows: [WorkflowRoute]
    internal let history: [HistoryEntry]
    internal var folderAvailable: Bool
    internal var readmeAvailable: Bool
    /// Every entry of the `CHANGELOG.md` beside the README, newest first; empty without one.
    internal var changelog: [HistoryEntry] = []
    internal var strip: HistoryStrip? = nil
    internal var overview: [ReadmeBlock] = []
    internal var models: [ReadmeBlock] = []
    internal var applications: [URL] = []
    internal var sourceWarning: String? = nil
    internal var isStale = false
    internal var classification = ProjectClassification()
    internal var alertRepository: GitHubRepository? = nil
    /// False for a folder found beside the registered projects; it has no register metadata to show.
    internal var isRegistered = true
    /// True when the README declares dated history, so a missing release number is expected, not absent.
    internal var usesDatedHistory = false

    /// True while the folder still resolves to the canonical identity captured with the snapshot, so a
    /// retargeted alias never lends another folder's icon or apps to this project.
    internal var hasCurrentIdentity: Bool {
        folder.resolvingSymlinksInPath().standardizedFileURL.path == id
    }
}

/// A complete repository snapshot; refresh failures never replace it with partial data.
internal struct RepositorySnapshot {
    internal let root: URL
    internal let projects: [ProjectRecord]
    internal let history: [HistoryEntry]
    internal let readAt: Date
    internal let fingerprint: [String]
    internal var overview: [ReadmeBlock] = []
    internal var commitActivity: CommitActivity = .unavailable
    /// Every entry of the root `CHANGELOG.md`, newest first; empty without one.
    internal var changelog: [HistoryEntry] = []
    internal var strip: HistoryStrip? = nil
    internal var gitHubRepository: GitHubRepository? = nil

    /// Resolves the GitHub identity and manifest scope used by the card and alert list.
    /// - Parameter project: The selected project, or nil for the repository screen.
    /// - Returns: A single source, or nil when the selection has no GitHub repository.
    internal func alertSource(for project: ProjectRecord?) -> DependabotSource? {
        DependabotSource.resolve(listed: project?.alertRepository, folder: project?.folder.lastPathComponent) {
            gitHubRepository
        }
    }

    internal var categories: [ProjectCategory] {
        var groups: [ProjectCategory] = []
        for project in projects {
            let name = project.classification.category
            if let index = groups.firstIndex(where: { $0.name == name }) {
                groups[index].projects.append(project)
            } else {
                groups.append(ProjectCategory(name: name, projects: [project]))
            }
        }
        return groups
    }
}

/// A plain-text note; legacy title and context remain readable without status tracking.
internal struct WorkNote: Codable, Identifiable, Equatable {
    internal let id: UUID
    internal var text: String
    internal var isValid: Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && text.count <= ControlConstants.maxNoteLength
    }
    private enum CodingKeys: String, CodingKey { case id, text, title, detail }

    /// Creates a plain note while allowing edits to retain the saved identity.
    /// - Parameters:
    ///   - id: Existing identity, or a new one for an unsaved note.
    ///   - text: Complete note content.
    /// - Returns: A plain-text work note with the supplied identity.
    internal init(id: UUID = UUID(), text: String) { self.id = id; self.text = text }

    /// Reads current notes or joins legacy title/context without modifying the saved file.
    /// - Parameter decoder: Local workspace decoder.
    /// - Returns: A current-format note containing all retained legacy text when applicable.
    /// - Throws: A decoding error for malformed or incomplete note data.
    internal init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(UUID.self, forKey: .id)
        if values.contains(.text) {
            text = try values.decode(String.self, forKey: .text)
        } else {
            let title = try values.decode(String.self, forKey: .title)
            let detail = try values.decode(String.self, forKey: .detail)
            text = [title, detail].filter { !$0.isEmpty }.joined(separator: ControlConstants.newline + ControlConstants.newline)
        }
    }

    /// Stores only the stable identity and complete plain-text content on the next authorized save.
    /// - Parameter encoder: Atomic workspace-save encoder.
    /// - Returns: Nothing; supplies the note's fields to the encoder.
    /// - Throws: An encoding error when the encoder cannot represent the note.
    internal func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(id, forKey: .id)
        try values.encode(text, forKey: .text)
    }
}

/// Local records and settings keyed by canonical project path.
internal struct WorkspaceState: Codable {
    internal var notes: [String: [WorkNote]] = [:]
    internal var applications: [String: String] = [:]
    internal var vulnerabilities: [String: [VulnerabilityRecord]] = [:]
    private enum CodingKeys: String, CodingKey { case notes, applications, vulnerabilities }

    /// Creates the workspace used before the first save.
    /// - Returns: An empty workspace with no local records or choices.
    internal init() {}

    /// Restores local records, including workspaces from before findings were introduced.
    /// - Parameter decoder: Local workspace decoder.
    /// - Returns: The stored workspace; throws if a present field cannot be decoded.
    internal init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        notes = try values.decode([String: [WorkNote]].self, forKey: .notes)
        applications = try values.decode([String: String].self, forKey: .applications)
        if values.contains(.vulnerabilities) {
            vulnerabilities = try values.decode([String: [VulnerabilityRecord]].self, forKey: .vulnerabilities)
        }
    }
}

/// User-facing failures that do not expose source contents.
internal struct ControlFailure: LocalizedError {
    internal let message: String
    internal let recovery: String?
    internal let command: String?
    internal var errorDescription: String? { message }

    /// Describes a failure without exposing the underlying input or process output.
    /// - Parameters:
    ///   - message: The user-facing failure title.
    ///   - recovery: An optional next step.
    ///   - command: An optional command the user may copy.
    /// - Returns: The user-safe failure.
    internal init(message: String, recovery: String? = nil, command: String? = nil) {
        self.message = message
        self.recovery = recovery
        self.command = command
    }
}
