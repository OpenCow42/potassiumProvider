import Combine
#if os(macOS)
import FileProvider
#endif
import Foundation
import OSLog
import PotassiumProviderCore
import Security

struct ProviderDriveKey: Hashable, Sendable {
    let accountIdentifier: String
    let driveID: Int
}

enum ProviderDriveAction: Equatable, Sendable {
    case addingToFiles
    case removingFromFiles
    case enablingKnownFolders
    case disablingKnownFolders
    case showingInFiles
    case syncingNow
}

private enum PendingEncryptedVaultActivation {
    case create(accountIdentifier: String, drive: KDriveDriveSummary)
    case recoveryKit(
        accountIdentifier: String,
        drive: KDriveDriveSummary,
        recoveryKitText: String
    )
    case iCloud(
        accountIdentifier: String,
        drive: KDriveDriveSummary,
        vaultID: VaultIdentifier
    )
}

@MainActor
final class PotassiumProviderAppModel: ObservableObject {
    private static let log = ProviderLog.app
    static let encryptedVaultRiskWarningDelaySeconds: TimeInterval = 5

    private(set) var lastDriveDiscoveryErrorClass: ProviderDiagnosticErrorClass?
    private(set) var lastDriveDiscoveryErrorCode: Int?

    @Published private(set) var accounts: [ProviderAccount] = []
    @Published private(set) var drivesByAccountIdentifier: [String: [KDriveDriveSummary]] = [:]
    @Published private(set) var domains: [ProviderDomainConfiguration] = []
    @Published private(set) var isConnecting = false
    @Published private(set) var loadingDriveAccountIdentifiers: Set<String> = []
    @Published private(set) var knownFolderSyncStatesByConfigurationIdentifier: [String: ProviderKnownFolderSyncState] = [:]
    @Published private(set) var domainTransitionConfigurationIdentifiers: Set<String> = []
    @Published private(set) var activeDriveActions: [ProviderDriveKey: ProviderDriveAction] = [:]
    @Published private(set) var isReloadingStoredState = false
    @Published private(set) var pendingVaultProvisioning: PendingVaultProvisioning?
    @Published private(set) var vaultSetupStep: VaultSetupStep?
    @Published private(set) var vaultSetupOutcome = VaultSetupOutcome()
    @Published private(set) var cloudAccessCandidatesByDriveID:
        [Int: [VaultCloudAccessCandidate]] = [:]
    @Published private(set) var cloudAccessStatusesByVaultID:
        [VaultIdentifier: VaultCloudAccessStatus] = [:]
    @Published private(set) var localKeyStatusesByVaultID:
        [VaultIdentifier: VaultLocalKeyStatus] = [:]
    @Published private(set) var knownFolderPreflightsByDomainIdentifier:
        [String: KnownFolderPreflight] = [:]
    @Published private(set) var knownFolderTransferPhasesByDomainIdentifier:
        [String: KnownFolderTransferPhase] = [:]
    @Published private(set) var vaultUXPreferencesByVaultID:
        [VaultIdentifier: VaultUXPreferences] = [:]
    @Published private(set) var encryptedVaultsEnabled: Bool
    @Published private(set) var encryptedVaultICloudKeychainEnabled: Bool
    @Published private(set) var placementStatesByConfigurationIdentifier: [String: ProviderDomainPlacementState] = [:]
    @Published var preservedDataLocation: ProviderPreservedDataLocation?
    @Published private(set) var statusMessage: String?
    @Published private(set) var stabilityLabPreflightResult: StabilityLabPreflightResult?
    @Published private(set) var isPerformingStabilityLabOperation = false
    @Published private(set) var activeStabilityRunID: UUID?
    @Published var errorMessage: String?
    @Published var manualAccessToken = ""
    @Published var selectedDriveIDs: [String: Int] = [:]
    @Published var manualDriveIDs: [String: String] = [:]
    @Published var manualDriveNames: [String: String] = [:]

    private let accountStore: any ProviderAccountStoring
    private let domainStore: any DomainConfigurationStoring
    private let tokenStore: any OAuthTokenStoring
    private let oauthAuthenticator: any KDriveOAuthAuthenticating
    private let domainRegistrar: any ProviderDomainRegistering
    private let relocationJournalStore: any ProviderDomainRelocationJournaling
    private let externalVolumeSelector: any ProviderExternalVolumeSelecting
    private let snapshotStore: (any KDriveSnapshotStoring)?
    private let injectedEventStore: (any KDriveProviderEventStoring)?
    private let defaultEventStore: (any KDriveProviderEventStoring)?
    private let fileProviderFactory: (String) -> any KDriveFileProviding
    private let objectStoreFactory: (Int, String) -> any KDriveObjectStoreProviding
    private let vaultKeyStore: any VaultKeyStoring
    private let vaultDeviceIdentityStore: any VaultDeviceIdentityStoring
    private let vaultCloudAccessStore: any VaultCloudAccessStoring
    private let vaultUserPresenceAuthorizer: any VaultUserPresenceAuthorizing
    private let vaultUXDefaults: UserDefaults
    private let computerNameProvider: @Sendable () throws -> String
    private let currentUptime: () -> TimeInterval
    private var pendingVaultAccountIdentifier: String?
    private var pendingVaultDriveID: Int?
    private var pendingVaultDriveName: String?
    private var pendingVaultActivation: PendingEncryptedVaultActivation?
    private var vaultRiskWarningStartedAtUptime: TimeInterval?
    private var automaticallyLoadedDriveAccountIdentifiers: Set<String> = []
    private var fileProviderDomainChangeCancellable: AnyCancellable?

    var stabilityLabConfiguration: ProviderDomainConfiguration? {
        domains.first { $0.purpose == .stabilityLab }
    }

    private var eventStore: (any KDriveProviderEventStoring)? {
        if let injectedEventStore {
            return injectedEventStore
        }
        if ProviderRuntimeProfile.current == .stability {
            return Self.makeDefaultEventStore()
        }
        return defaultEventStore
    }

    init(
        accountStore: (any ProviderAccountStoring)? = nil,
        domainStore: (any DomainConfigurationStoring)? = nil,
        tokenStore: (any OAuthTokenStoring)? = nil,
        oauthAuthenticator: (any KDriveOAuthAuthenticating)? = nil,
        domainRegistrar: (any ProviderDomainRegistering)? = nil,
        relocationJournalStore: (any ProviderDomainRelocationJournaling)? = nil,
        externalVolumeSelector: (any ProviderExternalVolumeSelecting)? = nil,
        snapshotStore: (any KDriveSnapshotStoring)? = nil,
        eventStore: (any KDriveProviderEventStoring)? = nil,
        automaticallyReloadStoredState: Bool = true,
        initialAccounts: [ProviderAccount] = [],
        initialDrivesByAccountIdentifier: [String: [KDriveDriveSummary]] = [:],
        initialDomains: [ProviderDomainConfiguration] = [],
        initialPlacementStatesByConfigurationIdentifier: [String: ProviderDomainPlacementState] = [:],
        fileProviderFactory: ((String) -> any KDriveFileProviding)? = nil,
        objectStoreFactory: @escaping (Int, String) -> any KDriveObjectStoreProviding = {
            PotassiumKDriveObjectStore(driveID: $0, bearerToken: $1)
        },
        vaultKeyStore: (any VaultKeyStoring)? = nil,
        vaultDeviceIdentityStore: (any VaultDeviceIdentityStoring)? = nil,
        vaultCloudAccessStore: (any VaultCloudAccessStoring)? = nil,
        vaultUserPresenceAuthorizer: (any VaultUserPresenceAuthorizing)? = nil,
        vaultUXDefaults: UserDefaults? = nil,
        encryptedVaultsEnabled: Bool = UserDefaults.standard.bool(
            forKey: ProviderConstants.encryptedVaultFeatureFlag
        ),
        encryptedVaultICloudKeychainEnabled: Bool = UserDefaults.standard.bool(
            forKey: ProviderConstants.encryptedVaultICloudKeychainFeatureFlag
        ),
        computerNameProvider: @escaping @Sendable () throws -> String = { try KDriveMachineNamespaceName.current() },
        currentUptime: @escaping () -> TimeInterval = {
            ProcessInfo.processInfo.systemUptime
        }
    ) {
        self.accountStore = accountStore ?? Self.makeDefaultAccountStore()
        self.domainStore = domainStore ?? Self.makeDefaultDomainStore()
        self.tokenStore = tokenStore ?? KeychainOAuthTokenStore(accessGroup: ProviderConstants.keychainAccessGroup)
        self.oauthAuthenticator = oauthAuthenticator ?? KDriveOAuthWebAuthenticator()
        self.domainRegistrar = domainRegistrar ?? FileProviderDomainRegistrar()
        self.relocationJournalStore = relocationJournalStore ?? Self.makeDefaultRelocationJournalStore()
        self.externalVolumeSelector = externalVolumeSelector ?? ProviderExternalVolumeSelectionService()
        self.snapshotStore = snapshotStore ?? Self.makeDefaultSnapshotStore()
        let resolvedEventStore = eventStore ?? Self.makeDefaultEventStore()
        self.injectedEventStore = eventStore
        self.defaultEventStore = resolvedEventStore
        if let injectedRecorder = eventStore as? any ProviderDiagnosticRecording {
            self.fileProviderFactory = fileProviderFactory ?? { token in
                PotassiumKDriveService(
                    bearerToken: token,
                    diagnosticRecorder: injectedRecorder,
                    diagnosticSource: .app
                )
            }
        } else {
            self.fileProviderFactory = fileProviderFactory ?? { token in
                PotassiumKDriveService(
                    bearerToken: token,
                    diagnosticRecorder: Self.makeDefaultEventStore()
                        as? any ProviderDiagnosticRecording,
                    diagnosticSource: .app
                )
            }
        }
        self.objectStoreFactory = objectStoreFactory
        let defaultVaultKeyStore = KeychainVaultKeyStore(
            accessGroup: ProviderConstants.keychainAccessGroup
        )
        self.vaultKeyStore = vaultKeyStore ?? defaultVaultKeyStore
        self.vaultDeviceIdentityStore = vaultDeviceIdentityStore
            ?? (vaultKeyStore as? any VaultDeviceIdentityStoring)
            ?? defaultVaultKeyStore
        self.vaultCloudAccessStore = vaultCloudAccessStore
            ?? KeychainVaultCloudAccessStore(
                accessGroup: ProviderConstants.keychainAccessGroup
            )
        self.vaultUserPresenceAuthorizer = vaultUserPresenceAuthorizer
            ?? LocalAuthenticationVaultUserPresenceAuthorizer()
        self.vaultUXDefaults = vaultUXDefaults
            ?? UserDefaults(
                suiteName: ProviderConstants.appGroupIdentifier
            )
            ?? .standard
        self.encryptedVaultsEnabled = encryptedVaultsEnabled
        self.encryptedVaultICloudKeychainEnabled =
            encryptedVaultICloudKeychainEnabled
        self.computerNameProvider = computerNameProvider
        self.currentUptime = currentUptime
        accounts = initialAccounts
        drivesByAccountIdentifier = initialDrivesByAccountIdentifier
        domains = initialDomains
        placementStatesByConfigurationIdentifier = initialPlacementStatesByConfigurationIdentifier
        isReloadingStoredState = automaticallyReloadStoredState
        statusMessage = initialAccounts.isEmpty
            ? "No accounts connected."
            : "Loaded \(initialAccounts.count) account\(initialAccounts.count == 1 ? "" : "s")."
        observeFileProviderDomainChanges()
        if automaticallyReloadStoredState {
            Task { await reloadStoredState() }
        }
    }

    var isConnected: Bool {
        accounts.isEmpty == false
    }

    var providerEventStore: (any KDriveProviderEventStoring)? {
        eventStore
    }

    var snapshotStatisticsProvider: (any KDriveSnapshotStatisticsProviding)? {
        snapshotStore as? any KDriveSnapshotStatisticsProviding
    }

    var providerEventStatisticsProvider: (any KDriveProviderEventStatisticsProviding)? {
        eventStore as? any KDriveProviderEventStatisticsProviding
    }

    func account(accountIdentifier: String) -> ProviderAccount? {
        accounts.first { $0.accountIdentifier == accountIdentifier }
    }

    func drives(for accountIdentifier: String) -> [KDriveDriveSummary] {
        drivesByAccountIdentifier[accountIdentifier] ?? []
    }

    func hasCompletedDriveDiscovery(for accountIdentifier: String) -> Bool {
        drivesByAccountIdentifier[accountIdentifier] != nil
    }

    func domains(for accountIdentifier: String) -> [ProviderDomainConfiguration] {
        domains.filter { $0.accountIdentifier == accountIdentifier }
    }

    func isLoadingDrives(for accountIdentifier: String) -> Bool {
        loadingDriveAccountIdentifiers.contains(accountIdentifier)
    }

    func canLoadDrives(for accountIdentifier: String) -> Bool {
        account(accountIdentifier: accountIdentifier) != nil && isLoadingDrives(for: accountIdentifier) == false
    }

    func loadDrivesForAccountsIfPossible() async {
        for account in accounts {
            await loadDrivesIfPossible(accountIdentifier: account.accountIdentifier)
        }
    }

    func canAddDomain(for accountIdentifier: String) -> Bool {
        resolvedDriveDraft(accountIdentifier: accountIdentifier) != nil
    }

    func isConfigured(accountIdentifier: String, driveID: Int) -> Bool {
        domains.contains { $0.accountIdentifier == accountIdentifier && $0.driveID == driveID }
    }

    func knownFolderSyncState(for configuration: ProviderDomainConfiguration) -> ProviderKnownFolderSyncState {
        knownFolderSyncStatesByConfigurationIdentifier[configuration.configurationIdentifier] ?? .unavailable
    }

    func knownFolderPreflight(
        for configuration: ProviderDomainConfiguration
    ) -> KnownFolderPreflight? {
        knownFolderPreflightsByDomainIdentifier[configuration.domainIdentifier]
    }

    func knownFolderTransferPhase(
        for configuration: ProviderDomainConfiguration
    ) -> KnownFolderTransferPhase {
        knownFolderTransferPhasesByDomainIdentifier[
            configuration.domainIdentifier
        ] ?? .idle
    }

    func cloudAccessCandidates(driveID: Int) -> [VaultCloudAccessCandidate] {
        cloudAccessCandidatesByDriveID[driveID] ?? []
    }

    func cloudAccessStatus(
        for configuration: ProviderDomainConfiguration
    ) -> VaultCloudAccessStatus {
        guard let vaultID = configuration.vault?.vaultIdentifier else {
            return .disabled
        }
        return cloudAccessStatusesByVaultID[vaultID] ?? .disabled
    }

    func vaultSetupNeedsAttention(
        for configuration: ProviderDomainConfiguration
    ) -> Bool {
        guard let vaultID = configuration.vault?.vaultIdentifier else {
            return false
        }
        return vaultUXPreferencesByVaultID[vaultID]?.onboardingVersion
            != VaultUXPreferences.currentOnboardingVersion
    }

    func localKeyStatus(
        for configuration: ProviderDomainConfiguration
    ) -> VaultLocalKeyStatus {
        guard let vaultID = configuration.vault?.vaultIdentifier else {
            return .missing
        }
        return localKeyStatusesByVaultID[vaultID] ?? .missing
    }

    func isChangingKnownFolderSync(for configuration: ProviderDomainConfiguration) -> Bool {
        domainTransitionConfigurationIdentifiers.contains(configuration.configurationIdentifier)
    }

    func knownFolderRemotePath(for configuration: ProviderDomainConfiguration) -> String {
        let state = knownFolderSyncState(for: configuration)
        if configuration.knownFolderLayout == .legacyPrivate, state != .inactive {
            return "/Private"
        }
        guard let namespaceName = try? computerNameProvider() else {
            return "/Private/<this Mac>"
        }
        return "/Private/\(namespaceName)"
    }

    func activeDriveAction(for key: ProviderDriveKey) -> ProviderDriveAction? {
        activeDriveActions[key]
    }

    func isPerformingDriveAction(for accountIdentifier: String) -> Bool {
        activeDriveActions.keys.contains { $0.accountIdentifier == accountIdentifier }
    }

    func isPerformingDomainAction(_ domainIdentifier: String) -> Bool {
        guard let configuration = domains.first(where: { $0.domainIdentifier == domainIdentifier }) else {
            return false
        }
        return activeDriveActions[driveKey(for: configuration)] != nil
    }

    func placementState(for configuration: ProviderDomainConfiguration) -> ProviderDomainPlacementState {
        placementStatesByConfigurationIdentifier[configuration.configurationIdentifier] ?? .registering
    }

    func isTransitioning(_ configuration: ProviderDomainConfiguration) -> Bool {
        domainTransitionConfigurationIdentifiers.contains(configuration.configurationIdentifier)
    }

    func canMutate(_ configuration: ProviderDomainConfiguration) -> Bool {
        guard isTransitioning(configuration) == false else { return false }
        switch placementState(for: configuration) {
        case .connected:
            return true
        case .authenticationRequired, .volumeUnavailable, .registering, .moving, .needsRepair:
            return false
        }
    }

    func selectExternalVolume() async -> ProviderExternalVolume? {
        do {
            let volume = try await externalVolumeSelector.selectExternalVolume()
            errorMessage = nil
            return volume
        } catch {
            errorMessage = "Could not inspect the external drive: \(error.localizedDescription)"
            statusMessage = nil
            return nil
        }
    }

    func selectedDriveID(for accountIdentifier: String) -> Int? {
        selectedDriveIDs[accountIdentifier]
    }

    func setSelectedDriveID(_ driveID: Int?, for accountIdentifier: String) {
        selectedDriveIDs[accountIdentifier] = driveID
        refreshDraftFromSelectedDrive(accountIdentifier: accountIdentifier)
    }

    func manualDriveID(for accountIdentifier: String) -> String {
        manualDriveIDs[accountIdentifier] ?? ""
    }

    func setManualDriveID(_ driveID: String, for accountIdentifier: String) {
        manualDriveIDs[accountIdentifier] = driveID
    }

    func manualDriveName(for accountIdentifier: String) -> String {
        manualDriveNames[accountIdentifier] ?? ""
    }

    func setManualDriveName(_ driveName: String, for accountIdentifier: String) {
        manualDriveNames[accountIdentifier] = driveName
    }

    func acknowledgePreservedData(_ location: ProviderPreservedDataLocation) async {
        do {
            try await relocationJournalStore.acknowledgePreservedData(id: location.id)
            if preservedDataLocation == nil || preservedDataLocation?.id == location.id {
                preservedDataLocation = try await relocationJournalStore.pendingPreservedData().first
            }
        } catch {
            errorMessage = "Could not update the reminder for preserved local data."
        }
    }

    func reloadStoredState() async {
        isReloadingStoredState = true
        defer { isReloadingStoredState = false }

        do {
            try await migrateLegacyStateIfNeeded()
            accounts = try await accountStore.allAccounts()
            let synchronizedState = try await synchronizedDomainConfigurations()
            domains = synchronizedState.configurations
            try await refreshDomainSystemStates()
            await refreshVaultAccessState()
            seedDraftState()

            if let synchronizationError = synchronizedState.registrationError {
                errorMessage = "Could not refresh Finder domain names: \(synchronizationError.localizedDescription)"
                statusMessage = nil
                await recordAppFailure(
                    kind: .domainManagement,
                    summary: "Could not refresh File Provider domain registration.",
                    error: synchronizationError,
                    category: .fileProvider
                )
            } else {
                errorMessage = nil
                statusMessage = accounts.isEmpty ? "No accounts connected." : "Loaded \(accounts.count) account\(accounts.count == 1 ? "" : "s")."
            }
        } catch {
            await recordAppFailure(
                kind: .runtimeLoading,
                summary: "Could not load saved provider state.",
                error: error,
                category: .storage
            )
            errorMessage = "Could not load saved provider state: \(error.localizedDescription)"
            statusMessage = nil
        }
        #if os(macOS)
        if preservedDataLocation == nil {
            do {
                preservedDataLocation = try await relocationJournalStore.pendingPreservedData().first
            } catch {
                if errorMessage == nil { errorMessage = "Could not load reminders for preserved local data." }
            }
        }
        #endif
    }

    func connectWithOAuth() async {
        isConnecting = true
        errorMessage = nil
        statusMessage = "Opening Infomaniak login."
        defer { isConnecting = false }

        do {
            let token = try await oauthAuthenticator.authenticate()
            let account = try await createAccount(authenticationKind: .oauth, token: token)
            statusMessage = "Connected \(account.displayName). Loading kDrives."
            await loadDrives(accountIdentifier: account.accountIdentifier)
        } catch {
            await recordAppFailure(
                kind: .authentication,
                summary: "Could not connect with Infomaniak.",
                error: error,
                category: .authentication
            )
            errorMessage = "Could not connect with Infomaniak: \(error.localizedDescription)"
            statusMessage = nil
        }
    }

    func saveManualAccessToken() async {
        let accessToken = manualAccessToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard accessToken.isEmpty == false else {
            errorMessage = "Enter an access token before saving."
            statusMessage = nil
            return
        }

        let token = KDriveOAuthToken(
            accessToken: accessToken,
            tokenType: "Bearer",
            refreshToken: nil,
            scope: nil,
            idToken: nil,
            expiresAt: nil
        )

        do {
            let account = try await createAccount(authenticationKind: .manualAccessToken, token: token)
            manualAccessToken = ""
            statusMessage = "Access token saved for \(account.displayName). Loading kDrives."
            await loadDrives(accountIdentifier: account.accountIdentifier)
        } catch {
            await recordAppFailure(
                kind: .authentication,
                summary: "Could not save the access token.",
                error: error,
                category: .authentication
            )
            errorMessage = "Could not save the access token: \(error.localizedDescription)"
            statusMessage = nil
        }
    }

    func loadDrives(accountIdentifier: String) async {
        guard let account = account(accountIdentifier: accountIdentifier) else {
            errorMessage = "Choose an account before loading kDrives."
            statusMessage = nil
            return
        }
        guard loadingDriveAccountIdentifiers.contains(accountIdentifier) == false else {
            return
        }

        lastDriveDiscoveryErrorClass = nil
        lastDriveDiscoveryErrorCode = nil
        loadingDriveAccountIdentifiers.insert(accountIdentifier)
        defer { loadingDriveAccountIdentifiers.remove(accountIdentifier) }

        do {
            let token = try await usableToken(accountIdentifier: accountIdentifier)
            errorMessage = nil

            let discoveredDrives = try await fileProviderFactory(token.accessToken).listDrives()
            let usableDrives = discoveredDrives.filter(\.isUsableInternalDrive)
            drivesByAccountIdentifier[accountIdentifier] = usableDrives
            await refreshVaultAccessState()
            if selectedDriveIDs[accountIdentifier] == nil ||
                usableDrives.contains(where: { $0.id == selectedDriveIDs[accountIdentifier] }) == false {
                selectedDriveIDs[accountIdentifier] = usableDrives.first?.id
            }
            refreshDraftFromSelectedDrive(accountIdentifier: accountIdentifier)
            statusMessage = usableDrives.isEmpty
                ? "No usable kDrives found for \(account.displayName)."
                : "Loaded \(usableDrives.count) usable kDrive\(usableDrives.count == 1 ? "" : "s") for \(account.displayName)."
        } catch {
            lastDriveDiscoveryErrorClass = ProviderDiagnosticErrorClassifier.classify(error)
            lastDriveDiscoveryErrorCode = KDriveRemoteErrorClassifier.apiRejection(from: error)?.statusCode
            await recordAppFailure(
                kind: .driveDiscovery,
                summary: "Could not load kDrives.",
                error: error,
                category: .api
            )
            errorMessage = "Could not load kDrives. Refresh and try again."
            statusMessage = nil
        }
    }

    func addDomain(accountIdentifier: String) async {
        guard ProviderRuntimeProfile.current == .standard else {
            errorMessage = "The Stability build registers only a verified Stability Lab root. Use the Stability Lab tab."
            statusMessage = nil
            return
        }
        guard let account = account(accountIdentifier: accountIdentifier) else {
            errorMessage = "Choose an account before adding a domain."
            statusMessage = nil
            return
        }
        guard let draft = resolvedDriveDraft(accountIdentifier: accountIdentifier) else {
            errorMessage = "Choose or enter a kDrive before adding a domain."
            statusMessage = nil
            return
        }
        guard isConfigured(accountIdentifier: accountIdentifier, driveID: draft.id) == false else {
            errorMessage = "\(draft.name) is already available in Files for \(account.displayName)."
            statusMessage = nil
            return
        }
        let key = ProviderDriveKey(accountIdentifier: accountIdentifier, driveID: draft.id)
        guard beginDriveAction(.addingToFiles, for: key) else { return }
        defer { endDriveAction(for: key) }

        var savedConfiguration: ProviderDomainConfiguration?
        do {
            let now = Date()
            let configuration = ProviderDomainConfiguration(
                accountIdentifier: accountIdentifier,
                displayName: ProviderDomainConfiguration.finderDisplayName(forDriveName: draft.name),
                driveID: draft.id,
                driveName: draft.name,
                createdAt: now,
                updatedAt: now
            )

            try await domainStore.save(configuration)
            savedConfiguration = configuration
            let synchronizedState = try await synchronizedDomainConfigurations()
            domains = synchronizedState.configurations
            if let registrationError = synchronizedState.registrationError {
                throw registrationError
            }
            try await refreshDomainSystemStates()
            statusMessage = "Added \(configuration.driveName) to Files."
            errorMessage = nil
        } catch {
            if let savedConfiguration {
                await rollbackFailedDomainAddition(savedConfiguration)
            }
            await recordAppFailure(
                kind: .domainManagement,
                summary: "Could not add the provider domain.",
                error: error,
                category: .fileProvider
            )
            if FileProviderDomainRegistrationDiagnostics
                .applicationExtensionNotFoundError(in: error) != nil {
                errorMessage = FileProviderDomainRegistrationDiagnostics.userFacingMessage
            } else {
                errorMessage = "Could not add the provider domain: \(error.localizedDescription)"
            }
            statusMessage = nil
        }
    }

    func addDomain(accountIdentifier: String, drive: KDriveDriveSummary) async {
        guard canCreateDomain(for: drive) else { return }
        selectedDriveIDs[accountIdentifier] = drive.id
        manualDriveIDs[accountIdentifier] = String(drive.id)
        manualDriveNames[accountIdentifier] = drive.name
        await addDomain(accountIdentifier: accountIdentifier)
    }

    func provisionStabilityLab(
        accountIdentifier: String,
        drive: KDriveDriveSummary
    ) async {
        guard beginStabilityLabOperation() else { return }
        defer { isPerformingStabilityLabOperation = false }

        do {
            try requireStabilityRuntime()
            guard drive.isUsableInternalDrive else {
                throw StabilityLabAppError.driveAccessNotVerified
            }
            let storedConfigurations = try await domainStore.allConfigurations()
            let registeredIdentifiers = try await domainRegistrar.registeredDomainIdentifiers()
            guard storedConfigurations.isEmpty, registeredIdentifiers.isEmpty else {
                throw StabilityLabAppError.domainIsolationRequired
            }

            let token = try await usableToken(accountIdentifier: accountIdentifier)
            let remote = fileProviderFactory(token.accessToken)
            let coordinator = StabilityLabRemoteCoordinator(remote: remote)
            let privateParentID = try await KDrivePrivateDirectoryResolver.resolveFileID(
                driveID: drive.id, rootFileID: ProviderConstants.defaultRootFileID, remote: remote
            )
            let provisioned = try await coordinator.provision(
                driveID: drive.id,
                driveRootFileID: ProviderConstants.defaultRootFileID,
                privateParentFileID: privateParentID,
                registeredDomainsProvider: { [weak self] in
                    guard let self else { throw StabilityLabAppError.domainIsolationRequired }
                    return try await self.provisioningDomainEvidence()
                }
            )
            let now = Date()
            let configuration = ProviderDomainConfiguration(
                accountIdentifier: accountIdentifier,
                displayName: "Potassium Stability Lab",
                driveID: provisioned.driveID,
                driveName: drive.name,
                rootFileID: provisioned.rootFileID,
                knownFolderLayout: .machineNamespace,
                encryptionMode: .legacyPlaintext,
                purpose: .stabilityLab,
                stabilityLab: ProviderStabilityLabConfiguration(
                    driveRootFileID: provisioned.driveRootFileID,
                    markerFileID: provisioned.ownershipMarkerFileID,
                    ownershipMarker: provisioned.ownershipMarker
                ),
                createdAt: now,
                updatedAt: now
            )

            // Persist ownership evidence before registering the domain. If
            // registration fails, keep the record so the remote root never
            // becomes an untracked automatic-cleanup candidate.
            try await domainStore.save(configuration)
            domains = try await domainStore.allConfigurations()
            do {
                let finalStoredConfigurations = try await domainStore.allConfigurations()
                let finalRegisteredIdentifiers = try await domainRegistrar.registeredDomainIdentifiers()
                guard finalStoredConfigurations == [configuration],
                      finalRegisteredIdentifiers.isEmpty else {
                    throw StabilityLabAppError.domainIsolationRequired
                }
                try await domainRegistrar.addDomain(for: configuration)
            } catch {
                throw StabilityLabAppError.domainRegistrationFailed
            }
            stabilityLabPreflightResult = nil
            errorMessage = nil
            statusMessage = "Stability Lab provisioned. Verify it before starting a Finder run."
        } catch {
            await refreshDomainListAfterStabilityLabOperation()
#if STABILITY
            print("stability lab failure: type \(String(reflecting: type(of: error))); class \(ProviderDiagnosticErrorClassifier.classify(error).rawValue); code \(KDriveRemoteErrorClassifier.apiRejection(from: error)?.statusCode ?? 0)")
#endif
            errorMessage = stabilityLabMessage(for: error)
            statusMessage = nil
        }
    }

    /// Retry only registration for a previously provisioned, positively identified lab.
    func resumeStabilityLabRegistration() async throws {
        guard beginStabilityLabOperation() else { throw StabilityLabAppError.domainIsolationRequired }
        defer { isPerformingStabilityLabOperation = false }
        let context = try await makeStabilityLabContext(requireRegisteredDomain: false)
        _ = try await context.coordinator.observe(configuration: context.remoteConfiguration)
        let registered = try await domainRegistrar.registeredDomainIdentifiers()
        guard registered.isEmpty || registered == [context.domain.domainIdentifier] else {
            throw StabilityLabAppError.domainIsolationRequired
        }
        if registered.isEmpty { try await domainRegistrar.addDomain(for: context.domain) }
        _ = try await verifyStabilityLabWhileHoldingOperationGate()
    }

    func verifyStabilityLab() async {
        guard beginStabilityLabOperation() else { return }
        defer { isPerformingStabilityLabOperation = false }

        do {
            _ = try await verifyStabilityLabWhileHoldingOperationGate()
            errorMessage = nil
            statusMessage = "Stability Lab ownership, root, marker, and domain isolation are verified."
        } catch {
            stabilityLabPreflightResult = nil
            errorMessage = stabilityLabMessage(for: error)
            statusMessage = nil
        }
    }

    func resetStabilityLab(typedConfirmation: String) async {
        guard beginStabilityLabOperation() else { return }
        defer { isPerformingStabilityLabOperation = false }

        do {
            let runCoordinator = try StabilityRunCoordinator()
            let context = try await makeStabilityLabContext(requireRegisteredDomain: true)
            let confirmation = try StabilityLabResetConfirmation(
                typedPhrase: typedConfirmation,
                marker: context.remoteConfiguration.ownershipMarker
            )
            let result = try await runCoordinator.withInactiveRunLease {
                try await context.coordinator.reset(
                    configuration: context.remoteConfiguration,
                    configuredEncryptionMode: context.domain.encryptionMode,
                    registeredDomainsProvider: { [weak self] in
                        guard let self else { throw StabilityLabAppError.domainIsolationRequired }
                        return try await self.registeredLabDomainEvidence(for: context.domain)
                    },
                    confirmation: confirmation
                )
            }
            stabilityLabPreflightResult = nil
            errorMessage = nil
            statusMessage = "Stability Lab reset completed safely; \(result.trashedImmediateChildCount) immediate item(s) moved to trash. The root and ownership marker were preserved."
        } catch {
            stabilityLabPreflightResult = nil
            errorMessage = stabilityLabMessage(for: error)
            statusMessage = nil
        }
    }

    func startStabilityRun() async {
        guard beginStabilityLabOperation() else { return }
        defer { isPerformingStabilityLabOperation = false }

        do {
            _ = try await verifyStabilityLabWhileHoldingOperationGate()
            let coordinator = try StabilityRunCoordinator()
            let handle = try await coordinator.startRun()
            activeStabilityRunID = handle.runID
            statusMessage = "Stability diagnostics run started."
        } catch {
            stabilityLabPreflightResult = nil
            errorMessage = stabilityLabMessage(for: error)
            statusMessage = nil
        }
    }

    func finishStabilityRun() async {
        guard beginStabilityLabOperation() else { return }
        defer { isPerformingStabilityLabOperation = false }
        do {
            let coordinator = try StabilityRunCoordinator()
            guard let handle = try await coordinator.activeRun() else {
                activeStabilityRunID = nil
                throw StabilityLabAppError.noActiveRun
            }
            try await coordinator.finishRun(
                runID: handle.runID,
                summary: StabilityRunSummary(
                    assertionCount: 0,
                    failedAssertionCount: 0,
                    checkpointCount: 0
                )
            )
            _ = try await coordinator.pruneCompletedRuns()
            activeStabilityRunID = nil
            errorMessage = nil
            statusMessage = "Stability diagnostics run finished and sealed."
        } catch {
            errorMessage = stabilityLabMessage(for: error)
            statusMessage = nil
        }
    }

    /// Begins encrypted-vault onboarding without creating remote objects. The
    /// unsupported-feature warning must remain visible for the configured delay
    /// before `acceptEncryptedVaultRiskAndPrepare` can prepare the vault.
    func prepareEncryptedVault(
        accountIdentifier: String,
        drive: KDriveDriveSummary
    ) async {
        guard canCreateDomain(for: drive) else { return }
        beginEncryptedVaultActivation(.create(
            accountIdentifier: accountIdentifier,
            drive: drive
        ))
    }

    func prepareOpenEncryptedVault(
        accountIdentifier: String,
        drive: KDriveDriveSummary,
        recoveryKitText: String
    ) {
        guard canCreateDomain(for: drive) else { return }
        beginEncryptedVaultActivation(.recoveryKit(
            accountIdentifier: accountIdentifier,
            drive: drive,
            recoveryKitText: recoveryKitText
        ))
    }

    func prepareOpenEncryptedVaultFromICloud(
        accountIdentifier: String,
        drive: KDriveDriveSummary,
        vaultID: VaultIdentifier
    ) {
        guard canCreateDomain(for: drive) else { return }
        guard encryptedVaultICloudKeychainEnabled else {
            errorMessage = "iCloud Keychain vault access is disabled until its security review is complete."
            return
        }
        beginEncryptedVaultActivation(.iCloud(
            accountIdentifier: accountIdentifier,
            drive: drive,
            vaultID: vaultID
        ))
    }

    private func beginEncryptedVaultActivation(
        _ activation: PendingEncryptedVaultActivation
    ) {
        guard encryptedVaultsEnabled else {
            errorMessage = "Encrypted vaults are disabled until the format passes the configured security-review gate."
            statusMessage = nil
            return
        }
        guard pendingVaultProvisioning == nil, vaultSetupStep == nil else {
            errorMessage = "Finish or cancel the current vault setup first."
            return
        }
        pendingVaultActivation = activation
        switch activation {
        case .create(let accountIdentifier, let drive),
             .recoveryKit(let accountIdentifier, let drive, _),
             .iCloud(let accountIdentifier, let drive, _):
            pendingVaultAccountIdentifier = accountIdentifier
            pendingVaultDriveID = drive.id
            pendingVaultDriveName = drive.name
        }
        vaultRiskWarningStartedAtUptime = currentUptime()
        vaultSetupStep = .unsupportedRiskWarning
        vaultSetupOutcome = VaultSetupOutcome()
        errorMessage = nil
        statusMessage = "Read and acknowledge the unsupported encrypted-vault data-loss warning."
    }

    /// Creates the randomized remote vault only after the mandatory warning
    /// delay. No domain is registered and no key is committed to the Keychain
    /// until `confirmEncryptedVault` succeeds.
    func acceptEncryptedVaultRiskAndPrepare() async {
        guard vaultSetupStep == .unsupportedRiskWarning,
              let warningStartedAt = vaultRiskWarningStartedAtUptime,
              currentUptime() - warningStartedAt
                >= Self.encryptedVaultRiskWarningDelaySeconds else {
            errorMessage = "Wait five seconds before continuing with this unsupported feature."
            return
        }
        guard let activation = pendingVaultActivation else {
            errorMessage = "There is no pending encrypted vault setup."
            return
        }
        vaultRiskWarningStartedAtUptime = nil
        switch activation {
        case .create(let accountIdentifier, let drive):
            await prepareNewEncryptedVaultAfterRiskAcceptance(
                accountIdentifier: accountIdentifier,
                drive: drive
            )
        case .recoveryKit(let accountIdentifier, let drive, let recoveryKitText):
            await openEncryptedVaultAfterRiskAcceptance(
                accountIdentifier: accountIdentifier,
                drive: drive,
                recoveryKitText: recoveryKitText
            )
        case .iCloud(let accountIdentifier, let drive, let vaultID):
            await openEncryptedVaultFromICloudAfterRiskAcceptance(
                accountIdentifier: accountIdentifier,
                drive: drive,
                vaultID: vaultID
            )
        }
    }

    private func prepareNewEncryptedVaultAfterRiskAcceptance(
        accountIdentifier: String,
        drive: KDriveDriveSummary
    ) async {
        let driveID = drive.id
        let key = ProviderDriveKey(accountIdentifier: accountIdentifier, driveID: driveID)
        guard beginDriveAction(.addingToFiles, for: key) else { return }
        defer { endDriveAction(for: key) }

        do {
            let token = try await usableToken(accountIdentifier: accountIdentifier)
            let service = VaultProvisioningService(
                objectStore: objectStoreFactory(driveID, token.accessToken),
                keyStore: vaultKeyStore
            )
            let pending = try await service.prepareNewVault(driveID: driveID)
            pendingVaultProvisioning = pending
            vaultSetupStep = .overview
            vaultSetupOutcome = VaultSetupOutcome()
            errorMessage = nil
            statusMessage = "Review encrypted-vault protection before saving the recovery kit."
        } catch {
            vaultSetupStep = .unsupportedRiskWarning
            vaultRiskWarningStartedAtUptime =
                currentUptime() - Self.encryptedVaultRiskWarningDelaySeconds
            errorMessage = "Could not prepare the encrypted vault: \(error.localizedDescription)"
            statusMessage = nil
        }
    }

    func confirmEncryptedVault(
        recoveryKitConfirmation: String,
        useICloudKeychain: Bool = false
    ) async {
        guard let pending = pendingVaultProvisioning,
              let accountIdentifier = pendingVaultAccountIdentifier,
              let driveName = pendingVaultDriveName else {
            errorMessage = "There is no pending encrypted vault to confirm."
            return
        }
        let key = ProviderDriveKey(accountIdentifier: accountIdentifier, driveID: pending.driveID)
        guard beginDriveAction(.addingToFiles, for: key) else { return }
        defer { endDriveAction(for: key) }

        do {
            vaultSetupStep = .registering
            let token = try await usableToken(accountIdentifier: accountIdentifier)
            let service = VaultProvisioningService(
                objectStore: objectStoreFactory(pending.driveID, token.accessToken),
                keyStore: vaultKeyStore
            )
            let vaultConfiguration = try await service.confirm(
                pending,
                recoveryKitConfirmation: recoveryKitConfirmation
            )
            try await registerEncryptedDomain(
                accountIdentifier: accountIdentifier,
                driveID: pending.driveID,
                driveName: driveName,
                vaultConfiguration: vaultConfiguration
            )
            guard let configuration = domains.first(where: { configuration in
                configuration.vault?.vaultIdentifier == pending.vaultID
            }) else {
                throw VaultDomainRegistrationError.vaultAlreadyRegistered
            }
            var cloudStatus = VaultCloudAccessStatus.disabled
            if useICloudKeychain {
                guard encryptedVaultICloudKeychainEnabled else {
                    cloudStatus = .unavailable
                    vaultSetupOutcome = VaultSetupOutcome(
                        configuration: configuration,
                        cloudAccessStatus: cloudStatus,
                        recoveryKitVerified: true
                    )
                    clearPendingVault()
                    advanceVaultSetupAfterRegistration(
                        configuration: configuration
                    )
                    statusMessage = "Created the vault. iCloud Keychain convenience remains behind its security-review gate."
                    errorMessage = nil
                    return
                }
                do {
                    try await vaultCloudAccessStore.save(
                        VaultCloudAccessRecord(
                            configuration: vaultConfiguration,
                            driveID: pending.driveID,
                            rootKey: pending.rootKey
                        )
                    )
                    cloudStatus = .available
                } catch {
                    cloudStatus = .unavailable
                }
            }
            vaultSetupOutcome = VaultSetupOutcome(
                configuration: configuration,
                cloudAccessStatus: cloudStatus,
                recoveryKitVerified: true
            )
            clearPendingVault()
            await refreshVaultAccessState()
            advanceVaultSetupAfterRegistration(
                configuration: configuration
            )
            statusMessage = cloudStatus == .unavailable
                ? "Created the encrypted vault. iCloud Keychain setup needs attention."
                : "Created the encrypted vault and added it to Files."
            errorMessage = nil
        } catch {
            vaultSetupStep = .recoveryKit
            errorMessage = "Could not confirm the encrypted vault: \(error.localizedDescription)"
            statusMessage = nil
        }
    }

    func cancelEncryptedVaultProvisioning() async {
        guard let pending = pendingVaultProvisioning,
              let accountIdentifier = pendingVaultAccountIdentifier else {
            finishVaultSetup()
            return
        }
        if let token = try? await usableToken(accountIdentifier: accountIdentifier) {
            let service = VaultProvisioningService(
                objectStore: objectStoreFactory(pending.driveID, token.accessToken),
                keyStore: vaultKeyStore
            )
            await service.cancel(pending)
        }
        clearPendingVault()
        vaultSetupStep = nil
        vaultSetupOutcome = VaultSetupOutcome()
        statusMessage = "Cancelled encrypted-vault setup."
    }

    func setVaultSetupStep(_ step: VaultSetupStep) {
        guard vaultSetupStep != nil else { return }
        vaultSetupStep = step
    }

    func finishVaultSetup() {
        if vaultSetupStep == .complete,
           let configuration = vaultSetupOutcome.configuration {
            saveVaultUXPreferences(
                VaultUXPreferences(
                    desktopDocumentsDeferred:
                        vaultSetupOutcome.desktopDocumentsDeferred
                ),
                configuration: configuration
            )
        }
        clearPendingVault()
        vaultSetupStep = nil
        vaultSetupOutcome = VaultSetupOutcome()
    }

    func resumeVaultSetup(for configuration: ProviderDomainConfiguration) {
        guard configuration.encryptionMode == .opaqueVaultV2,
              let vault = configuration.vault else {
            errorMessage = "The selected domain is not an encrypted vault."
            return
        }
        let preferences = vaultUXPreferencesByVaultID[vault.vaultIdentifier]
        let desktopDocumentsEnabled =
            knownFolderSyncState(for: configuration) == .active
        vaultSetupOutcome = VaultSetupOutcome(
            configuration: configuration,
            cloudAccessStatus:
                cloudAccessStatusesByVaultID[vault.vaultIdentifier]
                ?? .disabled,
            recoveryKitVerified: true,
            desktopDocumentsDeferred:
                preferences?.desktopDocumentsDeferred ?? false,
            desktopDocumentsEnabled: desktopDocumentsEnabled
        )
        #if os(macOS)
        vaultSetupStep = desktopDocumentsEnabled ? .complete : .desktopDocuments
        #else
        vaultSetupStep = .complete
        #endif
        errorMessage = nil
    }

    private func openEncryptedVaultAfterRiskAcceptance(
        accountIdentifier: String,
        drive: KDriveDriveSummary,
        recoveryKitText: String
    ) async {
        let key = ProviderDriveKey(accountIdentifier: accountIdentifier, driveID: drive.id)
        guard beginDriveAction(.addingToFiles, for: key) else { return }
        defer { endDriveAction(for: key) }

        do {
            let token = try await usableToken(accountIdentifier: accountIdentifier)
            let service = VaultProvisioningService(
                objectStore: objectStoreFactory(drive.id, token.accessToken),
                keyStore: vaultKeyStore
            )
            let vaultConfiguration = try await service.openExistingVault(
                recoveryKitText: recoveryKitText,
                expectedDriveID: drive.id
            )
            try await registerEncryptedDomain(
                accountIdentifier: accountIdentifier,
                driveID: drive.id,
                driveName: drive.name,
                vaultConfiguration: vaultConfiguration
            )
            await refreshVaultAccessState()
            vaultSetupOutcome = VaultSetupOutcome(
                configuration: domains.first(where: {
                    $0.vault?.vaultIdentifier == vaultConfiguration.vaultIdentifier
                }),
                cloudAccessStatus: .disabled,
                recoveryKitVerified: true
            )
            clearPendingVault()
            vaultSetupStep = .complete
            statusMessage = "Opened the encrypted vault on this device."
            errorMessage = nil
        } catch {
            vaultRiskWarningStartedAtUptime =
                currentUptime() - Self.encryptedVaultRiskWarningDelaySeconds
            errorMessage = "Could not open the encrypted vault: \(error.localizedDescription)"
            statusMessage = nil
        }
    }

    private func openEncryptedVaultFromICloudAfterRiskAcceptance(
        accountIdentifier: String,
        drive: KDriveDriveSummary,
        vaultID: VaultIdentifier
    ) async {
        let key = ProviderDriveKey(
            accountIdentifier: accountIdentifier,
            driveID: drive.id
        )
        guard beginDriveAction(.addingToFiles, for: key) else { return }
        defer { endDriveAction(for: key) }

        do {
            try await vaultUserPresenceAuthorizer.authorize(
                reason: "Open the encrypted kDrive vault on this device."
            )
            guard let record = try await vaultCloudAccessStore.record(
                vaultID: vaultID
            ) else {
                throw VaultCloudAccessStoreError.malformedRecord
            }
            let token = try await usableToken(accountIdentifier: accountIdentifier)
            let provisioning = VaultProvisioningService(
                objectStore: objectStoreFactory(drive.id, token.accessToken),
                keyStore: vaultKeyStore
            )
            let vaultConfiguration = try await provisioning.openExistingVault(
                cloudAccessRecord: record,
                expectedDriveID: drive.id
            )
            try await registerEncryptedDomain(
                accountIdentifier: accountIdentifier,
                driveID: drive.id,
                driveName: drive.name,
                vaultConfiguration: vaultConfiguration
            )
            await refreshVaultAccessState()
            vaultSetupOutcome = VaultSetupOutcome(
                configuration: domains.first(where: {
                    $0.vault?.vaultIdentifier == vaultConfiguration.vaultIdentifier
                }),
                cloudAccessStatus: .available,
                recoveryKitVerified: true
            )
            clearPendingVault()
            vaultSetupStep = .complete
            statusMessage = "Authenticated the iCloud Keychain record and opened the vault on this device."
            errorMessage = nil
        } catch {
            vaultRiskWarningStartedAtUptime =
                currentUptime() - Self.encryptedVaultRiskWarningDelaySeconds
            errorMessage = "Could not open the vault from iCloud Keychain: \(error.localizedDescription)"
            statusMessage = nil
        }
    }

    func enableICloudKeychainAccess(
        for configuration: ProviderDomainConfiguration
    ) async {
        guard encryptedVaultICloudKeychainEnabled else {
            errorMessage = "iCloud Keychain vault access is behind a separate security-review feature gate."
            return
        }
        guard let vault = configuration.vault else {
            errorMessage = "The selected domain is not an encrypted vault."
            return
        }
        do {
            try await vaultUserPresenceAuthorizer.authorize(
                reason: "Allow trusted Apple devices to open this encrypted vault."
            )
            guard let rootKey = try await vaultKeyStore.loadRootKey(
                vaultID: vault.vaultIdentifier
            ) else {
                throw EncryptedVaultError.missingKey
            }
            if let existing = try await vaultCloudAccessStore.record(
                vaultID: vault.vaultIdentifier
            ) {
                guard existing.keyEpoch <= vault.keyEpoch else {
                    throw VaultProvisioningError.keyEpochMismatch
                }
                if existing.keyEpoch == vault.keyEpoch,
                   existing.rootKey != rootKey {
                    throw VaultCloudAccessStoreError.conflictingRecord
                }
            }
            try await vaultCloudAccessStore.save(
                VaultCloudAccessRecord(
                    configuration: vault,
                    driveID: configuration.driveID,
                    rootKey: rootKey
                )
            )
            await refreshVaultAccessState()
            statusMessage = "Saved an end-to-end encrypted vault access record to iCloud Keychain. Other devices may take a moment to see it."
            errorMessage = nil
        } catch {
            await refreshVaultAccessState()
            errorMessage = "Could not enable iCloud Keychain access: \(error.localizedDescription)"
            statusMessage = nil
        }
    }

    func removeICloudKeychainAccess(
        for configuration: ProviderDomainConfiguration
    ) async {
        guard let vaultID = configuration.vault?.vaultIdentifier else {
            errorMessage = "The selected domain is not an encrypted vault."
            return
        }
        do {
            try await vaultUserPresenceAuthorizer.authorize(
                reason: "Remove this vault access record from iCloud Keychain."
            )
            try await vaultCloudAccessStore.delete(vaultID: vaultID)
            await refreshVaultAccessState()
            statusMessage = "Removed the synchronized iCloud Keychain record. Device-local keys remain available and a full rekey is still required to revoke a lost device."
            errorMessage = nil
        } catch {
            errorMessage = "Could not remove iCloud Keychain access: \(error.localizedDescription)"
            statusMessage = nil
        }
    }

    func restoreVaultKeyFromICloud(
        for configuration: ProviderDomainConfiguration
    ) async {
        guard let vault = configuration.vault else {
            errorMessage = "The selected domain is not an encrypted vault."
            return
        }
        do {
            try await vaultUserPresenceAuthorizer.authorize(
                reason: "Restore this vault key to the current device."
            )
            guard let record = try await vaultCloudAccessStore.record(
                vaultID: vault.vaultIdentifier
            ) else {
                throw VaultCloudAccessStoreError.malformedRecord
            }
            guard record.vaultConfiguration == vault,
                  record.driveID == configuration.driveID else {
                throw VaultProvisioningError.cloudRecordMismatch
            }
            let token = try await usableToken(
                accountIdentifier: configuration.accountIdentifier
            )
            let provisioning = VaultProvisioningService(
                objectStore: objectStoreFactory(
                    configuration.driveID,
                    token.accessToken
                ),
                keyStore: vaultKeyStore
            )
            _ = try await provisioning.openExistingVault(
                cloudAccessRecord: record,
                expectedDriveID: configuration.driveID
            )
            await refreshVaultAccessState()
            try? await domainRegistrar.signalWorkingSet(for: configuration)
            statusMessage = "Authenticated iCloud Keychain and restored the vault key to this device."
            errorMessage = nil
        } catch {
            await refreshVaultAccessState()
            errorMessage = "Could not restore the vault key from iCloud Keychain: \(error.localizedDescription)"
            statusMessage = nil
        }
    }

    func verifyRecoveryKit(
        for configuration: ProviderDomainConfiguration,
        recoveryKitText: String
    ) async {
        guard let vault = configuration.vault else {
            errorMessage = "The selected domain is not an encrypted vault."
            return
        }
        do {
            let token = try await usableToken(
                accountIdentifier: configuration.accountIdentifier
            )
            let provisioning = VaultProvisioningService(
                objectStore: objectStoreFactory(
                    configuration.driveID,
                    token.accessToken
                ),
                keyStore: vaultKeyStore
            )
            try await provisioning.verifyRecoveryKit(
                recoveryKitText,
                expectedConfiguration: vault,
                expectedDriveID: configuration.driveID
            )
            statusMessage = "The recovery kit authenticated this vault."
            errorMessage = nil
        } catch {
            errorMessage = "The recovery kit could not be verified: \(error.localizedDescription)"
            statusMessage = nil
        }
    }

    /// Normal logout and domain removal deliberately retain the device key.
    /// This separate destructive action requires the matching recovery kit and
    /// preserves the rollback checkpoint so a later import can still alarm.
    func forgetVaultKey(
        for configuration: ProviderDomainConfiguration,
        recoveryKitConfirmation: String
    ) async {
        guard let vault = configuration.vault else {
            errorMessage = "The selected domain is not an encrypted vault."
            return
        }
        do {
            let token = try await usableToken(
                accountIdentifier: configuration.accountIdentifier
            )
            let provisioning = VaultProvisioningService(
                objectStore: objectStoreFactory(
                    configuration.driveID,
                    token.accessToken
                ),
                keyStore: vaultKeyStore
            )
            try await provisioning.verifyRecoveryKit(
                recoveryKitConfirmation,
                expectedConfiguration: vault,
                expectedDriveID: configuration.driveID
            )
            try await vaultKeyStore.deleteRootKey(vaultID: vault.vaultIdentifier)
            await refreshVaultAccessState()
            statusMessage = cloudAccessStatusesByVaultID[vault.vaultIdentifier] == .available
                ? "Forgot this device-local key. Restore from iCloud Keychain or use the recovery kit to unlock it again."
                : "Forgot this vault key on this device. The recovery kit is required to unlock it again."
            errorMessage = nil
        } catch {
            errorMessage = "Could not forget the vault key: \(error.localizedDescription)"
            statusMessage = nil
        }
    }

    func addDomain(
        accountIdentifier: String,
        drive: KDriveDriveSummary,
        externalVolume: ProviderExternalVolume
    ) async {
        guard ProviderRuntimeProfile.current == .standard else {
            errorMessage = "The Stability build registers only a verified Stability Lab root. Use the Stability Lab tab."
            statusMessage = nil
            return
        }
        guard canCreateDomain(for: drive) else { return }
        selectedDriveIDs[accountIdentifier] = drive.id
        manualDriveIDs[accountIdentifier] = String(drive.id)
        manualDriveNames[accountIdentifier] = drive.name

        guard account(accountIdentifier: accountIdentifier) != nil else {
            errorMessage = "Choose an account before adding a domain."
            statusMessage = nil
            return
        }
        guard isConfigured(accountIdentifier: accountIdentifier, driveID: drive.id) == false else {
            errorMessage = "\(drive.name) is already available in Files."
            statusMessage = nil
            return
        }
        guard case .eligible = externalVolume.eligibility else {
            errorMessage = "Choose an eligible encrypted APFS drive."
            statusMessage = nil
            return
        }

        let configurationIdentifier = UUID().uuidString
        domainTransitionConfigurationIdentifiers.insert(configurationIdentifier)
        placementStatesByConfigurationIdentifier[configurationIdentifier] = .registering
        defer { domainTransitionConfigurationIdentifiers.remove(configurationIdentifier) }

        var savedConfiguration: ProviderDomainConfiguration?
        do {
            let configuration = try await externalVolumeSelector.withSecurityScopedAccess(
                to: externalVolume
            ) { volumeURL in
                let prepared = try self.domainRegistrar.prepareDomain(
                    configurationIdentifier: configurationIdentifier,
                    domainIdentifier: UUID().uuidString,
                    displayName: ProviderDomainConfiguration.finderDisplayName(forDriveName: drive.name),
                    target: .externalVolume(volumeURL)
                )
                guard let preparedVolumeUUID = prepared.volumeUUID,
                      preparedVolumeUUID == externalVolume.uuid
                else {
                    throw PotassiumProviderAppModelError.externalVolumeIdentityMismatch
                }

                let now = Date()
                let configuration = ProviderDomainConfiguration(
                    configurationIdentifier: configurationIdentifier,
                    domainIdentifier: prepared.domainIdentifier,
                    accountIdentifier: accountIdentifier,
                    displayName: ProviderDomainConfiguration.finderDisplayName(forDriveName: drive.name),
                    driveID: drive.id,
                    driveName: drive.name,
                    storageLocation: .externalVolume(
                        uuid: preparedVolumeUUID,
                        displayName: externalVolume.displayName
                    ),
                    createdAt: now,
                    updatedAt: now
                )
                try await self.domainStore.save(configuration)
                savedConfiguration = configuration
                try await self.domainRegistrar.addPreparedDomain(prepared)
                return configuration
            }

            domains = try await domainStore.allConfigurations()
            try await refreshDomainSystemStates()
            statusMessage = "Added \(configuration.driveName) to Files on \(externalVolume.displayName)."
            errorMessage = nil
        } catch {
            if let savedConfiguration {
                await rollbackFailedDomainAddition(savedConfiguration)
            }
            placementStatesByConfigurationIdentifier[configurationIdentifier] = nil
            await recordAppFailure(
                kind: .domainManagement,
                summary: "Could not add the provider domain on an external drive.",
                error: error,
                category: .fileProvider
            )
            errorMessage = "Could not add the provider domain: \(error.localizedDescription)"
            statusMessage = nil
        }
    }

    func moveDomain(
        _ configuration: ProviderDomainConfiguration,
        toExternalVolume externalVolume: ProviderExternalVolume?
    ) async {
        guard configuration.supportsStorageRelocation else {
            errorMessage = PotassiumProviderAppModelError.unsupportedStorageRelocation.localizedDescription
            statusMessage = nil
            return
        }
        guard configuration.isCompatible(with: .current) else {
            errorMessage = "This domain cannot be managed by this build of Potassium."
            statusMessage = nil
            return
        }

        let targetStorageLocation: ProviderDomainStorageLocation
        if let externalVolume {
            guard case .eligible = externalVolume.eligibility else {
                errorMessage = "Choose an eligible encrypted APFS drive."
                statusMessage = nil
                return
            }
            targetStorageLocation = .externalVolume(
                uuid: externalVolume.uuid,
                displayName: externalVolume.displayName
            )
        } else {
            targetStorageLocation = .onThisMac
        }

        guard targetStorageLocation != configuration.storageLocation else { return }
        guard canMutate(configuration),
              domainTransitionConfigurationIdentifiers.insert(configuration.configurationIdentifier).inserted
        else { return }
        placementStatesByConfigurationIdentifier[configuration.configurationIdentifier] = .moving
        defer { domainTransitionConfigurationIdentifiers.remove(configuration.configurationIdentifier) }

        do {
            if let externalVolume {
                try await externalVolumeSelector.withSecurityScopedAccess(to: externalVolume) { volumeURL in
                    try await self.performDomainMove(
                        configuration,
                        targetStorageLocation: targetStorageLocation,
                        targetVolumeURL: volumeURL
                    )
                }
            } else {
                try await performDomainMove(
                    configuration,
                    targetStorageLocation: targetStorageLocation,
                    targetVolumeURL: nil
                )
            }
        } catch {
            await recordAppFailure(
                kind: .domainManagement,
                summary: "Could not change File Provider storage.",
                error: error,
                category: .fileProvider
            )
            errorMessage = "Could not change storage for \(configuration.driveName): \(error.localizedDescription)"
            statusMessage = nil
        }
    }

    func repairDomain(_ configuration: ProviderDomainConfiguration) async {
        guard configuration.supportsStorageRelocation else {
            errorMessage = PotassiumProviderAppModelError.unsupportedStorageRelocation.localizedDescription
            statusMessage = nil
            return
        }
        guard configuration.isCompatible(with: .current) else {
            errorMessage = "This domain cannot be managed by this build of Potassium."
            statusMessage = nil
            return
        }

        guard domainTransitionConfigurationIdentifiers.insert(configuration.configurationIdentifier).inserted else {
            return
        }
        placementStatesByConfigurationIdentifier[configuration.configurationIdentifier] = .moving
        defer { domainTransitionConfigurationIdentifiers.remove(configuration.configurationIdentifier) }

        do {
            guard var journal = try await relocationJournalStore.journal(
                configurationIdentifier: configuration.configurationIdentifier
            ) else {
                if case .authenticationRequired = placementState(for: configuration) {
                    try await domainRegistrar.reconnectDomain(for: configuration)
                    try await refreshDomainSystemStates()
                    errorMessage = nil
                    return
                }

                let repairJournal = ProviderDomainRelocationJournal(
                    configurationIdentifier: configuration.configurationIdentifier,
                    sourceConfiguration: configuration,
                    targetStorageLocation: configuration.storageLocation,
                    knownFoldersWereActive: false,
                    phase: .needsRepair
                )
                try await relocationJournalStore.save(repairJournal)
                try await registerRepairTarget(from: repairJournal)
                statusMessage = "Repaired File Provider storage for \(configuration.driveName)."
                errorMessage = nil
                return
            }

            let registeredStates = try await domainRegistrar.registeredDomainStates()
            let registeredDomainIdentifiers = Set(registeredStates.map(\.domainIdentifier))
            let currentConfiguration = try await domainStore.configuration(
                configurationIdentifier: configuration.configurationIdentifier
            )

            if journal.phase == .knownFolderReclaimRequired {
                try await reclaimKnownFolders(for: configuration)
                try await relocationJournalStore.remove(
                    configurationIdentifier: configuration.configurationIdentifier
                )
                try await refreshDomainSystemStates()
                statusMessage = "Repaired Desktop and Documents for \(configuration.driveName)."
                errorMessage = nil
                return
            }


            if let currentConfiguration,
               currentConfiguration.domainIdentifier == journal.targetDomainIdentifier,
               registeredDomainIdentifiers.contains(currentConfiguration.domainIdentifier) {
                try await snapshotStore?.removeSnapshots(
                    domainIdentifier: journal.sourceConfiguration.domainIdentifier
                )
                try await eventStore?.removeEvents(
                    domainIdentifier: journal.sourceConfiguration.domainIdentifier
                )
                if journal.knownFoldersWereActive {
                    try await reclaimKnownFolders(for: currentConfiguration)
                }
                try await relocationJournalStore.remove(
                    configurationIdentifier: configuration.configurationIdentifier
                )
                domains = try await domainStore.allConfigurations()
                try await refreshDomainSystemStates()
                statusMessage = "Finished repairing \(configuration.driveName)."
                errorMessage = nil
                return
            }

            if let currentConfiguration,
               currentConfiguration.domainIdentifier == journal.sourceConfiguration.domainIdentifier,
               registeredDomainIdentifiers.contains(journal.sourceConfiguration.domainIdentifier) {
                if journal.knownFoldersWereActive {
                    try await refreshKnownFolderSyncStates()
                    if knownFolderSyncState(for: currentConfiguration) != .active {
                        try await reclaimKnownFolders(for: currentConfiguration)
                    }
                }
                try await relocationJournalStore.remove(
                    configurationIdentifier: configuration.configurationIdentifier
                )
                try await refreshDomainSystemStates()
                statusMessage = "Restored the original storage for \(configuration.driveName)."
                errorMessage = nil
                return
            }

            journal.phase = .needsRepair
            journal.updatedAt = Date()
            try await relocationJournalStore.save(journal)
            try await registerRepairTarget(from: journal)
            statusMessage = "Repaired File Provider storage for \(configuration.driveName)."
            errorMessage = nil
        } catch {
            placementStatesByConfigurationIdentifier[configuration.configurationIdentifier] = .needsRepair(
                error.localizedDescription
            )
            errorMessage = "Could not repair \(configuration.driveName): \(error.localizedDescription)"
            statusMessage = nil
        }
    }

    func removeDomain(_ configuration: ProviderDomainConfiguration) async {
        let key = driveKey(for: configuration)
        guard canMutate(configuration),
              beginDriveAction(.removingFromFiles, for: key),
              domainTransitionConfigurationIdentifiers.insert(configuration.configurationIdentifier).inserted
        else {
            endDriveAction(for: key)
            return
        }
        defer {
            domainTransitionConfigurationIdentifiers.remove(configuration.configurationIdentifier)
            endDriveAction(for: key)
        }

        do {
            try await removeDomainAndLocalState(configuration)
            let synchronizedState = try await synchronizedDomainConfigurations()
            domains = synchronizedState.configurations
            try await refreshDomainSystemStates()
            statusMessage = "Removed \(configuration.displayName) from Files."
            errorMessage = nil
        } catch {
            await recordAppFailure(
                kind: .domainManagement,
                summary: "Could not remove the provider domain.",
                error: error,
                category: .fileProvider
            )
            errorMessage = "Could not remove the provider domain: \(error.localizedDescription)"
            statusMessage = nil
        }
    }

    func prepareKnownFolderSync(
        for configuration: ProviderDomainConfiguration
    ) async {
        #if os(macOS)
        knownFolderTransferPhasesByDomainIdentifier[
            configuration.domainIdentifier
        ] = .preparing
        do {
            let preflight = try await evaluateKnownFolderPreflight(
                for: configuration
            )
            knownFolderPreflightsByDomainIdentifier[
                configuration.domainIdentifier
            ] = preflight
            knownFolderTransferPhasesByDomainIdentifier[
                configuration.domainIdentifier
            ] = preflight.canRequestClaim ? .idle : .attentionRequired
            errorMessage = nil
        } catch {
            knownFolderTransferPhasesByDomainIdentifier[
                configuration.domainIdentifier
            ] = .attentionRequired
            errorMessage = "Could not prepare Desktop and Documents protection: \(error.localizedDescription)"
        }
        #endif
    }

    func enableKnownFolderSync(for configuration: ProviderDomainConfiguration) async {
        #if os(macOS)
        guard beginKnownFolderTransition(.enablingKnownFolders, for: configuration) else { return }
        defer { endKnownFolderTransition(for: configuration) }

        var namespacedConfiguration = configuration
        var didClaimKnownFolders = false
        var plaintextNamespaceName: String?
        do {
            knownFolderTransferPhasesByDomainIdentifier[
                configuration.domainIdentifier
            ] = .preparing
            let preflight = try await evaluateKnownFolderPreflight(
                for: configuration
            )
            knownFolderPreflightsByDomainIdentifier[
                configuration.domainIdentifier
            ] = preflight
            guard preflight.canRequestClaim else {
                switch preflight.ownership {
                case .legacyPotassium:
                    throw KnownFolderSetupError.legacyMigrationRequired
                case .partial:
                    throw KnownFolderSetupError.partialClaimRequiresRepair
                case .thisVault:
                    try await refreshKnownFolderSyncStates()
                    knownFolderTransferPhasesByDomainIdentifier[
                        configuration.domainIdentifier
                    ] = .connectedUploading
                    return
                case .none, .externalProvider:
                    throw KnownFolderSetupError.preflightFailed
                }
            }
            knownFolderTransferPhasesByDomainIdentifier[
                configuration.domainIdentifier
            ] = .awaitingConsent
            let token = try await usableToken(accountIdentifier: configuration.accountIdentifier)
            namespacedConfiguration.knownFolderLayout = .machineNamespace
            namespacedConfiguration.updatedAt = Date()
            try await domainStore.save(namespacedConfiguration)
            replaceDomainConfiguration(namespacedConfiguration)

            if configuration.encryptionMode == .opaqueVaultV2 {
                let vault = try await makeEncryptedVaultService(
                    configuration: namespacedConfiguration,
                    accessToken: token.accessToken
                )
                _ = try await vault.synchronize()
                let privateFolder = try await resolveOrCreateVaultFolder(
                    named: "Private",
                    parentID: nil,
                    vault: vault
                )
                let namespace = try await resolveOrCreateVaultFolder(
                    named: try computerNameProvider(),
                    parentID: privateFolder.id,
                    vault: vault
                )
                try await domainRegistrar.claimKnownFolders(
                    for: namespacedConfiguration,
                    parentItemIdentifier: namespace.id.fileProviderIdentifier
                )
            } else {
                let remote = fileProviderFactory(token.accessToken)
                let privateFileID = try await KDrivePrivateDirectoryResolver.resolveFileID(
                    driveID: configuration.driveID,
                    rootFileID: configuration.rootFileID,
                    remote: remote
                )
                let namespace = try await KDriveMachineNamespaceResolver.resolveOrCreate(
                    driveID: configuration.driveID,
                    privateDirectoryFileID: privateFileID,
                    computerName: try computerNameProvider(),
                    remote: remote
                )
                plaintextNamespaceName = namespace.name
                try await domainRegistrar.claimKnownFolders(
                    for: namespacedConfiguration,
                    parentFileID: namespace.fileID
                )
            }
            didClaimKnownFolders = true
            try await refreshKnownFolderSyncStates()
            knownFolderTransferPhasesByDomainIdentifier[
                configuration.domainIdentifier
            ] = .connectedUploading
            if configuration.encryptionMode == .opaqueVaultV2 {
                statusMessage = "Desktop and Documents are connected to \(configuration.displayName). Finder shows initial encrypted-upload progress."
            } else {
                statusMessage = "Desktop and Documents now sync with \(configuration.displayName) in kDrive /Private/\(plaintextNamespaceName ?? "<this Mac>")."
            }
            errorMessage = nil
        } catch {
            if didClaimKnownFolders == false, namespacedConfiguration != configuration {
                do {
                    try await domainStore.save(configuration)
                    replaceDomainConfiguration(configuration)
                } catch {
                    Self.log.error("failed to restore known-folder layout for domain(\(configuration.domainIdentifier, privacy: .public)): \(error.localizedDescription, privacy: .public)")
                }
            }
            try? await refreshKnownFolderSyncStates()
            guard isUserCancellation(error) == false else {
                knownFolderTransferPhasesByDomainIdentifier[
                    configuration.domainIdentifier
                ] = .idle
                return
            }
            knownFolderTransferPhasesByDomainIdentifier[
                configuration.domainIdentifier
            ] = error.localizedDescription.localizedCaseInsensitiveContains(
                "quota"
            ) ? .quotaBlocked : .attentionRequired
            await recordAppFailure(
                kind: .domainManagement,
                summary: "Could not enable Desktop and Documents synchronization.",
                error: error,
                category: .fileProvider
            )
            errorMessage = "Could not sync Desktop and Documents with this Mac's kDrive namespace: \(error.localizedDescription)"
            statusMessage = nil
        }
        #endif
    }

    func disableKnownFolderSync(for configuration: ProviderDomainConfiguration) async {
        #if os(macOS)
        guard beginKnownFolderTransition(.disablingKnownFolders, for: configuration) else { return }
        defer { endKnownFolderTransition(for: configuration) }

        do {
            try await domainRegistrar.releaseKnownFolders(for: configuration)
            try await refreshKnownFolderSyncStates()
            knownFolderTransferPhasesByDomainIdentifier[
                configuration.domainIdentifier
            ] = .idle
            statusMessage = "Stopped syncing Desktop and Documents with \(configuration.displayName)."
            errorMessage = nil
        } catch {
            try? await refreshKnownFolderSyncStates()
            await recordAppFailure(
                kind: .domainManagement,
                summary: "Could not stop Desktop and Documents synchronization.",
                error: error,
                category: .fileProvider
            )
            errorMessage = "Could not stop syncing Desktop and Documents: \(error.localizedDescription)"
            statusMessage = nil
            knownFolderTransferPhasesByDomainIdentifier[
                configuration.domainIdentifier
            ] = .attentionRequired
        }
        #endif
    }

    func configureDesktopDocumentsDuringSetup(enable: Bool) async {
        guard let configuration = vaultSetupOutcome.configuration else {
            errorMessage = "The encrypted vault has not been registered."
            return
        }
        guard enable else {
            vaultSetupOutcome.desktopDocumentsDeferred = true
            saveVaultUXPreferences(
                VaultUXPreferences(desktopDocumentsDeferred: true),
                configuration: configuration
            )
            vaultSetupStep = .complete
            return
        }

        await enableKnownFolderSync(for: configuration)
        if knownFolderSyncState(for: configuration) == .active {
            vaultSetupOutcome.desktopDocumentsEnabled = true
            saveVaultUXPreferences(
                VaultUXPreferences(desktopDocumentsDeferred: false),
                configuration: configuration
            )
            vaultSetupStep = .complete
        }
    }

    func userVisibleRootURL(for configuration: ProviderDomainConfiguration) async -> URL? {
        guard configuration.encryptionMode != .opaqueVaultV1 else {
            errorMessage = KnownFolderSetupError.unsupportedEncryptedVaultFormat
                .localizedDescription
            statusMessage = nil
            return nil
        }
        let key = driveKey(for: configuration)
        guard beginDriveAction(.showingInFiles, for: key) else { return nil }
        defer { endDriveAction(for: key) }

        do {
            let url = try await domainRegistrar.userVisibleRootURL(for: configuration)
            errorMessage = nil
            return url
        } catch {
            await recordAppFailure(
                kind: .domainManagement,
                summary: "Could not show the File Provider domain.",
                error: error,
                category: .fileProvider
            )
            #if os(macOS)
            errorMessage = "Could not show \(configuration.displayName) in Finder: \(error.localizedDescription)"
            #else
            errorMessage = "Could not show \(configuration.displayName) in Files: \(error.localizedDescription)"
            #endif
            statusMessage = nil
            return nil
        }
    }

    func syncNow(_ configuration: ProviderDomainConfiguration) async {
        guard configuration.encryptionMode != .opaqueVaultV1 else {
            errorMessage = KnownFolderSetupError.unsupportedEncryptedVaultFormat
                .localizedDescription
            statusMessage = nil
            return
        }
        let key = driveKey(for: configuration)
        guard beginDriveAction(.syncingNow, for: key) else { return }
        defer { endDriveAction(for: key) }

        do {
            try await domainRegistrar.signalWorkingSet(for: configuration)
            if knownFolderSyncState(for: configuration) == .active {
                knownFolderTransferPhasesByDomainIdentifier[
                    configuration.domainIdentifier
                ] = .upToDate
            }
            statusMessage = "Requested a fresh sync for \(configuration.displayName)."
            errorMessage = nil
        } catch {
            await recordAppFailure(
                kind: .changeSync,
                summary: "Could not request a fresh provider sync.",
                error: error,
                category: .fileProvider
            )
            errorMessage = "Could not sync \(configuration.displayName): \(error.localizedDescription)"
            statusMessage = nil
        }
    }

    func logoutAccount(_ account: ProviderAccount) async {
        guard isPerformingDriveAction(for: account.accountIdentifier) == false else {
            errorMessage = "Wait for the current drive action to finish before logging out \(account.displayName)."
            statusMessage = nil
            return
        }

        let accountDomains = domains(for: account.accountIdentifier)
        guard let unavailableDomain = accountDomains.first(where: { canMutate($0) == false }) else {
            let identifiers = Set(accountDomains.map(\.configurationIdentifier))
            domainTransitionConfigurationIdentifiers.formUnion(identifiers)
            defer { domainTransitionConfigurationIdentifiers.subtract(identifiers) }
            await performLogout(account, domains: accountDomains)
            return
        }
        errorMessage = "Connect \(unavailableDomain.storageLocation.userFacingTitle) and finish or repair its File Provider operation before logging out."
        statusMessage = nil
    }

    private func performLogout(_ account: ProviderAccount, domains accountDomains: [ProviderDomainConfiguration]) async {
        do {
            for domain in accountDomains {
                try await removeDomainAndLocalState(domain)
            }

            try await tokenStore.deleteToken(accountIdentifier: account.accountIdentifier)
            try await accountStore.remove(accountIdentifier: account.accountIdentifier)
            drivesByAccountIdentifier[account.accountIdentifier] = nil
            selectedDriveIDs[account.accountIdentifier] = nil
            manualDriveIDs[account.accountIdentifier] = nil
            manualDriveNames[account.accountIdentifier] = nil
            automaticallyLoadedDriveAccountIdentifiers.remove(account.accountIdentifier)

            accounts = try await accountStore.allAccounts()
            let synchronizedState = try await synchronizedDomainConfigurations()
            domains = synchronizedState.configurations
            try await refreshDomainSystemStates()
            statusMessage = "Logged out \(account.displayName)."
            errorMessage = nil
        } catch {
            await recordAppFailure(
                kind: .authentication,
                summary: "Could not log out the account.",
                error: error,
                category: .authentication
            )
            errorMessage = "Could not log out \(account.displayName): \(error.localizedDescription)"
            statusMessage = nil
        }
    }

    func renameAccount(accountIdentifier: String, displayName: String) async {
        guard var account = account(accountIdentifier: accountIdentifier) else { return }
        guard account.updateDisplayName(displayName) else { return }

        do {
            try await accountStore.save(account)
            accounts = try await accountStore.allAccounts()
            let synchronizedState = try await synchronizedDomainConfigurations()
            domains = synchronizedState.configurations
            try await refreshDomainSystemStates()
            errorMessage = nil
        } catch {
            await recordAppFailure(
                kind: .domainManagement,
                summary: "Could not rename the account.",
                error: error,
                category: .storage
            )
            errorMessage = "Could not rename the account: \(error.localizedDescription)"
            statusMessage = nil
        }
    }

    private func loadDrivesIfPossible(accountIdentifier: String) async {
        guard account(accountIdentifier: accountIdentifier) != nil,
              loadingDriveAccountIdentifiers.contains(accountIdentifier) == false,
              drivesByAccountIdentifier[accountIdentifier] == nil,
              automaticallyLoadedDriveAccountIdentifiers.contains(accountIdentifier) == false
        else {
            return
        }

        do {
            guard let token = try await tokenStore.loadToken(accountIdentifier: accountIdentifier) else {
                return
            }
            guard token.shouldRefresh() == false || token.refreshToken != nil else {
                return
            }

            automaticallyLoadedDriveAccountIdentifiers.insert(accountIdentifier)
            await loadDrives(accountIdentifier: accountIdentifier)
        } catch {
            automaticallyLoadedDriveAccountIdentifiers.insert(accountIdentifier)
            await recordAppFailure(
                kind: .driveDiscovery,
                summary: "Could not check saved account credentials.",
                error: error,
                category: .authentication
            )
            errorMessage = "Could not check saved account credentials: \(error.localizedDescription)"
            statusMessage = nil
        }
    }

    private func createAccount(authenticationKind: ProviderAccountAuthenticationKind, token: KDriveOAuthToken) async throws -> ProviderAccount {
        let now = Date()
        let account = ProviderAccount(
            displayName: nextAccountDisplayName(authenticationKind: authenticationKind, token: token),
            authenticationKind: authenticationKind,
            createdAt: now,
            updatedAt: now
        )

        try await tokenStore.saveToken(token, accountIdentifier: account.accountIdentifier)
        do {
            try await accountStore.save(account)
        } catch {
            try? await tokenStore.deleteToken(accountIdentifier: account.accountIdentifier)
            throw error
        }

        accounts = try await accountStore.allAccounts()
        seedDraftState(for: account.accountIdentifier)
        errorMessage = nil
        return account
    }

    private func nextAccountDisplayName(authenticationKind: ProviderAccountAuthenticationKind, token: KDriveOAuthToken) -> String {
        let baseName = idTokenDisplayName(from: token) ??
            (authenticationKind == .manualAccessToken ? "Manual Token" : "Infomaniak Account")
        return uniqueAccountDisplayName(baseName: baseName)
    }

    private func uniqueAccountDisplayName(baseName: String) -> String {
        let existingNames = Set(accounts.map(\.displayName))
        let normalizedBaseName = trimmed(baseName).nilIfEmpty ?? "Infomaniak Account"
        guard existingNames.contains(normalizedBaseName) else {
            return normalizedBaseName
        }

        var index = 2
        var candidate = "\(normalizedBaseName) \(index)"
        while existingNames.contains(candidate) {
            index += 1
            candidate = "\(normalizedBaseName) \(index)"
        }
        return candidate
    }

    private func idTokenDisplayName(from token: KDriveOAuthToken) -> String? {
        guard let idToken = token.idToken,
              let payloadData = jwtPayloadData(from: idToken),
              let claims = try? JSONDecoder().decode(OAuthIDTokenDisplayNameClaims.self, from: payloadData)
        else {
            return nil
        }

        let fullName = [claims.givenName, claims.familyName]
            .compactMap { trimmed($0 ?? "").nilIfEmpty }
            .joined(separator: " ")

        return [claims.name, fullName.nilIfEmpty]
            .compactMap { $0 }
            .compactMap { trimmed($0).nilIfEmpty }
            .first
    }

    private func jwtPayloadData(from token: String) -> Data? {
        let segments = token.split(separator: ".")
        guard segments.count >= 2 else { return nil }

        var payload = String(segments[1])
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")

        let padding = payload.count % 4
        if padding > 0 {
            payload += String(repeating: "=", count: 4 - padding)
        }

        return Data(base64Encoded: payload)
    }

    private func registerEncryptedDomain(
        accountIdentifier: String,
        driveID: Int,
        driveName: String,
        vaultConfiguration: ProviderVaultConfiguration
    ) async throws {
        guard domains.contains(where: {
            $0.vault?.vaultIdentifier == vaultConfiguration.vaultIdentifier
        }) == false else {
            throw VaultDomainRegistrationError.vaultAlreadyRegistered
        }

        let now = Date()
        let configuration = ProviderDomainConfiguration(
            accountIdentifier: accountIdentifier,
            displayName: "\(ProviderDomainConfiguration.finderDisplayName(forDriveName: driveName)) — Encrypted",
            driveID: driveID,
            driveName: driveName,
            knownFolderLayout: .machineNamespace,
            encryptionMode: .opaqueVaultV2,
            vault: vaultConfiguration,
            createdAt: now,
            updatedAt: now
        )

        try await domainStore.save(configuration)
        do {
            let synchronizedState = try await synchronizedDomainConfigurations()
            domains = synchronizedState.configurations
            if let registrationError = synchronizedState.registrationError {
                throw registrationError
            }
            try await refreshKnownFolderSyncStates()
        } catch {
            await rollbackFailedDomainAddition(configuration)
            throw error
        }
    }

    private func performDomainMove(
        _ sourceConfiguration: ProviderDomainConfiguration,
        targetStorageLocation: ProviderDomainStorageLocation,
        targetVolumeURL: URL?
    ) async throws {
        guard sourceConfiguration.supportsStorageRelocation else {
            throw PotassiumProviderAppModelError.unsupportedStorageRelocation
        }

        try await refreshKnownFolderSyncStates()
        let knownFoldersWereActive: Bool
        switch knownFolderSyncState(for: sourceConfiguration) {
        case .active, .partial:
            knownFoldersWereActive = true
        case .inactive, .unavailable:
            knownFoldersWereActive = false
        }

        var journal = ProviderDomainRelocationJournal(
            configurationIdentifier: sourceConfiguration.configurationIdentifier,
            sourceConfiguration: sourceConfiguration,
            targetStorageLocation: targetStorageLocation,
            knownFoldersWereActive: knownFoldersWereActive
        )
        try await relocationJournalStore.save(journal)

        var sourceWasRemoved = false
        var targetWasRegistered = false
        do {
            try await domainRegistrar.waitForStabilization(for: sourceConfiguration)
            if knownFoldersWereActive {
                try await domainRegistrar.releaseKnownFolders(for: sourceConfiguration)
                journal.phase = .knownFoldersReleased
                journal.updatedAt = Date()
                try await relocationJournalStore.save(journal)
                try await domainRegistrar.waitForStabilization(for: sourceConfiguration)
            }

            let prepared = try prepareReplacementDomain(
                for: sourceConfiguration,
                targetStorageLocation: targetStorageLocation,
                targetVolumeURL: targetVolumeURL
            )
            journal.targetDomainIdentifier = prepared.domainIdentifier
            journal.updatedAt = Date()
            try await relocationJournalStore.save(journal)

            let preservedURL = try await domainRegistrar.removeDomainPreservingDirtyUserData(
                for: sourceConfiguration
            )
            sourceWasRemoved = true
            if let preservedURL {
                journal.preservedData = ProviderPreservedDataLocation(
                    url: preservedURL,
                    driveName: sourceConfiguration.driveName
                )
            }
            journal.phase = .sourceRemoved
            journal.updatedAt = Date()
            do {
                try await relocationJournalStore.save(journal)
            } catch {
                if let location = journal.preservedData { preservedDataLocation = location }
                throw error
            }
            if preservedDataLocation == nil { preservedDataLocation = journal.preservedData }

            var replacementConfiguration = sourceConfiguration
            replacementConfiguration.domainIdentifier = prepared.domainIdentifier
            replacementConfiguration.storageLocation = targetStorageLocation
            replacementConfiguration.updatedAt = Date()
            try await domainStore.save(replacementConfiguration)
            journal.phase = .targetConfigurationSaved
            journal.updatedAt = Date()
            try await relocationJournalStore.save(journal)

            try await domainRegistrar.addPreparedDomain(prepared)
            targetWasRegistered = true
            journal.phase = .targetRegistered
            journal.updatedAt = Date()
            try await relocationJournalStore.save(journal)

            domains = try await domainStore.allConfigurations()
            try await snapshotStore?.removeSnapshots(
                domainIdentifier: sourceConfiguration.domainIdentifier
            )
            try await eventStore?.removeEvents(
                domainIdentifier: sourceConfiguration.domainIdentifier
            )

            if knownFoldersWereActive {
                do {
                    try await reclaimKnownFolders(for: replacementConfiguration)
                } catch {
                    journal.phase = .knownFolderReclaimRequired
                    journal.updatedAt = Date()
                    try await relocationJournalStore.save(journal)
                    placementStatesByConfigurationIdentifier[sourceConfiguration.configurationIdentifier] = .needsRepair(
                        "Storage changed, but Desktop & Documents still need permission."
                    )
                    statusMessage = "Moved \(sourceConfiguration.driveName), but Desktop and Documents need repair."
                    errorMessage = nil
                    return
                }
            }

            try await relocationJournalStore.remove(
                configurationIdentifier: sourceConfiguration.configurationIdentifier
            )
            try await refreshDomainSystemStates()
            statusMessage = "Moved \(sourceConfiguration.driveName) to \(targetStorageLocation.userFacingTitle)."
            errorMessage = nil
        } catch {
            let registeredStatesAfterFailure = try? await domainRegistrar.registeredDomainStates()
            let targetIsInRegisteredStates = registeredStatesAfterFailure?.contains {
                $0.domainIdentifier == journal.targetDomainIdentifier
            } == true
            let targetAppearsRegistered = targetWasRegistered || targetIsInRegisteredStates
            if targetAppearsRegistered {
                journal.phase = .targetRegistered
                journal.updatedAt = Date()
                try? await relocationJournalStore.save(journal)
                placementStatesByConfigurationIdentifier[sourceConfiguration.configurationIdentifier] = .needsRepair(
                    "The new storage is registered, but cleanup still needs to finish."
                )
            } else if sourceWasRemoved {
                do {
                    try await recoverSourcePlacement(from: journal)
                } catch let recoveryError {
                    journal.phase = .needsRepair
                    journal.updatedAt = Date()
                    try? await relocationJournalStore.save(journal)
                    placementStatesByConfigurationIdentifier[sourceConfiguration.configurationIdentifier] = .needsRepair(
                        recoveryError.localizedDescription
                    )
                    throw PotassiumProviderAppModelError.storageMoveAndRecoveryFailed(
                        move: error.localizedDescription,
                        recovery: recoveryError.localizedDescription
                    )
                }
            } else {
                if knownFoldersWereActive, journal.phase == .knownFoldersReleased {
                    do {
                        try await reclaimKnownFolders(for: sourceConfiguration)
                    } catch {
                        journal.phase = .knownFolderReclaimRequired
                        journal.updatedAt = Date()
                        try? await relocationJournalStore.save(journal)
                        placementStatesByConfigurationIdentifier[sourceConfiguration.configurationIdentifier] = .needsRepair(
                            "Desktop & Documents need permission after the canceled storage change."
                        )
                        throw error
                    }
                }
                try? await relocationJournalStore.remove(
                    configurationIdentifier: sourceConfiguration.configurationIdentifier
                )
                try? await refreshDomainSystemStates()
            }
            throw error
        }
    }

    private func makeEncryptedVaultService(
        configuration: ProviderDomainConfiguration,
        accessToken: String
    ) async throws -> any EncryptedVaultProviding {
        guard let vaultConfiguration = configuration.vault,
              let rootKey = try await vaultKeyStore.loadRootKey(
                vaultID: vaultConfiguration.vaultIdentifier
              ) else {
            throw EncryptedVaultError.missingKey
        }
        let deviceID = try await vaultDeviceIdentityStore.loadOrCreateDeviceID(
            vaultID: vaultConfiguration.vaultIdentifier
        )
        let localStore = try VaultSQLiteStore(
            appGroupIdentifier: ProviderConstants.appGroupIdentifier,
            domainIdentifier: configuration.domainIdentifier,
            vaultID: vaultConfiguration.vaultIdentifier,
            rootKey: rootKey,
            keyEpoch: vaultConfiguration.keyEpoch
        )
        return try EncryptedVaultService(
            configuration: configuration,
            rootKey: rootKey,
            deviceID: deviceID,
            objectStore: objectStoreFactory(configuration.driveID, accessToken),
            localStore: localStore,
            keyStore: vaultKeyStore
        )
    }

    private func resolveOrCreateVaultFolder(
        named filename: String,
        parentID: VaultItemIdentifier?,
        vault: any EncryptedVaultProviding
    ) async throws -> VaultItem {
        var cursor: String?
        repeat {
            let page = try await vault.children(
                of: parentID,
                trashed: false,
                cursor: cursor,
                limit: 200
            )
            if let item = page.items.first(where: {
                $0.isDirectory && $0.filename == filename
            }) {
                return item
            }
            cursor = page.nextCursor
        } while cursor != nil
        return try await vault.createDirectory(
            parentID: parentID,
            filename: filename,
            createdAt: Date()
        )
    }

    private func clearPendingVault() {
        pendingVaultProvisioning = nil
        pendingVaultAccountIdentifier = nil
        pendingVaultDriveID = nil
        pendingVaultDriveName = nil
        pendingVaultActivation = nil
        vaultRiskWarningStartedAtUptime = nil
    }

    private func advanceVaultSetupAfterRegistration(
        configuration: ProviderDomainConfiguration
    ) {
        #if os(macOS)
        vaultSetupStep = .desktopDocuments
        #else
        saveVaultUXPreferences(
            VaultUXPreferences(desktopDocumentsDeferred: false),
            configuration: configuration
        )
        vaultSetupStep = .complete
        #endif
    }

    private func saveVaultUXPreferences(
        _ preferences: VaultUXPreferences,
        configuration: ProviderDomainConfiguration
    ) {
        guard let vaultID = configuration.vault?.vaultIdentifier,
              let data = try? JSONEncoder().encode(preferences) else {
            return
        }
        vaultUXDefaults.set(
            data,
            forKey: "vaultUX:\(vaultID.rawValue.uuidString.lowercased())"
        )
        vaultUXPreferencesByVaultID[vaultID] = preferences
    }

    private func evaluateKnownFolderPreflight(
        for configuration: ProviderDomainConfiguration
    ) async throws -> KnownFolderPreflight {
        guard configuration.encryptionMode != .opaqueVaultV1 else {
            throw KnownFolderSetupError.unsupportedEncryptedVaultFormat
        }
        let owner = try await domainRegistrar.knownFolderOwner()
        let ownership: KnownFolderPreflight.Ownership
        if let owner {
            if owner.isPartial {
                ownership = .partial(displayName: owner.displayName)
            } else if owner.domainIdentifier == configuration.domainIdentifier {
                ownership = .thisVault
            } else if let ownerConfiguration = domains.first(where: {
                $0.domainIdentifier == owner.domainIdentifier
            }), ownerConfiguration.encryptionMode == .legacyPlaintext {
                ownership = .legacyPotassium(
                    domainIdentifier: ownerConfiguration.domainIdentifier
                )
            } else {
                ownership = .externalProvider(displayName: owner.displayName)
            }
        } else {
            ownership = .none
        }

        let vaultIsUnlocked: Bool
        let remoteIsReachable: Bool
        if configuration.encryptionMode == .opaqueVaultV2,
           let vaultID = configuration.vault?.vaultIdentifier {
            let rootKey = try await vaultKeyStore.loadRootKey(vaultID: vaultID)
            vaultIsUnlocked = rootKey != nil
            if rootKey != nil {
                do {
                    let token = try await usableToken(
                        accountIdentifier: configuration.accountIdentifier
                    )
                    let vault = try await makeEncryptedVaultService(
                        configuration: configuration,
                        accessToken: token.accessToken
                    )
                    _ = try await vault.synchronize()
                    remoteIsReachable = true
                } catch {
                    remoteIsReachable = false
                }
            } else {
                remoteIsReachable = false
            }
        } else {
            vaultIsUnlocked = true
            do {
                _ = try await usableToken(
                    accountIdentifier: configuration.accountIdentifier
                )
                remoteIsReachable = true
            } catch {
                remoteIsReachable = false
            }
        }

        return KnownFolderPreflight(
            ownership: ownership,
            vaultIsUnlocked: vaultIsUnlocked,
            remoteIsReachable: remoteIsReachable,
            availableQuotaBytes: nil
        )
    }

    func refreshVaultAccessState() async {
        vaultUXPreferencesByVaultID = Dictionary(
            uniqueKeysWithValues: domains.compactMap { configuration in
                guard let vaultID = configuration.vault?.vaultIdentifier,
                      let data = vaultUXDefaults.data(
                        forKey:
                            "vaultUX:\(vaultID.rawValue.uuidString.lowercased())"
                      ),
                      let preferences = try? JSONDecoder().decode(
                        VaultUXPreferences.self,
                        from: data
                      ) else {
                    return nil
                }
                return (vaultID, preferences)
            }
        )

        var localStatuses: [VaultIdentifier: VaultLocalKeyStatus] = [:]
        for configuration in domains where configuration.encryptionMode == .opaqueVaultV2 {
            guard let vaultID = configuration.vault?.vaultIdentifier else {
                continue
            }
            do {
                localStatuses[vaultID] = try await vaultKeyStore.loadRootKey(
                    vaultID: vaultID
                ) == nil ? .missing : .available
            } catch VaultKeyStoreError.unhandledStatus(let status)
                where status == errSecInteractionNotAllowed {
                localStatuses[vaultID] = .locked
            } catch VaultCryptoError.invalidKeyLength {
                localStatuses[vaultID] = .invalid
            } catch {
                localStatuses[vaultID] = .invalid
            }
        }
        localKeyStatusesByVaultID = localStatuses

        guard encryptedVaultICloudKeychainEnabled else {
            cloudAccessCandidatesByDriveID = [:]
            cloudAccessStatusesByVaultID = Dictionary(
                uniqueKeysWithValues: localStatuses.keys.map { ($0, .disabled) }
            )
            return
        }

        do {
            let records = try await vaultCloudAccessStore.records()
            let groupedByVault = Dictionary(grouping: records, by: \.vaultID)
            cloudAccessCandidatesByDriveID = Dictionary(
                grouping: records.map(VaultCloudAccessCandidate.init),
                by: \.driveID
            ).mapValues {
                $0.sorted { lhs, rhs in
                    if lhs.createdAt != rhs.createdAt {
                        return lhs.createdAt < rhs.createdAt
                    }
                    return lhs.vaultID.rawValue.uuidString
                        < rhs.vaultID.rawValue.uuidString
                }
            }

            var statuses: [VaultIdentifier: VaultCloudAccessStatus] = [:]
            for configuration in domains where configuration.encryptionMode == .opaqueVaultV2 {
                guard let vault = configuration.vault else { continue }
                let matching = groupedByVault[vault.vaultIdentifier] ?? []
                guard matching.count <= 1 else {
                    statuses[vault.vaultIdentifier] = .conflict
                    continue
                }
                guard let record = matching.first else {
                    statuses[vault.vaultIdentifier] = .disabled
                    continue
                }
                if record.keyEpoch != vault.keyEpoch {
                    statuses[vault.vaultIdentifier] = .staleEpoch
                } else if record.driveID != configuration.driveID
                    || record.vaultConfiguration != vault {
                    statuses[vault.vaultIdentifier] = .conflict
                } else {
                    let localKey = try? await vaultKeyStore.loadRootKey(
                        vaultID: vault.vaultIdentifier
                    )
                    statuses[vault.vaultIdentifier] =
                        localKey != nil && localKey != record.rootKey
                        ? .conflict
                        : .available
                }
            }
            cloudAccessStatusesByVaultID = statuses
        } catch {
            cloudAccessCandidatesByDriveID = [:]
            cloudAccessStatusesByVaultID = Dictionary(
                uniqueKeysWithValues: localStatuses.keys.map { ($0, .unavailable) }
            )
        }
    }

    private func prepareReplacementDomain(
        for sourceConfiguration: ProviderDomainConfiguration,
        targetStorageLocation: ProviderDomainStorageLocation,
        targetVolumeURL: URL?
    ) throws -> ProviderPreparedDomain {
        guard sourceConfiguration.supportsStorageRelocation else {
            throw PotassiumProviderAppModelError.unsupportedStorageRelocation
        }

        let target: ProviderDomainPreparationTarget
        switch targetStorageLocation {
        case .onThisMac:
            target = .onThisMac
        case .externalVolume(let expectedVolumeUUID, _):
            guard let targetVolumeURL else {
                throw PotassiumProviderAppModelError.externalVolumeUnavailable
            }
            target = .externalVolume(targetVolumeURL)
            let prepared = try domainRegistrar.prepareDomain(
                configurationIdentifier: sourceConfiguration.configurationIdentifier,
                domainIdentifier: UUID().uuidString,
                displayName: sourceConfiguration.displayName,
                target: target
            )
            guard prepared.volumeUUID == expectedVolumeUUID else {
                throw PotassiumProviderAppModelError.externalVolumeIdentityMismatch
            }
            return prepared
        }

        return try domainRegistrar.prepareDomain(
            configurationIdentifier: sourceConfiguration.configurationIdentifier,
            domainIdentifier: UUID().uuidString,
            displayName: sourceConfiguration.displayName,
            target: target
        )
    }

    private func recoverSourcePlacement(
        from journal: ProviderDomainRelocationJournal
    ) async throws {
        let source = journal.sourceConfiguration
        let recovered: ProviderDomainConfiguration

        switch source.storageLocation {
        case .onThisMac:
            recovered = try await prepareSaveAndRegisterRecovery(
                source,
                targetStorageLocation: .onThisMac,
                volumeURL: nil
            )
        case .externalVolume(let volumeUUID, _):
            guard let mountedVolume = try externalVolumeSelector.mountedVolume(uuid: volumeUUID) else {
                throw PotassiumProviderAppModelError.externalVolumeUnavailable
            }
            recovered = try await externalVolumeSelector.withSecurityScopedAccess(to: mountedVolume) { volumeURL in
                try await self.prepareSaveAndRegisterRecovery(
                    source,
                    targetStorageLocation: source.storageLocation,
                    volumeURL: volumeURL
                )
            }
        }

        try await snapshotStore?.removeSnapshots(domainIdentifier: source.domainIdentifier)
        try await eventStore?.removeEvents(domainIdentifier: source.domainIdentifier)
        if journal.knownFoldersWereActive {
            try await reclaimKnownFolders(for: recovered)
        }
        try await relocationJournalStore.remove(
            configurationIdentifier: source.configurationIdentifier
        )
        domains = try await domainStore.allConfigurations()
        try await refreshDomainSystemStates()
    }

    private func prepareSaveAndRegisterRecovery(
        _ source: ProviderDomainConfiguration,
        targetStorageLocation: ProviderDomainStorageLocation,
        volumeURL: URL?
    ) async throws -> ProviderDomainConfiguration {
        let prepared = try prepareReplacementDomain(
            for: source,
            targetStorageLocation: targetStorageLocation,
            targetVolumeURL: volumeURL
        )
        var recovered = source
        recovered.domainIdentifier = prepared.domainIdentifier
        recovered.storageLocation = targetStorageLocation
        recovered.updatedAt = Date()
        try await domainStore.save(recovered)
        try await domainRegistrar.addPreparedDomain(prepared)
        return recovered
    }

    private func registerRepairTarget(
        from journal: ProviderDomainRelocationJournal
    ) async throws {
        let source = journal.sourceConfiguration
        let repaired: ProviderDomainConfiguration
        switch journal.targetStorageLocation {
        case .onThisMac:
            repaired = try await prepareSaveAndRegisterRecovery(
                source,
                targetStorageLocation: .onThisMac,
                volumeURL: nil
            )
        case .externalVolume(let volumeUUID, _):
            guard let mountedVolume = try externalVolumeSelector.mountedVolume(uuid: volumeUUID) else {
                throw PotassiumProviderAppModelError.externalVolumeUnavailable
            }
            repaired = try await externalVolumeSelector.withSecurityScopedAccess(to: mountedVolume) { volumeURL in
                try await self.prepareSaveAndRegisterRecovery(
                    source,
                    targetStorageLocation: journal.targetStorageLocation,
                    volumeURL: volumeURL
                )
            }
        }

        try await snapshotStore?.removeSnapshots(domainIdentifier: source.domainIdentifier)
        try await eventStore?.removeEvents(domainIdentifier: source.domainIdentifier)
        if journal.knownFoldersWereActive {
            do {
                try await reclaimKnownFolders(for: repaired)
            } catch {
                var reclaimJournal = journal
                reclaimJournal.phase = .knownFolderReclaimRequired
                reclaimJournal.updatedAt = Date()
                try await relocationJournalStore.save(reclaimJournal)
                domains = try await domainStore.allConfigurations()
                try await refreshDomainSystemStates()
                return
            }
        }
        try await relocationJournalStore.remove(configurationIdentifier: source.configurationIdentifier)
        domains = try await domainStore.allConfigurations()
        try await refreshDomainSystemStates()
    }

    private func reclaimKnownFolders(for configuration: ProviderDomainConfiguration) async throws {
        let token = try await usableToken(accountIdentifier: configuration.accountIdentifier)
        let remote = fileProviderFactory(token.accessToken)
        let privateFileID = try await KDrivePrivateDirectoryResolver.resolveFileID(
            driveID: configuration.driveID,
            rootFileID: configuration.rootFileID,
            remote: remote
        )
        let parentFileID: Int
        switch configuration.knownFolderLayout {
        case .legacyPrivate: parentFileID = privateFileID
        case .machineNamespace:
            parentFileID = try await KDriveMachineNamespaceResolver.resolveOrCreate(
                driveID: configuration.driveID, privateDirectoryFileID: privateFileID,
                computerName: computerNameProvider(), remote: remote).fileID
        }
        try await domainRegistrar.claimKnownFolders(
            for: configuration,
            parentFileID: parentFileID
        )
    }

    private func removeDomainAndLocalState(_ configuration: ProviderDomainConfiguration) async throws {
        try await releaseKnownFoldersBeforeRemovingDomain(configuration)
        try await domainRegistrar.removeDomain(for: configuration)
        try await snapshotStore?.removeSnapshots(domainIdentifier: configuration.domainIdentifier)
        try await eventStore?.removeEvents(domainIdentifier: configuration.domainIdentifier)
        try await domainStore.remove(configurationIdentifier: configuration.configurationIdentifier)
        try await relocationJournalStore.remove(
            configurationIdentifier: configuration.configurationIdentifier
        )
        knownFolderSyncStatesByConfigurationIdentifier[configuration.configurationIdentifier] = nil
    }

    private func rollbackFailedDomainAddition(_ configuration: ProviderDomainConfiguration) async {
        try? await domainRegistrar.removeDomain(for: configuration)
        try? await snapshotStore?.removeSnapshots(domainIdentifier: configuration.domainIdentifier)
        try? await domainStore.remove(configurationIdentifier: configuration.configurationIdentifier)

        if let synchronizedState = try? await synchronizedDomainConfigurations() {
            domains = synchronizedState.configurations
        } else if let storedDomains = try? await domainStore.allConfigurations() {
            domains = storedDomains
        } else {
            domains.removeAll { $0.configurationIdentifier == configuration.configurationIdentifier }
        }
    }

    private func beginStabilityLabOperation() -> Bool {
        guard isPerformingStabilityLabOperation == false else { return false }
        isPerformingStabilityLabOperation = true
        errorMessage = nil
        return true
    }

    private func requireStabilityRuntime() throws {
        guard ProviderRuntimeProfile.current == .stability else {
            throw StabilityLabAppError.stabilityBuildRequired
        }
    }

    private func makeStabilityLabContext(
        requireRegisteredDomain: Bool
    ) async throws -> StabilityLabAppContext {
        try requireStabilityRuntime()
        let storedConfigurations = try await domainStore.allConfigurations()
        guard storedConfigurations.contains(where: { $0.purpose == .ordinary }) == false else {
            throw StabilityLabAppError.domainIsolationRequired
        }
        let labConfigurations = storedConfigurations.filter { $0.purpose == .stabilityLab }
        guard labConfigurations.count == 1,
              let domain = labConfigurations.first else {
            throw StabilityLabAppError.singleLabRequired
        }
        guard domain.hasConsistentPurposeConfiguration,
              let lab = domain.stabilityLab else {
            throw StabilityLabAppError.invalidLocalOwnershipEvidence
        }

        let registeredIdentifiers = try await domainRegistrar.registeredDomainIdentifiers()
        if requireRegisteredDomain {
            guard registeredIdentifiers == [domain.domainIdentifier] else {
                throw StabilityLabAppError.domainIsolationRequired
            }
        } else if registeredIdentifiers.subtracting([domain.domainIdentifier]).isEmpty == false {
            throw StabilityLabAppError.domainIsolationRequired
        }
        let token = try await usableToken(accountIdentifier: domain.accountIdentifier)
        let remote = fileProviderFactory(token.accessToken)
        let remoteConfiguration = StabilityLabRemoteConfiguration(
            driveID: domain.driveID,
            driveRootFileID: lab.driveRootFileID,
            rootFileID: domain.rootFileID,
            ownershipMarkerFileID: lab.markerFileID,
            ownershipMarker: lab.ownershipMarker
        )
        return StabilityLabAppContext(
            domain: domain,
            remoteConfiguration: remoteConfiguration,
            coordinator: StabilityLabRemoteCoordinator(remote: remote)
        )
    }

    private func verifyStabilityLabWhileHoldingOperationGate() async throws
        -> StabilityLabAppContext
    {
        let context = try await makeStabilityLabContext(requireRegisteredDomain: true)
        let observation = try await context.coordinator.observe(
            configuration: context.remoteConfiguration
        )
        let freshRegisteredDomains = try await registeredLabDomainEvidence(
            for: context.domain
        )
        let result = StabilityLabSafety.preflight(StabilityLabPreflightInput(
            expectedMarker: context.remoteConfiguration.ownershipMarker,
            expectedOwnershipMarkerFileID: context.remoteConfiguration.ownershipMarkerFileID,
            configuredEncryptionMode: context.domain.encryptionMode,
            root: observation,
            registeredDomains: freshRegisteredDomains
        ))
        stabilityLabPreflightResult = result
        guard result.isAllowed else {
            throw StabilityLabAppError.preflightRejected
        }
        return context
    }

    private func provisioningDomainEvidence() async throws -> [StabilityLabRegisteredDomain] {
        let storedConfigurations = try await domainStore.allConfigurations()
        let registeredIdentifiers = try await domainRegistrar.registeredDomainIdentifiers()
        guard storedConfigurations.isEmpty, registeredIdentifiers.isEmpty else {
            return [StabilityLabRegisteredDomain(
                purpose: .ordinary,
                driveID: 0,
                rootFileID: 0,
                encryptionMode: .legacyPlaintext
            )]
        }
        return []
    }

    private func registeredLabDomainEvidence(
        for expectedDomain: ProviderDomainConfiguration
    ) async throws -> [StabilityLabRegisteredDomain] {
        let storedConfigurations = try await domainStore.allConfigurations()
        let registeredIdentifiers = try await domainRegistrar.registeredDomainIdentifiers()
        guard storedConfigurations.count == 1,
              storedConfigurations.first == expectedDomain,
              registeredIdentifiers == [expectedDomain.domainIdentifier],
              let lab = expectedDomain.stabilityLab,
              expectedDomain.hasConsistentPurposeConfiguration else {
            throw StabilityLabAppError.domainIsolationRequired
        }
        return [StabilityLabRegisteredDomain(
            purpose: .stabilityLab,
            driveID: expectedDomain.driveID,
            rootFileID: expectedDomain.rootFileID,
            encryptionMode: expectedDomain.encryptionMode,
            ownershipMarkerIdentifier: lab.ownershipMarker.identifier
        )]
    }

    private func refreshDomainListAfterStabilityLabOperation() async {
        if let configurations = try? await domainStore.allConfigurations() {
            domains = configurations
        }
    }

    private func stabilityLabMessage(for error: Error) -> String {
        switch error {
        case StabilityLabAppError.domainIsolationRequired:
            return "Stability Lab isolation failed. Run scripts/uninstall-file-provider.sh --dry-run, review it, then run the explicit safe --yes cleanup. Hard purge is never automatic."
        case StabilityLabAppError.stabilityBuildRequired:
            return "Open the macOS Stability build to use the Stability Lab."
        case StabilityLabAppError.driveAccessNotVerified:
            return "Choose an available internal drive reached through the dedicated development account."
        case StabilityLabAppError.singleLabRequired:
            return "Exactly one saved Stability Lab configuration is required."
        case StabilityLabAppError.invalidLocalOwnershipEvidence:
            return "The saved Stability Lab ownership evidence is incomplete or inconsistent. No remote change was made."
        case StabilityLabAppError.domainRegistrationFailed:
            return "The lab root was provisioned and its ownership evidence was saved, but File Provider registration failed. The root was not cleaned automatically."
        case StabilityLabAppError.preflightRejected:
            return "Stability Lab preflight rejected the root or domain state. No remote change was made."
        case StabilityLabAppError.noActiveRun:
            return "There is no active Stability diagnostics run."
        case ProviderDiagnosticStoreError.runAlreadyActive:
            return "Finish and seal the active Stability diagnostics run before resetting its lab contents."
        case is StabilityLabResetConfirmationError:
            return "Type the exact reset phrase before moving lab contents to trash."
        case is StabilityLabRemoteCoordinatorError,
             is StabilityLabResetPlanningError:
            return "The Stability Lab safety coordinator rejected the operation. No unverified target was changed."
        default:
            return "The Stability Lab operation could not be completed safely."
        }
    }

    private func usableToken(accountIdentifier: String) async throws -> KDriveOAuthToken {
        guard account(accountIdentifier: accountIdentifier) != nil else {
            throw PotassiumProviderAppModelError.missingAccount
        }
        guard var token = try await tokenStore.loadToken(accountIdentifier: accountIdentifier) else {
            throw PotassiumProviderAppModelError.missingToken
        }

        if token.shouldRefresh() {
            guard let refreshToken = token.refreshToken else {
                throw PotassiumProviderAppModelError.expiredToken
            }
            token = try await KDriveOAuthClient.refresh(refreshToken: refreshToken)
            try await tokenStore.saveToken(token, accountIdentifier: accountIdentifier)
        }

        return token
    }

    private func driveKey(for configuration: ProviderDomainConfiguration) -> ProviderDriveKey {
        ProviderDriveKey(
            accountIdentifier: configuration.accountIdentifier,
            driveID: configuration.driveID
        )
    }

    private func beginDriveAction(_ action: ProviderDriveAction, for key: ProviderDriveKey) -> Bool {
        guard activeDriveActions[key] == nil else { return false }
        activeDriveActions[key] = action
        return true
    }

    private func endDriveAction(for key: ProviderDriveKey) {
        activeDriveActions[key] = nil
    }

    private func beginKnownFolderTransition(
        _ action: ProviderDriveAction,
        for configuration: ProviderDomainConfiguration
    ) -> Bool {
        let key = driveKey(for: configuration)
        guard beginDriveAction(action, for: key) else { return false }
        guard domainTransitionConfigurationIdentifiers.insert(
            configuration.configurationIdentifier
        ).inserted else {
            endDriveAction(for: key)
            return false
        }
        return true
    }

    private func endKnownFolderTransition(for configuration: ProviderDomainConfiguration) {
        domainTransitionConfigurationIdentifiers.remove(configuration.configurationIdentifier)
        endDriveAction(for: driveKey(for: configuration))
    }

    private func replaceDomainConfiguration(_ configuration: ProviderDomainConfiguration) {
        guard let index = domains.firstIndex(where: {
            $0.configurationIdentifier == configuration.configurationIdentifier
        }) else {
            return
        }
        domains[index] = configuration
    }

    private func refreshKnownFolderSyncStates() async throws {
        let systemStates = try await domainRegistrar.knownFolderSyncStates()
        knownFolderSyncStatesByConfigurationIdentifier = Dictionary(uniqueKeysWithValues: domains.map { configuration in
            (
                configuration.configurationIdentifier,
                systemStates[configuration.domainIdentifier] ?? .unavailable
            )
        })
    }

    private func refreshDomainSystemStates() async throws {
        try await refreshKnownFolderSyncStates()
        try await refreshPlacementStates()
    }

    private func refreshPlacementStates() async throws {
        let registeredStates = try await domainRegistrar.registeredDomainStates()
        let registeredByDomainIdentifier = Dictionary(
            uniqueKeysWithValues: registeredStates.map { ($0.domainIdentifier, $0) }
        )
        let journals = try await relocationJournalStore.allJournals()
        let journalsByConfigurationIdentifier = Dictionary(
            uniqueKeysWithValues: journals.map { ($0.configurationIdentifier, $0) }
        )

        var states: [String: ProviderDomainPlacementState] = [:]
        for configuration in domains {
            if let journal = journalsByConfigurationIdentifier[configuration.configurationIdentifier] {
                switch journal.phase {
                case .preparing, .knownFoldersReleased, .sourceRemoved,
                     .targetConfigurationSaved, .targetRegistered:
                    states[configuration.configurationIdentifier] = .needsRepair(
                        "A storage change was interrupted. Repair it before continuing."
                    )
                case .knownFolderReclaimRequired:
                    states[configuration.configurationIdentifier] = .needsRepair(
                        "Storage changed, but Desktop & Documents still need permission."
                    )
                case .needsRepair:
                    states[configuration.configurationIdentifier] = .needsRepair(
                        "File Provider could not finish the storage change."
                    )
                }
                continue
            }

            if let registeredState = registeredByDomainIdentifier[configuration.domainIdentifier] {
                if case .externalVolume(let volumeUUID, _) = configuration.storageLocation,
                   registeredState.configurationIdentifier != configuration.configurationIdentifier ||
                    registeredState.volumeUUID != volumeUUID {
                    states[configuration.configurationIdentifier] = .needsRepair(
                        "The registered external domain does not match this Mac's configuration."
                    )
                } else if registeredState.isDisconnected {
                    states[configuration.configurationIdentifier] = .authenticationRequired
                } else {
                    states[configuration.configurationIdentifier] = .connected
                }
                continue
            }

            switch configuration.storageLocation {
            case .onThisMac:
                #if os(macOS)
                states[configuration.configurationIdentifier] = .needsRepair(
                    "The File Provider domain is missing from this Mac."
                )
                #else
                // Other platforms do not expose registered-domain state.
                states[configuration.configurationIdentifier] = .connected
                #endif
            case .externalVolume(let volumeUUID, _):
                let mountedVolume = try externalVolumeSelector.mountedVolume(uuid: volumeUUID)
                states[configuration.configurationIdentifier] = mountedVolume == nil
                    ? .volumeUnavailable
                    : .needsRepair("The drive is connected, but its File Provider domain is missing.")
            }
        }
        placementStatesByConfigurationIdentifier = states
    }

    private func releaseKnownFoldersBeforeRemovingDomain(_ configuration: ProviderDomainConfiguration) async throws {
        #if os(macOS)
        try await refreshKnownFolderSyncStates()
        switch knownFolderSyncState(for: configuration) {
        case .active, .partial:
            try await domainRegistrar.releaseKnownFolders(for: configuration)
            try await refreshKnownFolderSyncStates()
        case .inactive, .unavailable:
            break
        }
        #endif
    }

    private func observeFileProviderDomainChanges() {
        #if os(macOS)
        fileProviderDomainChangeCancellable = NotificationCenter.default
            .publisher(for: .fileProviderDomainDidChange)
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in
                    try? await self?.refreshKnownFolderSyncStates()
                    try? await self?.refreshPlacementStates()
                }
            }
        #endif
    }

    private func isUserCancellation(_ error: Error) -> Bool {
        let nsError = error as NSError
        return nsError.domain == NSCocoaErrorDomain && nsError.code == NSUserCancelledError
    }

    private func refreshDraftFromSelectedDrive(accountIdentifier: String) {
        guard let selectedDriveID = selectedDriveIDs[accountIdentifier],
              let selectedDrive = drivesByAccountIdentifier[accountIdentifier]?.first(where: { $0.id == selectedDriveID })
        else {
            manualDriveIDs[accountIdentifier] = ""
            manualDriveNames[accountIdentifier] = ""
            return
        }
        manualDriveIDs[accountIdentifier] = String(selectedDrive.id)
        manualDriveNames[accountIdentifier] = selectedDrive.name
    }

    private func canCreateDomain(for drive: KDriveDriveSummary) -> Bool {
        guard drive.isUsableInternalDrive else {
            errorMessage = "Only usable internal kDrives can be added to Files."
            statusMessage = nil
            return false
        }
        return true
    }

    private func resolvedDriveDraft(accountIdentifier: String) -> (id: Int, name: String)? {
        if let selectedDriveID = selectedDriveIDs[accountIdentifier],
           let selectedDrive = drivesByAccountIdentifier[accountIdentifier]?.first(where: { $0.id == selectedDriveID }) {
            return (selectedDrive.id, selectedDrive.name)
        }

        guard let id = Int(trimmed(manualDriveIDs[accountIdentifier] ?? "")), id > 0 else {
            return nil
        }
        let name = trimmed(manualDriveNames[accountIdentifier] ?? "").nilIfEmpty ?? "kDrive \(id)"
        return (id, name)
    }

    private static func makeDefaultAccountStore() -> any ProviderAccountStoring {
        if let appGroupStore = try? ProviderAccountFileStore(appGroupIdentifier: ProviderConstants.appGroupIdentifier) {
            return appGroupStore
        }

        let applicationSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first ?? FileManager.default.temporaryDirectory
        return ProviderAccountFileStore(
            directoryURL: applicationSupport
                .appendingPathComponent("potassiumProvider", isDirectory: true)
                .appendingPathComponent("Accounts", isDirectory: true)
        )
    }

    private static func makeDefaultDomainStore() -> any DomainConfigurationStoring {
        if let appGroupStore = try? DomainConfigurationFileStore(appGroupIdentifier: ProviderConstants.appGroupIdentifier) {
            return appGroupStore
        }

        let applicationSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first ?? FileManager.default.temporaryDirectory
        return DomainConfigurationFileStore(
            directoryURL: applicationSupport
                .appendingPathComponent("potassiumProvider", isDirectory: true)
                .appendingPathComponent("DomainConfigurations", isDirectory: true)
        )
    }

    private static func makeDefaultRelocationJournalStore() -> any ProviderDomainRelocationJournaling {
        if let appGroupStore = try? ProviderDomainRelocationFileStore(
            appGroupIdentifier: ProviderConstants.appGroupIdentifier
        ) {
            return appGroupStore
        }

        let applicationSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first ?? FileManager.default.temporaryDirectory
        return ProviderDomainRelocationFileStore(
            directoryURL: applicationSupport
                .appendingPathComponent("potassiumProvider", isDirectory: true)
                .appendingPathComponent("DomainRelocations", isDirectory: true)
        )
    }

    private static func makeDefaultSnapshotStore() -> (any KDriveSnapshotStoring)? {
        try? KDriveSnapshotSQLiteStore(appGroupIdentifier: ProviderConstants.appGroupIdentifier)
    }

    private static func makeDefaultEventStore() -> (any KDriveProviderEventStoring)? {
        try? ProviderEventStoreFactory.makeDefault()
    }

    private func trimmed(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func migrateLegacyStateIfNeeded() async throws {
        let storedDomains = try await domainStore.allConfigurations()
        let legacyToken = try await tokenStore.loadLegacyToken()
        let needsLegacyAccount = legacyToken != nil ||
            storedDomains.contains { $0.accountIdentifier == ProviderConstants.legacyAccountIdentifier }

        guard needsLegacyAccount else { return }

        if try await accountStore.account(accountIdentifier: ProviderConstants.legacyAccountIdentifier) == nil {
            let now = Date()
            let authenticationKind: ProviderAccountAuthenticationKind = legacyToken?.refreshToken == nil ? .manualAccessToken : .oauth
            try await accountStore.save(ProviderAccount(
                accountIdentifier: ProviderConstants.legacyAccountIdentifier,
                displayName: "Legacy Account",
                authenticationKind: authenticationKind,
                createdAt: now,
                updatedAt: now
            ))
        }

        try await tokenStore.migrateLegacyToken(to: ProviderConstants.legacyAccountIdentifier)

        for configuration in storedDomains where configuration.accountIdentifier == ProviderConstants.legacyAccountIdentifier {
            try await domainStore.save(configuration)
        }
    }

    private func seedDraftState() {
        for account in accounts {
            seedDraftState(for: account.accountIdentifier)
        }
    }

    private func seedDraftState(for accountIdentifier: String) {
        if selectedDriveIDs[accountIdentifier] == nil {
            selectedDriveIDs[accountIdentifier] = drivesByAccountIdentifier[accountIdentifier]?.first?.id
        }
        if manualDriveIDs[accountIdentifier] == nil {
            manualDriveIDs[accountIdentifier] = ""
        }
        if manualDriveNames[accountIdentifier] == nil {
            manualDriveNames[accountIdentifier] = ""
        }
    }

    private func synchronizedDomainConfigurations() async throws -> (configurations: [ProviderDomainConfiguration], registrationError: Error?) {
        var configurations = try await domainStore.allConfigurations()
        let pendingRelocationConfigurationIdentifiers = Set(
            try await relocationJournalStore.allJournals().map(\.configurationIdentifier)
        )
        let accountLookup = Dictionary(uniqueKeysWithValues: accounts.map { ($0.accountIdentifier, $0) })
        let displayNames = desiredDomainDisplayNames(for: configurations, accounts: accountLookup)
        var registrationError: Error?

        for index in configurations.indices {
            let desiredDisplayName = displayNames[configurations[index].configurationIdentifier] ?? configurations[index].displayName
            if configurations[index].displayName != desiredDisplayName {
                configurations[index].displayName = desiredDisplayName
                configurations[index].updatedAt = Date()
                try await domainStore.save(configurations[index])
            }

            // Preserve the saved record so the user can explicitly remove it,
            // but never re-register an incompatible v1 domain with File
            // Provider. An already registered system domain remains inert
            // because every extension runtime load also fails closed.
            guard configurations[index].encryptionMode != .opaqueVaultV1 else {
                continue
            }

            // Stability Lab domains and ordinary user domains have disjoint
            // build identities. Never let launching the wrong profile silently
            // register the other profile's saved domain.
            guard configurations[index].isCompatible(with: .current) else { continue }

            if case .onThisMac = configurations[index].storageLocation,
               pendingRelocationConfigurationIdentifiers.contains(
                    configurations[index].configurationIdentifier
               ) == false {
                do {
                    try await domainRegistrar.addDomain(for: configurations[index])
                } catch {
                    registrationError = registrationError ?? error
                }
            }
        }

        return (
            configurations.sorted { lhs, rhs in
                lhs.displayName.localizedStandardCompare(rhs.displayName) == .orderedAscending
            },
            registrationError
        )
    }

    private func desiredDomainDisplayNames(
        for configurations: [ProviderDomainConfiguration],
        accounts: [String: ProviderAccount]
    ) -> [String: String] {
        let baseNames = Dictionary(uniqueKeysWithValues: configurations.map {
            let driveName = ProviderDomainConfiguration.finderDisplayName(forDriveName: $0.driveName)
            let displayName = $0.encryptionMode == .opaqueVaultV2
                ? "\(driveName) — Encrypted"
                : driveName
            return ($0.configurationIdentifier, displayName)
        })
        let groupedByBaseName = Dictionary(grouping: configurations) { configuration in
            baseNames[configuration.configurationIdentifier]?.localizedLowercase ?? configuration.driveName.localizedLowercase
        }

        var names: [String: String] = [:]
        for (_, group) in groupedByBaseName {
            if group.count == 1, let configuration = group.first {
                names[configuration.configurationIdentifier] = baseNames[configuration.configurationIdentifier]
                continue
            }

            for configuration in group {
                let baseName = baseNames[configuration.configurationIdentifier] ?? "kDrive"
                let accountName = accounts[configuration.accountIdentifier]?.displayName ?? "Account"
                names[configuration.configurationIdentifier] = "\(baseName) (\(accountName))"
            }
        }

        names = disambiguatedDisplayNames(names, configurations: configurations, suffix: { " - Drive \($0.driveID)" })
        names = disambiguatedDisplayNames(names, configurations: configurations, suffix: { " - \($0.domainIdentifier.prefix(8))" })
        return names
    }

    private func disambiguatedDisplayNames(
        _ names: [String: String],
        configurations: [ProviderDomainConfiguration],
        suffix: (ProviderDomainConfiguration) -> String
    ) -> [String: String] {
        let groupedNames = Dictionary(grouping: configurations) { configuration in
            names[configuration.configurationIdentifier] ?? configuration.displayName
        }
        var updatedNames = names

        for (_, group) in groupedNames where group.count > 1 {
            for configuration in group {
                let currentName = updatedNames[configuration.configurationIdentifier] ?? configuration.displayName
                updatedNames[configuration.configurationIdentifier] = currentName + suffix(configuration)
            }
        }

        return updatedNames
    }

    private func recordAppFailure(
        kind: KDriveProviderActivityKind,
        summary: String,
        error: Error,
        category: KDriveProviderActivityErrorCategory
    ) async {
        guard let eventStore else { return }

        do {
            try await eventStore.recordActivity(KDriveProviderActivityEvent(
                domainIdentifier: ProviderConstants.appActivityDomainIdentifier,
                driveID: 0,
                kind: kind,
                scope: .app,
                outcome: .failure,
                severity: .error,
                itemIdentifier: nil,
                itemName: nil,
                itemPath: nil,
                summary: summary,
                diagnostic: appDiagnostic(for: error, category: category),
                correlationID: UUID().uuidString
            ))
        } catch {
            Self.log.error("failed to save app failure activity event: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func appDiagnostic(
        for error: Error,
        category preferredCategory: KDriveProviderActivityErrorCategory
    ) -> KDriveProviderActivityErrorDiagnostic {
        let nsError = error as NSError
        let diagnosticError = FileProviderDomainRegistrationDiagnostics
            .applicationExtensionNotFoundError(in: error) ?? nsError
        let category = appErrorCategory(for: error, nsError: nsError, preferredCategory: preferredCategory)
        let recoverySuggestion = FileProviderDomainRegistrationDiagnostics
            .recoverySuggestion(for: error)
            ?? (error as? LocalizedError)?.recoverySuggestion
        let diagnosticSummary = FileProviderDomainRegistrationDiagnostics
            .diagnosticSummary(for: error)
            ?? appDiagnosticSummary(for: category)
        return KDriveProviderActivityErrorDiagnostic(
            errorCategory: category,
            underlyingErrorDomain: diagnosticError.domain,
            underlyingErrorCode: diagnosticError.code,
            recoverySuggestion: recoverySuggestion,
            diagnosticSummary: diagnosticSummary
        )
    }

    private func appErrorCategory(
        for error: Error,
        nsError: NSError,
        preferredCategory: KDriveProviderActivityErrorCategory
    ) -> KDriveProviderActivityErrorCategory {
        if error is KDriveOAuthError || error is KeychainTokenStoreError || error is PotassiumProviderAppModelError {
            return .authentication
        }
        if error is KDriveSnapshotStoreError {
            return .snapshot
        }
        if error is ProviderAccountStoreError || error is DomainConfigurationStoreError {
            return .storage
        }
        if nsError.domain == NSURLErrorDomain {
            return .network
        }
        if nsError.domain == NSCocoaErrorDomain {
            return .storage
        }
        return preferredCategory
    }

    private func appDiagnosticSummary(for category: KDriveProviderActivityErrorCategory) -> String {
        switch category {
        case .authentication:
            return "The app could not complete an authentication operation."
        case .network:
            return "The app could not reach the remote service."
        case .api:
            return "The remote API rejected an app request."
        case .fileProvider:
            return "The app could not complete File Provider domain management."
        case .listing:
            return "The app could not process a remote listing."
        case .snapshot:
            return "The app could not update local sync state."
        case .storage:
            return "The app could not read or write local state."
        case .validation:
            return "The app could not validate the requested operation."
        case .mutationConflict:
            return "The app detected a provider mutation conflict."
        case .unknown:
            return "The app encountered an unexpected error."
        }
    }
}

private enum FileProviderDomainRegistrationDiagnostics {
    static let userFacingMessage =
        "macOS cannot find this app's File Provider extension. Run potassiumProvider on My Mac from Xcode (not a test build), then try again."

    private static let errorDomain = "NSFileProviderErrorDomain"
    private static let applicationExtensionNotFoundCode = -2014

    static func applicationExtensionNotFoundError(in error: Error) -> NSError? {
        var candidate: NSError? = error as NSError

        // File Provider commonly wraps -2014 in a generic -2001 error. Keep
        // following NSUnderlyingErrorKey so the activity shows the actionable
        // cause rather than only the outer wrapper.
        for _ in 0..<16 {
            guard let current = candidate else { return nil }
            if current.domain == errorDomain,
               current.code == applicationExtensionNotFoundCode {
                return current
            }
            candidate = current.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return nil
    }

    static func recoverySuggestion(for error: Error) -> String? {
        guard applicationExtensionNotFoundError(in: error) != nil else { return nil }
        return "Run the containing potassiumProvider app with the My Mac destination, not an XCTest/test-derived app. If it still fails, clean stale File Provider registrations and relaunch the app."
    }

    static func diagnosticSummary(for error: Error) -> String? {
        guard applicationExtensionNotFoundError(in: error) != nil else { return nil }
        return "macOS rejected domain registration because the app bundle did not expose a usable File Provider extension (NSFileProviderErrorDomain -2014)."
    }
}

enum PotassiumProviderAppModelError: Error, Equatable, LocalizedError {
    case missingAccount
    case missingToken
    case expiredToken
    case externalVolumeUnavailable
    case externalVolumeIdentityMismatch
    case registeredTargetMissing
    case unsupportedStorageRelocation
    case storageMoveAndRecoveryFailed(move: String, recovery: String)

    var errorDescription: String? {
        switch self {
        case .missingAccount:
            return "Choose an account before loading drives."
        case .missingToken:
            return "Connect to kDrive before loading drives."
        case .expiredToken:
            return "The saved access token has expired. Reconnect to kDrive."
        case .externalVolumeUnavailable:
            return "Connect the configured external drive and try again."
        case .externalVolumeIdentityMismatch:
            return "The selected drive changed while File Provider was preparing it."
        case .registeredTargetMissing:
            return "The replacement File Provider domain is no longer registered."
        case .unsupportedStorageRelocation:
            return "Encrypted vault storage cannot be moved because changing the File Provider domain identity would discard its local rollback witness."
        case .storageMoveAndRecoveryFailed(let move, let recovery):
            return "The storage move failed (\(move)) and the original placement could not be recovered (\(recovery))."
        }
    }
}

private struct StabilityLabAppContext {
    let domain: ProviderDomainConfiguration
    let remoteConfiguration: StabilityLabRemoteConfiguration
    let coordinator: StabilityLabRemoteCoordinator
}

private enum StabilityLabAppError: Error, Equatable {
    case stabilityBuildRequired
    case driveAccessNotVerified
    case domainIsolationRequired
    case singleLabRequired
    case invalidLocalOwnershipEvidence
    case domainRegistrationFailed
    case preflightRejected
    case noActiveRun
}

private enum VaultDomainRegistrationError: Error, LocalizedError {
    case vaultAlreadyRegistered

    var errorDescription: String? {
        "This encrypted vault is already registered on this device."
    }
}

private enum KnownFolderSetupError: Error, LocalizedError {
    case legacyMigrationRequired
    case partialClaimRequiresRepair
    case preflightFailed
    case unsupportedEncryptedVaultFormat

    var errorDescription: String? {
        switch self {
        case .legacyMigrationRequired:
            return "Desktop and Documents are owned by a legacy plaintext Potassium domain. Safe encrypted migration is not implemented, so ownership cannot switch to this vault."
        case .partialClaimRequiresRepair:
            return "Only one known folder is currently claimed. Stop the partial configuration before enabling both folders again."
        case .preflightFailed:
            return "Desktop and Documents protection did not pass its unlock and reachability checks."
        case .unsupportedEncryptedVaultFormat:
            return "This experimental encrypted-vault format is unsupported. Export any recoverable data with an older build; this app will not activate or mutate it."
        }
    }
}

private extension String {
    var nilIfEmpty: String? {
        isEmpty ? nil : self
    }
}

private struct OAuthIDTokenDisplayNameClaims: Decodable {
    let name: String?
    let givenName: String?
    let familyName: String?

    enum CodingKeys: String, CodingKey {
        case name
        case givenName = "given_name"
        case familyName = "family_name"
    }
}
