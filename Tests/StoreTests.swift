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
        let store = ControlStore(storage: storage, preferences: preferences, readRepository: { url in
            if url == firstRoot {
                started.signal()
                guard release.wait(timeout: .now() + TestConstants.storeWaitSeconds) == .success else {
                    throw ControlFailure(message: TestConstants.checkReaderStarted)
                }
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
        let privateAlerts = try DependabotAlerts.decode(pages, for: privateSource)
        TestSupport.check(privateAlerts.map(\.id) == [1, 3], "Exclude sibling manifests and deduplicate pages")
        TestSupport.check(privateAlerts.first?.severityLabel == ControlConstants.severityHigh
            && privateAlerts.first?.securityVulnerability?.firstPatchedVersion?.identifier == "3.0.1"
            && privateAlerts.last?.statusLabel == ControlConstants.vulnerabilityFixed, "Show GitHub severity, fix and status")
        TestSupport.check(try DependabotAlerts.decode(pages, for: publicSource).map(\.id) == [1, 2, 3],
            "Standalone repository alerts need no monorepo path prefix")
        TestSupport.check(try DependabotAlerts.decode(Data("[[]]".utf8), for: privateSource).isEmpty,
            "A successful empty page returns an empty list")
        TestSupport.checkThrows("An API error cannot be displayed as an empty result") {
            _ = try DependabotAlerts.decode(Data(#"{"message":"Forbidden"}"#.utf8), for: privateSource)
        }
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
