import Foundation

/// Groups and describes a complete Dependabot response for the project tab.
internal struct AlertOverview {
    internal struct Group: Identifiable {
        internal struct Key: Hashable {
            internal let ecosystem: String
            internal let name: String
            internal let manifest: String?
        }

        internal enum Route {
            case direct, transitive, unknown, partial, none

            internal var label: String {
                switch self {
                case .direct: ControlConstants.fixDirect
                case .transitive: ControlConstants.fixTransitive
                case .unknown: ControlConstants.fixUnknown
                case .partial: ControlConstants.fixPartial
                case .none: ControlConstants.fixNone
                }
            }

            internal var advice: String {
                switch self {
                case .direct: ControlConstants.fixDirectAdvice
                case .transitive: ControlConstants.fixTransitiveAdvice
                case .unknown: ControlConstants.fixUnknownAdvice
                case .partial: ControlConstants.fixPartialAdvice
                case .none: ControlConstants.fixNoneAdvice
                }
            }
        }

        internal let id: Key
        internal let alerts: [DependabotAlert]
        internal let counts: [VulnerabilitySeverity: Int]
        internal let fixedVersion: String?
        internal let route: Route
        internal var installedVersion: String? { alerts.first?.installedVersion }

        /// Orders the alerts and determines the best available fix and its route.
        /// - Parameters:
        ///   - id: Ecosystem, package, and manifest identity.
        ///   - alerts: Open alerts belonging to this package and manifest.
        /// - Returns: The complete table group.
        fileprivate init(id: Key, alerts: [DependabotAlert]) {
            self.id = id
            self.alerts = alerts.sorted {
                if $0.severity == $1.severity { return $0.number > $1.number }
                return AlertOverview.severityOrder.firstIndex(of: $0.severity)!
                    < AlertOverview.severityOrder.firstIndex(of: $1.severity)!
            }
            counts = Dictionary(grouping: alerts, by: \.severity).mapValues(\.count)
            let fixes = alerts.compactMap { $0.securityVulnerability?.firstPatchedVersion?.identifier }
            fixedVersion = fixes.max(by: AlertOverview.versionPrecedes)
            if fixes.isEmpty { route = .none }
            else if fixes.count < alerts.count { route = .partial }
            else {
                switch self.alerts.first?.dependency.relationship {
                case "direct": route = .direct
                case "transitive": route = .transitive
                default: route = .unknown
                }
            }
        }
    }

    internal struct Advice {
        internal let leading: String
        internal let package: String?
        internal let trailing: String

        /// Holds the advice text with an optional package styled separately.
        /// - Parameters:
        ///   - leading: Text before the package, or the full advice.
        ///   - package: The package to emphasize.
        ///   - trailing: Text after it.
        /// - Returns: The advice parts in reading order.
        fileprivate init(_ leading: String, package: String? = nil, trailing: String = "") {
            self.leading = leading
            self.package = package
            self.trailing = trailing
        }
    }

    internal struct ClosedLine: Identifiable {
        internal let id: String
        internal let count: Int
        internal let outcomes: String
    }

    internal static let severityOrder = Array(VulnerabilitySeverity.allCases.reversed())
    internal let groups: [Group]
    internal let closedLines: [ClosedLine]
    internal let closedCount: Int
    internal let multipleManifests: Bool
    internal let worstSeverity: VulnerabilitySeverity?
    internal let title: String
    internal let advice: Advice

    /// Prepares the open groups, header text and compact closed history.
    /// - Parameters:
    ///   - alerts: The last complete result.
    ///   - stale: Whether the latest refresh failed.
    /// - Returns: The presentation values for the given result.
    internal init(_ alerts: [DependabotAlert], stale: Bool = false) {
        let open = alerts.filter { $0.state == "open" }
        let closed = alerts.filter { $0.state != "open" }
        let groups = Dictionary(grouping: open) {
            Group.Key(ecosystem: $0.dependency.package.ecosystem, name: $0.dependency.package.name,
                      manifest: $0.dependency.manifestPath)
        }.map { Group(id: $0.key, alerts: $0.value) }.sorted { lhs, rhs in
            for severity in Self.severityOrder {
                let left = lhs.counts[severity, default: 0]
                let right = rhs.counts[severity, default: 0]
                if left != right { return left > right }
            }
            return (lhs.id.name, lhs.id.manifest ?? "", lhs.id.ecosystem)
                < (rhs.id.name, rhs.id.manifest ?? "", rhs.id.ecosystem)
        }
        self.groups = groups
        multipleManifests = Set(groups.map(\.id.manifest)).count > 1
        closedCount = closed.count
        closedLines = Dictionary(grouping: closed, by: \.dependency.package.name).map { name, alerts in
            let counts = Dictionary(grouping: alerts, by: \.state).mapValues(\.count)
            let outcomes = [("fixed", ControlConstants.alertFixedCount), ("dismissed", ControlConstants.alertDismissedCount),
                            ("auto_dismissed", ControlConstants.alertAutoDismissedCount)].compactMap { state, format in
                counts[state].map { String(format: format, $0) }
            }
            return ClosedLine(id: name, count: alerts.count, outcomes: outcomes.joined(separator: ControlConstants.joined))
        }.sorted { $0.count == $1.count ? $0.id < $1.id : $0.count > $1.count }

        let totals = Dictionary(grouping: open, by: \.severity).mapValues(\.count)
        let worst = Self.severityOrder.first { totals[$0] != nil }
        worstSeverity = worst
        if let worst, let count = totals[worst] {
            let word = worst.rawValue
            if open.count == 1 { title = String(format: ControlConstants.oneOpenAlert, word) }
            else if count == open.count { title = String(format: ControlConstants.sameSeverityAlerts, count, word) }
            else { title = String(format: ControlConstants.mixedAlerts, open.count, count, word) }
        } else {
            title = stale ? ControlConstants.nothingOpenStale : ControlConstants.nothingOpen
        }

        if let group = groups.first, groups.count == 1 {
            advice = Advice(open.count == 1 ? ControlConstants.onePackageAlert : ControlConstants.severalPackageAlerts,
                            package: group.id.name, trailing: ". " + group.route.advice)
        } else if let firstFix = groups.first(where: { $0.fixedVersion != nil }) {
            advice = Advice(String(format: ControlConstants.packageAdviceStart, groups.count),
                            package: firstFix.id.name, trailing: ".")
        } else if !groups.isEmpty {
            advice = Advice(String(format: ControlConstants.packageAdviceNoFix, groups.count))
        } else if closed.count == 1 {
            advice = Advice(ControlConstants.oneAlertClosed)
        } else {
            advice = Advice(closed.isEmpty ? ControlConstants.emptyAlerts
                            : String(format: ControlConstants.alertsClosed, closed.count))
        }
    }

    /// Compares numeric components, then orders suffixed versions before final releases.
    /// - Parameters:
    ///   - lhs: Candidate lower version.
    ///   - rhs: Candidate higher version.
    /// - Returns: True if the first version precedes the second.
    internal static func versionPrecedes(_ lhs: String, _ rhs: String) -> Bool {
        let left = lhs.split(separator: "-", maxSplits: 1)
        let right = rhs.split(separator: "-", maxSplits: 1)
        let a = left.first?.split(separator: ".", omittingEmptySubsequences: false) ?? []
        let b = right.first?.split(separator: ".", omittingEmptySubsequences: false) ?? []
        for index in 0..<max(a.count, b.count) {
            let x = index < a.count ? String(a[index]) : "0"
            let y = index < b.count ? String(b[index]) : "0"
            let comparison = x.compare(y, options: .numeric)
            if comparison != .orderedSame { return comparison == .orderedAscending }
        }
        if left.count != right.count { return left.count > right.count }
        guard left.count == 2 else { return false }
        return left[1].compare(right[1], options: .numeric) == .orderedAscending
    }
}
