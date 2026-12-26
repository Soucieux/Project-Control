import AppKit
import SwiftUI

/// Displays a project or repository's last successful alert list and latest check status.
internal struct VulnerabilitiesView: View {
    @ObservedObject internal var store: ControlStore
    internal let project: ProjectRecord?
    @State private var rowChoices: [AlertOverview.Group.Key: Bool] = [:]
    @State private var closedExpanded = false

    private var source: DependabotSource? { store.snapshot?.alertSource(for: project) }

    private var state: AlertState {
        let key = project?.id ?? store.snapshot?.root.path ?? ControlConstants.empty
        return store.alerts[key] ?? AlertState(source: source, isLoading: true)
    }

    internal var body: some View {
        let state = state
        let overview = state.alerts.map { AlertOverview($0, stale: state.failure != nil) }
        let hasTable = overview?.groups.isEmpty == false
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 0) {
                AlertHeader(state: state, overview: overview) {
                    Task { await store.refreshAlerts(for: project) }
                }
                if overview != nil, let failure = state.failure {
                    AlertFailureNote(failure: failure).padding(.top, 16)
                }
                if let overview, hasTable {
                    AlertTable(overview: overview, repository: state.source?.repository, rowChoices: $rowChoices)
                        .padding(.top, 18)
                }
            }
            .padding([.top, .leading, .trailing], 20).padding(.bottom, hasTable ? 8 : 20)
            .frame(maxWidth: .infinity, alignment: .leading)
            .glassPlane()
            if let overview, overview.closedCount > 0 {
                ClosedAlertCard(overview: overview, expanded: $closedExpanded)
            }
        }
        .foregroundStyle(ControlTheme.ink)
        .task(id: source) { await store.refreshAlerts(for: project) }
        .onChange(of: state.source) { previous, _ in
            if previous != nil {
                rowChoices.removeAll()
                closedExpanded = false
            }
        }
        .onChange(of: state.isLoading) { wasLoading, isLoading in
            if wasLoading, !isLoading {
                let title = state.failure?.message ?? overview?.title ?? ControlConstants.noAlertRepository
                AccessibilityNotification.Announcement(title).post()
            }
        }
    }
}

private struct AlertHeader: View {
    internal let state: AlertState
    internal let overview: AlertOverview?
    internal let refresh: () -> Void

    private var title: String {
        if let overview { return overview.title }
        if state.isUnlinked { return ControlConstants.noAlertRepository }
        if state.failure != nil { return ControlConstants.alertsLoadFailed }
        return ControlConstants.checkingAlerts
    }

    private var advice: Text {
        if let advice = overview?.advice {
            return Text(verbatim: advice.leading)
                + Text(verbatim: advice.package ?? "").fontWeight(.semibold)
                + Text(verbatim: advice.trailing)
        }
        if let failure = state.failure {
            return Text(verbatim: [failure.message, failure.recovery].compactMap { $0 }.joined(separator: ". "))
        }
        return Text(verbatim: state.isUnlinked ? ControlConstants.noAlertRepositoryAdvice : ControlConstants.checkingAlertsAdvice)
    }

    private var symbol: String {
        if let severity = overview?.worstSeverity { return severity.alertSymbol }
        if state.isUnlinked { return ControlConstants.alertUnratedIcon }
        return state.failure != nil ? ControlConstants.alertWarningIcon : ControlConstants.completeIcon
    }

    private var symbolColor: Color {
        if let severity = overview?.worstSeverity {
            switch severity {
            case .critical: return ControlTheme.coral
            case .high: return ControlTheme.amber
            default: return ControlTheme.ink
            }
        }
        if state.isUnlinked { return ControlTheme.muted }
        return state.failure != nil ? ControlTheme.amber : ControlTheme.mint
    }

    internal var body: some View {
        HStack(alignment: .top, spacing: 14) {
            Group {
                if overview == nil && state.failure == nil && !state.isUnlinked {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: symbol).resizable().scaledToFit().foregroundStyle(symbolColor)
                }
            }.frame(width: 28, height: 28).accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: title).font(.system(size: 20, weight: .medium)).accessibilityAddTraits(.isHeader)
                advice.font(.system(size: 13)).fixedSize(horizontal: false, vertical: true)
                if let checkedAt = state.checkedAt, let repository = state.source?.repository {
                    AlertSourceLine(state: state, checkedAt: checkedAt, repository: repository)
                } else {
                    if state.failure != nil {
                        Text(ControlConstants.alertsNeverChecked).font(.system(size: 12)).foregroundStyle(ControlTheme.muted)
                    }
                    if let repository = state.source?.repository, let url = repository.alertsURL {
                        RepositoryLink(repository: repository, destination: url,
                            label: String(format: ControlConstants.alertRepoLink, repository.name))
                    }
                }
            }.frame(maxWidth: .infinity, alignment: .leading).fixedSize(horizontal: false, vertical: true)

            if !state.isUnlinked {
                if overview == nil, let command = state.failure?.command {
                    CopyAlertCommand(command: command)
                }
                Button(action: refresh) {
                    Label(ControlConstants.refreshAlerts, systemImage: ControlConstants.refreshIcon)
                }.buttonStyle(.borderedProminent).controlSize(.large).foregroundStyle(ControlTheme.background)
                    .fixedSize().disabled(state.isLoading)
            }
        }
    }
}

private struct AlertSourceLine: View {
    internal let state: AlertState
    internal let checkedAt: Date
    internal let repository: GitHubRepository

    private var timestamp: String {
        let time = checkedAt.formatted(date: .omitted, time: .shortened)
        if state.isLoading { return String(format: ControlConstants.alertsRefreshing, time) }
        if Calendar.current.isDateInToday(checkedAt) {
            return String(format: state.failure == nil ? ControlConstants.alertsCheckedToday : ControlConstants.alertsLastCheckedToday, time)
        }
        let day = checkedAt.formatted(date: .abbreviated, time: .omitted)
        return String(format: state.failure == nil ? ControlConstants.alertsCheckedDate : ControlConstants.alertsLastCheckedDate, day, time)
    }

    internal var body: some View {
        HStack(spacing: 0) {
            if state.isLoading {
                ProgressView().controlSize(.mini).padding(.trailing, 5).accessibilityHidden(true)
            }
            Text(verbatim: timestamp).foregroundStyle(ControlTheme.muted)
            if let url = repository.alertsURL {
                Text(verbatim: ControlConstants.joined).foregroundStyle(ControlTheme.muted)
                RepositoryLink(repository: repository, destination: url,
                    label: String(format: ControlConstants.alertRepoLink, repository.name))
            }
        }.font(.system(size: 12)).fixedSize(horizontal: false, vertical: true)
    }
}

private struct CopyAlertCommand: View {
    internal let command: String
    @State private var copied = false

    internal var body: some View {
        Button {
            NSPasteboard.general.clearContents()
            copied = NSPasteboard.general.setString(command, forType: .string)
        } label: {
            Text(copied ? ControlConstants.alertCommandCopied : ControlConstants.copyAlertCommand)
                .foregroundStyle(ControlTheme.ink)
        }.buttonStyle(.bordered).controlSize(.large).fixedSize().disabled(copied)
            .task(id: copied) {
                guard copied else { return }
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
                copied = false
            }
    }
}

private struct AlertFailureNote: View {
    internal let failure: ControlFailure

    internal var body: some View {
        HStack(spacing: 12) {
            Image(systemName: ControlConstants.alertWarningIcon)
                .font(.system(size: 14)).foregroundStyle(ControlTheme.amber).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: failure.message).font(.system(size: 13, weight: .semibold))
                Text(verbatim: [failure.recovery, ControlConstants.alertsStale].compactMap { $0 }.joined(separator: " "))
                    .font(.system(size: 13)).foregroundStyle(ControlTheme.muted)
            }.frame(maxWidth: .infinity, alignment: .leading).fixedSize(horizontal: false, vertical: true)
            if let command = failure.command { CopyAlertCommand(command: command) }
        }.padding(.horizontal, 14).padding(.vertical, 12)
            .background(Color.black.opacity(0.24), in: RoundedRectangle(cornerRadius: 12))
    }
}

private struct AlertTable: View {
    internal let overview: AlertOverview
    internal let repository: GitHubRepository?
    @Binding internal var rowChoices: [AlertOverview.Group.Key: Bool]
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private let columns: [VulnerabilitySeverity] = [.critical, .high, .medium, .low]

    internal var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 0) {
                Text(ControlConstants.alertPackage).frame(maxWidth: .infinity, alignment: .leading)
                ForEach(columns, id: \.self) { severity in
                    Text(severity.label).frame(width: 58)
                }
                Text(ControlConstants.alertUpdate).padding(.leading, 12).frame(width: 150, alignment: .leading)
                Text(ControlConstants.alertCanFix).frame(width: 168, alignment: .leading)
                Spacer(minLength: 0).frame(width: 26)
            }.font(.system(size: 11)).foregroundStyle(ControlTheme.muted).padding(.bottom, 8)
                .accessibilityHidden(true)
            ForEach(overview.groups) { group in
                let expanded = rowChoices[group.id] ?? (overview.groups.count == 1)
                Button {
                    withAnimation(reduceMotion ? nil : .easeOut(duration: ControlTheme.historyGrowDuration)) {
                        rowChoices[group.id] = !expanded
                    }
                } label: {
                    AlertPackageRow(group: group, columns: columns, showManifest: overview.multipleManifests,
                                    expanded: expanded)
                }.buttonStyle(.plain)
                    .overlay(alignment: .top) {
                        Rectangle().fill(ControlTheme.line).frame(height: 1)
                            .allowsHitTesting(false).accessibilityHidden(true)
                    }
                    .accessibilityLabel(AlertPackageRow.spokenLabel(for: group))
                    .accessibilityValue(expanded ? ControlConstants.expanded : ControlConstants.collapsed)
                if expanded {
                    AlertDetails(alerts: group.alerts, repository: repository)
                        .padding(.bottom, 12).transition(.opacity)
                }
            }
        }
    }
}

private struct AlertPackageRow: View {
    internal let group: AlertOverview.Group
    internal let columns: [VulnerabilitySeverity]
    internal let showManifest: Bool
    internal let expanded: Bool

    private var installed: String { group.installedVersion ?? ControlConstants.alertUnknownVersion }

    /// Reads the package, nonzero counts, version and fix route as one row label.
    /// - Parameter group: The grouped alerts for this row.
    /// - Returns: The row's VoiceOver label.
    fileprivate static func spokenLabel(for group: AlertOverview.Group) -> String {
        let installed = group.installedVersion ?? ControlConstants.alertUnknownVersion
        let counts = AlertOverview.severityOrder.compactMap { severity in
            group.counts[severity].map { String(format: ControlConstants.alertAccessibleCount, $0, severity.rawValue) }
        }
        let update = group.fixedVersion.map { String(format: ControlConstants.alertAccessibleUpdate, installed, $0) }
            ?? String(format: ControlConstants.alertAccessibleInstalled, installed)
        return ([group.id.name] + counts + [update, group.route.label]).joined(separator: ", ")
    }

    private var update: Text {
        let version = Text(verbatim: installed)
        guard let fixed = group.fixedVersion else { return version }
        return version + Text(ControlConstants.alertUpdateArrow) + Text(verbatim: fixed).fontWeight(.semibold)
    }

    internal var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: group.id.name).font(.system(size: 13, weight: .semibold)).help(group.id.name)
                if showManifest, let manifest = group.id.manifest {
                    Text(verbatim: manifest).font(.system(size: 11, design: .monospaced)).foregroundStyle(ControlTheme.muted)
                }
            }.lineLimit(1).truncationMode(.tail).padding(.trailing, 12).frame(maxWidth: .infinity, alignment: .leading)
            ForEach(columns, id: \.self) { severity in
                let count = group.counts[severity, default: 0]
                Group {
                    if count == 0 {
                        Text(verbatim: String(count)).font(.system(size: 12)).foregroundStyle(ControlTheme.muted)
                    } else {
                        AlertSeverityStyle(severity: severity) {
                            Text(verbatim: String(count)).font(.system(size: 12, weight: .semibold))
                                .frame(width: 32, height: 24)
                        }
                    }
                }.frame(width: 58)
            }
            update.font(.system(size: 12, design: .monospaced)).lineLimit(1)
                .minimumScaleFactor(0.8).truncationMode(.middle)
                .padding(.leading, 12).frame(width: 150, alignment: .leading)
            Text(group.route.label).font(.system(size: 12)).frame(width: 168, alignment: .leading)
            RoundDisclosure(expanded: expanded)
        }.frame(minHeight: 46).contentShape(Rectangle())
    }
}

private struct AlertSeverityStyle<Label: View>: View {
    internal let severity: VulnerabilitySeverity
    private let label: Label

    /// Applies the shared severity styling to the supplied count or badge.
    /// - Parameters:
    ///   - severity: The severity represented by the label.
    ///   - label: The content, including its requested frame.
    /// - Returns: The styled label.
    internal init(severity: VulnerabilitySeverity, @ViewBuilder label: () -> Label) {
        self.severity = severity
        self.label = label()
    }

    private var filled: Bool { severity == .critical || severity == .high }

    private var fill: Color {
        switch severity {
        case .critical: ControlTheme.coral
        case .high: ControlTheme.amber
        case .medium: .white.opacity(0.16)
        default: .clear
        }
    }

    internal var body: some View {
        label.foregroundStyle(filled ? ControlTheme.sceneInk : ControlTheme.ink)
            .background(fill, in: RoundedRectangle(cornerRadius: 6))
            .overlay {
                if severity == .low || severity == .unrated {
                    RoundedRectangle(cornerRadius: 6).strokeBorder(.white.opacity(0.35), lineWidth: 1)
                }
            }
    }
}

extension VulnerabilitySeverity {
    fileprivate var alertSymbol: String {
        switch self {
        case .critical: ControlConstants.alertCriticalIcon
        case .high: ControlConstants.alertWarningIcon
        case .medium: ControlConstants.alertMediumIcon
        case .low: ControlConstants.alertLowIcon
        case .unrated: ControlConstants.alertUnratedIcon
        }
    }
}

private struct AlertDetails: View {
    internal let alerts: [DependabotAlert]
    internal let repository: GitHubRepository?

    internal var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(alerts) { alert in
                if alert.id != alerts.first?.id {
                    Rectangle().fill(ControlTheme.line).frame(height: 1).accessibilityHidden(true)
                }
                HStack(alignment: .top, spacing: 12) {
                    HStack(alignment: .top, spacing: 12) {
                        AlertSeverityStyle(severity: alert.severity) {
                            HStack(spacing: 5) {
                                Image(systemName: alert.severity.alertSymbol).font(.system(size: 11, weight: .semibold))
                                Text(verbatim: alert.severityLabel).font(.system(size: 12, weight: .semibold))
                            }.padding(.leading, 7).frame(width: 84, height: 22, alignment: .leading)
                        }
                        summary(alert.securityAdvisory.summary).textSelection(.enabled).padding(.top, 3)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }.accessibilityElement(children: .ignore)
                        .accessibilityLabel(alert.severityLabel + ". " + alert.securityAdvisory.summary)
                    if let url = repository?.alertsURL?.appendingPathComponent(String(alert.number)) {
                        Link(destination: url) {
                            HStack(spacing: 4) {
                                Text(verbatim: String(format: ControlConstants.alertNumber, alert.number)).font(.system(size: 12))
                                Image(systemName: ControlConstants.alertExternalIcon).font(.system(size: 8, weight: .semibold))
                            }.foregroundStyle(ControlTheme.ink).fixedSize()
                        }.padding(.top, 3)
                            .accessibilityLabel(String(format: ControlConstants.alertGitHubLink, alert.number))
                    }
                }.padding(.vertical, 10)
            }
        }.padding(.horizontal, 14)
            .background(Color.black.opacity(0.24), in: RoundedRectangle(cornerRadius: 12))
    }

    /// Displays paired backticks as inline code and treats all outside text literally.
    /// - Parameter value: Advisory summary supplied by GitHub.
    /// - Returns: Selectable text with code spans in monospaced type.
    private func summary(_ value: String) -> Text {
        let parts = value.components(separatedBy: "`")
        return parts.enumerated().reduce(Text(verbatim: "")) { text, part in
            let (index, value) = part
            if index.isMultiple(of: 2) {
                return text + Text(verbatim: value).font(.system(size: 13))
            }
            if index == parts.count - 1 {
                return text + Text(verbatim: "`" + value).font(.system(size: 13))
            }
            return text + Text(verbatim: value).font(.system(size: 12, design: .monospaced))
        }
    }
}

private struct ClosedAlertCard: View {
    internal let overview: AlertOverview
    @Binding internal var expanded: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    internal var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Button {
                withAnimation(reduceMotion ? nil : .easeOut(duration: ControlTheme.historyGrowDuration)) {
                    expanded.toggle()
                }
            } label: {
                HStack {
                    Text(verbatim: overview.closedCount == 1 ? ControlConstants.oneClosedAlert
                         : String(format: ControlConstants.closedAlerts, overview.closedCount))
                        .font(.system(size: 13, weight: .medium))
                        .frame(maxWidth: .infinity, alignment: .leading)
                    RoundDisclosure(expanded: expanded)
                }.contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityValue(expanded ? ControlConstants.expanded : ControlConstants.collapsed)
            if expanded {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(overview.closedLines) { line in
                        if line.id != overview.closedLines.first?.id {
                            Rectangle().fill(ControlTheme.line).frame(height: 1).accessibilityHidden(true)
                        }
                        HStack {
                            Text(verbatim: line.id).font(.system(size: 13))
                            Spacer()
                            Text(verbatim: line.outcomes).font(.system(size: 12)).foregroundStyle(ControlTheme.muted)
                        }.padding(.vertical, 9)
                    }
                }.padding(.horizontal, 14)
                    .background(Color.black.opacity(0.24), in: RoundedRectangle(cornerRadius: 12))
                    .transition(.opacity)
            }
        }.padding(14).glassPlane(radius: 14)
    }
}
