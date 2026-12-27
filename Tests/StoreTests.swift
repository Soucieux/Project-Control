import Foundation

/// Isolated state-transition checks; never loads the user's workspace or launches applications.
@main
@MainActor
internal enum StoreTests {
    /// Exercises queued reloads and atomic note mutations with disposable local state.
    /// - Returns: Nothing; exits unsuccessfully on a failed check, and throws when a fixture or the workspace file
    ///   cannot be written, read or removed, or a wait is cancelled.
    internal static func main() async throws {
        let root = try TestSupport.temporaryFolder()
        defer { TestSupport.removeTemporaryFolder() }
        let preferences = TestSupport.preferences(in: root)
        let firstRoot = root.appendingPathComponent(TestConstants.project)
        let secondRoot = root.appendingPathComponent(TestConstants.secondRepository)
        for folder in [firstRoot, secondRoot] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try TestConstants.rootReadme.write(to: folder.appendingPathComponent(ControlConstants.readme), atomically: true, encoding: .utf8)
        }
        let storage = WorkspaceStorage(file: root.appendingPathComponent(ControlConstants.stateFile))
        if CommandLine.arguments.contains("--alert-screens") {
            try await dependabotChecks(root, preferences: preferences)
            print(TestConstants.storePassed + String(TestSupport.count))
            return
        }
        if CommandLine.arguments.contains(TestConstants.activityOnly) {
            await activityPublishingCheck(secondRoot, storage: storage, preferences: preferences)
            print(TestConstants.storePassed + String(TestSupport.count))
            return
        }
        if CommandLine.arguments.contains(TestConstants.classificationOnly) {
            try await classificationRecoveryCheck(secondRoot, storage: storage, preferences: preferences)
            print(TestConstants.storePassed + String(TestSupport.count))
            return
        }
        let started = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let cancelled = DispatchSemaphore(value: 0)
        let store = ControlStore(storage: storage, preferences: preferences, readRepository: { url in
            if url == firstRoot {
                started.signal()
                guard release.wait(timeout: .now() + TestConstants.storeWaitSeconds) == .success else {
                    throw ControlFailure(message: TestConstants.checkReaderStarted)
                }
                if Task.isCancelled { cancelled.signal() }
            }
            return try RepositoryReader.load(url)
        })
        let first = Task { await store.reload(firstRoot) }
        let didStart = await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                continuation.resume(returning: started.wait(timeout: .now() + TestConstants.storeWaitSeconds) == .success)
            }
        }
        TestSupport.check(didStart, TestConstants.checkReaderStarted)
        await store.reload(secondRoot)
        release.signal()
        await first.value
        TestSupport.check(cancelled.wait(timeout: .now()) == .success, "A superseded read was not cancelled.")
        TestSupport.check(store.snapshot?.root == secondRoot.resolvingSymlinksInPath(), TestConstants.checkStoreQueue)
        TestSupport.check(!store.loading && store.error == nil, TestConstants.checkStoreLoading)
        TestSupport.check(preferences.string(forKey: ControlConstants.folderPreference) == secondRoot.resolvingSymlinksInPath().path, TestConstants.checkStorePreference)
        try await refreshCheck(secondRoot, storage: storage, preferences: preferences)
        await navigationChecks(secondRoot, storage: storage, preferences: preferences)
        await activityPublishingCheck(secondRoot, storage: storage, preferences: preferences)
        try await sourceRecoveryChecks(secondRoot, storage: storage, preferences: preferences)
        try await classificationRecoveryCheck(secondRoot, storage: storage, preferences: preferences)
        try await initialRecoveryCheck(root, storage: storage, preferences: preferences)
        try await pollingRaceCheck(root, storage: storage, preferences: preferences)
        try applicationChecks(secondRoot, storage: storage, preferences: preferences)
        try await launchGuardCheck(secondRoot, storage: storage, preferences: preferences)
        let note = WorkNote(text: TestConstants.title + ControlConstants.newline + TestConstants.detail)
        TestSupport.check(try store.save(note, for: TestConstants.project) && storage.load().notes[TestConstants.project] == [note], TestConstants.checkStoreSave)
        var edited = note
        edited.text = TestConstants.detail
        TestSupport.check(store.save(edited, for: TestConstants.project) && store.notes(for: TestConstants.project) == [edited], TestConstants.checkStoreEdit)
        store.delete(edited, for: TestConstants.project)
        TestSupport.check(try storage.load().notes[TestConstants.project] == [], TestConstants.checkStoreDelete)
        try TestConstants.corrupt.write(to: storage.file, atomically: true, encoding: .utf8)
        let locked = ControlStore(storage: storage, preferences: preferences)
        TestSupport.check(try !locked.storageReady && !locked.save(note, for: TestConstants.project)
            && String(contentsOf: storage.file, encoding: .utf8) == TestConstants.corrupt, TestConstants.checkStoreCorrupt)
        let blocked = root.appendingPathComponent(TestConstants.blockedFile)
        try TestConstants.corrupt.write(to: blocked, atomically: true, encoding: .utf8)
        let failing = ControlStore(storage: WorkspaceStorage(file: blocked.appendingPathComponent(ControlConstants.stateFile)), preferences: preferences)
        TestSupport.check(!failing.save(note, for: TestConstants.project) && failing.notes(for: TestConstants.project).isEmpty, TestConstants.checkStoreFailedSave)
        try await dependabotChecks(root, preferences: preferences)
        print(TestConstants.storePassed + String(TestSupport.count))
    }

    /// Checks the register, Git remote selection and project scoping without contacting GitHub.
    /// - Parameters:
    ///   - root: Disposable test folder.
    ///   - preferences: Isolated repository preferences.
    /// - Returns: Nothing; reports assertion and fixture failures.
    private static func dependabotChecks(_ root: URL, preferences: UserDefaults) async throws {
        let repository = root.appendingPathComponent("alerts")
        for folder in ["PublicProject", "PrivateProject", "PrivateProjectSibling"] {
            try FileManager.default.createDirectory(at: repository.appendingPathComponent(folder),
                withIntermediateDirectories: true)
        }
        let readme = """
        ## Projects

        | Project | Professional scope |
        | --- | --- |
        | [Same name](PublicProject/) | <ul><li><strong>Repository:</strong> [Public Mirror](https://github.com/owner/public-mirror)</li></ul> |
        | [Same name](PrivateProject/) | <ul><li><strong>Repository:</strong> N/A</li></ul> |
        | [Sibling](PrivateProjectSibling/) | <ul><li><strong>Repository:</strong> N/A</li></ul> |
        """
        try readme.write(to: repository.appendingPathComponent(ControlConstants.readme), atomically: true, encoding: .utf8)
        try TestFixtures.git(["init"], in: repository)
        try TestFixtures.git(["remote", "add", "shared", "git@github.com:owner/private.git"], in: repository)
        let store = ControlStore(storage: WorkspaceStorage(file: repository.appendingPathComponent(ControlConstants.stateFile)),
                                 preferences: preferences)
        await store.reload(URL(fileURLWithPath: repository.path, isDirectory: true))
        guard let projects = store.snapshot?.projects, projects.count == 3 else {
            TestSupport.fail("Read alert sources from the fixture register")
        }
        let publicProject = projects[0]
        let privateProject = projects[1]
        TestSupport.check(publicProject.name == privateProject.name && publicProject.id != privateProject.id,
            "Same-name projects retain separate alert identities")
        let shared = GitActivityReader.gitHubRepository(repository)
        TestSupport.check(shared?.name == "owner/private", "Resolve the sole GitHub remote without an origin")
        var consultedShared = false
        guard let publicSource = DependabotSource.resolve(listed: publicProject.alertRepository, folder: "PublicProject", shared: {
            consultedShared = true
            return shared
        }), let privateSource = DependabotSource.resolve(listed: privateProject.alertRepository, folder: "PrivateProject", shared: {
            shared
        }) else { TestSupport.fail("Resolve both Dependabot sources") }
        TestSupport.check(publicSource.repository.name == "owner/public-mirror" && publicSource.folder == nil && !consultedShared,
            "Read only the public mirror when the private checkout also has the project")
        TestSupport.check(privateSource.repository.name == "owner/private" && privateSource.folder == "PrivateProject",
            "Use exact manifest scope for a project in the shared repository")
        TestSupport.check(DependabotSource.resolve(listed: nil, folder: "Unlinked", shared: { nil }) == nil,
            "No GitHub source is a distinct state")
        TestSupport.check(GitHubRepository(remote: "https://github.com.example/owner/project") == nil
            && GitHubRepository(remote: "https://github.com/owner/project/security") == nil
            && GitHubRepository(remote: "https://token@github.com/owner/project") == nil,
            "Reject off-host, deep or credential-bearing repository addresses")

        let first = #"{"number":1,"state":"open","dependency":{"package":{"ecosystem":"npm","name":"fixture"},"manifest_path":"PrivateProject/package-lock.json"},"security_advisory":{"summary":"Synthetic finding","severity":"medium"},"security_vulnerability":{"severity":"high","first_patched_version":{"identifier":"3.0.1"}}}"#
        let second = first.replacingOccurrences(of: #""number":1"#, with: #""number":2"#)
            .replacingOccurrences(of: "PrivateProject/package", with: "PrivateProjectSibling/package")
        let fixed = first.replacingOccurrences(of: #""number":1"#, with: #""number":3"#)
            .replacingOccurrences(of: #""state":"open""#, with: #""state":"fixed""#)
        let pages = Data("[[\(first),\(second)],[\(fixed),\(first)]]".utf8)
        let screenStore = ControlStore(storage: WorkspaceStorage(file: repository.appendingPathComponent(ControlConstants.stateFile)),
            preferences: preferences, readAlerts: { try DependabotAlerts.decode(pages, for: $0) })
        await screenStore.reload(repository)
        let screens: [(String, DependabotSource, [Int])] = [
            (publicProject.id, publicSource, [1, 2, 3]),
            (privateProject.id, privateSource, [1, 3]),
            (repository.path, DependabotSource(repository: privateSource.repository, folder: nil), [1, 2, 3])
        ]
        for (key, source, ids) in screens {
            screenStore.selection = key
            await screenStore.refreshAlerts(for: screenStore.selectedProject)
            let state = screenStore.alerts[key]
            let sourceURL = "https://github.com/" + source.repository.name
            TestSupport.check(state?.source == source && state?.alerts?.map(\.id) == ids,
                              "Load \(source.repository.name) alerts for \(source.folder ?? key.split(separator: "/").last.map(String.init) ?? key)")
            let chosen = screenStore.snapshot?.alertSource(for: screenStore.selectedProject)?.repository
            TestSupport.check(chosen == state?.source?.repository && chosen?.url?.absoluteString == sourceURL
                && chosen?.alertsURL?.appendingPathComponent("1").absoluteString == sourceURL + "/security/dependabot/1",
                "Use the same GitHub repository for the card, alerts header and alert number")
        }
        TestSupport.check(RepositoryTab.allCases.map(\.label) == [ControlConstants.overview, ControlConstants.vulnerabilities,
            ControlConstants.repositoryHistory, ControlConstants.commitActivity], "Place Vulnerabilities before Repository history")
        TestSupport.check(screenStore.alerts[privateProject.id]?.alerts?.map(\.id) == [1, 3],
                          "Repository screen alerts do not replace a project's filtered list")
        guard let snapshot = screenStore.snapshot else { TestSupport.fail(TestConstants.checkStoreLoading) }
        try TestFixtures.git(["remote", "set-url", "shared", "https://github.com/owner/new-checkout"], in: repository)
        TestSupport.check(RepositoryReader.fingerprint(snapshot) != snapshot.fingerprint,
                          "A changed checkout GitHub remote triggers a reload")
        await screenStore.reload(repository)
        TestSupport.check(screenStore.alerts[repository.path] == nil && screenStore.alerts[privateProject.id] == nil
            && screenStore.alerts[publicProject.id]?.source == publicSource,
            "A changed remote clears the checkout-scoped lists and leaves the public list")
        try TestFixtures.git(["remote", "remove", "shared"], in: repository)
        await screenStore.reload(repository)
        await screenStore.refreshAlerts(for: nil)
        TestSupport.check(screenStore.alerts[repository.path]?.isUnlinked == true
            && screenStore.snapshot?.alertSource(for: privateProject) == nil,
            "An unlinked checkout has no repository-wide alerts or fallback project link")
        try TestFixtures.git(["remote", "add", "shared", "git@github.com:owner/private.git"], in: repository)
        let privateAlerts = try DependabotAlerts.decode(pages, for: privateSource)
        TestSupport.check(privateAlerts.map(\.id) == [1, 3], "Exclude sibling manifests and deduplicate pages")
        TestSupport.check(privateAlerts.first?.severityLabel == ControlConstants.severityHigh
            && privateAlerts.first?.securityVulnerability?.firstPatchedVersion?.identifier == "3.0.1",
            "Show GitHub severity and fix")
        TestSupport.check(try DependabotAlerts.decode(pages, for: publicSource).map(\.id) == [1, 2, 3],
            "Standalone repository alerts need no monorepo path prefix")
        TestSupport.check(try DependabotAlerts.decode(Data("[[]]".utf8), for: privateSource).isEmpty,
            "A successful empty page returns an empty list")
        TestSupport.checkThrows("An API error cannot be displayed as an empty result") {
            _ = try DependabotAlerts.decode(Data(#"{"message":"Forbidden"}"#.utf8), for: privateSource)
        }
        alertFailureChecks(publicSource, alert: first)
        try alertOverviewChecks(publicSource)
        await alertKeepingChecks(repository, project: publicProject, sibling: privateProject, list: privateAlerts)
    }

    /// Checks synthetic CLI results, including an error after a valid page.
    /// - Parameters:
    ///   - source: The fixture repository.
    ///   - alert: One valid JSON alert.
    /// - Returns: Nothing; reports mismatched classifications or incomplete-response acceptance.
    private static func alertFailureChecks(_ source: DependabotSource, alert: String) {
        let cases: [(Int32, String, Bool, String)] = [
            (4, "", true, ControlConstants.alertsTimeout),
            (4, "", false, ControlConstants.alertsSignedOut),
            (1, #"[{"message":"Bad credentials","status":"401"}]"#, false, ControlConstants.alertsSignedOut),
            (1, #"[{"message":"RATE LIMIT","status":"429"}]"#, false, ControlConstants.alertsLimit),
            (1, #"[{"message":"Rate limit","status":"403"}]"#, false, ControlConstants.alertsLimit),
            (1, #"[{"message":"Dependabot alerts are disabled for this repository.","status":"403"}]"#, false, ControlConstants.alertsDisabled),
            (1, #"[{"message":"You are not authorized to perform this operation.","status":"403"}]"#, false, ControlConstants.alertsNoAccess),
            (1, #"[{"message":"Not found","status":"404"}]"#, false, ControlConstants.alertsNotFound),
            (1, #"[{"message":"Down","status":"500"}]"#, false, ControlConstants.alertsUnavailable),
            (1, "[]", false, ControlConstants.alertsUnreachable)
        ]
        for (status, body, timeout, expected) in cases {
            let failure = DependabotAlerts.failure(status: status, answer: Data(body.utf8), timedOut: timeout)
            TestSupport.check(failure.message == expected && failure.recovery != nil, "Classify \(expected)")
            TestSupport.check(failure.command == (expected == ControlConstants.alertsSignedOut ? "gh auth login" : nil),
                              "Offer a command only for a signed-out CLI")
        }
        let partial = Data("[[\(alert)],{\"message\":\"Not found\",\"status\":\"404\"}]".utf8)
        do {
            _ = try DependabotAlerts.response(status: 1, answer: partial, timedOut: false, source: source)
            TestSupport.fail("Reject a valid first page when a later page fails")
        } catch {
            TestSupport.check((error as? ControlFailure)?.message == ControlConstants.alertsNotFound,
                              "Classify an error after a valid page without returning alerts")
        }
        for body in [Data("invalid".utf8), Data(count: ControlConstants.alertResponseLimit + 1)] {
            do {
                _ = try DependabotAlerts.response(status: 0, answer: body, timedOut: false, source: source)
                TestSupport.fail("Reject undecodable or oversized successful output")
            } catch {
                TestSupport.check((error as? ControlFailure)?.message == ControlConstants.alertsUnreadable,
                                  "Invalid and oversized answers have the unreadable recovery")
            }
        }
    }

    /// Checks all advice variants, grouping keys, fix routes and version comparisons.
    /// - Parameter source: The source used to decode invented alerts.
    /// - Returns: Nothing; throws if a synthetic page cannot decode.
    private static func alertOverviewChecks(_ source: DependabotSource) throws {
        let direct = DependabotAlert.Dependency(package: .init(ecosystem: "npm", name: "fixture"),
            manifestPath: "package-lock.json", relationship: "direct", versionRequirement: "= 1.2.3")
        let unknownData = Data(#"[[{"number":7,"state":"open","dependency":{"package":{"ecosystem":"rust","name":"unknown"},"version_requirement":"= 1.2.3"},"security_advisory":{"summary":"Invented","severity":"future"},"security_vulnerability":{"severity":"future","first_patched_version":{"identifier":"1.2.4"}}}]]"#.utf8)
        let unknown = try DependabotAlerts.decode(unknownData, for: source)[0]
        TestSupport.check(unknown.installedVersion == "1.2.3" && unknown.dependency.relationship == nil
            && unknown.severity == .unrated, "Decode an equals version, missing relationship and unknown severity")
        let high = DependabotAlert(number: 1, state: "open", dependency: direct,
            securityAdvisory: .init(summary: "Invented", severity: "medium"),
            securityVulnerability: .init(severity: "high", firstPatchedVersion: .init(identifier: "1.10.0")))
        let peer = DependabotAlert(number: 2, state: high.state, dependency: direct, securityAdvisory: high.securityAdvisory,
            securityVulnerability: .init(severity: "high", firstPatchedVersion: .init(identifier: "1.9.9")))
        let unpatched = DependabotAlert(number: 3, state: "open", dependency: direct,
            securityAdvisory: .init(summary: "Invented", severity: "low"), securityVulnerability: nil)
        let otherManifest = DependabotAlert.Dependency(package: direct.package, manifestPath: "nested/package-lock.json",
            relationship: "transitive", versionRequirement: "1.3.0")
        let transitive = DependabotAlert(number: 4, state: "open", dependency: otherManifest,
            securityAdvisory: high.securityAdvisory, securityVulnerability: high.securityVulnerability)
        let anotherEcosystem = DependabotAlert(number: 5, state: "open",
            dependency: .init(package: .init(ecosystem: "other", name: "fixture"), manifestPath: direct.manifestPath,
                              relationship: nil, versionRequirement: nil),
            securityAdvisory: high.securityAdvisory, securityVulnerability: nil)
        let closed = DependabotAlert(number: 6, state: "fixed", dependency: direct,
            securityAdvisory: high.securityAdvisory, securityVulnerability: nil)
        let grouped = AlertOverview([unknown, unpatched, high, peer, transitive, anotherEcosystem, closed])
        TestSupport.check(grouped.multipleManifests && grouped.groups.map { $0.alerts.map(\.number) } == [[2, 1, 3], [4], [5], [7]],
                          "Group by ecosystem, name and path and order groups and alerts by severity")
        TestSupport.check(grouped.groups[0].fixedVersion == "1.10.0", "Pick the greatest patched version")
        TestSupport.check(grouped.groups.map(\.route) == [.partial, .transitive, .none, .unknown]
            && AlertOverview([high]).groups.first?.route == .direct, "Distinguish all five fix routes")
        for (earlier, later) in [("16.3.8", "16.4.1"), ("1.9.9", "1.10.0"), ("2.0.0-beta.2", "2.0.0"),
                                 ("2.0.0-beta.2", "2.0.0-beta.10")] {
            TestSupport.check(AlertOverview.versionPrecedes(earlier, later) && !AlertOverview.versionPrecedes(later, earlier),
                              "Version \(earlier) precedes \(later)")
        }
        TestSupport.check(!AlertOverview.versionPrecedes("2", "2.0.0") && !AlertOverview.versionPrecedes("2.0.0", "2"),
                          "Missing numeric components equal zero")
        let cases: [(AlertOverview, String, String)] = [
            (.init([]), "Nothing open", "GitHub lists no alerts for this selection."),
            (.init([closed], stale: true), "Nothing open at the last check", "1 alert closed so far."),
            (.init([high]), "1 open alert, high", "It’s in fixture. Update this dependency in the manifest where it’s declared."),
            (.init([transitive]), "1 open alert, high", "It’s in fixture. Another package brings it in and must allow the new version."),
            (.init([unknown]), "1 open alert, unrated", "It’s in unknown. A fixed version is out."),
            (.init([unpatched]), "1 open alert, low", "It’s in fixture. No fixed version has been released yet."),
            (.init([high, peer]), "2 open alerts, all high", "All from one package, fixture. Update this dependency in the manifest where it’s declared."),
            (.init([high, unpatched]), "2 open alerts, 1 high", "All from one package, fixture. The newest fix covers only some of these alerts."),
            (.init([high, unknown]), "2 open alerts, 1 high", "2 packages affected. Start with fixture."),
            (.init([unpatched, anotherEcosystem]), "2 open alerts, 1 medium", "2 packages affected. No fixed versions have been released yet.")
        ]
        for (overview, title, advice) in cases {
            TestSupport.check(overview.title == title && overview.advice.leading + (overview.advice.package ?? "")
                + overview.advice.trailing == advice, "Show the expected title and advice for \(advice)")
        }
        TestSupport.check(grouped.closedCount == 1 && grouped.closedLines.first?.outcomes == "1 fixed",
                          "Keep closed counts separate from the open groups")
    }

    /// Holds individual reads to exercise refresh state, cancellation and source replacement.
    /// - Parameters:
    ///   - root: A disposable repository and preference location.
    ///   - project: The project whose source can be replaced.
    ///   - sibling: A separate project in the same root.
    ///   - list: A successful nonempty response.
    /// - Returns: Nothing; reports a state transition that loses, mixes, or resurrects alerts.
    private static func alertKeepingChecks(_ root: URL, project: ProjectRecord, sibling: ProjectRecord,
                                           list: [DependabotAlert]) async {
        let started = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let replaced = DispatchSemaphore(value: 0)
        let oldRepository = project.alertRepository
        let store = ControlStore(storage: WorkspaceStorage(file: root.appendingPathComponent(ControlConstants.stateFile)),
            preferences: TestSupport.preferences(in: root), readAlerts: { source in
                if source.repository != oldRepository {
                    replaced.signal()
                    return []
                }
                started.signal()
                guard release.wait(timeout: .now() + TestConstants.storeWaitSeconds) == .success else {
                    throw ControlFailure(message: ControlConstants.alertsUnreachable)
                }
                return list
            })
        await store.reload(root)
        let initial = Task { await store.refreshAlerts(for: project) }
        await awaitAlertRead(started)
        TestSupport.check(store.alerts[project.id]?.isLoading == true && store.alerts[project.id]?.alerts == nil,
                          "Start a first check without inventing an empty list")
        await store.refreshAlerts(for: project)
        await store.refreshAlerts(for: sibling)
        TestSupport.check(store.alerts[sibling.id]?.alerts?.isEmpty == true && store.alerts[project.id]?.alerts == nil,
                          "Check once per project without blocking a sibling")
        initial.cancel()
        release.signal()
        await initial.value
        let time = store.alerts[project.id]?.checkedAt
        TestSupport.check(time != nil && store.alerts[project.id]?.alerts?.map(\.id) == list.map(\.id),
                          "Keep success even when the tab's task was cancelled")
        let failed = Task { await store.refreshAlerts(for: project) }
        await awaitAlertRead(started)
        TestSupport.check(store.alerts[project.id]?.isLoading == true && store.alerts[project.id]?.checkedAt == time
            && store.alerts[project.id]?.alerts?.count == list.count, "Keep list and time while refreshing")
        await failed.value
        TestSupport.check(store.alerts[project.id]?.failure?.message == ControlConstants.alertsUnreachable
            && store.alerts[project.id]?.checkedAt == time && store.alerts[project.id]?.alerts?.count == list.count,
                          "Only the failure changes when a refresh fails")
        let recovered = Task { await store.refreshAlerts(for: project) }
        await awaitAlertRead(started)
        TestSupport.check(store.alerts[project.id]?.isLoading == true && store.alerts[project.id]?.failure != nil
            && store.alerts[project.id]?.checkedAt == time, "Starting a retry preserves the last error and time")
        release.signal()
        await recovered.value
        TestSupport.check(store.alerts[project.id]?.failure == nil && store.alerts[project.id]?.checkedAt != time
            && store.alerts[project.id]?.alerts?.map(\.id) == list.map(\.id),
                          "A successful refresh of the same source clears its error and advances the check time")
        let older = Task { await store.refreshAlerts(for: project) }
        await awaitAlertRead(started)
        var replacement = project
        replacement.alertRepository = GitHubRepository(remote: "https://github.com/example/replacement")
        await store.refreshAlerts(for: replacement)
        await awaitAlertRead(replaced)
        release.signal()
        await older.value
        TestSupport.check(store.alerts[project.id]?.source?.repository == replacement.alertRepository
            && store.alerts[project.id]?.failure == nil && store.alerts[project.id]?.alerts?.isEmpty == true
            && store.alerts[project.id]?.checkedAt != nil, "Replace the source and ignore a superseded answer")
        let abandoned = Task { await store.refreshAlerts(for: project) }
        await awaitAlertRead(started)
        TestSupport.check(store.alerts[project.id]?.alerts == nil && store.alerts[project.id]?.checkedAt == nil,
                          "Drop the last list and time before reading another source")
        await store.reload(root.deletingLastPathComponent().appendingPathComponent(TestConstants.secondRepository))
        release.signal()
        await abandoned.value
        TestSupport.check(store.alerts.isEmpty, "Changing repository folders clears the list and invalidates late answers")
    }

    /// Waits off the main actor for the injected synchronous reader.
    /// - Parameter signal: The reader's start signal.
    /// - Returns: Nothing; fails if the expected reader never starts.
    private static func awaitAlertRead(_ signal: DispatchSemaphore) async {
        let started = await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                continuation.resume(returning: signal.wait(timeout: .now() + TestConstants.storeWaitSeconds) == .success)
            }
        }
        TestSupport.check(started, TestConstants.checkReaderStarted)
    }

    /// Confirms that store publication preserves the complete activity supplied by the repository reader.
    /// - Parameters:
    ///   - root: Disposable selected repository.
    ///   - storage: Isolated local state.
    ///   - preferences: Isolated repository preference.
    /// - Returns: Nothing; terminates if activity is discarded or recalculated.
    private static func activityPublishingCheck(_ root: URL, storage: WorkspaceStorage, preferences: UserDefaults) async {
        let expected = CommitActivity(years: [CommitActivityYear(year: 2026,
            months: Array(repeating: 1, count: ControlConstants.monthCount))], totalCount: 12, available: true)
        let result = RepositorySnapshot(root: root.resolvingSymlinksInPath().standardizedFileURL,
            projects: [], history: [], readAt: Date(), fingerprint: [], commitActivity: expected)
        let store = ControlStore(storage: storage, preferences: preferences, readRepository: { _ in result })
        await store.reload(root)
        TestSupport.check(store.snapshot?.commitActivity == expected, TestConstants.checkActivityStore)
    }

    /// Preserves project identity and notes while root-owned classification changes over stale content.
    /// - Parameters:
    ///   - root: Disposable repository.
    ///   - storage: Isolated note storage.
    ///   - preferences: Isolated repository preferences.
    /// - Returns: Nothing; fails if project-content recovery masks authoritative root metadata, and throws when a
    ///   fixture folder or README cannot be written.
    private static func classificationRecoveryCheck(_ root: URL, storage: WorkspaceStorage, preferences: UserDefaults) async throws {
        let readme = root.appendingPathComponent(ControlConstants.readme)
        let projectReadme = root.appendingPathComponent(TestConstants.project).appendingPathComponent(ControlConstants.readme)
        try FileManager.default.createDirectory(at: projectReadme.deletingLastPathComponent(), withIntermediateDirectories: true)
        try TestConstants.classifiedRoot.write(to: readme, atomically: true, encoding: .utf8)
        try TestConstants.mappedReadme.write(to: projectReadme, atomically: true, encoding: .utf8)
        let store = ControlStore(storage: storage, preferences: preferences)
        await store.reload(root)
        guard let project = store.snapshot?.projects.first else { TestSupport.fail(TestConstants.checkClassification) }
        store.selection = project.id
        let existingNotes = store.notes(for: project.id)
        let note = WorkNote(text: TestConstants.title + ControlConstants.newline + TestConstants.detail)
        TestSupport.check(store.save(note, for: project.id), TestConstants.checkSyncNotes)
        try TestConstants.invalidMappings[0].write(to: projectReadme, atomically: true, encoding: .utf8)
        try TestConstants.classifiedRoot.replacingOccurrences(of: TestConstants.managementCategory, with: TestConstants.renamedCategory)
            .replacingOccurrences(of: TestConstants.readmeDriven, with: TestConstants.hostedAI)
            .write(to: readme, atomically: true, encoding: .utf8)
        await store.reload(root)
        TestSupport.check(store.selectedProject?.isStale == true && store.selectedProject?.architecture.isEmpty == false
            && store.selectedProject?.classification.category == TestConstants.renamedCategory
            && store.selectedProject?.classification.technologies == [TestConstants.swiftUI, TestConstants.hostedAI], TestConstants.checkClassificationStale)
        TestSupport.check(store.selection == project.id && store.notes(for: project.id) == existingNotes + [note], TestConstants.checkSyncNotes)
        try TestConstants.mappedRoot.write(to: readme, atomically: true, encoding: .utf8)
        await store.reload(root)
        TestSupport.check(store.selectedProject?.isStale == true && store.selectedProject?.classification == ProjectClassification(),
            TestConstants.checkClassificationStale)
        TestSupport.check(store.selection == project.id && store.notes(for: project.id) == existingNotes + [note], TestConstants.checkSyncNotes)
    }

    /// Keeps failures isolated while applying valid edits, removals, and source recovery.
    /// - Parameters:
    ///   - root: Disposable repository.
    ///   - storage: Isolated local notes.
    ///   - preferences: Isolated preferences.
    /// - Returns: Nothing; fails if stale state or local data is mishandled, and throws when a fixture README cannot
    ///   be written or removed.
    private static func sourceRecoveryChecks(_ root: URL, storage: WorkspaceStorage, preferences: UserDefaults) async throws {
        let readme = root.appendingPathComponent(ControlConstants.readme)
        let projectReadme = root.appendingPathComponent(TestConstants.project).appendingPathComponent(ControlConstants.readme)
        try TestConstants.mappedRoot.write(to: readme, atomically: true, encoding: .utf8)
        try TestConstants.mappedReadme.write(to: projectReadme, atomically: true, encoding: .utf8)
        let store = ControlStore(storage: storage, preferences: preferences)
        await store.reload(root)
        guard let project = store.snapshot?.projects.first else { TestSupport.fail(TestConstants.checkMappedRoot) }
        store.selection = project.id
        let note = WorkNote(text: TestConstants.title + ControlConstants.newline + TestConstants.detail)
        TestSupport.check(store.save(note, for: project.id), TestConstants.checkSyncNotes)
        try TestConstants.invalidMappings[0].write(to: projectReadme, atomically: true, encoding: .utf8)
        try TestConstants.mappedRoot.replacingOccurrences(of: TestConstants.repositoryOverview, with: TestConstants.updatedRepositoryOverview)
            .write(to: readme, atomically: true, encoding: .utf8)
        await store.reload(root)
        TestSupport.check(store.selectedProject?.isStale == true && store.selectedProject?.sourceWarning == ControlConstants.mappingFailure
            && store.selectedProject?.architecture.isEmpty == false, TestConstants.checkStaleProject)
        TestSupport.check(store.snapshot?.overview.first?.text == TestConstants.updatedRepositoryOverview, TestConstants.checkIndependentSync)
        TestSupport.check(store.selection == project.id && store.notes(for: project.id) == [note], TestConstants.checkSyncNotes)
        try FileManager.default.removeItem(at: projectReadme)
        await store.reload(root)
        TestSupport.check(store.selectedProject?.isStale == true && store.selectedProject?.readmeAvailable == false,
              TestConstants.checkStaleProject)
        try TestConstants.mappedWithoutArchitecture.write(to: projectReadme, atomically: true, encoding: .utf8)
        await store.reload(root)
        TestSupport.check(store.selectedProject?.architecture.isEmpty == true && store.selectedProject?.isStale == false
            && store.selectedProject?.sourceWarning == nil, TestConstants.checkProjectRecovery)
        await store.reload(root.appendingPathComponent(TestConstants.external))
        TestSupport.check(store.syncFailure == nil && store.error != nil && store.selectedProject?.id == project.id,
              TestConstants.checkWrongRootWarning)
        try TestConstants.invalidMappings[0].write(to: readme, atomically: true, encoding: .utf8)
        await store.reload(root)
        TestSupport.check(store.syncFailure != nil && store.selectedProject?.id == project.id, TestConstants.checkStaleRoot)
        try TestConstants.mappedRoot.replacingOccurrences(of: TestConstants.mappedProjectRow,
            with: TestConstants.mappedProjectRow + TestConstants.mappedSecondRow)
            .write(to: readme, atomically: true, encoding: .utf8)
        await store.reload(root)
        TestSupport.check(store.syncFailure == nil && store.snapshot?.projects.count == 2, TestConstants.checkMappedRoot)
        try TestConstants.mappedRoot.replacingOccurrences(of: TestConstants.mappedProjectRow, with: ControlConstants.empty)
            .write(to: readme, atomically: true, encoding: .utf8)
        await store.reload(root)
        TestSupport.check(store.snapshot?.projects.map(\.id) == [project.id] && store.snapshot?.projects.first?.isRegistered == false
            && store.selection == project.id, TestConstants.checkEmptyRegister)
        TestSupport.check(store.notes(for: project.id) == [note], TestConstants.checkSyncNotes)
        try TestConstants.rootReadme.write(to: readme, atomically: true, encoding: .utf8)
        try TestConstants.projectReadme.write(to: projectReadme, atomically: true, encoding: .utf8)
    }

    /// Holds a poll across a repository switch to exercise the main-actor handoff deterministically.
    /// - Parameters:
    ///   - root: Disposable parent.
    ///   - storage: Isolated notes.
    ///   - preferences: Isolated preferences.
    /// - Returns: Nothing; fails if the old poll is queued after the user's newer selection, and throws when a
    ///   fixture cannot be written or the wait between the two reads is cancelled.
    private static func pollingRaceCheck(_ root: URL, storage: WorkspaceStorage, preferences: UserDefaults) async throws {
        let base = root.appendingPathComponent(TestConstants.raceDirectory)
        let oldRoot = base.appendingPathComponent(TestConstants.project)
        let newRoot = base.appendingPathComponent(TestConstants.secondRepository)
        for folder in [oldRoot, newRoot] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try TestConstants.mappedRoot.write(to: folder.appendingPathComponent(ControlConstants.readme), atomically: true, encoding: .utf8)
        }
        let pollStarted = DispatchSemaphore(value: 0)
        let pollRelease = DispatchSemaphore(value: 0)
        let readStarted = DispatchSemaphore(value: 0)
        let readRelease = DispatchSemaphore(value: 0)
        let store = ControlStore(storage: storage, preferences: preferences, fingerprintRepository: { _ in
            pollStarted.signal()
            _ = pollRelease.wait(timeout: .now() + TestConstants.storeWaitSeconds)
            return []
        }, readRepository: { url in
            if url == newRoot {
                readStarted.signal()
                _ = readRelease.wait(timeout: .now() + TestConstants.storeWaitSeconds)
            }
            return try RepositoryReader.load(url)
        })
        await store.reload(oldRoot)
        let observer = Task { await store.observe() }
        let polling = await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                continuation.resume(returning: pollStarted.wait(timeout: .now() + TestConstants.storeWaitSeconds) == .success)
            }
        }
        TestSupport.check(polling, TestConstants.checkPollingRace)
        let switchTask = Task { await store.reload(newRoot) }
        let switching = await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                continuation.resume(returning: readStarted.wait(timeout: .now() + TestConstants.storeWaitSeconds) == .success)
            }
        }
        TestSupport.check(switching, TestConstants.checkPollingRace)
        pollRelease.signal()
        try await Task.sleep(for: .milliseconds(250))
        readRelease.signal()
        await switchTask.value
        observer.cancel()
        await observer.value
        TestSupport.check(store.snapshot?.root == newRoot.resolvingSymlinksInPath().standardizedFileURL, TestConstants.checkPollingRace)
    }

    /// Exercises automatic recovery when the remembered root README initially cannot be read.
    /// - Parameters:
    ///   - root: Disposable parent.
    ///   - storage: Isolated notes.
    ///   - preferences: Isolated preferences.
    /// - Returns: Nothing; terminates on a retry-lifecycle regression, and throws when the fixture cannot be
    ///   written or the wait for recovery is cancelled.
    private static func initialRecoveryCheck(_ root: URL, storage: WorkspaceStorage, preferences: UserDefaults) async throws {
        let repository = root.appendingPathComponent(TestConstants.alias)
        try FileManager.default.createDirectory(at: repository, withIntermediateDirectories: true)
        preferences.set(repository.path, forKey: ControlConstants.folderPreference)
        let store = ControlStore(storage: storage, preferences: preferences)
        await store.reload(repository)
        TestSupport.check(store.snapshot == nil && store.syncFailure != nil, TestConstants.checkInitialRecovery)
        let observer = Task { await store.observe() }
        try TestConstants.mappedRoot.write(to: repository.appendingPathComponent(ControlConstants.readme), atomically: true, encoding: .utf8)
        let deadline = ContinuousClock.now.advanced(by: .seconds(TestConstants.storeWaitSeconds))
        while store.snapshot == nil && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(TestConstants.storePollMilliseconds))
        }
        observer.cancel()
        await observer.value
        TestSupport.check(store.snapshot?.projects.count == 1 && store.syncFailure == nil, TestConstants.checkInitialRecovery)
    }

    /// Keeps parent and child selections stable across repository refreshes.
    /// - Parameters:
    ///   - root: Disposable repository.
    ///   - storage: Isolated state.
    ///   - preferences: Isolated preferences.
    /// - Returns: Nothing; terminates on a navigation-state regression.
    private static func navigationChecks(_ root: URL, storage: WorkspaceStorage, preferences: UserDefaults) async {
        let store = ControlStore(storage: storage, preferences: preferences)
        await store.reload(root)
        let parent = root.resolvingSymlinksInPath().standardizedFileURL.path
        TestSupport.check(store.selection == parent && store.selectedProject == nil, TestConstants.checkRepositorySelection)
        let child = store.snapshot?.projects.first?.id
        store.selection = child
        await store.reload(root)
        TestSupport.check(child != nil && store.selectedProject?.id == child, TestConstants.checkProjectSelection)
        store.selection = parent
        await store.reload(root)
        TestSupport.check(store.selection == parent && store.selectedProject == nil, TestConstants.checkRepositorySelection)
        store.selection = TestConstants.external
        await store.reload(root)
        TestSupport.check(store.selection == parent, TestConstants.checkSelectionFallback)
    }

    /// Reproduces an edit between snapshot parsing and delivery to the main actor.
    /// - Parameters:
    ///   - root: Disposable repository.
    ///   - storage: Isolated workspace file.
    ///   - preferences: Isolated preference suite.
    /// - Returns: Nothing; fails if polling misses the concurrent edit, and throws when the fixture cannot be
    ///   written or the wait for the refresh is cancelled.
    private static func refreshCheck(_ root: URL, storage: WorkspaceStorage, preferences: UserDefaults) async throws {
        let folder = root.appendingPathComponent(TestConstants.project)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let readme = folder.appendingPathComponent(ControlConstants.readme)
        try TestConstants.projectReadme.write(to: readme, atomically: true, encoding: .utf8)
        let mutation = DispatchSemaphore(value: 0)
        mutation.signal()
        let store = ControlStore(storage: storage, preferences: preferences, readRepository: { url in
            let snapshot = try RepositoryReader.load(url)
            if mutation.wait(timeout: .now()) == .success {
                try TestConstants.updatedReadme.write(to: readme, atomically: true, encoding: .utf8)
            }
            return snapshot
        })
        await store.reload(root)
        let observer = Task { await store.observe() }
        let deadline = ContinuousClock.now.advanced(by: .seconds(TestConstants.storeWaitSeconds))
        while store.snapshot?.projects.first?.introduction != TestConstants.updatedIntroduction && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(TestConstants.storePollMilliseconds))
        }
        observer.cancel()
        await observer.value
        TestSupport.check(store.snapshot?.projects.first?.introduction == TestConstants.updatedIntroduction, TestConstants.checkConcurrentRefresh)
    }

    /// Checks manual fallback resolution and automatic precedence without executing applications.
    /// - Parameters:
    ///   - root: Disposable repository.
    ///   - storage: Isolated workspace file.
    ///   - preferences: Isolated preference suite.
    /// - Returns: Nothing; fails if launch-target selection changes the safety or fallback contract, and throws
    ///   when the fixture repository cannot be read or an app fixture or the workspace file cannot be written or
    ///   removed.
    private static func applicationChecks(_ root: URL, storage: WorkspaceStorage, preferences: UserDefaults) throws {
        var project = try RepositoryReader.load(root).projects[0]
        let manual = try TestFixtures.application(in: root, name: TestConstants.external)
        var state = WorkspaceState()
        state.applications[project.id] = manual.path
        try storage.save(state)
        let store = ControlStore(storage: storage, preferences: preferences)
        TestSupport.check(store.application(for: project) == manual, TestConstants.checkManualApp)
        let automatic = try TestFixtures.application(in: project.folder, name: project.name)
        project.applications = [automatic]
        TestSupport.check(store.application(for: project) == automatic, TestConstants.checkAutomaticApp)
        store.clearApplication(for: project.id)
        TestSupport.check(try storage.load().applications[project.id] == nil && FileManager.default.fileExists(atPath: manual.path), TestConstants.checkClearApp)
        try storage.save(state)
        try FileManager.default.removeItem(at: automatic)
        try FileManager.default.removeItem(at: manual)
        let stale = ControlStore(storage: storage, preferences: preferences)
        TestSupport.check(stale.application(for: project) == nil, TestConstants.checkStaleApp)
    }

    /// Refuses a detected-menu choice whose bundle became a link to an app outside the project after the
    /// snapshot, without opening anything.
    /// - Parameters:
    ///   - root: Disposable repository whose first project owns the replaced bundle.
    ///   - storage: Isolated workspace file.
    ///   - preferences: Isolated preference suite.
    /// - Returns: Nothing; fails if the stale detected choice is accepted as a launch target, and throws when an
    ///   app fixture or its link cannot be created or removed.
    private static func launchGuardCheck(_ root: URL, storage: WorkspaceStorage, preferences: UserDefaults) async throws {
        let store = ControlStore(storage: storage, preferences: preferences)
        await store.reload(root)
        guard var project = store.snapshot?.projects.first else { TestSupport.fail(TestConstants.checkLaunchGuard) }
        let detected = try TestFixtures.application(in: project.folder, name: TestConstants.replacedApp)
        let elsewhere = try TestFixtures.application(in: root, name: TestConstants.elsewhereApp)
        project.applications = [detected]
        try FileManager.default.removeItem(at: detected)
        try FileManager.default.createSymbolicLink(at: detected, withDestinationURL: elsewhere)
        store.launch(project, selectedApp: detected)
        TestSupport.check(store.error == ControlConstants.invalidApplication, TestConstants.checkLaunchGuard)
        try FileManager.default.removeItem(at: detected)
        try FileManager.default.removeItem(at: elsewhere)
    }
}
