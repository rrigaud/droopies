//
//  CloudAccountStore.swift
//  Droopies
//
//  Gestionnaire centralisé multi-comptes des services Cloud (Dropbox, Google Drive, etc.).
//  Permet de configurer plusieurs comptes (y compris plusieurs comptes d'un même fournisseur,
//  ex. Dropbox Perso + Dropbox Pro) avec isolation complète des jetons OAuth, du dossier source
//  et de l'état de synchronisation hors-ligne.
//

import Foundation
import SwiftUI
import Observation

/// Niveau d'accès du service Cloud vis-à-vis des données de l'utilisateur.
public enum CloudAccessScope: Sendable, Equatable {
    case isolatedDroopies
    case fullDrive

    public var iconName: String {
        switch self {
        case .isolatedDroopies: return "lock.shield.fill"
        case .fullDrive: return "externaldrive.badge.checkmark"
        }
    }

    public var shortLabel: String {
        switch self {
        case .isolatedDroopies: return "Restreint"
        case .fullDrive: return "Total"
        }
    }

    public var badgeColor: Color {
        switch self {
        case .isolatedDroopies, .fullDrive: return .green
        }
    }

    public func popoverTitle(for provider: AppSettings.StorageProviderType) -> String {
        switch self {
        case .isolatedDroopies:
            return "Accès restreint à Droopies (\(provider.displayName))"
        case .fullDrive:
            return "Accès complet (\(provider.displayName))"
        }
    }

    public func popoverDescription(for provider: AppSettings.StorageProviderType) -> String {
        switch (self, provider) {
        case (.isolatedDroopies, .dropbox):
            return "Droopies utilise un dossier applicatif dédié (Applications/Droopies). L'application n'a accès qu'aux fichiers placés dans ce dossier ; le reste de votre Dropbox demeure strictement privé et inaccessible."
        case (.isolatedDroopies, .googleDrive):
            return "Droopies utilise la portée restreinte drive.file : l'application accède uniquement aux dossiers et fichiers qu'elle crée dans Mon Drive › Droopies. Tous vos autres fichiers Google Drive restent invisibles et protégés."
        case (.isolatedDroopies, _):
            return "Droopies accède uniquement à son dossier applicatif dédié. Vos autres fichiers personnels ne sont jamais lus ni modifiés."
        case (.fullDrive, .nextcloud):
            return "La connexion Nextcloud / Nuage utilise WebDAV avec un mot de passe d'application dédié. Droopies range vos évaluations dans le dossier « Droopies » sans jamais toucher à vos autres dossiers."
        case (.fullDrive, _):
            return "Ce connecteur dispose d'un accès étendu à votre espace Cloud afin de parcourir vos dossiers existants."
        }
    }
}

/// Profil d'un compte Cloud configuré dans Droopies.
public struct CloudAccountProfile: Identifiable, Codable, Hashable, Sendable {
    public let id: UUID
    public var providerType: AppSettings.StorageProviderType
    public var label: String
    public var rootFolderPath: String
    public var customKeyOverride: String
    public var accountDisplayName: String?
    public var accountEmail: String?
    public var createdAt: Date

    public init(
        id: UUID = UUID(),
        providerType: AppSettings.StorageProviderType,
        label: String = "",
        rootFolderPath: String = "",
        customKeyOverride: String = "",
        accountDisplayName: String? = nil,
        accountEmail: String? = nil,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.providerType = providerType
        self.label = label
        self.rootFolderPath = rootFolderPath
        self.customKeyOverride = customKeyOverride
        self.accountDisplayName = accountDisplayName
        self.accountEmail = accountEmail
        self.createdAt = createdAt
    }

    public var accessScope: CloudAccessScope {
        switch providerType {
        case .dropbox, .googleDrive:
            return .isolatedDroopies
        case .oneDrive, .nextcloud, .local:
            return .fullDrive
        }
    }

    public var effectiveLabel: String {
        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "Personnel" : trimmed
    }

    public var displayTitle: String {
        "\(providerType.displayName) · \(effectiveLabel)"
    }

    public var folderDisplayLabel: String {
        let clean = rootFolderPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if clean.isEmpty {
            return "À choisir…"
        }
        return "/\(clean)"
    }

    public var breadcrumbTitle: String {
        let clean = rootFolderPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let folder = clean.isEmpty ? "Racine" : clean
        return "\(providerType.displayName) › \(folder)"
    }

    public var switchAlertTitle: String {
        "Basculer sur « \(effectiveLabel) » : \(breadcrumbTitle)"
    }
}

@Observable
@MainActor
public final class CloudAccountStore {
    public static let shared = CloudAccountStore()

    /// Fournisseurs disponibles pour l'ajout d'un service Cloud.
    public static let supportedProviders: [AppSettings.StorageProviderType] = [.dropbox, .googleDrive, .nextcloud]

    private static let kProfilesKey = "droopies_cloud_profiles_v1"
    private static let kActiveProfileIDKey = "droopies_active_cloud_profile_id"

    public private(set) var profiles: [CloudAccountProfile] = []
    public var activeProfileID: UUID? {
        didSet {
            if let activeProfileID {
                UserDefaults.standard.set(activeProfileID.uuidString, forKey: Self.kActiveProfileIDKey)
            } else {
                UserDefaults.standard.removeObject(forKey: Self.kActiveProfileIDKey)
            }
        }
    }

    /// Incrémenté lorsqu'une session OAuth change afin de forcer le rafraîchissement des vues SwiftUI.
    public private(set) var credentialsRevision: Int = 0

    private init() {
        loadOrMigrateProfiles()
    }

    // MARK: - Persistance & Migration Initiale

    private func loadOrMigrateProfiles() {
        let defaults = UserDefaults.standard

        if let data = defaults.data(forKey: Self.kProfilesKey),
           let decoded = try? JSONDecoder().decode([CloudAccountProfile].self, from: data) {
            self.profiles = decoded
            let didNormalize = normalizeEmptyLabels()
            if let rawID = defaults.string(forKey: Self.kActiveProfileIDKey),
               let uuid = UUID(uuidString: rawID),
               self.profiles.contains(where: { $0.id == uuid }) {
                self.activeProfileID = uuid
            } else {
                self.activeProfileID = self.profiles.first(where: { isConnected($0) })?.id ?? self.profiles.first?.id
            }
            if didNormalize {
                saveProfiles()
            }
            return
        }

        // Migration unique depuis les emplacements historiques mono-compte
        var migrated: [CloudAccountProfile] = []
        let selectedProviderRaw = defaults.string(forKey: "droopies_selected_provider")
        let selectedFolderLegacy = defaults.string(forKey: "droopies_selected_folder") ?? ""

        // 1. Ancien compte Dropbox
        let dbToken = defaults.string(forKey: "droopies_dropbox_token") ?? ""
        let dbRefresh = defaults.string(forKey: "droopies_dropbox_refresh_token") ?? ""
        let dbAppKey = defaults.string(forKey: "droopies_dropbox_app_key") ?? ""
        let dbRoot = defaults.string(forKey: "droopies_dropbox_root_path")
            ?? (selectedProviderRaw == AppSettings.StorageProviderType.dropbox.rawValue ? selectedFolderLegacy : "")
        let dbName = defaults.string(forKey: "droopies_dropbox_account_name")
        let dbEmail = defaults.string(forKey: "droopies_dropbox_account_email")
        let dbExpires = defaults.double(forKey: "droopies_dropbox_token_expires_at")

        if !dbToken.isEmpty || !dbRefresh.isEmpty {
            let id = UUID()
            copyScopedValue(dbToken, profileID: id, suffix: "token")
            copyScopedValue(dbRefresh, profileID: id, suffix: "refresh_token")
            copyScopedValue(dbAppKey, profileID: id, suffix: "app_key")
            copyScopedValue(dbRoot, profileID: id, suffix: "root_path")
            copyScopedValue(dbName, profileID: id, suffix: "account_name")
            copyScopedValue(dbEmail, profileID: id, suffix: "account_email")
            if dbExpires > 0 {
                defaults.set(dbExpires, forKey: Self.scopedKey(for: id, suffix: "token_expires_at"))
            }
            migrated.append(CloudAccountProfile(
                id: id,
                providerType: .dropbox,
                label: "",
                rootFolderPath: dbRoot,
                customKeyOverride: dbAppKey == DropboxOAuthManager.defaultAppKey ? "" : dbAppKey,
                accountDisplayName: dbName,
                accountEmail: dbEmail
            ))
        }

        // 2. Ancien compte Google Drive
        let gdToken = defaults.string(forKey: "droopies_gdrive_token") ?? ""
        let gdRefresh = defaults.string(forKey: "droopies_gdrive_refresh_token") ?? ""
        let gdClientID = defaults.string(forKey: "droopies_gdrive_client_id") ?? ""
        let gdRoot = defaults.string(forKey: "droopies_gdrive_root_path")
            ?? (selectedProviderRaw == AppSettings.StorageProviderType.googleDrive.rawValue ? selectedFolderLegacy : "")
        let gdName = defaults.string(forKey: "droopies_gdrive_account_name")
        let gdEmail = defaults.string(forKey: "droopies_gdrive_account_email")
        let gdExpires = defaults.double(forKey: "droopies_gdrive_token_expires_at")

        if !gdToken.isEmpty || !gdRefresh.isEmpty {
            let id = UUID()
            copyScopedValue(gdToken, profileID: id, suffix: "token")
            copyScopedValue(gdRefresh, profileID: id, suffix: "refresh_token")
            copyScopedValue(gdClientID, profileID: id, suffix: "client_id")
            copyScopedValue(gdRoot, profileID: id, suffix: "root_path")
            copyScopedValue(gdName, profileID: id, suffix: "account_name")
            copyScopedValue(gdEmail, profileID: id, suffix: "account_email")
            if gdExpires > 0 {
                defaults.set(gdExpires, forKey: Self.scopedKey(for: id, suffix: "token_expires_at"))
            }
            migrated.append(CloudAccountProfile(
                id: id,
                providerType: .googleDrive,
                label: "",
                rootFolderPath: gdRoot,
                customKeyOverride: gdClientID == GoogleDriveOAuthManager.defaultClientID ? "" : gdClientID,
                accountDisplayName: gdName,
                accountEmail: gdEmail
            ))
        }

        self.profiles = migrated
        _ = normalizeEmptyLabels()

        if let selectedProviderRaw,
           let preferredType = AppSettings.StorageProviderType(rawValue: selectedProviderRaw),
           let matching = self.profiles.first(where: { $0.providerType == preferredType }) {
            self.activeProfileID = matching.id
        } else {
            self.activeProfileID = self.profiles.first?.id
        }

        saveProfiles()
    }

    @discardableResult
    private func normalizeEmptyLabels() -> Bool {
        var changed = false
        for idx in profiles.indices {
            if profiles[idx].label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let fallback = nextDefaultLabel(for: profiles[idx].providerType, excludingID: profiles[idx].id)
                profiles[idx].label = fallback
                changed = true
            }
        }
        return changed
    }

    /// Génère un nom de profil par défaut (« Personnel », « Personnel 2 », etc.) pour le fournisseur donné.
    public func nextDefaultLabel(for providerType: AppSettings.StorageProviderType, excludingID: UUID? = nil) -> String {
        let existingLower = Set(
            profiles
                .filter { $0.providerType == providerType && $0.id != excludingID }
                .map { $0.label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                .filter { !$0.isEmpty }
        )
        if !existingLower.contains("personnel") {
            return "Personnel"
        }
        var index = 2
        while existingLower.contains("personnel \(index)") {
            index += 1
        }
        return "Personnel \(index)"
    }

    private func copyScopedValue(_ value: String?, profileID: UUID, suffix: String) {
        guard let value, !value.isEmpty else { return }
        UserDefaults.standard.set(value, forKey: Self.scopedKey(for: profileID, suffix: suffix))
    }

    private static func scopedKey(for profileID: UUID, suffix: String) -> String {
        "droopies_cloud_profile_\(profileID.uuidString)_\(suffix)"
    }

    private func saveProfiles() {
        if let encoded = try? JSONEncoder().encode(profiles) {
            UserDefaults.standard.set(encoded, forKey: Self.kProfilesKey)
        }
    }

    // MARK: - Lecture d'état

    public var activeProfile: CloudAccountProfile? {
        guard let activeProfileID else { return nil }
        return profiles.first(where: { $0.id == activeProfileID })
    }

    public func profile(withID id: UUID?) -> CloudAccountProfile? {
        guard let id else { return nil }
        return profiles.first(where: { $0.id == id })
    }

    public var connectedProfiles: [CloudAccountProfile] {
        _ = credentialsRevision
        return profiles.filter { isConnected($0) }
    }

    public func isConnected(_ profile: CloudAccountProfile) -> Bool {
        _ = credentialsRevision
        return makeProvider(for: profile).isConnected
    }

    public func isConfigured(_ profile: CloudAccountProfile) -> Bool {
        switch profile.providerType {
        case .dropbox:
            let key = profile.customKeyOverride.trimmingCharacters(in: .whitespacesAndNewlines)
            return !(key.isEmpty ? DropboxOAuthManager.defaultAppKey : key).isEmpty
        case .googleDrive:
            let clientID = profile.customKeyOverride.trimmingCharacters(in: .whitespacesAndNewlines)
            return !(clientID.isEmpty ? GoogleDriveOAuthManager.defaultClientID : clientID).isEmpty
        case .nextcloud:
            let server = profile.customKeyOverride.trimmingCharacters(in: .whitespacesAndNewlines)
            let savedServer = UserDefaults.standard.string(forKey: Self.scopedKey(for: profile.id, suffix: "server_url")) ?? ""
            let effective = server.isEmpty ? savedServer : server
            return NextcloudAuthManager.normalizeServerURL(effective) != nil
        default:
            return false
        }
    }

    public func makeProvider(for profile: CloudAccountProfile) -> any CloudAccountConfigurableProvider {
        switch profile.providerType {
        case .googleDrive:
            return GoogleDriveStorageProvider(
                profileID: profile.id,
                clientID: profile.customKeyOverride,
                rootFolderPath: profile.rootFolderPath,
                accountDisplayName: profile.accountDisplayName,
                accountEmail: profile.accountEmail
            )
        case .nextcloud:
            return NextcloudStorageProvider(
                profileID: profile.id,
                serverURL: profile.customKeyOverride,
                rootFolderPath: profile.rootFolderPath,
                accountDisplayName: profile.accountDisplayName,
                accountEmail: profile.accountEmail
            )
        default:
            return DropboxStorageProvider(
                profileID: profile.id,
                appKey: profile.customKeyOverride,
                rootFolderPath: profile.rootFolderPath,
                accountDisplayName: profile.accountDisplayName,
                accountEmail: profile.accountEmail
            )
        }
    }

    public func makeProvider(forProfileID id: UUID) -> (any CloudAccountConfigurableProvider)? {
        guard let profile = profile(withID: id) else { return nil }
        return makeProvider(for: profile)
    }

    /// Construit le fournisseur Cloud actif persisté pour `StorageManager` et `SplashSetupView`.
    public func makeActiveSavedProvider() -> any StorageProvider {
        if let active = activeProfile {
            return makeProvider(for: active)
        }
        return Self.resolveSavedActiveProvider()
    }

    /// Résolution synchrone et thread-safe (`nonisolated`) pour l'initialisation de `StorageManager`.
    nonisolated public static func resolveSavedActiveProvider() -> StorageProvider {
        let defaults = UserDefaults.standard
        if let data = defaults.data(forKey: "droopies_cloud_profiles_v1"),
           let decoded = try? JSONDecoder().decode([CloudAccountProfile].self, from: data),
           !decoded.isEmpty {
            let activeID = defaults.string(forKey: "droopies_active_cloud_profile_id").flatMap(UUID.init(uuidString:))
            if let chosen = decoded.first(where: { $0.id == activeID }) ?? decoded.first {
                switch chosen.providerType {
                case .googleDrive:
                    return GoogleDriveStorageProvider(
                        profileID: chosen.id,
                        clientID: chosen.customKeyOverride,
                        rootFolderPath: chosen.rootFolderPath,
                        accountDisplayName: chosen.accountDisplayName,
                        accountEmail: chosen.accountEmail
                    )
                case .nextcloud:
                    return NextcloudStorageProvider(
                        profileID: chosen.id,
                        serverURL: chosen.customKeyOverride,
                        rootFolderPath: chosen.rootFolderPath,
                        accountDisplayName: chosen.accountDisplayName,
                        accountEmail: chosen.accountEmail
                    )
                default:
                    return DropboxStorageProvider(
                        profileID: chosen.id,
                        appKey: chosen.customKeyOverride,
                        rootFolderPath: chosen.rootFolderPath,
                        accountDisplayName: chosen.accountDisplayName,
                        accountEmail: chosen.accountEmail
                    )
                }
            }
        }

        // Fallback rétrocompatible si aucun profil v1 n'est encore persisté
        let savedTypeRaw = defaults.string(forKey: "droopies_selected_provider")
        switch savedTypeRaw {
        case AppSettings.StorageProviderType.googleDrive.rawValue:
            return GoogleDriveStorageProvider()
        case AppSettings.StorageProviderType.nextcloud.rawValue:
            return NextcloudStorageProvider()
        default:
            return DropboxStorageProvider()
        }
    }

    // MARK: - Actions CRUD & OAuth sur les Profils

    /// Crée immédiatement une ligne de profil (brouillon ou prêt à configurer).
    @discardableResult
    public func addDraftProfile(providerType: AppSettings.StorageProviderType, label: String = "") -> CloudAccountProfile {
        let clean = label.trimmingCharacters(in: .whitespacesAndNewlines)
        let profile = CloudAccountProfile(
            providerType: providerType,
            label: clean
        )
        profiles.append(profile)
        saveProfiles()
        return profile
    }

    /// Met à jour les métadonnées éditables d'un profil (libellé, clé avancée) sans modifier ses jetons OAuth.
    public func updateConfiguration(
        id: UUID,
        label: String,
        customKeyOverride: String
    ) {
        guard let idx = profiles.firstIndex(where: { $0.id == id }) else { return }
        let cleanLabel = label.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedLabel = cleanLabel.isEmpty
            ? (profiles[idx].label.isEmpty ? nextDefaultLabel(for: profiles[idx].providerType, excludingID: id) : profiles[idx].label)
            : cleanLabel
        let cleanKey = customKeyOverride.trimmingCharacters(in: .whitespacesAndNewlines)

        profiles[idx].label = resolvedLabel
        profiles[idx].customKeyOverride = cleanKey

        let defaults = UserDefaults.standard
        switch profiles[idx].providerType {
        case .dropbox:
            if cleanKey.isEmpty {
                defaults.removeObject(forKey: Self.scopedKey(for: id, suffix: "app_key"))
            } else {
                defaults.set(cleanKey, forKey: Self.scopedKey(for: id, suffix: "app_key"))
            }
        case .googleDrive:
            if cleanKey.isEmpty {
                defaults.removeObject(forKey: Self.scopedKey(for: id, suffix: "client_id"))
            } else {
                defaults.set(cleanKey, forKey: Self.scopedKey(for: id, suffix: "client_id"))
            }
        case .nextcloud:
            let normalized = NextcloudAuthManager.normalizeServerURL(cleanKey)?.absoluteString ?? cleanKey
            profiles[idx].customKeyOverride = normalized
            if normalized.isEmpty {
                defaults.removeObject(forKey: Self.scopedKey(for: id, suffix: "server_url"))
            } else {
                defaults.set(normalized, forKey: Self.scopedKey(for: id, suffix: "server_url"))
            }
        default:
            break
        }

        saveProfiles()
        credentialsRevision &+= 1
    }

    /// Lance l'authentification OAuth pour le profil donné, sauvegarde ses jetons isolés et récupère son nom/email.
    /// Ne bascule PAS sur ce profil si un autre compte actif est déjà connecté, sauf s'il s'agit du tout premier service connecté.
    @discardableResult
    public func connectProfile(
        id: UUID,
        label: String? = nil,
        customKeyOverride: String? = nil
    ) async throws -> (profile: CloudAccountProfile, shouldAutoActivate: Bool) {
        guard let idx = profiles.firstIndex(where: { $0.id == id }) else {
            throw StorageError.unknown("Profil Cloud introuvable.")
        }

        if let label {
            profiles[idx].label = label.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let customKeyOverride {
            profiles[idx].customKeyOverride = customKeyOverride.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        let target = profiles[idx]
        let hasOtherConnectedSameProvider = profiles.contains {
            $0.id != target.id && $0.providerType == target.providerType && isConnected($0)
        }
        let hadConnectedActive = activeProfile.map { isConnected($0) } ?? false

        let keyOverride = target.customKeyOverride.trimmingCharacters(in: .whitespacesAndNewlines)

        switch target.providerType {
        case .dropbox:
            let session = try await DropboxOAuthManager.shared.signInWithDropbox(
                customAppKey: keyOverride.isEmpty ? nil : keyOverride,
                forceAccountPrompt: hasOtherConnectedSameProvider,
                persistToLegacyDefaults: false
            )
            let provider = DropboxStorageProvider(profileID: target.id)
            provider.configure(session: session, rootFolderPath: target.rootFolderPath.isEmpty ? nil : target.rootFolderPath)
            profiles[idx].accountDisplayName = session.displayName
            profiles[idx].accountEmail = session.email

        case .googleDrive:
            let session = try await GoogleDriveOAuthManager.shared.signInWithGoogle(
                customClientID: keyOverride.isEmpty ? nil : keyOverride,
                forceAccountPrompt: hasOtherConnectedSameProvider,
                persistToLegacyDefaults: false
            )
            let provider = GoogleDriveStorageProvider(profileID: target.id)
            provider.configure(session: session, rootFolderPath: target.rootFolderPath.isEmpty ? nil : target.rootFolderPath)
            profiles[idx].accountDisplayName = session.displayName
            profiles[idx].accountEmail = session.email

        case .nextcloud:
            let savedServer = UserDefaults.standard.string(forKey: Self.scopedKey(for: target.id, suffix: "server_url")) ?? ""
            let effectiveServer = keyOverride.isEmpty ? savedServer : keyOverride
            let session = try await NextcloudAuthManager.shared.signInWithNextcloud(
                serverURL: effectiveServer,
                forceAccountPrompt: hasOtherConnectedSameProvider
            )
            let provider = NextcloudStorageProvider(profileID: target.id)
            provider.configure(session: session, rootFolderPath: target.rootFolderPath.isEmpty ? nil : target.rootFolderPath)
            profiles[idx].customKeyOverride = session.serverURL
            profiles[idx].accountDisplayName = session.displayName
            profiles[idx].accountEmail = session.email

        default:
            throw StorageError.unknown("Fournisseur Cloud non encore pris en charge.")
        }

        let shouldAutoActivate = !hadConnectedActive || activeProfileID == target.id
        if shouldAutoActivate {
            activeProfileID = target.id
            UserDefaults.standard.set(target.providerType.rawValue, forKey: "droopies_selected_provider")
        }

        saveProfiles()
        credentialsRevision &+= 1
        return (profiles[idx], shouldAutoActivate)
    }

    /// Connexion manuelle Nextcloud / Nuage via identifiant et mot de passe d'application généré côté serveur.
    @discardableResult
    public func connectNextcloudManually(
        id: UUID,
        label: String? = nil,
        serverURL: String,
        loginName: String,
        appPassword: String
    ) async throws -> (profile: CloudAccountProfile, shouldAutoActivate: Bool) {
        guard let idx = profiles.firstIndex(where: { $0.id == id }) else {
            throw StorageError.unknown("Profil Cloud introuvable.")
        }
        if let label {
            profiles[idx].label = label.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let hadConnectedActive = activeProfile.map { isConnected($0) } ?? false

        let session = try await NextcloudAuthManager.shared.verifyManualCredentials(
            serverURL: serverURL,
            loginName: loginName,
            appPassword: appPassword
        )
        let provider = NextcloudStorageProvider(profileID: profiles[idx].id)
        provider.configure(
            session: session,
            rootFolderPath: profiles[idx].rootFolderPath.isEmpty ? nil : profiles[idx].rootFolderPath
        )
        profiles[idx].customKeyOverride = session.serverURL
        profiles[idx].accountDisplayName = session.displayName
        profiles[idx].accountEmail = session.email

        let shouldAutoActivate = !hadConnectedActive || activeProfileID == profiles[idx].id
        if shouldAutoActivate {
            activeProfileID = profiles[idx].id
            UserDefaults.standard.set(AppSettings.StorageProviderType.nextcloud.rawValue, forKey: "droopies_selected_provider")
        }

        saveProfiles()
        credentialsRevision &+= 1
        return (profiles[idx], shouldAutoActivate)
    }

    /// Met à jour le dossier source d'un profil (et bascule le cache si ce profil est actuellement actif).
    public func updateRootFolderPath(
        _ path: String,
        for profileID: UUID,
        using appState: AppState? = nil
    ) async {
        let clean = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let idx = profiles.firstIndex(where: { $0.id == profileID }) else { return }
        profiles[idx].rootFolderPath = clean
        makeProvider(for: profiles[idx]).setRootFolderPath(clean)
        saveProfiles()
        credentialsRevision &+= 1

        if profileID == activeProfileID, let appState {
            await appState.switchSourceFolder(to: clean)
        }
    }

    /// Synchronise le dossier source du profil actif lorsqu'il a été modifié depuis l'assistant de démarrage ou un picker.
    public func syncActiveProfileRootFolder(_ path: String) {
        let clean = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let activeProfileID,
              let idx = profiles.firstIndex(where: { $0.id == activeProfileID }) else { return }
        if profiles[idx].rootFolderPath != clean {
            profiles[idx].rootFolderPath = clean
            makeProvider(for: profiles[idx]).setRootFolderPath(clean)
            saveProfiles()
            credentialsRevision &+= 1
        }
    }

    private func makeLegacyProvider(for providerType: AppSettings.StorageProviderType) -> any CloudAccountConfigurableProvider {
        switch providerType {
        case .googleDrive:
            return GoogleDriveStorageProvider()
        case .nextcloud:
            return NextcloudStorageProvider()
        default:
            return DropboxStorageProvider()
        }
    }

    /// Enregistre ou met à jour un profil après une connexion effectuée depuis l'écran d'accueil (Splash).
    @discardableResult
    public func syncProfileFromSplashLogin(
        providerType: AppSettings.StorageProviderType,
        rootFolderPath: String
    ) -> CloudAccountProfile {
        let defaults = UserDefaults.standard
        let cleanRoot = rootFolderPath.trimmingCharacters(in: .whitespacesAndNewlines)

        // S'il existe déjà un profil actif du même type, on le met à jour
        if let activeID = activeProfileID,
           let idx = profiles.firstIndex(where: { $0.id == activeID && $0.providerType == providerType }) {
            let legacyProvider = makeLegacyProvider(for: providerType)
            copyLegacySession(from: providerType, toProfileID: activeID, rootFolderPath: cleanRoot)
            profiles[idx].rootFolderPath = cleanRoot
            profiles[idx].accountDisplayName = legacyProvider.accountDisplayName
            profiles[idx].accountEmail = legacyProvider.accountEmail
            if let nc = legacyProvider as? NextcloudStorageProvider {
                profiles[idx].customKeyOverride = nc.serverURL
            }
            saveProfiles()
            credentialsRevision &+= 1
            return profiles[idx]
        }

        // Sinon si un profil du même type existe déjà (ex. reconnecté depuis le Splash)
        if let idx = profiles.firstIndex(where: { $0.providerType == providerType }) {
            let existingID = profiles[idx].id
            let legacyProvider = makeLegacyProvider(for: providerType)
            copyLegacySession(from: providerType, toProfileID: existingID, rootFolderPath: cleanRoot)
            profiles[idx].rootFolderPath = cleanRoot
            profiles[idx].accountDisplayName = legacyProvider.accountDisplayName
            profiles[idx].accountEmail = legacyProvider.accountEmail
            if let nc = legacyProvider as? NextcloudStorageProvider {
                profiles[idx].customKeyOverride = nc.serverURL
            }
            activeProfileID = existingID
            defaults.set(providerType.rawValue, forKey: "droopies_selected_provider")
            saveProfiles()
            credentialsRevision &+= 1
            return profiles[idx]
        }

        // Nouveau profil créé depuis le Splash
        let newID = UUID()
        copyLegacySession(from: providerType, toProfileID: newID, rootFolderPath: cleanRoot)
        let legacyProvider = makeLegacyProvider(for: providerType)
        let customKey: String
        if providerType == .dropbox {
            let ak = defaults.string(forKey: "droopies_dropbox_app_key") ?? ""
            customKey = (ak == DropboxOAuthManager.defaultAppKey) ? "" : ak
        } else if providerType == .googleDrive {
            let cid = defaults.string(forKey: "droopies_gdrive_client_id") ?? ""
            customKey = (cid == GoogleDriveOAuthManager.defaultClientID) ? "" : cid
        } else if providerType == .nextcloud {
            customKey = defaults.string(forKey: "droopies_nextcloud_server_url") ?? ""
        } else {
            customKey = ""
        }

        let created = CloudAccountProfile(
            id: newID,
            providerType: providerType,
            label: nextDefaultLabel(for: providerType),
            rootFolderPath: cleanRoot,
            customKeyOverride: customKey,
            accountDisplayName: legacyProvider.accountDisplayName,
            accountEmail: legacyProvider.accountEmail
        )
        profiles.append(created)
        activeProfileID = newID
        defaults.set(providerType.rawValue, forKey: "droopies_selected_provider")
        saveProfiles()
        credentialsRevision &+= 1
        return created
    }

    private func copyLegacySession(from providerType: AppSettings.StorageProviderType, toProfileID id: UUID, rootFolderPath: String) {
        let defaults = UserDefaults.standard
        switch providerType {
        case .dropbox:
            copyScopedValue(defaults.string(forKey: "droopies_dropbox_token"), profileID: id, suffix: "token")
            copyScopedValue(defaults.string(forKey: "droopies_dropbox_refresh_token"), profileID: id, suffix: "refresh_token")
            copyScopedValue(defaults.string(forKey: "droopies_dropbox_app_key"), profileID: id, suffix: "app_key")
            copyScopedValue(rootFolderPath, profileID: id, suffix: "root_path")
            copyScopedValue(defaults.string(forKey: "droopies_dropbox_account_name"), profileID: id, suffix: "account_name")
            copyScopedValue(defaults.string(forKey: "droopies_dropbox_account_email"), profileID: id, suffix: "account_email")
            let exp = defaults.double(forKey: "droopies_dropbox_token_expires_at")
            if exp > 0 { defaults.set(exp, forKey: Self.scopedKey(for: id, suffix: "token_expires_at")) }
        case .googleDrive:
            copyScopedValue(defaults.string(forKey: "droopies_gdrive_token"), profileID: id, suffix: "token")
            copyScopedValue(defaults.string(forKey: "droopies_gdrive_refresh_token"), profileID: id, suffix: "refresh_token")
            copyScopedValue(defaults.string(forKey: "droopies_gdrive_client_id"), profileID: id, suffix: "client_id")
            copyScopedValue(rootFolderPath, profileID: id, suffix: "root_path")
            copyScopedValue(defaults.string(forKey: "droopies_gdrive_account_name"), profileID: id, suffix: "account_name")
            copyScopedValue(defaults.string(forKey: "droopies_gdrive_account_email"), profileID: id, suffix: "account_email")
            let exp = defaults.double(forKey: "droopies_gdrive_token_expires_at")
            if exp > 0 { defaults.set(exp, forKey: Self.scopedKey(for: id, suffix: "token_expires_at")) }
        case .nextcloud:
            copyScopedValue(defaults.string(forKey: "droopies_nextcloud_server_url"), profileID: id, suffix: "server_url")
            copyScopedValue(defaults.string(forKey: "droopies_nextcloud_login_name"), profileID: id, suffix: "login_name")
            copyScopedValue(defaults.string(forKey: "droopies_nextcloud_app_password"), profileID: id, suffix: "app_password")
            copyScopedValue(rootFolderPath, profileID: id, suffix: "root_path")
            copyScopedValue(defaults.string(forKey: "droopies_nextcloud_account_name"), profileID: id, suffix: "account_name")
            copyScopedValue(defaults.string(forKey: "droopies_nextcloud_account_email"), profileID: id, suffix: "account_email")
        default:
            break
        }
    }

    /// Déconnecte le compte OAuth associé au profil sans supprimer la ligne de configuration.
    public func disconnectProfile(_ id: UUID, using appState: AppState? = nil) async {
        guard let idx = profiles.firstIndex(where: { $0.id == id }) else { return }
        let provider = makeProvider(for: profiles[idx])
        try? await provider.disconnect()

        profiles[idx].accountDisplayName = nil
        profiles[idx].accountEmail = nil
        saveProfiles()
        credentialsRevision &+= 1

        if id == activeProfileID, let appState {
            appState.storageManager.setProvider(makeProvider(for: profiles[idx]))
        }
    }

    /// Supprime définitivement un profil et nettoie tous ses jetons stockés.
    public func removeProfile(_ id: UUID) {
        let suffixes = [
            "token", "token_expires_at", "refresh_token",
            "app_key", "client_id", "root_path",
            "account_name", "account_email",
            "server_url", "login_name", "app_password"
        ]
        for suffix in suffixes {
            UserDefaults.standard.removeObject(forKey: Self.scopedKey(for: id, suffix: suffix))
        }
        profiles.removeAll { $0.id == id }
        if activeProfileID == id {
            activeProfileID = profiles.first(where: { isConnected($0) })?.id ?? profiles.first?.id
        }
        saveProfiles()
        credentialsRevision &+= 1
    }

    /// Bascule l'espace de travail Droopies vers le profil spécifié (avec overlay de transition complet).
    public func activateProfile(
        _ id: UUID,
        using appState: AppState,
        rootFolderPathOverride: String? = nil,
        showTransitionOverlay: Bool = true
    ) async {
        guard let idx = profiles.firstIndex(where: { $0.id == id }) else { return }
        if let rootFolderPathOverride {
            let clean = rootFolderPathOverride.trimmingCharacters(in: .whitespacesAndNewlines)
            profiles[idx].rootFolderPath = clean
            makeProvider(for: profiles[idx]).setRootFolderPath(clean)
        }

        let target = profiles[idx]
        activeProfileID = id
        saveProfiles()
        credentialsRevision &+= 1

        let provider = makeProvider(for: target)
        let title = target.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "Chargement de votre espace \(target.providerType.displayName)"
            : "Chargement de \(target.displayTitle)"

        await appState.switchCloudProvider(
            to: provider,
            rootFolderPath: target.rootFolderPath,
            transitionTitle: title,
            showTransitionOverlay: showTransitionOverlay
        )
    }
}
