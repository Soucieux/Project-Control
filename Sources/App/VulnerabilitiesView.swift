import SwiftUI

/// A project's Dependabot alerts in the existing detail surface.
internal struct VulnerabilitiesView: View {
    internal let project: ProjectRecord
    internal let root: URL?
    @State private var result = AlertResult.loading
    @State private var refresh = UUID()

    internal var body: some View {
        ContentSurface {
            VStack(alignment: .leading, spacing: 16) {
                HStack(spacing: 12) {
                    if let repository = result.repository, let address = repository.alertsURL {
                        Link(repository.name, destination: address).font(.callout)
                    }
                    Spacer(minLength: 0)
                    Button { refresh = UUID() } label: {
                        Label(ControlConstants.refreshAlerts, systemImage: ControlConstants.refreshIcon)
                    }.buttonStyle(.borderedProminent).foregroundStyle(ControlTheme.background)
                        .disabled(result.isLoading)
                }
                switch result {
                case .loading:
                    ProgressView(ControlConstants.loadingAlerts).controlSize(.small)
                case .unlinked:
                    Text(ControlConstants.noAlertRepository).font(.callout).foregroundStyle(ControlTheme.muted)
                case .failure(_, let message):
                    Text(message).font(.callout).foregroundStyle(ControlTheme.amber)
                case .loaded(let repository, let alerts):
                    if alerts.isEmpty {
                        Text(ControlConstants.emptyAlerts).font(.callout).foregroundStyle(ControlTheme.muted)
                    }
                    ForEach(alerts) { alert in
                        Divider().overlay(ControlTheme.line)
                        row(alert, repository: repository)
                    }
                }
            }
        }.task(id: refresh) { await load() }
            .onChange(of: project.alertRepository) { _, _ in refresh = UUID() }
    }

    /// Shows the dependency, severity, state, and upstream alert for one finding.
    /// - Parameters:
    ///   - alert: GitHub alert display fields.
    ///   - repository: Validated source used to construct the alert link.
    /// - Returns: A row with optional manifest and patched version details.
    private func row(_ alert: DependabotAlert, repository: GitHubRepository) -> some View {
        HStack(alignment: .top, spacing: 14) {
            VStack(alignment: .leading, spacing: 5) {
                Text(alert.securityAdvisory.summary).font(.headline).textSelection(.enabled)
                Text([alert.dependency.package.name, alert.severityLabel, alert.statusLabel]
                    .joined(separator: ControlConstants.joined))
                    .font(.callout).foregroundStyle(ControlTheme.muted)
                if let path = alert.dependency.manifestPath {
                    Text(path).font(.caption.monospaced()).foregroundStyle(ControlTheme.muted).textSelection(.enabled)
                }
                if let version = alert.securityVulnerability?.firstPatchedVersion?.identifier {
                    Text(String(format: ControlConstants.patchedVersion, version)).font(.callout)
                }
            }.frame(maxWidth: .infinity, alignment: .leading).fixedSize(horizontal: false, vertical: true)
            if let address = repository.alertsURL?.appendingPathComponent(String(alert.number)) {
                Link(ControlConstants.openOnGitHub, destination: address).font(.callout).fixedSize()
            }
        }
    }

    /// Reads the current project's one source without blocking its interface.
    /// - Returns: Nothing; publishes a complete result only while this tab is still active.
    @MainActor private func load() async {
        result = .loading
        let listed = project.alertRepository
        let folder = project.folder.lastPathComponent
        let root = root
        let response = await Task.detached(priority: .utility) {
            guard let source = DependabotSource.resolve(listed: listed, folder: folder, shared: {
                root.flatMap(GitActivityReader.gitHubRepository)
            }) else { return AlertResult.unlinked }
            do { return AlertResult.loaded(source.repository, try DependabotAlerts.load(source)) }
            catch {
                return AlertResult.failure(source.repository,
                    (error as? ControlFailure)?.message ?? ControlConstants.alertsUnavailable)
            }
        }.value
        if !Task.isCancelled { result = response }
    }
}

private enum AlertResult: Sendable {
    case loading
    case unlinked
    case failure(GitHubRepository, String)
    case loaded(GitHubRepository, [DependabotAlert])

    internal var isLoading: Bool {
        if case .loading = self { return true }
        return false
    }

    internal var repository: GitHubRepository? {
        switch self {
        case .loading, .unlinked: nil
        case .failure(let source, _), .loaded(let source, _): source
        }
    }
}
