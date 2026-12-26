import Foundation
import CryptoKit

/// Loads bounded READMEs, Git timestamps and paths, and app identity metadata; never reads source files or executes repository code.
internal enum RepositoryReader {
    /// Reads a bounded regular file as UTF-8, rejecting symlink destinations outside the root.
    /// - Parameters:
    ///   - url: README path.
    ///   - root: Allowed repository boundary.
    /// - Returns: The README text; throws when the path leaves the root, or the file is missing, not a regular
    ///   file, larger than the read limit or not UTF-8.
    private static func read(_ url: URL, within root: URL) throws -> String {
        guard contains(url, in: root) else { throw ControlFailure(message: ControlConstants.unsafeProject) }
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard values.isRegularFile == true, (values.fileSize ?? Int.max) <= ControlConstants.maxReadmeBytes else {
            throw ControlFailure(message: ControlConstants.readFailure)
        }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: ControlConstants.maxReadmeBytes + 1) ?? Data()
        guard data.count <= ControlConstants.maxReadmeBytes, let text = String(data: data, encoding: .utf8) else {
            throw ControlFailure(message: ControlConstants.readFailure)
        }
        return text
    }

    /// Checks canonical containment including symlink resolution.
    /// - Parameters:
    ///   - url: Candidate path.
    ///   - root: Repository root.
    /// - Returns: Whether the candidate is a descendant of the root.
    internal static func contains(_ url: URL, in root: URL) -> Bool {
        url.resolvingSymlinksInPath().standardizedFileURL.path.hasPrefix(
            root.resolvingSymlinksInPath().standardizedFileURL.path + ControlConstants.slash)
    }

    /// Builds a repository snapshot from its Projects table, then adds every other top-level folder that
    /// carries a README, so a project appears before it is registered.
    /// - Parameter root: User-selected local repository folder.
    /// - Returns: The complete snapshot; throws when the root README cannot be read, its section markers are
    ///   invalid, its register table is missing or has a row without a folder link, or a project link leaves the
    ///   repository.
    internal static func load(_ root: URL) throws -> RepositorySnapshot {
        let canonical = root.resolvingSymlinksInPath().standardizedFileURL
        let rootReadme = canonical.appendingPathComponent(ControlConstants.readme)
        let folders = discoveredFolders(canonical)
        let rootChangelog = canonical.appendingPathComponent(ControlConstants.changelog)
        let gitHubRepository = GitActivityReader.gitHubRepository(canonical)
        var identities = [documentIdentity(rootReadme, within: canonical), documentIdentity(rootChangelog, within: canonical),
            GitActivityReader.fingerprint(canonical), gitHubRepository?.name ?? ControlConstants.empty,
            folderListIdentity(folders)]
        let document = try read(rootReadme, within: canonical)
        let sections = try ReadmeParser.validatedSections(document)
        let explicitlyMapped = sections.contains { $0.mapping != nil }
        let register = ReadmeParser.topicSections(sections, topic: .projects).filter {
            $0.mapping == .projects || (!explicitlyMapped && $0.title.lowercased() == ControlConstants.projectsHeading)
        }.flatMap { section in
            section.lines.split { !$0.trimmingCharacters(in: .whitespaces).hasPrefix(ControlConstants.pipe) }
                .map(Array.init)
        }
        guard !register.isEmpty, register.allSatisfy({ ReadmeParser.tableHeaders($0).count >= 2 }) else {
            throw ControlFailure(message: ControlConstants.invalidRepository)
        }
        var seen: Set<String> = []
        let registered = try register.flatMap { lines -> [ProjectRecord] in
            let headers = ReadmeParser.tableHeaders(lines).map { ReadmeParser.plain($0).lowercased() }
            return try ReadmeParser.table(lines).compactMap { row -> ProjectRecord? in
                guard row.count >= 2,
                      let name = ReadmeParser.match(row[0], ControlConstants.linkPattern, group: 1),
                      let link = ReadmeParser.match(row[0], ControlConstants.linkPattern, group: 2),
                      let decoded = link.removingPercentEncoding else { throw ControlFailure(message: ControlConstants.invalidRepository) }
                // A row naming another repository documents work kept outside this one: there is no
                // folder here to read, so it is skipped rather than treated as an unsafe project.
                guard ReadmeParser.match(link, ControlConstants.absoluteLinkPattern) == nil else { return nil }
                let folder = canonical.appendingPathComponent(decoded).standardizedFileURL
                guard contains(folder, in: canonical), folder.deletingLastPathComponent() == canonical else {
                    throw ControlFailure(message: ControlConstants.unsafeProject)
                }
                let identifier = folder.resolvingSymlinksInPath().standardizedFileURL.path
                guard seen.insert(identifier).inserted else { return nil }
                identities += projectFingerprint(folder, within: canonical)
                let scope = row[1]
                var record = project(name: name, folder: folder, scope: ReadmeParser.plain(scope), root: canonical)
                if let source = ReadmeParser.labelledSource(scope, label: ControlConstants.repositoryLabel),
                   let link = ReadmeParser.match(source, ControlConstants.linkPattern, group: 2) {
                    record.alertRepository = GitHubRepository(remote: link)
                }
                record.classification = ProjectClassification(
                    category: registerValue(ControlConstants.categoryColumn, headers: headers, row: row, scope: scope)
                        ?? ControlConstants.uncategorized,
                    technicalScope: registerValue(ControlConstants.platformLabel, headers: headers, row: row, scope: scope)
                        ?? registerValue(ControlConstants.technicalScopeColumn, headers: headers, row: row, scope: scope),
                    technologies: technologyTags(registerValue(
                        ControlConstants.technologiesColumn, headers: headers, row: row, scope: scope)))
                return record
            }
        }
        // A folder the register already names keeps its register row; any other one is listed after the
        // registered projects, under the folder's own name and with no register metadata.
        let unregistered = folders.filter { seen.insert($0.path).inserted }.map { folder -> ProjectRecord in
            identities += projectFingerprint(folder, within: canonical)
            var record = project(name: folder.lastPathComponent, folder: folder, scope: ControlConstants.empty, root: canonical)
            record.isRegistered = false
            return record
        }
        let projects = registered + unregistered
        let commitActivity = GitActivityReader.load(canonical, projects: projects)
        let changelog = ChangelogParser.entries((try? read(rootChangelog, within: canonical)) ?? ControlConstants.empty)
        return RepositorySnapshot(root: canonical, projects: projects, history: ReadmeParser.history(sections),
            readAt: Date(), fingerprint: identities,
            overview: ReadmeParser.overview(sections, fallback: ControlConstants.noRepositoryOverview),
            commitActivity: commitActivity, changelog: changelog, strip: ChangelogParser.strip(changelog),
            gitHubRepository: gitHubRepository)
    }

    /// Reads legacy column metadata first, then falls back to a labelled scope value when the column is absent.
    /// - Parameters:
    ///   - key: Normalized metadata name.
    ///   - headers: Normalized source headings.
    ///   - row: Source cells.
    ///   - scope: Raw scope cell.
    /// - Returns: Inert display text, or nil for an explicit blank, missing label, or blank labelled value.
    private static func registerValue(_ key: String, headers: [String], row: [String], scope: String) -> String? {
        if let index = headers.firstIndex(of: key) {
            guard row.indices.contains(index) else { return nil }
            let value = ReadmeParser.plain(row[index]).trimmingCharacters(in: .whitespacesAndNewlines)
            return value.isEmpty ? nil : value
        }
        return ReadmeParser.labelledValue(scope, label: key)
    }

    /// Separates explicitly documented technologies without deriving tags from other metadata.
    /// - Parameter value: Optional, plain-text Technologies cell from the root register.
    /// - Returns: Nonempty, case-insensitively unique tags in their first source order.
    private static func technologyTags(_ value: String?) -> [String] {
        var seen: Set<String> = []
        return (value ?? ControlConstants.empty).components(separatedBy: ControlConstants.technologySeparator).compactMap {
            let tag = $0.trimmingCharacters(in: .whitespacesAndNewlines)
            return !tag.isEmpty && seen.insert(tag.lowercased()).inserted ? tag : nil
        }
    }

    /// Assembles a project while representing a missing README explicitly.
    /// - Parameters:
    ///   - name: Register label.
    ///   - folder: Local project folder.
    ///   - scope: Root summary.
    ///   - root: Trust boundary.
    /// - Returns: Presentation data with source availability flags.
    private static func project(name: String, folder: URL, scope: String, root: URL) -> ProjectRecord {
        let readme = folder.appendingPathComponent(ControlConstants.readme)
        let document = try? read(readme, within: root)
        var sections: [ReadmeSection] = []
        var warning: String?
        if let document {
            do { sections = try ReadmeParser.validatedSections(document) }
            catch { warning = ControlConstants.mappingFailure }
        } else { warning = ControlConstants.sourceUnavailable }
        let mapped = sections.contains { $0.mapping != nil }
        // The header's tagline comes first; a parsed paragraph is never empty, so only an empty register
        // summary needs the placeholder.
        let introduction = ReadmeParser.tagline(sections)
            ?? (mapped
            ? ReadmeParser.paragraphs(ReadmeParser.topicSections(sections, topic: .overview)).first
            : ReadmeParser.paragraphs(Array(sections.prefix(2))).first)
            ?? (mapped || scope.isEmpty ? ControlConstants.noIntroduction : scope)
        var isDirectory: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDirectory)
        let (architecture, models) = ReadmeParser.architectureAndModels(sections)
        let changelog = ChangelogParser.entries(
            (try? read(folder.appendingPathComponent(ControlConstants.changelog), within: root)) ?? ControlConstants.empty)
        return ProjectRecord(id: folder.resolvingSymlinksInPath().standardizedFileURL.path, name: name, folder: folder, readme: readme,
            introduction: introduction,
            version: ReadmeParser.release(sections, fallback: scope), architecture: architecture, workflows: ReadmeParser.workflows(sections),
            history: ReadmeParser.history(sections), folderAvailable: exists && isDirectory.boolValue,
            readmeAvailable: document != nil, changelog: changelog, strip: ChangelogParser.strip(changelog),
            overview: ReadmeParser.overview(sections, fallback: introduction),
            models: models,
            applications: ApplicationLocator.candidates(in: folder, within: root).filter(ApplicationLocator.isApplication), sourceWarning: warning,
            usesDatedHistory: ReadmeParser.usesDatedHistory(sections))
    }

    /// Lists the real top-level folders that carry a README, in name order. Hidden folders and symlinks are
    /// skipped, so a link can only be listed when the register names it and passes its containment check.
    /// - Parameter root: Canonical repository root.
    /// - Returns: Folder URLs directly inside the root, each holding a `README.md`.
    private static func discoveredFolders(_ root: URL) -> [URL] {
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey]
        let children = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: Array(keys),
            options: [.skipsHiddenFiles])) ?? []
        return children.compactMap { child -> URL? in
            guard let values = try? child.resourceValues(forKeys: keys),
                  values.isDirectory == true, values.isSymbolicLink == false else { return nil }
            let folder = root.appendingPathComponent(child.lastPathComponent).standardizedFileURL
            return FileManager.default.fileExists(atPath: folder.appendingPathComponent(ControlConstants.readme).path)
                ? folder : nil
        }.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }

    /// Names the folder list itself, so adding or removing a project folder changes the fingerprint.
    /// - Parameter folders: Top-level folders from `discoveredFolders(_:)`.
    /// - Returns: Their names in order, one per line.
    private static func folderListIdentity(_ folders: [URL]) -> String {
        folders.map(\.lastPathComponent).joined(separator: ControlConstants.newline)
    }

    /// Captures bounded README digests and metadata so unchanged files need not be parsed.
    /// - Parameter snapshot: Last successful snapshot.
    /// - Returns: Ordered content/metadata identities, including missing or unreadable files.
    internal static func fingerprint(_ snapshot: RepositorySnapshot) -> [String] {
        [documentIdentity(snapshot.root.appendingPathComponent(ControlConstants.readme), within: snapshot.root),
            documentIdentity(snapshot.root.appendingPathComponent(ControlConstants.changelog), within: snapshot.root),
            GitActivityReader.fingerprint(snapshot.root),
            GitActivityReader.gitHubRepository(snapshot.root)?.name ?? ControlConstants.empty,
            folderListIdentity(discoveredFolders(snapshot.root))]
            + snapshot.projects.flatMap { projectFingerprint($0.folder, within: snapshot.root) }
    }

    /// Observes top-level app additions, removals, and metadata changes alongside README changes.
    /// - Parameters:
    ///   - folder: Registered project folder.
    ///   - root: Allowed repository boundary.
    /// - Returns: Pre-read identities, including incomplete bundles so repairs can be detected.
    private static func projectFingerprint(_ folder: URL, within root: URL) -> [String] {
        [identity(folder), documentIdentity(folder.appendingPathComponent(ControlConstants.readme), within: root),
            documentIdentity(folder.appendingPathComponent(ControlConstants.changelog), within: root)]
            + ApplicationLocator.candidates(in: folder, within: root).flatMap { application in
                [identity(application), String(ApplicationLocator.isApplication(application)),
                    identity(application.appendingPathComponent(ControlConstants.appContents)
                    .appendingPathComponent(ControlConstants.appInfo))]
            }
    }

    /// Detects content changes even when an editor preserves file size and modification time.
    /// - Parameters:
    ///   - url: README path.
    ///   - root: Allowed repository boundary.
    /// - Returns: Fresh metadata and a bounded content digest, or a stable unreadable marker.
    private static func documentIdentity(_ url: URL, within root: URL) -> String {
        let metadata = identity(url)
        guard let document = try? read(url, within: root) else { return metadata + ControlConstants.sourceUnavailable }
        return metadata + ControlConstants.joined + Data(SHA256.hash(data: Data(document.utf8))).base64EncodedString()
    }

    /// Reads fresh metadata before parsing so concurrent edits trigger a later refresh.
    /// - Parameter url: Folder or README whose identity is being observed.
    /// - Returns: Resolved path, modification time, and size, or a missing-file marker.
    private static func identity(_ url: URL) -> String {
        let path = url.resolvingSymlinksInPath().standardizedFileURL.path
        guard let values = try? FileManager.default.attributesOfItem(atPath: path),
              let date = values[.modificationDate] as? Date,
              let size = values[.size] as? NSNumber else { return path }
        return path + ControlConstants.joined + String(date.timeIntervalSinceReferenceDate) + ControlConstants.joined + size.stringValue
    }
}
