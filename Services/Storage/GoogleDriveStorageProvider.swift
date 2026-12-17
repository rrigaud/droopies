//
//  GoogleDriveStorageProvider.swift
//  Droopies
//
//  Implémentation native de CloudAccountConfigurableProvider pour l'API Google Drive v3
//  avec le scope `drive.file` (accès strictement limité aux fichiers et dossiers
//  créés ou ouverts par Droopies).
//

import Foundation

public final class GoogleDriveStorageProvider: CloudAccountConfigurableProvider, @unchecked Sendable {
    public let providerType: AppSettings.StorageProviderType = .googleDrive

    public private(set) var clientID: String
    public private(set) var refreshToken: String
    public private(set) var accessToken: String?
    public private(set) var rootFolderPath: String

    public private(set) var accountDisplayName: String?
    public private(set) var accountEmail: String?

    private let session = URLSession(configuration: .default)
    private let refreshCoordinator = TokenRefreshCoordinator()
    private let hierarchyCache = DriveHierarchyCache()

    public let profileID: UUID?

    public var accountScopeIdentifier: String {
        "\(providerType.rawValue)::\(profileID?.uuidString ?? "legacy")"
    }

    private static let appContainerFolderName = "Droopies"
    private static let folderMimeType = "application/vnd.google-apps.folder"
    private let kTokenKey: String
    private let kTokenExpiresAtKey: String
    private let kRefreshTokenKey: String
    private let kClientIDKey: String
    private let kRootPathKey: String
    private let kAccountNameKey: String
    private let kAccountEmailKey: String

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

    private actor DriveHierarchyCache {
        private var containerID: String?
        private var inFlightContainer: Task<String, Error>?
        private var migratedTopFolders: Set<String> = []
        private var inFlightMigrations: [String: Task<Void, Error>] = [:]
        private var pathToID: [String: String] = [:]
        private var inFlightFolders: [String: Task<String, Error>] = [:]

        func runCoalescedContainer(
            operation: @Sendable @escaping () async throws -> String
        ) async throws -> String {
            if let existing = containerID {
                return existing
            }
            if let inFlight = inFlightContainer {
                return try await inFlight.value
            }
            let task = Task { try await operation() }
            inFlightContainer = task
            defer { inFlightContainer = nil }
            let id = try await task.value
            containerID = id
            return id
        }

        func runCoalescedMigration(
            topFolder: String,
            operation: @Sendable @escaping () async throws -> Void
        ) async throws {
            let key = Self.cacheKey(for: topFolder)
            guard !key.isEmpty, !migratedTopFolders.contains(key) else { return }
            if let inFlight = inFlightMigrations[key] {
                try await inFlight.value
                return
            }
            let task = Task { try await operation() }
            inFlightMigrations[key] = task
            defer { inFlightMigrations[key] = nil }
            try await task.value
            migratedTopFolders.insert(key)
        }

        func cachedID(for absolutePath: String) -> String? {
            let key = Self.cacheKey(for: absolutePath)
            if key.isEmpty { return containerID }
            return pathToID[key]
        }

        func storeID(_ id: String, for absolutePath: String) {
            let key = Self.cacheKey(for: absolutePath)
            guard !key.isEmpty else {
                containerID = id
                return
            }
            pathToID[key] = id
        }

        func invalidate(prefix: String) {
            let key = Self.cacheKey(for: prefix)
            guard !key.isEmpty else {
                reset()
                return
            }
            pathToID = pathToID.filter { k, _ in
                k != key && !k.hasPrefix("\(key)/")
            }
        }

        func reset() {
            containerID = nil
            inFlightContainer = nil
            migratedTopFolders.removeAll()
            inFlightMigrations.removeAll()
            pathToID.removeAll()
        }

        func runCoalescedFolder(
            for normalizedPath: String,
            operation: @Sendable @escaping () async throws -> String
        ) async throws -> String {
            let key = Self.cacheKey(for: normalizedPath)
            if key.isEmpty, let containerID {
                return containerID
            }
            if let existing = pathToID[key] {
                return existing
            }
            if let inFlight = inFlightFolders[key] {
                return try await inFlight.value
            }
            let task = Task { try await operation() }
            inFlightFolders[key] = task
            defer { inFlightFolders[key] = nil }
            let result = try await task.value
            pathToID[key] = result
            return result
        }

        private static func cacheKey(for absolutePath: String) -> String {
            absolutePath
                .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                .precomposedStringWithCanonicalMapping
                .lowercased()
        }
    }

    private struct DriveFileDTO: Decodable {
        let id: String
        let name: String
        let mimeType: String?
        let size: String?
        let modifiedTime: String?
        let webViewLink: String?
        let parents: [String]?
    }

    private struct DriveFilesListDTO: Decodable {
        let nextPageToken: String?
        let files: [DriveFileDTO]
    }

    public var isConnected: Bool {
        let effectiveID = clientID.isEmpty ? GoogleDriveOAuthManager.defaultClientID : clientID
        return (accessToken != nil && !accessToken!.isEmpty) || (!effectiveID.isEmpty && !refreshToken.isEmpty)
    }

    public init(
        profileID: UUID? = nil,
        clientID: String = "",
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
            self.kClientIDKey = prefix + "client_id"
            self.kRootPathKey = prefix + "root_path"
            self.kAccountNameKey = prefix + "account_name"
            self.kAccountEmailKey = prefix + "account_email"
        } else {
            self.kTokenKey = "droopies_gdrive_token"
            self.kTokenExpiresAtKey = "droopies_gdrive_token_expires_at"
            self.kRefreshTokenKey = "droopies_gdrive_refresh_token"
            self.kClientIDKey = "droopies_gdrive_client_id"
            self.kRootPathKey = "droopies_gdrive_root_path"
            self.kAccountNameKey = "droopies_gdrive_account_name"
            self.kAccountEmailKey = "droopies_gdrive_account_email"
        }

        let savedToken = UserDefaults.standard.string(forKey: self.kTokenKey)
        let savedRefresh = UserDefaults.standard.string(forKey: self.kRefreshTokenKey)
        let savedClientID = UserDefaults.standard.string(forKey: self.kClientIDKey)
        let savedRoot = UserDefaults.standard.string(forKey: self.kRootPathKey) ?? ""
        let savedName = UserDefaults.standard.string(forKey: self.kAccountNameKey)
        let savedEmail = UserDefaults.standard.string(forKey: self.kAccountEmailKey)

        self.accessToken = accessToken ?? savedToken
        self.refreshToken = refreshToken.isEmpty ? (savedRefresh ?? "") : refreshToken
        self.clientID = clientID.isEmpty ? (savedClientID ?? "") : clientID
        self.rootFolderPath = rootFolderPath.isEmpty ? savedRoot : rootFolderPath
        self.accountDisplayName = accountDisplayName ?? savedName
        self.accountEmail = accountEmail ?? savedEmail
    }

    public func setRootFolderPath(_ path: String) {
        let clean = path.trimmingCharacters(in: .whitespacesAndNewlines)
        self.rootFolderPath = clean
        if clean.isEmpty {
            UserDefaults.standard.removeObject(forKey: kRootPathKey)
        } else {
            UserDefaults.standard.set(clean, forKey: kRootPathKey)
        }
        Task {
            await hierarchyCache.reset()
        }
    }

    public func configure(session: GoogleDriveAuthSession, rootFolderPath: String? = nil) {
        self.clientID = session.clientID
        self.refreshToken = session.refreshToken
        self.accessToken = session.accessToken
        self.accountDisplayName = session.displayName
        self.accountEmail = session.email
        if let root = rootFolderPath, !root.isEmpty {
            self.rootFolderPath = root
            UserDefaults.standard.set(root, forKey: kRootPathKey)
        }

        UserDefaults.standard.set(session.accessToken, forKey: kTokenKey)
        UserDefaults.standard.set(session.refreshToken, forKey: kRefreshTokenKey)
        UserDefaults.standard.set(session.clientID, forKey: kClientIDKey)
        UserDefaults.standard.set(session.displayName, forKey: kAccountNameKey)
        UserDefaults.standard.set(session.email, forKey: kAccountEmailKey)
        if let expiresIn = session.expiresIn {
            UserDefaults.standard.set(Date().timeIntervalSince1970 + expiresIn, forKey: kTokenExpiresAtKey)
        }
        Task {
            await hierarchyCache.reset()
        }
    }

    public func disconnect() async throws {
        let tokenToRevoke = (accessToken?.isEmpty == false) ? accessToken! : refreshToken
        if !tokenToRevoke.isEmpty {
            var revokeReq = URLRequest(url: URL(string: "https://oauth2.googleapis.com/revoke")!)
            revokeReq.httpMethod = "POST"
            revokeReq.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            var comps = URLComponents()
            comps.queryItems = [URLQueryItem(name: "token", value: tokenToRevoke)]
            revokeReq.httpBody = comps.percentEncodedQuery?.data(using: .utf8)
            _ = try? await session.data(for: revokeReq)
        }

        self.refreshToken = ""
        self.accessToken = nil
        self.accountDisplayName = nil
        self.accountEmail = nil

        UserDefaults.standard.removeObject(forKey: kTokenKey)
        UserDefaults.standard.removeObject(forKey: kTokenExpiresAtKey)
        UserDefaults.standard.removeObject(forKey: kRefreshTokenKey)
        UserDefaults.standard.removeObject(forKey: kAccountNameKey)
        UserDefaults.standard.removeObject(forKey: kAccountEmailKey)
        await hierarchyCache.reset()
    }

    // MARK: - OAuth 2.0 Token Refresh & HTTP Helper

    @discardableResult
    public func refreshAccessToken() async throws -> String {
        try await refreshCoordinator.run { [self] in
            let effectiveID = clientID.isEmpty ? GoogleDriveOAuthManager.defaultClientID : clientID
            guard !effectiveID.isEmpty && !refreshToken.isEmpty else {
                throw StorageError.notConnected
            }

            var request = URLRequest(url: URL(string: "https://oauth2.googleapis.com/token")!)
            request.httpMethod = "POST"
            request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")

            var comps = URLComponents()
            comps.queryItems = [
                URLQueryItem(name: "grant_type", value: "refresh_token"),
                URLQueryItem(name: "refresh_token", value: refreshToken),
                URLQueryItem(name: "client_id", value: effectiveID)
            ]
            request.httpBody = comps.percentEncodedQuery?.data(using: .utf8)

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
            if expiresAt == 0 || Date().timeIntervalSince1970 < (expiresAt - 60) || refreshToken.isEmpty {
                return token
            }
        }
        return try await refreshAccessToken()
    }

    private func sendAuthorizedRequest(_ buildRequest: (String) throws -> URLRequest) async throws -> (Data, HTTPURLResponse) {
        var token = try await getValidAccessToken()
        var req = try buildRequest(token)
        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw StorageError.unknown("Réponse réseau invalide de Google Drive")
        }

        if http.statusCode == 401 {
            token = try await refreshAccessToken()
            req = try buildRequest(token)
            let (retryData, retryResponse) = try await session.data(for: req)
            guard let retryHttp = retryResponse as? HTTPURLResponse else {
                throw StorageError.unknown("Réponse réseau invalide de Google Drive lors du retry")
            }
            if retryHttp.statusCode == 401 {
                throw StorageError.unauthorized
            }
            return (retryData, retryHttp)
        }
        return (data, http)
    }

    // MARK: - Normalisation de chemin & Résolution d'IDs Google Drive

    private func normalizeRemotePath(_ path: String) -> String {
        let clean = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let root = rootFolderPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))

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

        if cleanLower == rootLower {
            return "/\(root)"
        }
        if cleanLower.hasPrefix("\(rootLower)/") {
            let subPath = clean.dropFirst(root.count).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            return "/\(root)/\(subPath)"
        }
        if path.hasPrefix("/") {
            return "/\(clean)"
        }
        return "/\(root)/\(clean)"
    }

    private static func escapeDriveQueryValue(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "'", with: "\\'")
    }

    private static func parseDriveDate(_ dateStr: String?) -> Date? {
        guard let dateStr else { return nil }
        let isoWithFractional = ISO8601DateFormatter()
        isoWithFractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = isoWithFractional.date(from: dateStr) {
            return d
        }
        let isoStandard = ISO8601DateFormatter()
        isoStandard.formatOptions = [.withInternetDateTime]
        return isoStandard.date(from: dateStr)
    }

    private static func mimeType(for path: String) -> String {
        switch URL(fileURLWithPath: path).pathExtension.lowercased() {
        case "pdf": return "application/pdf"
        case "json": return "application/json"
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "csv": return "text/csv"
        case "html", "htm": return "text/html"
        default: return "application/octet-stream"
        }
    }

    private func findChild(name: String, parentID: String, foldersOnly: Bool? = nil) async throws -> DriveFileDTO? {
        let escapedName = Self.escapeDriveQueryValue(name)
        var query = "'\(parentID)' in parents and name = '\(escapedName)' and trashed = false"
        if foldersOnly == true {
            query += " and mimeType = '\(Self.folderMimeType)'"
        } else if foldersOnly == false {
            query += " and mimeType != '\(Self.folderMimeType)'"
        }

        var comps = URLComponents(string: "https://www.googleapis.com/drive/v3/files")!
        comps.queryItems = [
            URLQueryItem(name: "q", value: query),
            URLQueryItem(name: "spaces", value: "drive"),
            URLQueryItem(name: "fields", value: "files(id,name,mimeType,size,modifiedTime,webViewLink,parents)"),
            URLQueryItem(name: "orderBy", value: "folder,modifiedTime desc"),
            URLQueryItem(name: "pageSize", value: "10")
        ]

        guard let url = comps.url else { return nil }
        let (data, http) = try await sendAuthorizedRequest { token in
            var req = URLRequest(url: url)
            req.httpMethod = "GET"
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            return req
        }

        guard (200...299).contains(http.statusCode) else {
            let errText = String(data: data, encoding: .utf8) ?? ""
            throw StorageError.serverError(statusCode: http.statusCode, message: "Erreur recherche Google Drive : \(errText)")
        }

        let decoded = try JSONDecoder().decode(DriveFilesListDTO.self, from: data)
        return decoded.files.first
    }

    private func fetchFileMetadata(id: String) async throws -> DriveFileDTO? {
        var comps = URLComponents(string: "https://www.googleapis.com/drive/v3/files/\(id)")!
        comps.queryItems = [
            URLQueryItem(name: "fields", value: "id,name,mimeType,size,modifiedTime,webViewLink,parents")
        ]
        guard let url = comps.url else { return nil }

        let (data, http) = try await sendAuthorizedRequest { token in
            var req = URLRequest(url: url)
            req.httpMethod = "GET"
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            return req
        }

        if http.statusCode == 404 {
            return nil
        }
        guard (200...299).contains(http.statusCode) else {
            let errText = String(data: data, encoding: .utf8) ?? ""
            throw StorageError.serverError(statusCode: http.statusCode, message: "Erreur métadonnées Google Drive : \(errText)")
        }
        return try JSONDecoder().decode(DriveFileDTO.self, from: data)
    }

    /// Garantit l'existence du dossier racine applicatif `Mon Drive/Droopies` (équivalent de `Applications/Droopies` sur Dropbox).
    private func ensureDroopiesContainerID() async throws -> String {
        try await hierarchyCache.runCoalescedContainer { [self] in
            if let existing = try await findChild(name: Self.appContainerFolderName, parentID: "root", foldersOnly: true) {
                return existing.id
            }
            return try await createSingleFolder(name: Self.appContainerFolderName, parentID: "root")
        }
    }

    /// Migre automatiquement un dossier racine créé avant cette mise à jour (ex. `Mon Drive/2026-2027`)
    /// vers `Mon Drive/Droopies/2026-2027` sans casser les identifiants ni les liens de partage élèves.
    private func ensureMigratedTopFolderIfNeeded(topFolder: String, containerID: String) async throws {
        let cleanTop = topFolder.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !cleanTop.isEmpty, cleanTop.lowercased() != Self.appContainerFolderName.lowercased() else { return }

        try await hierarchyCache.runCoalescedMigration(topFolder: cleanTop) { [self] in
            if let alreadyInside = try await findChild(name: cleanTop, parentID: containerID, foldersOnly: true) {
                await hierarchyCache.storeID(alreadyInside.id, for: cleanTop)
                return
            }

            if let legacyAtRoot = try await findChild(name: cleanTop, parentID: "root", foldersOnly: true) {
                var comps = URLComponents(string: "https://www.googleapis.com/drive/v3/files/\(legacyAtRoot.id)")!
                comps.queryItems = [
                    URLQueryItem(name: "addParents", value: containerID),
                    URLQueryItem(name: "removeParents", value: "root"),
                    URLQueryItem(name: "fields", value: "id,name,parents")
                ]
                if let url = comps.url {
                    let (respData, http) = try await sendAuthorizedRequest { token in
                        var req = URLRequest(url: url)
                        req.httpMethod = "PATCH"
                        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
                        return req
                    }
                    if (200...299).contains(http.statusCode) {
                        await hierarchyCache.storeID(legacyAtRoot.id, for: cleanTop)
                        print("[GoogleDriveStorageProvider] 📁 Dossier '\(cleanTop)' déplacé automatiquement dans Mon Drive/Droopies.")
                    } else {
                        let errText = String(data: respData, encoding: .utf8) ?? ""
                        print("[GoogleDriveStorageProvider] ⚠️ Migration '\(cleanTop)' ignorée : \(errText)")
                    }
                }
            }
        }
    }

    private func resolveAbsoluteItem(at absolutePath: String, foldersOnly: Bool? = nil) async throws -> DriveFileDTO? {
        let containerID = try await ensureDroopiesContainerID()
        let clean = absolutePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if clean.isEmpty {
            return DriveFileDTO(
                id: containerID,
                name: Self.appContainerFolderName,
                mimeType: Self.folderMimeType,
                size: nil,
                modifiedTime: nil,
                webViewLink: nil,
                parents: nil
            )
        }

        let parts = clean.split(separator: "/").map(String.init)
        if let firstSeg = parts.first {
            try await ensureMigratedTopFolderIfNeeded(topFolder: firstSeg, containerID: containerID)
        }

        if let cachedID = await hierarchyCache.cachedID(for: clean),
           let meta = try await fetchFileMetadata(id: cachedID) {
            if foldersOnly == true && meta.mimeType != Self.folderMimeType {
                return nil
            }
            if foldersOnly == false && meta.mimeType == Self.folderMimeType {
                return nil
            }
            return meta
        } else {
            await hierarchyCache.invalidate(prefix: clean)
        }

        var currentParentID = containerID
        var cumulative = ""
        var lastFound: DriveFileDTO? = nil

        for (index, part) in parts.enumerated() {
            cumulative = cumulative.isEmpty ? part : "\(cumulative)/\(part)"
            let isLast = (index == parts.count - 1)

            if !isLast, let cachedSegID = await hierarchyCache.cachedID(for: cumulative) {
                currentParentID = cachedSegID
                continue
            }

            let segmentFolderFilter: Bool? = isLast ? foldersOnly : true
            guard let found = try await findChild(name: part, parentID: currentParentID, foldersOnly: segmentFolderFilter) else {
                return nil
            }

            await hierarchyCache.storeID(found.id, for: cumulative)
            currentParentID = found.id
            lastFound = found
        }

        return lastFound
    }

    private func ensureAbsoluteFolderID(at absolutePath: String) async throws -> String {
        let containerID = try await ensureDroopiesContainerID()
        let clean = absolutePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if clean.isEmpty {
            return containerID
        }

        let parts = clean.split(separator: "/").map(String.init)
        if let firstSeg = parts.first {
            try await ensureMigratedTopFolderIfNeeded(topFolder: firstSeg, containerID: containerID)
        }

        var currentParentID = containerID
        var cumulative = ""

        for part in parts {
            cumulative = cumulative.isEmpty ? part : "\(cumulative)/\(part)"
            let parentIDSnapshot = currentParentID
            let folderName = part
            let pathSnapshot = cumulative

            currentParentID = try await hierarchyCache.runCoalescedFolder(for: pathSnapshot) { [self] in
                if let existing = try await findChild(name: folderName, parentID: parentIDSnapshot, foldersOnly: true) {
                    return existing.id
                }
                return try await createSingleFolder(name: folderName, parentID: parentIDSnapshot)
            }
        }

        return currentParentID
    }

    private func createSingleFolder(name: String, parentID: String) async throws -> String {
        let metadata: [String: Any] = [
            "name": name,
            "mimeType": Self.folderMimeType,
            "parents": [parentID]
        ]
        let payload = try JSONSerialization.data(withJSONObject: metadata)

        let (data, http) = try await sendAuthorizedRequest { token in
            var req = URLRequest(url: URL(string: "https://www.googleapis.com/drive/v3/files?fields=id,name,mimeType")!)
            req.httpMethod = "POST"
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = payload
            return req
        }

        guard (200...299).contains(http.statusCode) else {
            let bodyStr = String(data: data, encoding: .utf8) ?? ""
            throw StorageError.serverError(statusCode: http.statusCode, message: "Impossible de créer le dossier Google Drive '\(name)' : \(bodyStr)")
        }

        let created = try JSONDecoder().decode(DriveFileDTO.self, from: data)
        return created.id
    }

    // MARK: - CloudAccountConfigurableProvider & StorageProvider

    public func itemExists(at path: String) async throws -> Bool {
        let remotePath = normalizeRemotePath(path)
        guard !remotePath.isEmpty && remotePath != "/" else { return true }
        return (try? await resolveAbsoluteItem(at: remotePath)) != nil
    }

    public func folderExists(at absolutePath: String) async throws -> Bool {
        let clean = absolutePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !clean.isEmpty else { return false }
        return (try? await resolveAbsoluteItem(at: clean, foldersOnly: true)) != nil
    }

    public func createDirectory(at path: String) async throws {
        let remotePath = normalizeRemotePath(path)
        guard !remotePath.isEmpty && remotePath != "/" else { return }
        _ = try await ensureAbsoluteFolderID(at: remotePath)
    }

    public func listContents(at path: String) async throws -> [CloudItem] {
        let remotePath = normalizeRemotePath(path)
        let cleanRemote = remotePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))

        let folderID: String
        if cleanRemote.isEmpty {
            folderID = try await ensureDroopiesContainerID()
        } else {
            guard let folder = try await resolveAbsoluteItem(at: cleanRemote, foldersOnly: true) else {
                return []
            }
            folderID = folder.id
        }

        let allFiles = try await listChildrenInFolder(folderID: folderID, foldersOnly: false)
        var uniqueByName: [String: CloudItem] = [:]

        for dto in allFiles {
            let isDir = (dto.mimeType == Self.folderMimeType)
            let itemPath = cleanRemote.isEmpty ? "/\(dto.name)" : "/\(cleanRemote)/\(dto.name)"
            let parsedSize = dto.size.flatMap { Int64($0) }
            let parsedDate = Self.parseDriveDate(dto.modifiedTime)
            let cloudItem = CloudItem(
                name: dto.name,
                path: itemPath,
                isDirectory: isDir,
                size: parsedSize,
                modifiedAt: parsedDate
            )

            let key = "\(isDir ? "d" : "f")::\(dto.name.precomposedStringWithCanonicalMapping.lowercased())"
            if let existing = uniqueByName[key] {
                if let newDate = parsedDate, let oldDate = existing.modifiedAt, newDate > oldDate {
                    uniqueByName[key] = cloudItem
                }
            } else {
                uniqueByName[key] = cloudItem
            }

            let cachePath = cleanRemote.isEmpty ? dto.name : "\(cleanRemote)/\(dto.name)"
            await hierarchyCache.storeID(dto.id, for: cachePath)
        }

        return Array(uniqueByName.values)
    }

    public func listAccountFolders(at absolutePath: String = "") async throws -> [CloudItem] {
        let containerID = try await ensureDroopiesContainerID()
        let activeTop = rootFolderPath
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            .split(separator: "/")
            .first
            .map(String.init)
        if let activeTop, !activeTop.isEmpty {
            try? await ensureMigratedTopFolderIfNeeded(topFolder: activeTop, containerID: containerID)
        }

        let clean = absolutePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let folderID: String
        if clean.isEmpty {
            folderID = containerID
        } else {
            guard let folder = try await resolveAbsoluteItem(at: clean, foldersOnly: true) else {
                throw StorageError.folderNotFound(path: "/\(clean)")
            }
            folderID = folder.id
        }

        let folderDTOs = try await listChildrenInFolder(folderID: folderID, foldersOnly: true)
        var seen = Set<String>()
        var result: [CloudItem] = []

        for dto in folderDTOs {
            let key = dto.name.precomposedStringWithCanonicalMapping.lowercased()
            guard seen.insert(key).inserted else { continue }
            let folderPath = clean.isEmpty ? "/\(dto.name)" : "/\(clean)/\(dto.name)"
            await hierarchyCache.storeID(dto.id, for: folderPath)
            result.append(CloudItem(
                name: dto.name,
                path: folderPath,
                isDirectory: true,
                modifiedAt: Self.parseDriveDate(dto.modifiedTime)
            ))
        }

        return result
    }

    public func createAccountFolder(at absolutePath: String) async throws {
        let clean = absolutePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !clean.isEmpty else { return }
        _ = try await ensureAbsoluteFolderID(at: clean)
    }

    private func listChildrenInFolder(folderID: String, foldersOnly: Bool) async throws -> [DriveFileDTO] {
        var all: [DriveFileDTO] = []
        var pageToken: String? = nil

        repeat {
            var q = "'\(folderID)' in parents and trashed = false"
            if foldersOnly {
                q += " and mimeType = '\(Self.folderMimeType)'"
            }

            var comps = URLComponents(string: "https://www.googleapis.com/drive/v3/files")!
            var queryItems = [
                URLQueryItem(name: "q", value: q),
                URLQueryItem(name: "spaces", value: "drive"),
                URLQueryItem(name: "fields", value: "nextPageToken,files(id,name,mimeType,size,modifiedTime)"),
                URLQueryItem(name: "pageSize", value: "1000")
            ]
            if let pageToken {
                queryItems.append(URLQueryItem(name: "pageToken", value: pageToken))
            }
            comps.queryItems = queryItems

            guard let url = comps.url else { break }
            let (data, http) = try await sendAuthorizedRequest { token in
                var req = URLRequest(url: url)
                req.httpMethod = "GET"
                req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
                return req
            }

            guard (200...299).contains(http.statusCode) else {
                let errText = String(data: data, encoding: .utf8) ?? "Erreur HTTP \(http.statusCode)"
                throw StorageError.serverError(statusCode: http.statusCode, message: errText)
            }

            let decoded = try JSONDecoder().decode(DriveFilesListDTO.self, from: data)
            all.append(contentsOf: decoded.files)
            pageToken = decoded.nextPageToken
        } while pageToken != nil

        return all
    }

    // MARK: - Lecture & Écriture de Données

    public func readData(at path: String) async throws -> Data {
        let remotePath = normalizeRemotePath(path)
        guard let file = try await resolveAbsoluteItem(at: remotePath, foldersOnly: false) else {
            throw StorageError.fileNotFound(path: path)
        }

        let (data, http) = try await sendAuthorizedRequest { token in
            var req = URLRequest(url: URL(string: "https://www.googleapis.com/drive/v3/files/\(file.id)?alt=media")!)
            req.httpMethod = "GET"
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            return req
        }

        if http.statusCode == 404 {
            await hierarchyCache.invalidate(prefix: remotePath)
            throw StorageError.fileNotFound(path: path)
        }

        guard (200...299).contains(http.statusCode) else {
            let errText = String(data: data, encoding: .utf8) ?? ""
            throw StorageError.serverError(statusCode: http.statusCode, message: "Erreur lecture Google Drive (\(path)) : \(errText)")
        }

        return data
    }

    public func writeData(_ data: Data, to path: String) async throws {
        let remotePath = normalizeRemotePath(path).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !remotePath.isEmpty else {
            throw StorageError.unknown("Chemin de fichier Google Drive invalide.")
        }

        let nsPath = remotePath as NSString
        let parentPath = nsPath.deletingLastPathComponent
        let fileName = nsPath.lastPathComponent
        let contentType = Self.mimeType(for: remotePath)

        let parentID = try await ensureAbsoluteFolderID(at: parentPath)
        let existing = try await findChild(name: fileName, parentID: parentID, foldersOnly: false)

        if let existing {
            let (respData, http) = try await sendAuthorizedRequest { token in
                var req = URLRequest(url: URL(string: "https://www.googleapis.com/upload/drive/v3/files/\(existing.id)?uploadType=media&fields=id,name,size")!)
                req.httpMethod = "PATCH"
                req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
                req.setValue(contentType, forHTTPHeaderField: "Content-Type")
                req.httpBody = data
                return req
            }

            guard (200...299).contains(http.statusCode) else {
                let errText = String(data: respData, encoding: .utf8) ?? ""
                throw StorageError.serverError(statusCode: http.statusCode, message: "Échec mise à jour Google Drive (\(path)) : \(errText)")
            }
            await hierarchyCache.storeID(existing.id, for: remotePath)
            return
        }

        // Création via upload multipart/related (métadonnées + contenu)
        let boundary = "DroopiesBoundary-\(UUID().uuidString)"
        let metadata: [String: Any] = [
            "name": fileName,
            "parents": [parentID]
        ]
        let metadataJSON = try JSONSerialization.data(withJSONObject: metadata)

        var body = Data()
        body.append("--\(boundary)\r\nContent-Type: application/json; charset=UTF-8\r\n\r\n".data(using: .utf8)!)
        body.append(metadataJSON)
        body.append("\r\n--\(boundary)\r\nContent-Type: \(contentType)\r\n\r\n".data(using: .utf8)!)
        body.append(data)
        body.append("\r\n--\(boundary)--\r\n".data(using: .utf8)!)

        let (respData, http) = try await sendAuthorizedRequest { token in
            var req = URLRequest(url: URL(string: "https://www.googleapis.com/upload/drive/v3/files?uploadType=multipart&fields=id,name,size")!)
            req.httpMethod = "POST"
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            req.setValue("multipart/related; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
            req.httpBody = body
            return req
        }

        guard (200...299).contains(http.statusCode) else {
            let errText = String(data: respData, encoding: .utf8) ?? ""
            throw StorageError.serverError(statusCode: http.statusCode, message: "Échec écriture Google Drive (\(path)) : \(errText)")
        }

        if let created = try? JSONDecoder().decode(DriveFileDTO.self, from: respData) {
            await hierarchyCache.storeID(created.id, for: remotePath)
        }
    }

    // MARK: - Upload / Download de fichiers volumineux (Resumable Upload avec progression)

    public func uploadFile(localURL: URL, remotePath: String, progress: ((Double) -> Void)?) async throws -> CloudFileMetadata {
        let normalized = normalizeRemotePath(remotePath).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !normalized.isEmpty else {
            throw StorageError.unknown("Chemin distant Google Drive invalide.")
        }

        let attrs = try FileManager.default.attributesOfItem(atPath: localURL.path)
        let fileSize = (attrs[.size] as? Int64) ?? 0
        let contentType = Self.mimeType(for: normalized)

        let nsPath = normalized as NSString
        let parentPath = nsPath.deletingLastPathComponent
        let fileName = nsPath.lastPathComponent

        let parentID = try await ensureAbsoluteFolderID(at: parentPath)
        let existing = try await findChild(name: fileName, parentID: parentID, foldersOnly: false)

        progress?(0.02)

        // 1. Démarrer une session d'upload résumable
        let initURLString: String
        let initMethod: String
        let initMetadata: [String: Any]
        if let existing {
            initURLString = "https://www.googleapis.com/upload/drive/v3/files/\(existing.id)?uploadType=resumable&fields=id,name,size"
            initMethod = "PATCH"
            initMetadata = ["name": fileName]
        } else {
            initURLString = "https://www.googleapis.com/upload/drive/v3/files?uploadType=resumable&fields=id,name,size"
            initMethod = "POST"
            initMetadata = ["name": fileName, "parents": [parentID]]
        }

        let metaDataBody = try JSONSerialization.data(withJSONObject: initMetadata)
        let (initData, initHTTP) = try await sendAuthorizedRequest { token in
            var req = URLRequest(url: URL(string: initURLString)!)
            req.httpMethod = initMethod
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            req.setValue("application/json; charset=UTF-8", forHTTPHeaderField: "Content-Type")
            req.setValue(contentType, forHTTPHeaderField: "X-Upload-Content-Type")
            if fileSize > 0 {
                req.setValue("\(fileSize)", forHTTPHeaderField: "X-Upload-Content-Length")
            }
            req.httpBody = metaDataBody
            return req
        }

        guard (200...299).contains(initHTTP.statusCode),
              let locationStr = initHTTP.value(forHTTPHeaderField: "Location"),
              let uploadURL = URL(string: locationStr) else {
            let errText = String(data: initData, encoding: .utf8) ?? ""
            throw StorageError.serverError(statusCode: initHTTP.statusCode, message: "Échec initialisation upload Google Drive : \(errText)")
        }

        // 2. Envoyer le fichier en streaming depuis le disque avec suivi temps réel
        let progressDelegate = UploadProgressDelegate(onProgress: progress)
        let uploadSession = URLSession(configuration: .default, delegate: progressDelegate, delegateQueue: nil)
        defer { uploadSession.invalidateAndCancel() }

        var putReq = URLRequest(url: uploadURL)
        putReq.httpMethod = "PUT"
        putReq.setValue(contentType, forHTTPHeaderField: "Content-Type")
        if fileSize > 0 {
            putReq.setValue("\(fileSize)", forHTTPHeaderField: "Content-Length")
        }

        let (respData, resp) = try await uploadSession.upload(for: putReq, fromFile: localURL)
        guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            let code = (resp as? HTTPURLResponse)?.statusCode ?? -1
            let errText = String(data: respData, encoding: .utf8) ?? "Erreur HTTP \(code)"
            throw StorageError.serverError(statusCode: code, message: "Échec d'upload Google Drive : \(errText)")
        }

        if let uploaded = try? JSONDecoder().decode(DriveFileDTO.self, from: respData) {
            await hierarchyCache.storeID(uploaded.id, for: normalized)
        }

        progress?(1.0)
        return CloudFileMetadata(path: remotePath, name: localURL.lastPathComponent, size: fileSize)
    }

    private final class UploadProgressDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        private let onProgress: ((Double) -> Void)?
        private let lock = NSLock()
        private var lastReported: Double = -1.0
        private var lastReportTime: TimeInterval = 0

        init(onProgress: ((Double) -> Void)?) {
            self.onProgress = onProgress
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
            let cappedRatio = min(max(rawRatio, 0.02), 0.99)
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
        guard let file = try await resolveAbsoluteItem(at: normalizedPath, foldersOnly: false) else {
            throw StorageError.fileNotFound(path: remotePath)
        }

        func buildRequest(token: String) -> URLRequest {
            var req = URLRequest(url: URL(string: "https://www.googleapis.com/drive/v3/files/\(file.id)?alt=media")!)
            req.httpMethod = "GET"
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            return req
        }

        let expectedSize = file.size.flatMap(Int64.init)
        var token = try await getValidAccessToken()
        var (tempURL, http) = try await CloudDownloadHelper.downloadToTempFile(
            request: buildRequest(token: token),
            expectedSize: expectedSize,
            progress: progress
        )

        if http.statusCode == 401 {
            try? FileManager.default.removeItem(at: tempURL)
            token = try await refreshAccessToken()
            (tempURL, http) = try await CloudDownloadHelper.downloadToTempFile(
                request: buildRequest(token: token),
                expectedSize: expectedSize,
                progress: progress
            )
            if http.statusCode == 401 {
                try? FileManager.default.removeItem(at: tempURL)
                throw StorageError.unauthorized
            }
        }

        if http.statusCode == 404 {
            try? FileManager.default.removeItem(at: tempURL)
            await hierarchyCache.invalidate(prefix: normalizedPath)
            throw StorageError.fileNotFound(path: remotePath)
        }

        guard (200...299).contains(http.statusCode) else {
            try? FileManager.default.removeItem(at: tempURL)
            throw StorageError.serverError(statusCode: http.statusCode, message: "Erreur téléchargement Google Drive (\(remotePath))")
        }

        try CloudDownloadHelper.moveTempFile(tempURL, to: localURL)
        progress?(1.0)
    }

    // MARK: - Suppression, Déplacement & Liens de Partage Élèves

    public func deleteItem(at path: String) async throws {
        let remotePath = normalizeRemotePath(path)
        guard let item = try await resolveAbsoluteItem(at: remotePath) else { return }

        let (respData, http) = try await sendAuthorizedRequest { token in
            var req = URLRequest(url: URL(string: "https://www.googleapis.com/drive/v3/files/\(item.id)")!)
            req.httpMethod = "DELETE"
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            return req
        }

        if http.statusCode == 404 || (200...299).contains(http.statusCode) {
            await hierarchyCache.invalidate(prefix: remotePath)
            return
        }

        let errText = String(data: respData, encoding: .utf8) ?? ""
        throw StorageError.serverError(statusCode: http.statusCode, message: "Échec suppression Google Drive (\(remotePath)) : \(errText)")
    }

    public func moveItem(from sourcePath: String, to destinationPath: String) async throws {
        let fromRemote = normalizeRemotePath(sourcePath).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let toRemote = normalizeRemotePath(destinationPath).trimmingCharacters(in: CharacterSet(charactersIn: "/"))

        guard let sourceItem = try await resolveAbsoluteItem(at: fromRemote) else {
            throw StorageError.fileNotFound(path: sourcePath)
        }

        let destNS = toRemote as NSString
        let destParentPath = destNS.deletingLastPathComponent
        let destFileName = destNS.lastPathComponent
        let destParentID = try await ensureAbsoluteFolderID(at: destParentPath)

        let oldParents = sourceItem.parents ?? []
        let parentsToRemove = oldParents.filter { $0 != destParentID }.joined(separator: ",")
        var comps = URLComponents(string: "https://www.googleapis.com/drive/v3/files/\(sourceItem.id)")!
        var queryItems = [URLQueryItem(name: "fields", value: "id,name,parents")]
        if !oldParents.contains(destParentID) {
            queryItems.append(URLQueryItem(name: "addParents", value: destParentID))
        }
        if !parentsToRemove.isEmpty {
            queryItems.append(URLQueryItem(name: "removeParents", value: parentsToRemove))
        }
        comps.queryItems = queryItems

        let bodyData = try JSONSerialization.data(withJSONObject: ["name": destFileName])
        guard let url = comps.url else { return }

        let (respData, http) = try await sendAuthorizedRequest { token in
            var req = URLRequest(url: url)
            req.httpMethod = "PATCH"
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = bodyData
            return req
        }

        guard (200...299).contains(http.statusCode) else {
            let errText = String(data: respData, encoding: .utf8) ?? ""
            throw StorageError.serverError(statusCode: http.statusCode, message: "Échec déplacement Google Drive : \(errText)")
        }

        await hierarchyCache.invalidate(prefix: fromRemote)
        await hierarchyCache.storeID(sourceItem.id, for: toRemote)
    }

    public func createSharedLink(for remotePath: String) async throws -> String {
        let normalized = normalizeRemotePath(remotePath)
        guard let item = try await resolveAbsoluteItem(at: normalized) else {
            throw StorageError.fileNotFound(path: remotePath)
        }

        // 1. Vérifier si une permission publique "anyone" existe déjà
        let (permListData, permListHTTP) = try await sendAuthorizedRequest { token in
            var req = URLRequest(url: URL(string: "https://www.googleapis.com/drive/v3/files/\(item.id)/permissions?fields=permissions(id,type,role)")!)
            req.httpMethod = "GET"
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            return req
        }

        struct PermissionsListDTO: Decodable {
            struct Perm: Decodable {
                let id: String?
                let type: String?
                let role: String?
            }
            let permissions: [Perm]
        }

        var hasAnyoneReader = false
        if (200...299).contains(permListHTTP.statusCode),
           let decodedPerms = try? JSONDecoder().decode(PermissionsListDTO.self, from: permListData) {
            hasAnyoneReader = decodedPerms.permissions.contains { $0.type == "anyone" }
        }

        // 2. Créer la permission "anyone / reader" si absente
        if !hasAnyoneReader {
            let permPayload = try JSONSerialization.data(withJSONObject: [
                "role": "reader",
                "type": "anyone"
            ])
            let (createPermData, createPermHTTP) = try await sendAuthorizedRequest { token in
                var req = URLRequest(url: URL(string: "https://www.googleapis.com/drive/v3/files/\(item.id)/permissions")!)
                req.httpMethod = "POST"
                req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                req.httpBody = permPayload
                return req
            }

            if !(200...299).contains(createPermHTTP.statusCode) {
                let errText = String(data: createPermData, encoding: .utf8) ?? ""
                if createPermHTTP.statusCode == 403 {
                    throw StorageError.unknown("Le partage par lien public est bloqué sur ce compte Google Workspace (politique de l'établissement) : \(errText)")
                }
                throw StorageError.serverError(statusCode: createPermHTTP.statusCode, message: "Impossible de créer le partage Google Drive : \(errText)")
            }
        }

        // 3. Récupérer le lien webViewLink officiel
        if let existingLink = item.webViewLink, !existingLink.isEmpty {
            return existingLink
        }

        guard let freshMeta = try await fetchFileMetadata(id: item.id),
              let webLink = freshMeta.webViewLink, !webLink.isEmpty else {
            return "https://drive.google.com/drive/folders/\(item.id)"
        }
        return webLink
    }

    // MARK: - Informations du Compte Connecté

    public func fetchAccountInfo() async throws {
        let (data, http) = try await sendAuthorizedRequest { token in
            var req = URLRequest(url: URL(string: "https://www.googleapis.com/drive/v3/about?fields=user(displayName,emailAddress)")!)
            req.httpMethod = "GET"
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            return req
        }

        guard (200...299).contains(http.statusCode) else {
            let errText = String(data: data, encoding: .utf8) ?? ""
            throw StorageError.serverError(statusCode: http.statusCode, message: "Impossible de vérifier le compte Google Drive : \(errText)")
        }

        struct AboutDTO: Decodable {
            struct UserDTO: Decodable {
                let displayName: String?
                let emailAddress: String?
            }
            let user: UserDTO?
        }

        if let about = try? JSONDecoder().decode(AboutDTO.self, from: data), let user = about.user {
            if let name = user.displayName, !name.isEmpty {
                self.accountDisplayName = name
                UserDefaults.standard.set(name, forKey: kAccountNameKey)
            }
            if let email = user.emailAddress, !email.isEmpty {
                self.accountEmail = email
                UserDefaults.standard.set(email, forKey: kAccountEmailKey)
            }
        }
    }

    public func testConnection() async throws -> (name: String, email: String) {
        try await fetchAccountInfo()
        let name = accountDisplayName ?? "Utilisateur Google Drive"
        let email = accountEmail ?? "Connecté"
        return (name, email)
    }
}
