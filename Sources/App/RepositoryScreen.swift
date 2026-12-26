import SwiftUI

/// The repository parent's overview, vulnerability alerts, history, and commit activity.
internal struct RepositoryScreen: View {
    @ObservedObject internal var store: ControlStore
    internal let snapshot: RepositorySnapshot
    @State private var tab = RepositoryTab.overview
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    internal var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            ContentSurface(contentPadding: 16) {
                HStack(alignment: .center, spacing: 16) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(snapshot.root.lastPathComponent).font(.system(size: 36, weight: .light)).tracking(-1)
                            .fixedSize(horizontal: false, vertical: true).accessibilityAddTraits(.isHeader)
                        Text(snapshot.projectCountLabel + ControlConstants.joined + ControlConstants.repositorySummary)
                            .font(.callout).foregroundStyle(ControlTheme.muted)
                    }.frame(maxWidth: .infinity, alignment: .leading)
                    HStack(spacing: 10) {
                        Button { store.open(snapshot.root.appendingPathComponent(ControlConstants.readme)) } label: {
                            Label(ControlConstants.read, systemImage: ControlConstants.readIcon)
                                .foregroundStyle(ControlTheme.ink)
                        }.help(ControlConstants.openRepositoryReadme).accessibilityLabel(ControlConstants.read)
                        Button { store.chooseRepository() } label: {
                            Label(ControlConstants.changeRepository, systemImage: ControlConstants.folderIcon)
                                .foregroundStyle(ControlTheme.ink)
                        }.help(ControlConstants.changeRepository).accessibilityLabel(ControlConstants.changeRepository)
                    }.controlSize(.large).buttonStyle(.bordered).fixedSize()
                }
            }
            if let warning = store.syncFailure {
                ContentSurface(contentPadding: 14) {
                    Text(ControlConstants.staleContent + ControlConstants.space + warning)
                        .font(.callout).foregroundStyle(ControlTheme.amber)
                }
            }
            VStack(alignment: .leading, spacing: ControlTheme.tabContentGap) {
                TabStrip(tabs: RepositoryTab.allCases, label: \.label, selection: $tab)
                Group {
                    switch tab {
                    case .overview: ReadmeContent(blocks: snapshot.overview, empty: ControlConstants.noRepositoryOverview)
                    case .vulnerabilities: VulnerabilitiesView(store: store, project: nil)
                    case .history: HistoryList(entries: snapshot.changelog.isEmpty ? snapshot.history : snapshot.changelog,
                        strip: snapshot.strip)
                    case .activity:
                        TimelineView(.everyMinute) { context in
                            CommitActivityView(activity: snapshot.commitActivity,
                                projects: snapshot.projects, now: context.date)
                        }
                    }
                }.transition(.opacity).animation(reduceMotion ? nil : ControlTheme.motion, value: tab)
            }
        }
    }
}

extension RepositorySnapshot {
    /// The number of listed projects in words, as the repository title and the rail's count help show it.
    internal var projectCountLabel: String {
        String(format: projects.count == 1 ? ControlConstants.singleProjectCountFormat
            : ControlConstants.projectCountFormat, projects.count)
    }
}
