//
//  NextcloudStorageProvider.swift
//  Droopies
//
//  Implémentation de `CloudAccountConfigurableProvider` pour Nextcloud et Nuage (apps.education.fr).
//  - Stockage fichiers & dossiers via WebDAV (`/remote.php/dav/files/<loginName>/Droopies/...`)
//  - Génération de liens publics élèves via OCS Sharing API (`/ocs/v2.php/apps/files_sharing/api/v1/shares`)
//  - Isolation complète multi-comptes via `profileID`.
//

import Foundation

public final class NextcloudStorageProvider: CloudAccountConfigurableProvider, @unchecked Sendable {
    public let providerType: AppSettings.StorageProviderType = .nextcloud

    /// Dossier conteneur dédié à Droopies dans l'espace Nextcloud / Nuage de l'enseignant.
    private static let containerFolderName = "Droopies"

    public private(set) var serverURL: String
    public private(set) var loginName: String
    public private(set) var appPassword: String
    public private(set) var rootFolderPath: String

    public private(set) var accountDisplayName: String?
    public private(set) var accountEmail: String?

    public let profileID: UUID?

    public var accountScopeIdentifier: String {
        "\(providerType.rawValue)::\(profileID?.uuidString ?? "legacy")"
    }

    private let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 300
        return URLSession(configuration: config)
    }()

    private let cacheLock = NSLock()
    private var verifiedDirectories: Set<String> = []

    private let kServerURLKey: String
    private let kLoginNameKey: String
    private let kAppPasswordKey: String
    private let kRootPathKey: String
    private let kAccountNameKey: String
    private let kAccountEmailKey: String

    public var isConnected: Bool {
        !serverURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        !loginName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        !appPassword.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public init(
        profileID: UUID? = nil,
        serverURL: String = "",
        loginName: String = "",
        appPassword: String = "",
        rootFolderPath: String = "",
        accountDisplayName: String? = nil,
        accountEmail: String? = nil
    ) {
        self.profileID = profileID
        if let profileID {
            let prefix = "droopies_cloud_profile_\(profileID.uuidString)_"
            self.kServerURLKey = prefix + "server_url"
            self.kLoginNameKey = prefix + "login_name"
            self.kAppPasswordKey = prefix + "app_password"
            self.kRootPathKey = prefix + "root_path"
            self.kAccountNameKey = prefix + "account_name"
            self.kAccountEmailKey = prefix + "account_email"
        } else {
            self.kServerURLKey = "droopies_nextcloud_server_url"
            self.kLoginNameKey = "droopies_nextcloud_login_name"
            self.kAppPasswordKey = "droopies_nextcloud_app_password"
            self.kRootPathKey = "droopies_nextcloud_root_path"
            self.kAccountNameKey = "droopies_nextcloud_account_name"
            self.kAccountEmailKey = "droopies_nextcloud_account_email"
        }

        let defaults = UserDefaults.standard
        let savedServer = defaults.string(forKey: self.kServerURLKey) ?? ""
        let savedLogin = defaults.string(forKey: self.kLoginNameKey) ?? ""
        let savedPassword = defaults.string(forKey: self.kAppPasswordKey) ?? ""
        let savedRoot = defaults.string(forKey: self.kRootPathKey) ?? ""
        let savedName = defaults.string(forKey: self.kAccountNameKey)
        let savedEmail = defaults.string(forKey: self.kAccountEmailKey)

        let rawServer = serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedServer = rawServer.isEmpty ? savedServer : (NextcloudAuthManager.normalizeServerURL(rawServer)?.absoluteString ?? rawServer)

        self.serverURL = resolvedServer
        self.loginName = loginName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? savedLogin : loginName.trimmingCharacters(in: .whitespacesAndNewlines)
        self.appPassword = appPassword.isEmpty ? savedPassword : appPassword
        self.rootFolderPath = rootFolderPath.isEmpty ? savedRoot : rootFolderPath
        self.accountDisplayName = accountDisplayName ?? savedName
        self.accountEmail = accountEmail ?? savedEmail
    }

    public func configure(session: NextcloudAuthSession, rootFolderPath: String? = nil) {
        self.serverURL = NextcloudAuthManager.normalizeServerURL(session.serverURL)?.absoluteString ?? session.serverURL
        self.loginName = session.loginName
        self.appPassword = session.appPassword
        self.accountDisplayName = session.displayName
        self.accountEmail = session.email

        let defaults = UserDefaults.standard
        defaults.set(self.serverURL, forKey: kServerURLKey)
        defaults.set(self.loginName, forKey: kLoginNameKey)
        defaults.set(self.appPassword, forKey: kAppPasswordKey)
        defaults.set(session.displayName, forKey: kAccountNameKey)
        defaults.set(session.email, forKey: kAccountEmailKey)

        if let rootFolderPath {
            setRootFolderPath(rootFolderPath)
        }
    }

    public func setServerURL(_ rawServer: String) {
        let trimmed = rawServer.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = NextcloudAuthManager.normalizeServerURL(trimmed)?.absoluteString ?? trimmed
        self.serverURL = normalized
        if normalized.isEmpty {
            UserDefaults.standard.removeObject(forKey: kServerURLKey)
        } else {
            UserDefaults.standard.set(normalized, forKey: kServerURLKey)
        }
    }

    public func setRootFolderPath(_ path: String) {
        let clean = path.trimmingCharacters(in: .whitespacesAndNewlines)
        self.rootFolderPath = clean
        if clean.isEmpty {
            UserDefaults.standard.removeObject(forKey: kRootPathKey)
        } else {
            UserDefaults.standard.set(clean, forKey: kRootPathKey)
        }
        cacheLock.withLock {
            verifiedDirectories.removeAll()
        }
    }

    public func disconnect() async throws {
        // Révoquer éventuellement le mot de passe d'application côté serveur si possible (best-effort)
        if isConnected, let baseURL = NextcloudAuthManager.normalizeServerURL(serverURL) {
            let revokeURL = baseURL.appendingPathComponent("ocs/v2.php/core/apppassword")
            var request = URLRequest(url: revokeURL)
            request.httpMethod = "DELETE"
            applyBasicAuth(&request)
            request.setValue("true", forHTTPHeaderField: "OCS-APIRequest")
            _ = try? await session.data(for: request)
        }

        self.loginName = ""
        self.appPassword = ""
        self.accountDisplayName = nil
        self.accountEmail = nil

        let defaults = UserDefaults.standard
        for key in [kLoginNameKey, kAppPasswordKey, kAccountNameKey, kAccountEmailKey] {
            defaults.removeObject(forKey: key)
        }

        cacheLock.withLock {
            verifiedDirectories.removeAll()
        }
    }

    // MARK: - Connexion & Explorateur de Dossiers

    public func testConnection() async throws -> (name: String, email: String) {
        guard isConnected, let baseURL = NextcloudAuthManager.normalizeServerURL(serverURL) else {
            throw StorageError.notConnected
        }

        // 1. Vérifier les droits WebDAV sur la racine utilisateur
        let webdavRoot = try webdavURL(forContainerRelativeComponents: [])
        var propReq = URLRequest(url: webdavRoot)
        propReq.httpMethod = "PROPFIND"
        propReq.setValue("0", forHTTPHeaderField: "Depth")
        applyBasicAuth(&propReq)
        let (_, davResp) = try await session.data(for: propReq)
        if let http = davResp as? HTTPURLResponse {
            if http.statusCode == 401 || http.statusCode == 403 {
                throw StorageError.unauthorized
            }
            if http.statusCode < 200 || http.statusCode >= 300 {
                throw StorageError.serverError(statusCode: http.statusCode, message: "WebDAV inaccessible sur ce serveur.")
            }
        }

        // 2. Récupérer le profil utilisateur OCS
        var components = URLComponents(url: baseURL.appendingPathComponent("ocs/v2.php/cloud/user"), resolvingAgainstBaseURL: false)!
        components.queryItems = [URLQueryItem(name: "format", value: "json")]

        var ocsReq = URLRequest(url: components.url!)
        ocsReq.httpMethod = "GET"
        applyBasicAuth(&ocsReq)
        ocsReq.setValue("true", forHTTPHeaderField: "OCS-APIRequest")
        ocsReq.setValue("application/json", forHTTPHeaderField: "Accept")

        if let (data, response) = try? await session.data(for: ocsReq),
           let http = response as? HTTPURLResponse,
           http.statusCode >= 200 && http.statusCode < 300,
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let ocs = json["ocs"] as? [String: Any],
           let userData = ocs["data"] as? [String: Any] {
            let displayName = (userData["display-name"] as? String)
                ?? (userData["displayname"] as? String)
                ?? (userData["id"] as? String)
                ?? loginName
            let email = (userData["email"] as? String) ?? ""

            self.accountDisplayName = displayName
            self.accountEmail = email
            UserDefaults.standard.set(displayName, forKey: kAccountNameKey)
            UserDefaults.standard.set(email, forKey: kAccountEmailKey)

            return (displayName, email)
        }

        return (accountDisplayName ?? loginName, accountEmail ?? "")
    }

    public func folderExists(at absolutePath: String) async throws -> Bool {
        let components = scopedContainerComponents(for: absolutePath)
        return try await davItemExists(components: components)
    }

    public func listAccountFolders(at absolutePath: String) async throws -> [CloudItem] {
        // S'assurer que le dossier conteneur /Droopies existe avant de lister
        try await ensureWebDAVDirectory(components: [Self.containerFolderName])
        let components = scopedContainerComponents(for: absolutePath)
        let items = try await propfindList(components: components, logicalBasePath: absolutePath)
        return items.filter { $0.isDirectory }.sorted {
            $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
    }

    public func createAccountFolder(at absolutePath: String) async throws {
        let components = scopedContainerComponents(for: absolutePath)
        try await ensureWebDAVDirectory(components: components)
    }

    // MARK: - StorageProvider (Opérations relatives à rootFolderPath)

    public func itemExists(at path: String) async throws -> Bool {
        let components = try resolvedComponents(for: path)
        return try await davItemExists(components: components)
    }

    public func createDirectory(at path: String) async throws {
        let components = try resolvedComponents(for: path)
        try await ensureWebDAVDirectory(components: components)
    }

    public func listContents(at path: String) async throws -> [CloudItem] {
        let components = try resolvedComponents(for: path)
        return try await propfindList(components: components, logicalBasePath: cleanRelativePath(path))
    }

    public func moveItem(from sourcePath: String, to destinationPath: String) async throws {
        let srcComponents = try resolvedComponents(for: sourcePath)
        let dstComponents = try resolvedComponents(for: destinationPath)

        if dstComponents.count > 1 {
            try await ensureWebDAVDirectory(components: Array(dstComponents.dropLast()))
        }

        let srcURL = try webdavURL(forContainerRelativeComponents: srcComponents)
        let dstURL = try webdavURL(forContainerRelativeComponents: dstComponents)

        var request = URLRequest(url: srcURL)
        request.httpMethod = "MOVE"
        applyBasicAuth(&request)
        request.setValue(dstURL.absoluteString, forHTTPHeaderField: "Destination")
        request.setValue("T", forHTTPHeaderField: "Overwrite")

        let (data, response) = try await session.data(for: request)
        try validateHTTP(response, data: data, accepted: [200, 201, 204])
    }

    public func deleteItem(at path: String) async throws {
        let components = try resolvedComponents(for: path)
        let url = try webdavURL(forContainerRelativeComponents: components)

        var request = URLRequest(url: url)
        request.httpMethod = "DELETE"
        applyBasicAuth(&request)

        let (data, response) = try await session.data(for: request)
        if let http = response as? HTTPURLResponse, http.statusCode == 404 {
            return
        }
        try validateHTTP(response, data: data, accepted: [200, 204])

        let key = components.joined(separator: "/").lowercased()
        cacheLock.withLock {
            verifiedDirectories = verifiedDirectories.filter { !$0.hasPrefix(key) }
        }
    }

    public func readData(at path: String) async throws -> Data {
        let components = try resolvedComponents(for: path)
        let url = try webdavURL(forContainerRelativeComponents: components)

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        applyBasicAuth(&request)

        let (data, response) = try await session.data(for: request)
        if let http = response as? HTTPURLResponse, http.statusCode == 404 {
            throw StorageError.fileNotFound(path: path)
        }
        try validateHTTP(response, data: data, accepted: [200, 206])
        return data
    }

    public func writeData(_ data: Data, to path: String) async throws {
        let components = try resolvedComponents(for: path)
        if components.count > 1 {
            try await ensureWebDAVDirectory(components: Array(components.dropLast()))
        }

        let url = try webdavURL(forContainerRelativeComponents: components)
        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        applyBasicAuth(&request)
        request.httpBody = data
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")

        let (respData, response) = try await session.data(for: request)
        try validateHTTP(response, data: respData, accepted: [200, 201, 204])
    }

    public func uploadFile(localURL: URL, remotePath: String, progress: ((Double) -> Void)?) async throws -> CloudFileMetadata {
        let components = try resolvedComponents(for: remotePath)
        if components.count > 1 {
            try await ensureWebDAVDirectory(components: Array(components.dropLast()))
        }

        let url = try webdavURL(forContainerRelativeComponents: components)
        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        applyBasicAuth(&request)
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")

        let delegate = CloudUploadProgressDelegate(onProgress: progress)
        let (respData, response) = try await session.upload(for: request, fromFile: localURL, delegate: delegate)
        try validateHTTP(response, data: respData, accepted: [200, 201, 204])
        progress?(1.0)

        let fileName = components.last ?? URL(fileURLWithPath: remotePath).lastPathComponent
        let fileSize = (try? FileManager.default.attributesOfItem(atPath: localURL.path)[.size] as? Int64) ?? 0

        return CloudFileMetadata(
            path: cleanRelativePath(remotePath),
            name: fileName,
            size: fileSize
        )
    }

    public func downloadFile(remotePath: String, to localURL: URL) async throws {
        try await downloadFile(remotePath: remotePath, to: localURL, progress: nil)
    }

    public func downloadFile(remotePath: String, to localURL: URL, progress: ((Double) -> Void)?) async throws {
        let components = try resolvedComponents(for: remotePath)
        let url = try webdavURL(forContainerRelativeComponents: components)

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        applyBasicAuth(&request)

        let (tempURL, http) = try await CloudDownloadHelper.downloadToTempFile(
            request: request,
            progress: progress
        )
        if http.statusCode == 404 {
            try? FileManager.default.removeItem(at: tempURL)
            throw StorageError.fileNotFound(path: remotePath)
        }
        do {
            try validateHTTP(http, data: Data(), accepted: [200, 206])
        } catch {
            try? FileManager.default.removeItem(at: tempURL)
            throw error
        }

        try CloudDownloadHelper.moveTempFile(tempURL, to: localURL)
        progress?(1.0)
    }

    // MARK: - OCS Sharing API (Liens publics élèves)

    public func createSharedLink(for remotePath: String) async throws -> String {
        guard isConnected, let baseURL = NextcloudAuthManager.normalizeServerURL(serverURL) else {
            throw StorageError.notConnected
        }

        let components = try resolvedComponents(for: remotePath)
        let sharePath = "/" + components.joined(separator: "/")

        // 1. Vérifier s'il existe déjà un lien public (share_type == 3) pour ce dossier
        if let existing = try? await fetchExistingPublicShare(baseURL: baseURL, sharePath: sharePath) {
            return existing
        }

        // 2. Sinon créer un nouveau lien public en lecture seule (shareType = 3, permissions = 1)
        var urlComp = URLComponents(url: baseURL.appendingPathComponent("ocs/v2.php/apps/files_sharing/api/v1/shares"), resolvingAgainstBaseURL: false)!
        urlComp.queryItems = [URLQueryItem(name: "format", value: "json")]

        var request = URLRequest(url: urlComp.url!)
        request.httpMethod = "POST"
        applyBasicAuth(&request)
        request.setValue("true", forHTTPHeaderField: "OCS-APIRequest")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")

        var bodyComp = URLComponents()
        bodyComp.queryItems = [
            URLQueryItem(name: "path", value: sharePath),
            URLQueryItem(name: "shareType", value: "3"),
            URLQueryItem(name: "permissions", value: "1")
        ]
        request.httpBody = bodyComp.percentEncodedQuery?.data(using: .utf8)

        let (data, response) = try await session.data(for: request)
        try validateHTTP(response, data: data, accepted: [200, 201])

        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let ocs = json["ocs"] as? [String: Any] else {
            throw StorageError.unknown("Réponse OCS invalide lors de la création du lien Nextcloud.")
        }

        if let dataDict = ocs["data"] as? [String: Any],
           let shareURL = dataDict["url"] as? String,
           !shareURL.isEmpty {
            return shareURL
        }
        if let dataArray = ocs["data"] as? [[String: Any]],
           let shareURL = dataArray.first?["url"] as? String,
           !shareURL.isEmpty {
            return shareURL
        }

        let metaMsg = (ocs["meta"] as? [String: Any])?["message"] as? String ?? "Création de lien public refusée par le serveur Nextcloud."
        let metaCode = (ocs["meta"] as? [String: Any])?["statuscode"] as? Int ?? 403
        throw StorageError.serverError(statusCode: metaCode, message: metaMsg)
    }

    private func fetchExistingPublicShare(baseURL: URL, sharePath: String) async throws -> String? {
        var urlComp = URLComponents(url: baseURL.appendingPathComponent("ocs/v2.php/apps/files_sharing/api/v1/shares"), resolvingAgainstBaseURL: false)!
        urlComp.queryItems = [
            URLQueryItem(name: "path", value: sharePath),
            URLQueryItem(name: "format", value: "json")
        ]

        var request = URLRequest(url: urlComp.url!)
        request.httpMethod = "GET"
        applyBasicAuth(&request)
        request.setValue("true", forHTTPHeaderField: "OCS-APIRequest")
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode >= 200 && http.statusCode < 300 else {
            return nil
        }

        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let ocs = json["ocs"] as? [String: Any],
              let shares = ocs["data"] as? [[String: Any]] else {
            return nil
        }

        for share in shares {
            let shareType = share["share_type"] as? Int
            if shareType == 3, let url = share["url"] as? String, !url.isEmpty {
                return url
            }
        }
        return nil
    }

    // MARK: - Helpers WebDAV internes

    private func cleanRelativePath(_ path: String) -> String {
        path.split(separator: "/").map(String.init).joined(separator: "/")
    }

    private func scopedContainerComponents(for relativeToContainer: String) -> [String] {
        let parts = relativeToContainer.split(separator: "/").map(String.init)
        return [Self.containerFolderName] + parts
    }

    private func resolvedComponents(for path: String) throws -> [String] {
        guard isConnected else { throw StorageError.notConnected }
        let rootParts = rootFolderPath.split(separator: "/").map(String.init)
        guard !rootParts.isEmpty else { throw StorageError.notConfigured }
        let relParts = path.split(separator: "/").map(String.init)
        return [Self.containerFolderName] + rootParts + relParts
    }

    private func webdavURL(forContainerRelativeComponents components: [String]) throws -> URL {
        guard let baseURL = NextcloudAuthManager.normalizeServerURL(serverURL) else {
            throw StorageError.notConnected
        }
        let cleanUser = loginName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanUser.isEmpty else {
            throw StorageError.notConnected
        }

        var url = baseURL
            .appendingPathComponent("remote.php")
            .appendingPathComponent("dav")
            .appendingPathComponent("files")
            .appendingPathComponent(cleanUser)

        for comp in components where !comp.isEmpty {
            url.appendPathComponent(comp)
        }
        return url
    }

    private func applyBasicAuth(_ request: inout URLRequest) {
        let raw = "\(loginName):\(appPassword)"
        let encoded = Data(raw.utf8).base64EncodedString()
        request.setValue("Basic \(encoded)", forHTTPHeaderField: "Authorization")
        request.setValue("Droopies (Apple iPadOS/macOS)", forHTTPHeaderField: "User-Agent")
    }

    private func validateHTTP(_ response: URLResponse, data: Data, accepted: Set<Int>) throws {
        guard let http = response as? HTTPURLResponse else {
            throw StorageError.unknown("Réponse réseau invalide du serveur Nextcloud.")
        }
        if http.statusCode == 401 || http.statusCode == 403 {
            throw StorageError.unauthorized
        }
        guard accepted.contains(http.statusCode) else {
            let msg = String(data: data, encoding: .utf8) ?? HTTPURLResponse.localizedString(forStatusCode: http.statusCode)
            throw StorageError.serverError(statusCode: http.statusCode, message: msg)
        }
    }

    private func davItemExists(components: [String]) async throws -> Bool {
        let url = try webdavURL(forContainerRelativeComponents: components)
        var request = URLRequest(url: url)
        request.httpMethod = "PROPFIND"
        request.setValue("0", forHTTPHeaderField: "Depth")
        applyBasicAuth(&request)

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { return false }
        if http.statusCode == 404 { return false }
        if http.statusCode == 401 || http.statusCode == 403 { throw StorageError.unauthorized }
        try validateHTTP(response, data: data, accepted: [200, 207])
        return true
    }

    private func ensureWebDAVDirectory(components: [String]) async throws {
        var cumulative: [String] = []
        for segment in components where !segment.isEmpty {
            cumulative.append(segment)
            let cacheKey = cumulative.joined(separator: "/").lowercased()

            let alreadyVerified = cacheLock.withLock {
                verifiedDirectories.contains(cacheKey)
            }

            if alreadyVerified {
                continue
            }

            let url = try webdavURL(forContainerRelativeComponents: cumulative)
            var request = URLRequest(url: url)
            request.httpMethod = "MKCOL"
            applyBasicAuth(&request)

            let (data, response) = try await session.data(for: request)
            // 201 = créé, 405 = existe déjà en WebDAV
            try validateHTTP(response, data: data, accepted: [200, 201, 204, 405])

            _ = cacheLock.withLock {
                verifiedDirectories.insert(cacheKey)
            }
        }
    }

    private func propfindList(components: [String], logicalBasePath: String) async throws -> [CloudItem] {
        let url = try webdavURL(forContainerRelativeComponents: components)
        var request = URLRequest(url: url)
        request.httpMethod = "PROPFIND"
        request.setValue("1", forHTTPHeaderField: "Depth")
        request.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
        applyBasicAuth(&request)

        let body = """
        <?xml version="1.0" encoding="UTF-8"?>
        <d:propfind xmlns:d="DAV:">
          <d:prop>
            <d:resourcetype/>
            <d:getcontentlength/>
            <d:getlastmodified/>
            <d:getetag/>
          </d:prop>
        </d:propfind>
        """
        request.httpBody = body.data(using: .utf8)

        let (data, response) = try await session.data(for: request)
        if let http = response as? HTTPURLResponse, http.statusCode == 404 {
            return []
        }
        try validateHTTP(response, data: data, accepted: [200, 207])

        let entries = WebDAVPropfindParser.parse(data: data)
        let targetMarker = components.map { $0.lowercased() }.joined(separator: "/")

        var items: [CloudItem] = []
        for entry in entries {
            guard let relAfterFiles = Self.extractPathAfterFilesUser(href: entry.href) else { continue }
            let cleanEntry = relAfterFiles.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            // Ignorer le dossier interrogé lui-même (Depth: 1 inclut le parent en 1er élément)
            if cleanEntry.lowercased() == targetMarker {
                continue
            }

            let name = URL(fileURLWithPath: cleanEntry).lastPathComponent
            guard !name.isEmpty else { continue }

            let logicalPath = logicalBasePath.isEmpty ? name : "\(logicalBasePath)/\(name)"
            items.append(
                CloudItem(
                    name: name,
                    path: logicalPath,
                    isDirectory: entry.isDirectory,
                    size: entry.size,
                    modifiedAt: entry.modifiedDate
                )
            )
        }

        return items.sorted {
            if $0.isDirectory != $1.isDirectory {
                return $0.isDirectory && !$1.isDirectory
            }
            return $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
    }

    /// Extrait le chemin relatif utilisateur après `/remote.php/dav/files/<user>/`.
    private static func extractPathAfterFilesUser(href: String) -> String? {
        let rawPath: String
        if let url = URL(string: href), url.scheme != nil {
            rawPath = url.path
        } else {
            rawPath = href.removingPercentEncoding ?? href
        }

        guard let range = rawPath.range(of: "/remote.php/dav/files/", options: .caseInsensitive) else {
            return nil
        }
        let remainder = String(rawPath[range.upperBound...])
        let parts = remainder.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard parts.count >= 1 else { return nil }
        return parts.dropFirst().joined(separator: "/")
    }
}

// MARK: - Parseur XML WebDAV Multi-Status

private final class WebDAVPropfindParser: NSObject, XMLParserDelegate {
    struct Entry {
        var href: String = ""
        var isDirectory: Bool = false
        var size: Int64 = 0
        var modifiedDate: Date? = nil
        var etag: String? = nil
    }

    private var entries: [Entry] = []
    private var currentEntry: Entry?
    private var inResourceType = false
    private var textBuffer = ""

    private static let rfc1123Formatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(secondsFromGMT: 0)
        f.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return f
    }()

    static func parse(data: Data) -> [Entry] {
        let handler = WebDAVPropfindParser()
        let parser = XMLParser(data: data)
        parser.delegate = handler
        parser.parse()
        return handler.entries
    }

    private func localName(_ elementName: String) -> String {
        if let idx = elementName.lastIndex(of: ":") {
            return String(elementName[elementName.index(after: idx)...]).lowercased()
        }
        return elementName.lowercased()
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        let name = localName(elementName)
        textBuffer = ""
        if name == "response" {
            currentEntry = Entry()
        } else if name == "resourcetype" {
            inResourceType = true
        } else if name == "collection", inResourceType {
            currentEntry?.isDirectory = true
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        textBuffer += string
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        let name = localName(elementName)
        let trimmed = textBuffer.trimmingCharacters(in: .whitespacesAndNewlines)

        switch name {
        case "href":
            if currentEntry != nil && currentEntry?.href.isEmpty == true {
                currentEntry?.href = trimmed
            }
        case "getcontentlength":
            if let value = Int64(trimmed) {
                currentEntry?.size = value
            }
        case "getlastmodified":
            if !trimmed.isEmpty {
                currentEntry?.modifiedDate = Self.rfc1123Formatter.date(from: trimmed)
            }
        case "getetag":
            if !trimmed.isEmpty {
                currentEntry?.etag = trimmed.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            }
        case "resourcetype":
            inResourceType = false
        case "response":
            if let finished = currentEntry {
                entries.append(finished)
                currentEntry = nil
            }
        default:
            break
        }
    }
}
