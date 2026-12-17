//
//  StorageProvider.swift
//  Dropies
//
//  Protocole universel d'accès au stockage.
//  Abstrait les différences entre Dropbox, Nextcloud (Nuage) et le stockage local.
//

import Foundation

public enum StorageError: LocalizedError, Sendable {
    case notConnected
    case notConfigured
    case folderNotFound(path: String)
    case fileNotFound(path: String)
    case unauthorized
    case serverError(statusCode: Int, message: String)
    case networkError(Error)
    case decodingFailed(Error)
    case unknown(String)

    public var errorDescription: String? {
        switch self {
        case .notConnected:
            return "Le service de stockage n'est pas connecté."
        case .notConfigured:
            return "Aucun dossier source n'est configuré."
        case .folderNotFound(let path):
            return "Dossier introuvable : \(path)"
        case .fileNotFound(let path):
            return "Fichier introuvable : \(path)"
        case .unauthorized:
            return "Session expirée ou droits d'accès insuffisants."
        case .serverError(let code, let msg):
            return "Erreur serveur (\(code)) : \(msg)"
        case .networkError(let err):
            return "Erreur réseau : \(err.localizedDescription)"
        case .decodingFailed(let err):
            return "Erreur lors du décodage des données : \(err.localizedDescription)"
        case .unknown(let msg):
            return msg
        }
    }
}

public protocol StorageProvider: AnyObject, Sendable {
    var providerType: AppSettings.StorageProviderType { get }
    var isConnected: Bool { get }
    var accountDisplayName: String? { get }
    var accountEmail: String? { get }

    // MARK: - Connexion
    func disconnect() async throws

    // MARK: - Opérations sur les dossiers et fichiers
    func itemExists(at path: String) async throws -> Bool
    func createDirectory(at path: String) async throws
    func listContents(at path: String) async throws -> [CloudItem]
    func moveItem(from sourcePath: String, to destinationPath: String) async throws
    func deleteItem(at path: String) async throws

    // MARK: - Lecture et Écriture de données brutes
    func readData(at path: String) async throws -> Data
    func writeData(_ data: Data, to path: String) async throws

    // MARK: - Téléversement et Téléchargement de fichiers volumineux (PDF)
    func uploadFile(localURL: URL, remotePath: String, progress: ((Double) -> Void)?) async throws -> CloudFileMetadata
    func downloadFile(remotePath: String, to localURL: URL) async throws
    func downloadFile(remotePath: String, to localURL: URL, progress: ((Double) -> Void)?) async throws

    // MARK: - Partage (liens publics élèves)
    func createSharedLink(for remotePath: String) async throws -> String
}

/// Extension du protocole `StorageProvider` pour les fournisseurs Cloud basés sur un dossier racine sélectionnable
/// (Dropbox, Google Drive, OneDrive, etc.).
public protocol CloudAccountConfigurableProvider: StorageProvider {
    var accountScopeIdentifier: String { get }
    var rootFolderPath: String { get }
    func setRootFolderPath(_ path: String)
    func testConnection() async throws -> (name: String, email: String)
    func folderExists(at absolutePath: String) async throws -> Bool
    func listAccountFolders(at absolutePath: String) async throws -> [CloudItem]
    func createAccountFolder(at absolutePath: String) async throws
}

public extension StorageProvider {
    func downloadFile(remotePath: String, to localURL: URL, progress: ((Double) -> Void)?) async throws {
        try await downloadFile(remotePath: remotePath, to: localURL)
        progress?(1.0)
    }
}

public extension CloudAccountConfigurableProvider {
    var accountScopeIdentifier: String { providerType.rawValue }
}

// MARK: - Helpers partagés de progression réseau (Upload / Download)

final class CloudUploadProgressDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let onProgress: ((Double) -> Void)?
    private var lastReported: Double = -1

    init(onProgress: ((Double) -> Void)?) {
        self.onProgress = onProgress
    }

    func reset() {
        lastReported = -1
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didSendBodyData bytesSent: Int64,
        totalBytesSent: Int64,
        totalBytesExpectedToSend: Int64
    ) {
        guard let onProgress, totalBytesExpectedToSend > 0 else { return }
        let ratio = min(1.0, max(0.0, Double(totalBytesSent) / Double(totalBytesExpectedToSend)))
        if ratio - lastReported >= 0.015 || ratio >= 1.0 {
            lastReported = ratio
            onProgress(ratio)
        }
    }
}

enum CloudDownloadHelper {
    /// Télécharge une requête vers un fichier temporaire local tout en remontant la progression réelle (0.0...1.0).
    static func downloadToTempFile(
        request: URLRequest,
        expectedSize: Int64? = nil,
        progress: ((Double) -> Void)?
    ) async throws -> (tempFileURL: URL, response: HTTPURLResponse) {
        let delegate = DownloadProgressDelegate(expectedSize: expectedSize, onProgress: progress)
        let session = URLSession(configuration: .default, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        return try await withCheckedThrowingContinuation { continuation in
            delegate.continuation = continuation
            let task = session.downloadTask(with: request)
            task.resume()
        }
    }

    static func moveTempFile(_ tempURL: URL, to localURL: URL) throws {
        let parent = localURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: localURL.path) {
            try FileManager.default.removeItem(at: localURL)
        }
        try FileManager.default.moveItem(at: tempURL, to: localURL)
    }

    private final class DownloadProgressDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
        private let expectedSize: Int64?
        private let onProgress: ((Double) -> Void)?
        private var lastReported: Double = -1
        private var downloadedTempURL: URL?
        var continuation: CheckedContinuation<(tempFileURL: URL, response: HTTPURLResponse), Error>?

        init(expectedSize: Int64?, onProgress: ((Double) -> Void)?) {
            self.expectedSize = expectedSize
            self.onProgress = onProgress
        }

        func urlSession(
            _ session: URLSession,
            downloadTask: URLSessionDownloadTask,
            didWriteData bytesWritten: Int64,
            totalBytesWritten: Int64,
            totalBytesExpectedToWrite: Int64
        ) {
            guard let onProgress else { return }
            let expected = totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : (expectedSize ?? -1)
            guard expected > 0 else { return }
            let ratio = min(1.0, max(0.0, Double(totalBytesWritten) / Double(expected)))
            if ratio - lastReported >= 0.015 || ratio >= 1.0 {
                lastReported = ratio
                onProgress(ratio)
            }
        }

        func urlSession(
            _ session: URLSession,
            downloadTask: URLSessionDownloadTask,
            didFinishDownloadingTo location: URL
        ) {
            let stableTemp = FileManager.default.temporaryDirectory
                .appendingPathComponent("droopies_dl_\(UUID().uuidString).tmp")
            do {
                try FileManager.default.moveItem(at: location, to: stableTemp)
                downloadedTempURL = stableTemp
            } catch {
                downloadedTempURL = nil
            }
        }

        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            didCompleteWithError error: Error?
        ) {
            guard let cont = continuation else { return }
            continuation = nil

            if let error {
                if let temp = downloadedTempURL { try? FileManager.default.removeItem(at: temp) }
                cont.resume(throwing: error)
                return
            }

            guard let http = task.response as? HTTPURLResponse else {
                if let temp = downloadedTempURL { try? FileManager.default.removeItem(at: temp) }
                cont.resume(throwing: StorageError.unknown("Réponse réseau invalide"))
                return
            }

            guard let temp = downloadedTempURL else {
                cont.resume(throwing: StorageError.unknown("Fichier téléchargé introuvable"))
                return
            }

            cont.resume(returning: (temp, http))
        }
    }
}
