//
//  DropboxStorageProvider.swift
//  Droopies
//
//  Implémentation de StorageProvider pour l'API Dropbox v2.
//  Supporte à la fois les jetons d'accès directs (Developer Token)
//  et les Refresh Tokens persistants avec persistance automatique.
//

import Foundation

public final class DropboxStorageProvider: CloudAccountConfigurableProvider, @unchecked Sendable {
    public let providerType: AppSettings.StorageProviderType = .dropbox

    public private(set) var appKey: String
    public private(set) var refreshToken: String
    public private(set) var accessToken: String?
    public private(set) var rootFolderPath: String

    public private(set) var accountDisplayName: String?
    public private(set) var accountEmail: String?

    private let session = URLSession(configuration: .default)
    private let refreshCoordinator = TokenRefreshCoordinator()

    private actor TokenRefreshCoordinator {
        private var inFlightTask: Task<String, Error>?

        func run(_ operation: @Sendable @escaping () async throws -> String) async throws -> String {
            if let existing = inFlightTask {
                return try await existing.value
            }
            let task = Task { try await operation() }
            inFlightTask = task
            defer { inFlightTask = nil }
            return try await task.value
        }
    }

    public let profileID: UUID?

    public var accountScopeIdentifier: String {
        "\(providerType.rawValue)::\(profileID?.uuidString ?? "legacy")"
    }

    private let kTokenKey: String
    private let kTokenExpiresAtKey: String
    private let kRefreshTokenKey: String
    private let kAppKey: String
    private let kRootPathKey: String
    private let kAccountNameKey: String
    private let kAccountEmailKey: String

    public var isConnected: Bool {
        (accessToken != nil && !accessToken!.isEmpty) || (!appKey.isEmpty && !refreshToken.isEmpty)
    }

    public init(
        profileID: UUID? = nil,
        appKey: String = "",
        refreshToken: String = "",
        accessToken: String? = nil,
        rootFolderPath: String = "",
        accountDisplayName: String? = nil,
        accountEmail: String? = nil
    ) {
        self.profileID = profileID
        if let profileID {
            let prefix = "droopies_cloud_profile_\(profileID.uuidString)_"
            self.kTokenKey = prefix + "token"
            self.kTokenExpiresAtKey = prefix + "token_expires_at"
            self.kRefreshTokenKey = prefix + "refresh_token"
            self.kAppKey = prefix + "app_key"
            self.kRootPathKey = prefix + "root_path"
            self.kAccountNameKey = prefix + "account_name"
            self.kAccountEmailKey = prefix + "account_email"
        } else {
            self.kTokenKey = "droopies_dropbox_token"
            self.kTokenExpiresAtKey = "droopies_dropbox_token_expires_at"
            self.kRefreshTokenKey = "droopies_dropbox_refresh_token"
            self.kAppKey = "droopies_dropbox_app_key"
            self.kRootPathKey = "droopies_dropbox_root_path"
            self.kAccountNameKey = "droopies_dropbox_account_name"
            self.kAccountEmailKey = "droopies_dropbox_account_email"
        }

        // Chargement des valeurs persistées si non fournies
        let savedToken = UserDefaults.standard.string(forKey: self.kTokenKey)
        let savedRefresh = UserDefaults.standard.string(forKey: self.kRefreshTokenKey)
        let savedAppKey = UserDefaults.standard.string(forKey: self.kAppKey)
        let savedRoot = UserDefaults.standard.string(forKey: self.kRootPathKey) ?? ""
        let savedName = UserDefaults.standard.string(forKey: self.kAccountNameKey)
        let savedEmail = UserDefaults.standard.string(forKey: self.kAccountEmailKey)

        self.accessToken = accessToken ?? savedToken
        self.refreshToken = refreshToken.isEmpty ? (savedRefresh ?? "") : refreshToken
        self.appKey = appKey.isEmpty ? (savedAppKey ?? "") : appKey
        self.rootFolderPath = rootFolderPath.isEmpty ? savedRoot : rootFolderPath
        self.accountDisplayName = accountDisplayName ?? savedName
        self.accountEmail = accountEmail ?? savedEmail
    }

    public func configure(appKey: String? = nil, refreshToken: String? = nil, accessToken: String? = nil, rootFolderPath: String? = nil) {
        if let ak = appKey, !ak.isEmpty {
            self.appKey = ak
            UserDefaults.standard.set(ak, forKey: kAppKey)
        }
        if let rt = refreshToken, !rt.isEmpty {
            self.refreshToken = rt
            UserDefaults.standard.set(rt, forKey: kRefreshTokenKey)
        }
        if let at = accessToken {
            self.accessToken = at
            UserDefaults.standard.set(at, forKey: kTokenKey)
        }
        if let rfp = rootFolderPath {
            setRootFolderPath(rfp)
        }
    }

    /// Modifie uniquement le chemin du dossier source sans toucher aux identifiants OAuth
    public func setRootFolderPath(_ path: String) {
        let clean = path.trimmingCharacters(in: .whitespacesAndNewlines)
        self.rootFolderPath = clean
        if clean.isEmpty {
            UserDefaults.standard.removeObject(forKey: kRootPathKey)
        } else {
            UserDefaults.standard.set(clean, forKey: kRootPathKey)
        }
    }

    public func configure(session: DropboxAuthSession, rootFolderPath: String? = nil) {
        self.appKey = session.appKey
        self.refreshToken = session.refreshToken
        self.accessToken = session.accessToken
        self.accountDisplayName = session.displayName
        self.accountEmail = session.email
        if let root = rootFolderPath, !root.isEmpty {
            self.rootFolderPath = root
        }

        UserDefaults.standard.set(session.accessToken, forKey: kTokenKey)
        UserDefaults.standard.set(session.refreshToken, forKey: kRefreshTokenKey)
        UserDefaults.standard.set(session.appKey, forKey: kAppKey)
        UserDefaults.standard.set(session.displayName, forKey: kAccountNameKey)
        UserDefaults.standard.set(session.email, forKey: kAccountEmailKey)
        if let root = rootFolderPath, !root.isEmpty {
            UserDefaults.standard.set(root, forKey: kRootPathKey)
        }
    }

    public func disconnect() async throws {
        self.refreshToken = ""
        self.accessToken = nil
        self.accountDisplayName = nil
        self.accountEmail = nil

        UserDefaults.standard.removeObject(forKey: kTokenKey)
        UserDefaults.standard.removeObject(forKey: kTokenExpiresAtKey)
        UserDefaults.standard.removeObject(forKey: kRefreshTokenKey)
        UserDefaults.standard.removeObject(forKey: kAccountNameKey)
        UserDefaults.standard.removeObject(forKey: kAccountEmailKey)
    }

    // MARK: - Gestion de l'Access Token avec Rafraîchissement Automatique OAuth 2.0

    /// Rafraîchit le jeton d'accès via le Refresh Token OAuth 2.0 (coalescé si plusieurs requêtes parallèles)
    @discardableResult
    public func refreshAccessToken() async throws -> String {
        try await refreshCoordinator.run { [self] in
            let key = appKey.isEmpty ? DropboxOAuthManager.defaultAppKey : appKey
            guard !key.isEmpty && !refreshToken.isEmpty else {
                throw StorageError.notConnected
            }

            var request = URLRequest(url: URL(string: "https://api.dropboxapi.com/oauth2/token")!)
            request.httpMethod = "POST"
            request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")

            let params = [
                "grant_type": "refresh_token",
                "refresh_token": refreshToken,
                "client_id": key
            ]
            request.httpBody = params.map { "\($0.key)=\($0.value)" }.joined(separator: "&").data(using: .utf8)

            let (data, response) = try await session.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse, (200...299).contains(httpResponse.statusCode) else {
                throw StorageError.unauthorized
            }

            struct TokenResponse: Decodable {
                let access_token: String
                let expires_in: TimeInterval?
            }

            let decoded = try JSONDecoder().decode(TokenResponse.self, from: data)
            self.accessToken = decoded.access_token
            UserDefaults.standard.set(decoded.access_token, forKey: kTokenKey)
            if let expiresIn = decoded.expires_in {
                UserDefaults.standard.set(Date().timeIntervalSince1970 + expiresIn, forKey: kTokenExpiresAtKey)
            }
            return decoded.access_token
        }
    }

    private func getValidAccessToken(forceRefresh: Bool = false) async throws -> String {
        if !forceRefresh, let token = accessToken, !token.isEmpty {
            let expiresAt = UserDefaults.standard.double(forKey: kTokenExpiresAtKey)
            // Si la date d'expiration est connue et dépassée (marge de 60 s), rafraîchir avant l'appel pour éviter un 401 inutile
            if expiresAt == 0 || Date().timeIntervalSince1970 < (expiresAt - 60) || refreshToken.isEmpty {
                return token
            }
        }
        return try await refreshAccessToken()
    }

    /// Exécute une requête HTTP avec gestion automatique de la réauthentification (refresh token) sur HTTP 401
    private func sendAuthorizedRequest(_ buildRequest: (String) throws -> URLRequest) async throws -> (Data, HTTPURLResponse) {
        var token = try await getValidAccessToken()
        var req = try buildRequest(token)
        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw StorageError.unknown("Réponse réseau invalide de Dropbox")
        }

        if http.statusCode == 401 {
            // Token expiré : forcer le rafraîchissement et retenter une fois
            token = try await refreshAccessToken()
            req = try buildRequest(token)
            let (retryData, retryResponse) = try await session.data(for: req)
            guard let retryHttp = retryResponse as? HTTPURLResponse else {
                throw StorageError.unknown("Réponse réseau invalide de Dropbox lors du retry")
            }
            if retryHttp.statusCode == 401 {
                throw StorageError.unauthorized
            }
            return (retryData, retryHttp)
        }
        return (data, http)
    }

    // MARK: - Normalisation de chemin Dropbox
    private func normalizeRemotePath(_ path: String) -> String {
        let clean = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let root = rootFolderPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))

        // Si path est explicitement "/" -> Racine absolue du compte Dropbox
        if path == "/" {
            return ""
        }

        if root.isEmpty {
            return clean.isEmpty ? "" : "/\(clean)"
        }

        if clean.isEmpty {
            return "/\(root)"
        }

        let cleanLower = clean.lowercased()
        let rootLower = root.lowercased()

        // 1. Si le chemin correspond exactement au dossier root (insensible à la casse)
        if cleanLower == rootLower {
            return "/\(root)"
        }

        // 2. Si le chemin commence déjà par le dossier root (insensible à la casse)
        if cleanLower.hasPrefix("\(rootLower)/") {
            let subPath = clean.dropFirst(root.count).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            return "/\(root)/\(subPath)"
        }

        // 3. Si le chemin commence explicitement par "/" (chemin absolu hors du dossier root)
        if path.hasPrefix("/") {
            return "/\(clean)"
        }

        // 4. Chemin relatif par rapport au rootFolderPath
        return "/\(root)/\(clean)"
    }

    // MARK: - Opérations API Dropbox

    public func itemExists(at path: String) async throws -> Bool {
        let remotePath = normalizeRemotePath(path)
        guard !remotePath.isEmpty && remotePath != "/" else { return true }
        let payload = try JSONSerialization.data(withJSONObject: ["path": remotePath])

        do {
            let (_, http) = try await sendAuthorizedRequest { token in
                var request = URLRequest(url: URL(string: "https://api.dropboxapi.com/2/files/get_metadata")!)
                request.httpMethod = "POST"
                request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.httpBody = payload
                return request
            }
            return http.statusCode == 200
        } catch {
            return false
        }
    }

    /// Vérifie si un dossier absolu existe sur le compte Dropbox (renvoie false pour un chemin vide ou inexistant)
    public func folderExists(at absolutePath: String) async throws -> Bool {
        let clean = absolutePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        // Un chemin vide ou la racine brute "/" ne constituent pas un sous-dossier source dédié valide
        guard !clean.isEmpty else { return false }

        do {
            let payload = try JSONSerialization.data(withJSONObject: ["path": "/\(clean)"])
            let (data, http) = try await sendAuthorizedRequest { token in
                var request = URLRequest(url: URL(string: "https://api.dropboxapi.com/2/files/get_metadata")!)
                request.httpMethod = "POST"
                request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.httpBody = payload
                return request
            }
            guard http.statusCode == 200 else { return false }

            struct MetadataTag: Decodable {
                let tag: String
                enum CodingKeys: String, CodingKey {
                    case tag = ".tag"
                }
            }
            if let decoded = try? JSONDecoder().decode(MetadataTag.self, from: data) {
                return decoded.tag == "folder"
            }
            return false
        } catch {
            return false
        }
    }

    public func createDirectory(at path: String) async throws {
        let remotePath = normalizeRemotePath(path)
        guard !remotePath.isEmpty && remotePath != "/" else { return }

        // S'assurer que chaque niveau parent existe successivement
        let parts = remotePath.split(separator: "/").map(String.init)
        var cumulative = ""
        for part in parts {
            cumulative += "/\(part)"
            let payload = try JSONSerialization.data(withJSONObject: ["path": cumulative, "autorename": false])

            let (data, http) = try await sendAuthorizedRequest { token in
                var request = URLRequest(url: URL(string: "https://api.dropboxapi.com/2/files/create_folder_v2")!)
                request.httpMethod = "POST"
                request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.httpBody = payload
                return request
            }

            if (200...299).contains(http.statusCode) {
                continue
            } else if http.statusCode == 409 {
                let bodyStr = String(data: data, encoding: .utf8) ?? ""
                if bodyStr.contains("conflict") {
                    continue
                }
            }

            let bodyStr = String(data: data, encoding: .utf8) ?? ""
            throw StorageError.serverError(statusCode: http.statusCode, message: "Impossible de créer le dossier \(cumulative) : \(bodyStr)")
        }
    }

    public func listContents(at path: String) async throws -> [CloudItem] {
        let remotePath = normalizeRemotePath(path)
        let reqPath = (remotePath == "/" || remotePath.isEmpty) ? "" : remotePath
        let payload = try JSONSerialization.data(withJSONObject: ["path": reqPath, "recursive": false])

        let (data, http) = try await sendAuthorizedRequest { token in
            var request = URLRequest(url: URL(string: "https://api.dropboxapi.com/2/files/list_folder")!)
            request.httpMethod = "POST"
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = payload
            return request
        }

        guard (200...299).contains(http.statusCode) else {
            return []
        }

        struct ListFolderResponse: Decodable {
            struct Entry: Decodable {
                let tag: String
                let name: String
                let path_lower: String?
                let path_display: String?
                let size: Int64?
                let server_modified: String?
                let client_modified: String?

                enum CodingKeys: String, CodingKey {
                    case tag = ".tag"
                    case name
                    case path_lower
                    case path_display
                    case size
                    case server_modified
                    case client_modified
                }
            }
            let entries: [Entry]
            let cursor: String?
            let has_more: Bool?
        }

        let isoWithFractional = ISO8601DateFormatter()
        isoWithFractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let isoStandard = ISO8601DateFormatter()
        isoStandard.formatOptions = [.withInternetDateTime]

        let firstDecoded = try JSONDecoder().decode(ListFolderResponse.self, from: data)
        var allEntries = firstDecoded.entries
        var cursor = firstDecoded.cursor
        var hasMore = firstDecoded.has_more ?? false

        while hasMore, let nextCursor = cursor {
            let contPayload = try JSONSerialization.data(withJSONObject: ["cursor": nextCursor])
            let (contData, contHttp) = try await sendAuthorizedRequest { token in
                var request = URLRequest(url: URL(string: "https://api.dropboxapi.com/2/files/list_folder/continue")!)
                request.httpMethod = "POST"
                request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.httpBody = contPayload
                return request
            }
            guard (200...299).contains(contHttp.statusCode) else { break }
            let contDecoded = try JSONDecoder().decode(ListFolderResponse.self, from: contData)
            allEntries.append(contentsOf: contDecoded.entries)
            cursor = contDecoded.cursor
            hasMore = contDecoded.has_more ?? false
        }

        return allEntries.map { entry in
            let itemPath = entry.path_display ?? entry.path_lower ?? "/\(entry.name)"
            let dateStr = entry.server_modified ?? entry.client_modified
            let parsedDate = dateStr.flatMap { isoWithFractional.date(from: $0) ?? isoStandard.date(from: $0) }
            return CloudItem(
                name: entry.name,
                path: itemPath,
                isDirectory: entry.tag == "folder",
                size: entry.size,
                modifiedAt: parsedDate
            )
        }
    }

    // MARK: - Synchronisation Delta Récursive (`list_folder` + `list_folder/continue`)

    public enum DropboxDeltaError: Error {
        case cursorReset
    }

    public struct DropboxDeltaEntry: Sendable {
        public enum Kind: String, Sendable {
            case file
            case folder
            case deleted
        }
        public let kind: Kind
        public let name: String
        public let relativePath: String
        public let rev: String?
        public let contentHash: String?
        public let size: Int64?
        public let modifiedAt: Date?
    }

    public struct DropboxDeltaResult: Sendable {
        public let entries: [DropboxDeltaEntry]
        public let cursor: String
    }

    /// Convertit un chemin complet Dropbox (`/DossierSource/Evaluations/...`) en chemin relatif propre (`Evaluations/...`).
    private func toRelativePath(_ fullPath: String) -> String? {
        let cleanFull = fullPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let root = rootFolderPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if root.isEmpty {
            return cleanFull
        }
        let fullLower = cleanFull.lowercased()
        let rootLower = root.lowercased()
        if fullLower == rootLower {
            return ""
        }
        if fullLower.hasPrefix("\(rootLower)/") {
            return String(cleanFull.dropFirst(root.count + 1))
        }
        return nil
    }

    /// Récupère l'arborescence complète du dossier source et un curseur initial en un minimum d'appels.
    public func fetchRecursiveSnapshot() async throws -> DropboxDeltaResult {
        let reqPath = normalizeRemotePath("")
        let payload = try JSONSerialization.data(withJSONObject: [
            "path": reqPath,
            "recursive": true,
            "include_deleted": false
        ])

        let (data, http) = try await sendAuthorizedRequest { token in
            var request = URLRequest(url: URL(string: "https://api.dropboxapi.com/2/files/list_folder")!)
            request.httpMethod = "POST"
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = payload
            return request
        }

        guard (200...299).contains(http.statusCode) else {
            let errText = String(data: data, encoding: .utf8) ?? "Erreur HTTP \(http.statusCode)"
            throw StorageError.serverError(statusCode: http.statusCode, message: errText)
        }

        return try await collectDeltaPages(initialData: data)
    }

    /// Interroge uniquement les modifications depuis `cursor` (`list_folder/continue`).
    /// Lève `DropboxDeltaError.cursorReset` si Dropbox demande une réinitialisation (HTTP 409 `reset`).
    public func fetchDelta(cursor: String) async throws -> DropboxDeltaResult {
        let payload = try JSONSerialization.data(withJSONObject: ["cursor": cursor])

        let (data, http) = try await sendAuthorizedRequest { token in
            var request = URLRequest(url: URL(string: "https://api.dropboxapi.com/2/files/list_folder/continue")!)
            request.httpMethod = "POST"
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = payload
            return request
        }

        if http.statusCode == 409 {
            let bodyStr = String(data: data, encoding: .utf8) ?? ""
            if bodyStr.contains("reset") {
                throw DropboxDeltaError.cursorReset
            }
        }

        guard (200...299).contains(http.statusCode) else {
            let errText = String(data: data, encoding: .utf8) ?? "Erreur HTTP \(http.statusCode)"
            throw StorageError.serverError(statusCode: http.statusCode, message: errText)
        }

        return try await collectDeltaPages(initialData: data)
    }

    private func collectDeltaPages(initialData: Data) async throws -> DropboxDeltaResult {
        struct DeltaResponse: Decodable {
            struct Entry: Decodable {
                let tag: String
                let name: String
                let path_lower: String?
                let path_display: String?
                let rev: String?
                let content_hash: String?
                let size: Int64?
                let server_modified: String?
                let client_modified: String?

                enum CodingKeys: String, CodingKey {
                    case tag = ".tag"
                    case name
                    case path_lower
                    case path_display
                    case rev
                    case content_hash
                    case size
                    case server_modified
                    case client_modified
                }
            }
            let entries: [Entry]
            let cursor: String
            let has_more: Bool
        }

        let isoWithFractional = ISO8601DateFormatter()
        isoWithFractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let isoStandard = ISO8601DateFormatter()
        isoStandard.formatOptions = [.withInternetDateTime]

        var rawEntries: [DeltaResponse.Entry] = []
        var page = try JSONDecoder().decode(DeltaResponse.self, from: initialData)
        rawEntries.append(contentsOf: page.entries)

        while page.has_more {
            let contPayload = try JSONSerialization.data(withJSONObject: ["cursor": page.cursor])
            let (contData, contHttp) = try await sendAuthorizedRequest { token in
                var request = URLRequest(url: URL(string: "https://api.dropboxapi.com/2/files/list_folder/continue")!)
                request.httpMethod = "POST"
                request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.httpBody = contPayload
                return request
            }
            if contHttp.statusCode == 409 {
                let bodyStr = String(data: contData, encoding: .utf8) ?? ""
                if bodyStr.contains("reset") {
                    throw DropboxDeltaError.cursorReset
                }
            }
            guard (200...299).contains(contHttp.statusCode) else {
                let errText = String(data: contData, encoding: .utf8) ?? "Erreur HTTP \(contHttp.statusCode)"
                throw StorageError.serverError(statusCode: contHttp.statusCode, message: errText)
            }
            page = try JSONDecoder().decode(DeltaResponse.self, from: contData)
            rawEntries.append(contentsOf: page.entries)
        }

        let mapped: [DropboxDeltaEntry] = rawEntries.compactMap { entry in
            guard let kind = DropboxDeltaEntry.Kind(rawValue: entry.tag) else { return nil }
            let rawPath = entry.path_display ?? entry.path_lower ?? "/\(entry.name)"
            guard let relPath = toRelativePath(rawPath), !relPath.isEmpty else { return nil }
            let dateStr = entry.server_modified ?? entry.client_modified
            let parsedDate = dateStr.flatMap { isoWithFractional.date(from: $0) ?? isoStandard.date(from: $0) }
            return DropboxDeltaEntry(
                kind: kind,
                name: entry.name,
                relativePath: relPath,
                rev: entry.rev,
                contentHash: entry.content_hash,
                size: entry.size,
                modifiedAt: parsedDate
            )
        }

        return DropboxDeltaResult(entries: mapped, cursor: page.cursor)
    }

    /// Liste les dossiers à la racine ou dans un sous-dossier absolu du compte Dropbox (utilisé pour le sélecteur de dossier racine).
    public func listAccountFolders(at absolutePath: String = "") async throws -> [CloudItem] {
        let clean = absolutePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let reqPath = clean.isEmpty ? "" : "/\(clean)"
        let body: [String: Any] = [
            "path": reqPath,
            "recursive": false,
            "include_mounted_folders": true,
            "limit": 2000
        ]
        let payload = try JSONSerialization.data(withJSONObject: body)

        let (data, httpResponse) = try await sendAuthorizedRequest { token in
            var request = URLRequest(url: URL(string: "https://api.dropboxapi.com/2/files/list_folder")!)
            request.httpMethod = "POST"
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = payload
            return request
        }

        guard (200...299).contains(httpResponse.statusCode) else {
            let errorText = String(data: data, encoding: .utf8) ?? "Erreur HTTP \(httpResponse.statusCode)"
            throw StorageError.serverError(statusCode: httpResponse.statusCode, message: errorText)
        }

        struct ListFolderResponse: Decodable {
            struct Entry: Decodable {
                let tag: String
                let name: String
                let path_lower: String?
                let path_display: String?

                enum CodingKeys: String, CodingKey {
                    case tag = ".tag"
                    case name
                    case path_lower
                    case path_display
                }
            }
            let entries: [Entry]
        }

        let decoded = try JSONDecoder().decode(ListFolderResponse.self, from: data)
        return decoded.entries.compactMap { entry in
            guard entry.tag == "folder" else { return nil }
            let folderPath = entry.path_display ?? entry.path_lower ?? "/\(entry.name)"
            return CloudItem(
                name: entry.name,
                path: folderPath,
                isDirectory: true
            )
        }
    }

    /// Crée un dossier absolu à la racine ou dans l'arborescence du compte Dropbox
    public func createAccountFolder(at absolutePath: String) async throws {
        let clean = absolutePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !clean.isEmpty else { return }

        let parts = clean.split(separator: "/").map(String.init)
        var cumulative = ""
        for part in parts {
            cumulative += "/\(part)"
            let payload = try JSONSerialization.data(withJSONObject: ["path": cumulative, "autorename": false])
            let (data, http) = try await sendAuthorizedRequest { token in
                var request = URLRequest(url: URL(string: "https://api.dropboxapi.com/2/files/create_folder_v2")!)
                request.httpMethod = "POST"
                request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.httpBody = payload
                return request
            }
            if (200...299).contains(http.statusCode) {
                continue
            } else if http.statusCode == 409 {
                let bodyStr = String(data: data, encoding: .utf8) ?? ""
                if bodyStr.contains("conflict") {
                    continue
                }
            }
        }
    }

    public func readData(at path: String) async throws -> Data {
        let remotePath = normalizeRemotePath(path)
        let apiArg = ["path": remotePath]
        let apiArgData = try JSONSerialization.data(withJSONObject: apiArg)
        let argString = String(data: apiArgData, encoding: .utf8) ?? "{}"

        let (data, http) = try await sendAuthorizedRequest { token in
            var request = URLRequest(url: URL(string: "https://content.dropboxapi.com/2/files/download")!)
            request.httpMethod = "POST"
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            request.setValue(argString, forHTTPHeaderField: "Dropbox-API-Arg")
            return request
        }

        guard (200...299).contains(http.statusCode) else {
            throw StorageError.fileNotFound(path: path)
        }
        return data
    }

    public func writeData(_ data: Data, to path: String) async throws {
        let remotePath = normalizeRemotePath(path)
        let apiArg = [
            "path": remotePath,
            "mode": "overwrite",
            "autorename": false,
            "mute": true
        ] as [String : Any]
        let apiArgData = try JSONSerialization.data(withJSONObject: apiArg)
        let argString = String(data: apiArgData, encoding: .utf8) ?? "{}"

        let (respData, http) = try await sendAuthorizedRequest { token in
            var request = URLRequest(url: URL(string: "https://content.dropboxapi.com/2/files/upload")!)
            request.httpMethod = "POST"
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
            request.setValue(argString, forHTTPHeaderField: "Dropbox-API-Arg")
            request.httpBody = data
            return request
        }

        guard (200...299).contains(http.statusCode) else {
            let errorText = String(data: respData, encoding: .utf8) ?? "Erreur HTTP \(http.statusCode)"
            throw StorageError.serverError(statusCode: http.statusCode, message: "Échec d'écriture Dropbox : \(errorText)")
        }
    }

    public func uploadFile(localURL: URL, remotePath: String, progress: ((Double) -> Void)?) async throws -> CloudFileMetadata {
        let normalizedPath = normalizeRemotePath(remotePath)
        let apiArg: [String: Any] = [
            "path": normalizedPath,
            "mode": "overwrite",
            "autorename": false,
            "mute": true
        ]
        let apiArgData = try JSONSerialization.data(withJSONObject: apiArg)
        let argString = String(data: apiArgData, encoding: .utf8) ?? "{}"

        let attrs = try? FileManager.default.attributesOfItem(atPath: localURL.path)
        let fileSize = (attrs?[.size] as? NSNumber)?.int64Value ?? 0

        let delegate = UploadProgressDelegate(onProgress: progress)

        func buildUploadRequest(token: String) -> URLRequest {
            var request = URLRequest(url: URL(string: "https://content.dropboxapi.com/2/files/upload")!)
            request.httpMethod = "POST"
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
            request.setValue(argString, forHTTPHeaderField: "Dropbox-API-Arg")
            return request
        }

        var token = try await getValidAccessToken()
        var (respData, response) = try await session.upload(for: buildUploadRequest(token: token), fromFile: localURL, delegate: delegate)
        guard var http = response as? HTTPURLResponse else {
            throw StorageError.unknown("Réponse réseau invalide de Dropbox")
        }

        if http.statusCode == 401 {
            token = try await refreshAccessToken()
            delegate.reset()
            (respData, response) = try await session.upload(for: buildUploadRequest(token: token), fromFile: localURL, delegate: delegate)
            guard let retryHttp = response as? HTTPURLResponse else {
                throw StorageError.unknown("Réponse réseau invalide de Dropbox lors du retry")
            }
            if retryHttp.statusCode == 401 {
                throw StorageError.unauthorized
            }
            http = retryHttp
        }

        guard (200...299).contains(http.statusCode) else {
            let errorText = String(data: respData, encoding: .utf8) ?? "Erreur HTTP \(http.statusCode)"
            throw StorageError.serverError(statusCode: http.statusCode, message: "Échec d'upload Dropbox : \(errorText)")
        }

        progress?(1.0)
        return CloudFileMetadata(path: remotePath, name: localURL.lastPathComponent, size: fileSize)
    }

    /// Délégué natif URLSession pour le suivi réel octet par octet sans scrutation ni appel réseau supplémentaire
    private final class UploadProgressDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        private let onProgress: ((Double) -> Void)?
        private let lock = NSLock()
        private var lastReported: Double = -1.0
        private var lastReportTime: TimeInterval = 0

        init(onProgress: ((Double) -> Void)?) {
            self.onProgress = onProgress
        }

        func reset() {
            lock.lock()
            lastReported = -1.0
            lastReportTime = 0
            lock.unlock()
        }

        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            didSendBodyData bytesSent: Int64,
            totalBytesSent: Int64,
            totalBytesExpectedToSend: Int64
        ) {
            guard let onProgress, totalBytesExpectedToSend > 0 else { return }
            let rawRatio = Double(totalBytesSent) / Double(totalBytesExpectedToSend)
            let cappedRatio = min(max(rawRatio, 0.0), 0.99)
            let now = CFAbsoluteTimeGetCurrent()

            lock.lock()
            let shouldEmit = (cappedRatio - lastReported >= 0.02) || (now - lastReportTime >= 0.08)
            if shouldEmit {
                lastReported = cappedRatio
                lastReportTime = now
            }
            lock.unlock()

            if shouldEmit {
                onProgress(cappedRatio)
            }
        }
    }

    public func downloadFile(remotePath: String, to localURL: URL) async throws {
        try await downloadFile(remotePath: remotePath, to: localURL, progress: nil)
    }

    public func downloadFile(remotePath: String, to localURL: URL, progress: ((Double) -> Void)?) async throws {
        let normalizedPath = normalizeRemotePath(remotePath)
        let apiArg = ["path": normalizedPath]
        let apiArgData = try JSONSerialization.data(withJSONObject: apiArg)
        let argString = String(data: apiArgData, encoding: .utf8) ?? "{}"

        func buildRequest(token: String) -> URLRequest {
            var request = URLRequest(url: URL(string: "https://content.dropboxapi.com/2/files/download")!)
            request.httpMethod = "POST"
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            request.setValue(argString, forHTTPHeaderField: "Dropbox-API-Arg")
            return request
        }

        var token = try await getValidAccessToken()
        var (tempURL, http) = try await CloudDownloadHelper.downloadToTempFile(
            request: buildRequest(token: token),
            progress: progress
        )

        if http.statusCode == 401 {
            try? FileManager.default.removeItem(at: tempURL)
            token = try await refreshAccessToken()
            (tempURL, http) = try await CloudDownloadHelper.downloadToTempFile(
                request: buildRequest(token: token),
                progress: progress
            )
            if http.statusCode == 401 {
                try? FileManager.default.removeItem(at: tempURL)
                throw StorageError.unauthorized
            }
        }

        guard (200...299).contains(http.statusCode) else {
            try? FileManager.default.removeItem(at: tempURL)
            throw StorageError.fileNotFound(path: remotePath)
        }

        try CloudDownloadHelper.moveTempFile(tempURL, to: localURL)
        progress?(1.0)
    }

    public func deleteItem(at path: String) async throws {
        let remotePath = normalizeRemotePath(path)
        let payload = try JSONSerialization.data(withJSONObject: ["path": remotePath])

        let (respData, http) = try await sendAuthorizedRequest { token in
            var request = URLRequest(url: URL(string: "https://api.dropboxapi.com/2/files/delete_v2")!)
            request.httpMethod = "POST"
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = payload
            return request
        }

        guard (200...299).contains(http.statusCode) else {
            let errorText = String(data: respData, encoding: .utf8) ?? ""
            throw StorageError.unknown("Échec suppression Dropbox (\(remotePath)) : \(errorText)")
        }
    }

    public func moveItem(from sourcePath: String, to destinationPath: String) async throws {
        let fromRemote = normalizeRemotePath(sourcePath)
        let toRemote = normalizeRemotePath(destinationPath)
        let payload = try JSONSerialization.data(withJSONObject: [
            "from_path": fromRemote,
            "to_path": toRemote,
            "autorename": false
        ])

        let (respData, http) = try await sendAuthorizedRequest { token in
            var request = URLRequest(url: URL(string: "https://api.dropboxapi.com/2/files/move_v2")!)
            request.httpMethod = "POST"
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = payload
            return request
        }

        guard (200...299).contains(http.statusCode) else {
            let errorText = String(data: respData, encoding: .utf8) ?? ""
            throw StorageError.unknown("Échec déplacement Dropbox : \(errorText)")
        }
    }

    public func createSharedLink(for remotePath: String) async throws -> String {
        let fullPath = normalizeRemotePath(remotePath)
        let payload = try JSONSerialization.data(withJSONObject: ["path": fullPath])

        let (data, http) = try await sendAuthorizedRequest { token in
            var request = URLRequest(url: URL(string: "https://api.dropboxapi.com/2/sharing/create_shared_link_with_settings")!)
            request.httpMethod = "POST"
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = payload
            return request
        }

        struct SharedLinkResponse: Decodable {
            let url: String
        }

        if (200...299).contains(http.statusCode) {
            let decoded = try JSONDecoder().decode(SharedLinkResponse.self, from: data)
            return decoded.url
        }

        // Si le lien existe déjà (409 conflict), interroger `list_shared_links`
        let listPayload = try JSONSerialization.data(withJSONObject: ["path": fullPath, "direct_only": true])
        let (listData, listHttp) = try await sendAuthorizedRequest { token in
            var listReq = URLRequest(url: URL(string: "https://api.dropboxapi.com/2/sharing/list_shared_links")!)
            listReq.httpMethod = "POST"
            listReq.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            listReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
            listReq.httpBody = listPayload
            return listReq
        }

        guard (200...299).contains(listHttp.statusCode) else {
            let msg = String(data: listData, encoding: .utf8) ?? ""
            throw StorageError.unknown("Impossible d'obtenir le lien de partage : \(msg)")
        }

        struct ListLinksResponse: Decodable {
            struct Link: Decodable { let url: String }
            let links: [Link]
        }
        let listDecoded = try JSONDecoder().decode(ListLinksResponse.self, from: listData)
        if let first = listDecoded.links.first {
            return first.url
        }

        throw StorageError.unknown("Lien partagé introuvable pour \(remotePath)")
    }

    // MARK: - Informations du compte connecté
    public func fetchAccountInfo() async throws {
        do {
            try await requestAccountInfo(token: try await getValidAccessToken())
        } catch StorageError.unauthorized {
            let freshToken = try await refreshAccessToken()
            try await requestAccountInfo(token: freshToken)
        }
    }

    private func requestAccountInfo(token: String) async throws {
        var request = URLRequest(url: URL(string: "https://api.dropboxapi.com/2/users/get_current_account")!)
        request.httpMethod = "POST"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw StorageError.unknown("Réponse serveur invalide")
        }
        if http.statusCode == 401 {
            throw StorageError.unauthorized
        }
        guard http.statusCode == 200 else { return }

        struct AccountInfo: Decodable {
            struct Name: Decodable { let display_name: String }
            let name: Name
            let email: String
        }

        if let info = try? JSONDecoder().decode(AccountInfo.self, from: data) {
            self.accountDisplayName = info.name.display_name
            self.accountEmail = info.email
            UserDefaults.standard.set(info.name.display_name, forKey: kAccountNameKey)
            UserDefaults.standard.set(info.email, forKey: kAccountEmailKey)
        }
    }

    public func testConnection() async throws -> (name: String, email: String) {
        try await fetchAccountInfo()
        let name = accountDisplayName ?? "Utilisateur Dropbox"
        let email = accountEmail ?? "Connecté"
        return (name, email)
    }
}
