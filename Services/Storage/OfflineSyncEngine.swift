//
//  OfflineSyncEngine.swift
//  Droopies
//
//  Moteur de synchronisation intelligent et résilient (Mode Hors-Ligne + Cloud)
//  Applique les règles déterministes convenues pour les copies d'évaluation :
//  1. Téléchargement Cloud ➔ iPad : Télécharge les nouveaux devoirs ou versions plus récentes.
//  2. Envoi iPad ➔ Cloud : Envoie les devoirs locaux nouveaux ou modifiés plus récemment.
//  Optimisé via :
//  - Curseur delta Dropbox (`list_folder` récursif + `list_folder/continue`) : 1 requête si rien n'a changé
//  - Index local `.sync_state.json` (rev + horodatage) : aucun re-téléchargement de sidecars inchangés
//  - Téléchargements et envois parallélisés (TaskGroup)
//

import Foundation
import Observation
import CryptoKit

/// État de synchronisation granulaire d'un fichier PDF d'évaluation
public enum ScanSyncStatus: Equatable, Sendable {
    case verifying      // Vérification Cloud Dropbox en cours
    case synced         // 🟢 Synchronisé et à jour avec Dropbox
    case offline        // 🟡 Mode hors-ligne / Cache local disponible
    case downloading    // 🟣 Téléchargement d'une nouvelle version Cloud
    case uploading      // 🔵 Envoi d'annotations ou renommage vers Dropbox
}

/// Résultat synthétique d'un cycle de synchronisation
public struct SyncCycleResult: Sendable {
    public var didUpdateConfig: Bool = false
    public var didUpdateMetadata: Bool = false
    public var changedScanNames: Set<String> = []
    public var knownCloudDirs: Set<String>? = nil
    public var hasPendingHeavyPDFs: Bool = false

    public var hasVisibleChanges: Bool {
        didUpdateConfig || didUpdateMetadata || !changedScanNames.isEmpty
    }
}

@Observable
public final class OfflineSyncEngine: @unchecked Sendable {
    public static let shared = OfflineSyncEngine()

    public var isSyncing: Bool = false
    public var lastSyncDate: Date? = nil
    public var lastSyncMessage: String? = nil
    public var pendingUploadCount: Int = 0
    public var fileSyncStatuses: [String: ScanSyncStatus] = [:]
    public var fileTransferProgress: [String: Double] = [:]

    // MARK: - État local de synchronisation (jamais envoyé sur le Cloud)

    private struct SyncedFileRecord: Codable, Sendable {
        var relativePath: String
        var rev: String?
        var contentHash: String?
        var cloudModifiedAt: Date?
        var localModifiedAt: Date?
    }

    private struct LocalSyncState: Codable, Sendable {
        static let currentSchemaVersion = 2
        var schemaVersion: Int = 1
        var rootFolderPath: String
        var dropboxCursor: String?
        var structureVerified: Bool = false
        var knownCloudDirs: Set<String> = []
        var files: [String: SyncedFileRecord] = [:]
        var pendingCloudPDFs: Set<String> = []
        var pendingLocalPDFUploads: Set<String> = []
    }

    private let stateLock = NSLock()
    private var cachedState: LocalSyncState? = nil

    private init() {}

    // MARK: - Persistance de `.sync_state.json`

    private func syncStateURL(for storageManager: StorageManager) -> URL {
        storageManager.localCacheURL.appendingPathComponent(".sync_state.json")
    }

    private func scopedRootKey(for rootPath: String, storageManager: StorageManager) -> String {
        let cleanRoot = rootPath.trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased()
        let scopeID: String
        if let configurable = storageManager.activeProvider as? any CloudAccountConfigurableProvider {
            scopeID = configurable.accountScopeIdentifier
        } else {
            scopeID = storageManager.activeProvider.providerType.rawValue
        }
        return "\(scopeID)::\(cleanRoot)"
    }

    private func loadSyncState(for rootPath: String, storageManager: StorageManager) -> LocalSyncState {
        stateLock.lock()
        defer { stateLock.unlock() }

        let normalizedRoot = scopedRootKey(for: rootPath, storageManager: storageManager)
        if let cached = cachedState, cached.rootFolderPath == normalizedRoot {
            return cached
        }

        let url = syncStateURL(for: storageManager)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let data = try? Data(contentsOf: url),
           let decoded = try? decoder.decode(LocalSyncState.self, from: data),
           decoded.rootFolderPath == normalizedRoot,
           decoded.schemaVersion == LocalSyncState.currentSchemaVersion {
            cachedState = decoded
            return decoded
        }

        let fresh = LocalSyncState(
            schemaVersion: LocalSyncState.currentSchemaVersion,
            rootFolderPath: normalizedRoot
        )
        cachedState = fresh
        return fresh
    }

    /// Calcule le `content_hash` officiel Dropbox d'un fichier local (blocs SHA-256 de 4 Mo).
    private func dropboxContentHash(for fileURL: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: fileURL) else { return nil }
        defer { try? handle.close() }

        let chunkSize = 4 * 1024 * 1024
        var concatenatedHashes = Data()

        while true {
            let chunk: Data
            do {
                guard let readData = try handle.read(upToCount: chunkSize), !readData.isEmpty else {
                    break
                }
                chunk = readData
            } catch {
                return nil
            }
            let blockDigest = SHA256.hash(data: chunk)
            concatenatedHashes.append(contentsOf: blockDigest)
        }

        let finalDigest = SHA256.hash(data: concatenatedHashes)
        return finalDigest.map { String(format: "%02x", $0) }.joined()
    }

    private func saveSyncState(_ state: LocalSyncState, storageManager: StorageManager) {
        stateLock.lock()
        cachedState = state
        stateLock.unlock()

        let url = syncStateURL(for: storageManager)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        if let data = try? encoder.encode(state) {
            try? data.write(to: url, options: .atomic)
        }
    }

    public func isStructureVerified(for rootPath: String, storageManager: StorageManager) -> Bool {
        let state = loadSyncState(for: rootPath, storageManager: storageManager)
        return state.structureVerified
    }

    public func markStructureVerified(for rootPath: String, storageManager: StorageManager) {
        var state = loadSyncState(for: rootPath, storageManager: storageManager)
        if !state.structureVerified {
            state.structureVerified = true
            saveSyncState(state, storageManager: storageManager)
        }
    }

    public func cachedKnownCloudDirs(for rootPath: String, storageManager: StorageManager) -> Set<String>? {
        let state = loadSyncState(for: rootPath, storageManager: storageManager)
        return state.knownCloudDirs.isEmpty ? nil : state.knownCloudDirs
    }

    public func resetSyncState(storageManager: StorageManager) {
        stateLock.lock()
        cachedState = nil
        stateLock.unlock()
        let url = syncStateURL(for: storageManager)
        try? FileManager.default.removeItem(at: url)
    }

    private func localModificationDate(for relativePath: String, storageManager: StorageManager) -> Date? {
        let fileURL = storageManager.localURL(for: relativePath)
        let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path)
        return attrs?[.modificationDate] as? Date
    }

    // MARK: - Point d'entrée principal de synchronisation

    /// Exécute un cycle complet de synchronisation bidirectionnelle des copies et de la configuration.
    /// Lorsque `deferHeavyPDFDownloads == true`, les métadonnées/JSON/sidecars sont synchronisés tout de suite
    /// tandis que les gros PDF à télécharger/envoyer sont signalés dans `hasPendingHeavyPDFs` pour être traités en arrière-plan.
    @discardableResult
    public func performSync(
        storageManager: StorageManager,
        isOnline: Bool,
        protectedScanNames: Set<String> = [],
        deferHeavyPDFDownloads: Bool = false,
        onProgress: (@Sendable (Double, String) -> Void)? = nil
    ) async -> SyncCycleResult {
        guard isOnline else {
            print("[OfflineSyncEngine] Appareil hors-ligne, synchronisation Cloud ignorée.")
            return SyncCycleResult()
        }

        guard !isSyncing else {
            print("[OfflineSyncEngine] Synchronisation déjà en cours...")
            return SyncCycleResult()
        }

        await MainActor.run {
            self.isSyncing = true
            self.lastSyncMessage = "Synchronisation des devoirs..."
        }
        defer {
            Task { @MainActor in
                self.isSyncing = false
            }
        }

        var result = SyncCycleResult()

        do {
            // S'assurer de la présence des dossiers locaux (0 ms)
            try await storageManager.localCacheProvider.createDirectory(at: "Evaluations/A corriger")
            try await storageManager.localCacheProvider.createDirectory(at: "Configuration")
            try await storageManager.localCacheProvider.createDirectory(at: "Configuration/Annotations")

            if let dropbox = storageManager.activeProvider as? DropboxStorageProvider {
                result = try await syncWithDropboxDelta(
                    dropbox: dropbox,
                    storageManager: storageManager,
                    protectedScanNames: protectedScanNames,
                    deferHeavyPDFDownloads: deferHeavyPDFDownloads,
                    onProgress: onProgress
                )
            } else {
                onProgress?(0.08, "Vérification de l'espace Cloud...")
                try await storageManager.ensureSourceFolderStructure()

                onProgress?(0.18, "Vérification des élèves et réglages...")
                async let configChanged = syncConfigurationFiles(storageManager: storageManager)
                async let metaChanged = syncEvaluationsMetadataFile(storageManager: storageManager)
                let (resolvedConfig, resolvedMeta) = await (configChanged, metaChanged)
                result.didUpdateConfig = resolvedConfig
                result.didUpdateMetadata = resolvedMeta

                onProgress?(0.35, "Vérification des évaluations...")
                if deferHeavyPDFDownloads {
                    result.hasPendingHeavyPDFs = await hasPendingEvaluationCopies(storageManager: storageManager)
                } else {
                    let pdfChanged = await syncEvaluationCopies(
                        storageManager: storageManager,
                        onProgress: onProgress
                    )
                    result.changedScanNames.formUnion(pdfChanged)
                }

                onProgress?(0.90, "Synchronisation des annotations...")
                let sidecarChanged = await syncAnnotationSidecars(
                    storageManager: storageManager,
                    protectedScanNames: protectedScanNames
                )
                result.changedScanNames.formUnion(sidecarChanged)
                onProgress?(1.0, "Synchronisation terminée")
            }

            await MainActor.run {
                self.lastSyncDate = Date()
                self.lastSyncMessage = "Synchronisé avec le Cloud"
            }
        } catch {
            print("[OfflineSyncEngine] Erreur cycle de synchronisation : \(error)")
            await MainActor.run {
                self.lastSyncMessage = "Erreur synchro : \(error.localizedDescription)"
                if !deferHeavyPDFDownloads {
                    for (name, status) in self.fileSyncStatuses where status == .downloading || status == .uploading {
                        self.fileSyncStatuses[name] = .synced
                        self.fileTransferProgress.removeValue(forKey: name)
                    }
                }
            }
        }

        return result
    }

    // MARK: - Chemin Rapide Dropbox (Delta Cursor + Snapshot Récursif)

    private func syncWithDropboxDelta(
        dropbox: DropboxStorageProvider,
        storageManager: StorageManager,
        protectedScanNames: Set<String>,
        deferHeavyPDFDownloads: Bool,
        onProgress: (@Sendable (Double, String) -> Void)? = nil
    ) async throws -> SyncCycleResult {
        var result = SyncCycleResult()
        let rootPath = dropbox.rootFolderPath
        var state = loadSyncState(for: rootPath, storageManager: storageManager)

        onProgress?(0.15, "Vérification delta Dropbox...")

        var isFullSnapshot = false
        var deltaEntries: [DropboxStorageProvider.DropboxDeltaEntry] = []
        var newCursor: String

        if let existingCursor = state.dropboxCursor, !existingCursor.isEmpty {
            do {
                let delta = try await dropbox.fetchDelta(cursor: existingCursor)
                deltaEntries = delta.entries
                newCursor = delta.cursor
            } catch DropboxStorageProvider.DropboxDeltaError.cursorReset {
                print("[OfflineSyncEngine] Curseur Dropbox expiré, rafraîchissement complet...")
                let snapshot = try await dropbox.fetchRecursiveSnapshot()
                deltaEntries = snapshot.entries
                newCursor = snapshot.cursor
                isFullSnapshot = true
            }
        } else {
            let snapshot = try await dropbox.fetchRecursiveSnapshot()
            deltaEntries = snapshot.entries
            newCursor = snapshot.cursor
            isFullSnapshot = true
        }

        // Mettre à jour les dossiers connus et vérifier la structure uniquement si nécessaire
        if isFullSnapshot {
            var dirs = Set<String>()
            for entry in deltaEntries where entry.kind == .folder {
                dirs.insert(entry.relativePath.lowercased())
            }
            state.knownCloudDirs = dirs
            result.knownCloudDirs = dirs
            try await storageManager.ensureSourceFolderStructure(knownCloudDirs: dirs)
            state.structureVerified = true
        } else {
            for entry in deltaEntries {
                let lower = entry.relativePath.lowercased()
                if entry.kind == .folder {
                    state.knownCloudDirs.insert(lower)
                } else if entry.kind == .deleted {
                    state.knownCloudDirs.remove(lower)
                }
            }
            if !state.structureVerified {
                try await storageManager.ensureSourceFolderStructure()
                state.structureVerified = true
            }
            result.knownCloudDirs = state.knownCloudDirs.isEmpty ? nil : state.knownCloudDirs
        }

        // Regrouper les entrées delta par chemin relatif minuscule (la dernière entrée gagne)
        var cloudChangesByLower: [String: DropboxStorageProvider.DropboxDeltaEntry] = [:]
        for entry in deltaEntries where entry.kind != .folder {
            cloudChangesByLower[entry.relativePath.lowercased()] = entry
        }

        // 1. Fichiers de configuration (`eleves.json`, `settings.json`, `Icone Portail.png`)
        let configPaths = [
            "Configuration/eleves.json",
            "Configuration/settings.json",
            "Configuration/Icone Portail.png"
        ]
        var configPathsToDownload: [(String, DropboxStorageProvider.DropboxDeltaEntry)] = []
        var configPathsToUpload: [String] = []
        for path in configPaths {
            let lower = path.lowercased()
            let localMod = localModificationDate(for: path, storageManager: storageManager)
            let prevRecord = state.files[lower]
            let isLocalDirty = localMod.map { $0 > (prevRecord?.localModifiedAt ?? .distantPast).addingTimeInterval(1) } ?? false

            if let entry = cloudChangesByLower[lower], entry.kind == .file {
                let localExists = (localMod != nil)
                if !localExists {
                    configPathsToDownload.append((path, entry))
                } else if isLocalDirty,
                          let lDate = localMod,
                          let cDate = entry.modifiedAt,
                          lDate > cDate.addingTimeInterval(2) {
                    configPathsToUpload.append(path)
                } else if entry.rev != prevRecord?.rev {
                    configPathsToDownload.append((path, entry))
                }
            } else if isLocalDirty || (isFullSnapshot && localMod != nil) {
                configPathsToUpload.append(path)
            }
        }

        if !configPathsToUpload.isEmpty {
            for path in configPathsToUpload {
                if let localData = try? await storageManager.localCacheProvider.readData(at: path) {
                    try? await dropbox.writeData(localData, to: path)
                    state.files[path.lowercased()] = SyncedFileRecord(
                        relativePath: path,
                        rev: state.files[path.lowercased()]?.rev,
                        cloudModifiedAt: Date(),
                        localModifiedAt: localModificationDate(for: path, storageManager: storageManager)
                    )
                }
            }
        }

        if !configPathsToDownload.isEmpty {
            await withTaskGroup(of: (String, DropboxStorageProvider.DropboxDeltaEntry, Data?).self) { group in
                for (path, entry) in configPathsToDownload {
                    group.addTask {
                        let data = try? await dropbox.readData(at: path)
                        return (path, entry, data)
                    }
                }
                for await (path, entry, data) in group {
                    if let data {
                        try? await storageManager.localCacheProvider.writeData(data, to: path)
                        state.files[path.lowercased()] = SyncedFileRecord(
                            relativePath: path,
                            rev: entry.rev,
                            cloudModifiedAt: entry.modifiedAt,
                            localModifiedAt: localModificationDate(for: path, storageManager: storageManager)
                        )
                        result.didUpdateConfig = true
                    }
                }
            }
        }

        // 2. Métadonnées `Configuration/evaluations.json`
        let evalMetaLower = "configuration/evaluations.json"
        let evalMetaEntry = cloudChangesByLower[evalMetaLower]
        let prevEvalRecord = state.files[evalMetaLower]
        let evalLocalMod = localModificationDate(for: "Configuration/evaluations.json", storageManager: storageManager)
        let evalLocalDirty = evalLocalMod.map { $0 > (prevEvalRecord?.localModifiedAt ?? .distantPast).addingTimeInterval(1) } ?? false
        let evalCloudChanged = (evalMetaEntry?.kind == .file) && (evalMetaEntry?.rev != prevEvalRecord?.rev)

        if evalCloudChanged || evalLocalDirty || (isFullSnapshot && evalMetaEntry == nil && evalLocalMod != nil) {
            let metaChanged = await syncEvaluationsMetadataFile(storageManager: storageManager)
            if metaChanged {
                result.didUpdateMetadata = true
            }
            state.files[evalMetaLower] = SyncedFileRecord(
                relativePath: "Configuration/evaluations.json",
                rev: evalMetaEntry?.rev ?? prevEvalRecord?.rev,
                cloudModifiedAt: evalMetaEntry?.modifiedAt ?? Date(),
                localModifiedAt: localModificationDate(for: "Configuration/evaluations.json", storageManager: storageManager)
            )
        }

        // 3. Copies d'évaluation (`Evaluations/A corriger/*.pdf`)
        let pdfFolder = "Evaluations/A corriger"
        let pdfPrefix = "evaluations/a corriger/"
        let localPDFItems = (try? await storageManager.localCacheProvider.listContents(at: pdfFolder)) ?? []
        let localPDFByLower = Dictionary(
            uniqueKeysWithValues: localPDFItems
                .filter { !$0.isDirectory && $0.name.lowercased().hasSuffix(".pdf") }
                .map { ("\(pdfPrefix)\($0.name.lowercased())", $0) }
        )

        var pdfsToDownload: [(String, DropboxStorageProvider.DropboxDeltaEntry?)] = []
        for (lower, entry) in cloudChangesByLower where lower.hasPrefix(pdfPrefix) && lower.hasSuffix(".pdf") {
            let relPath = "\(pdfFolder)/\(entry.name)"
            if entry.kind == .deleted {
                state.pendingCloudPDFs.remove(relPath)
                state.pendingLocalPDFUploads.remove(relPath)
                if let prev = state.files[lower],
                   let localItem = localPDFByLower[lower] {
                    let localDate = localItem.modifiedDate ?? .distantPast
                    let prevLocalDate = prev.localModifiedAt ?? .distantPast
                    // Supprimer en local uniquement si le fichier n'a pas été modifié hors-ligne après la dernière synchro
                    if localDate <= prevLocalDate.addingTimeInterval(2) {
                        try? await storageManager.localCacheProvider.deleteItem(at: relPath)
                        state.files.removeValue(forKey: lower)
                        result.changedScanNames.insert(entry.name)
                    }
                } else {
                    state.files.removeValue(forKey: lower)
                }
                continue
            }

            let localItem = localPDFByLower[lower]
            let prev = state.files[lower]
            if localItem == nil {
                pdfsToDownload.append((relPath, entry))
            } else {
                // Vérifier d'abord par contentHash : si identique octet pour octet à Dropbox, aucun transfert nécessaire !
                let localURL = storageManager.localURL(for: relPath)
                let localHash = (entry.contentHash != nil) ? dropboxContentHash(for: localURL) : nil
                if let cHash = entry.contentHash, let lHash = localHash, cHash == lHash {
                    state.pendingCloudPDFs.remove(relPath)
                    state.pendingLocalPDFUploads.remove(relPath)
                    state.files[lower] = SyncedFileRecord(
                        relativePath: relPath,
                        rev: entry.rev,
                        contentHash: entry.contentHash,
                        cloudModifiedAt: entry.modifiedAt,
                        localModifiedAt: localItem?.modifiedDate
                    )
                } else if entry.rev != prev?.rev,
                          let cloudDate = entry.modifiedAt,
                          let localDate = localItem?.modifiedDate,
                          cloudDate > localDate.addingTimeInterval(2) {
                    pdfsToDownload.append((relPath, entry))
                } else if isFullSnapshot, prev == nil {
                    state.files[lower] = SyncedFileRecord(
                        relativePath: relPath,
                        rev: entry.rev,
                        contentHash: entry.contentHash,
                        cloudModifiedAt: entry.modifiedAt,
                        localModifiedAt: localItem?.modifiedDate
                    )
                }
            }
        }

        // Réintégrer d'éventuels PDF différés lors de la passe légère du Splash
        let queuedDownloadPaths = Set(pdfsToDownload.map { $0.0 })
        for pendingRelPath in state.pendingCloudPDFs where !queuedDownloadPaths.contains(pendingRelPath) {
            pdfsToDownload.append((pendingRelPath, nil))
        }

        // Vérifier les PDF locaux nouveaux ou modifiés localement (scan hors-ligne / annotations PDF externes)
        var pdfsToUpload: [(String, String)] = []
        for localFile in localPDFByLower.values {
            let relPath = "\(pdfFolder)/\(localFile.name)"
            let lower = relPath.lowercased()
            let cloudEntry = cloudChangesByLower[lower]

            if isFullSnapshot {
                if cloudEntry == nil {
                    pdfsToUpload.append((relPath, localFile.name))
                } else if let cEntry = cloudEntry,
                          let localDate = localFile.modifiedDate,
                          let cloudDate = cEntry.modifiedAt,
                          localDate > cloudDate.addingTimeInterval(2) {
                    // Ne jamais ré-uploader un fichier dont le contentHash correspond déjà exactement à Dropbox
                    let localURL = storageManager.localURL(for: relPath)
                    let localHash = (cEntry.contentHash != nil) ? dropboxContentHash(for: localURL) : nil
                    if let cHash = cEntry.contentHash, let lHash = localHash, cHash == lHash {
                        state.files[lower] = SyncedFileRecord(
                            relativePath: relPath,
                            rev: cEntry.rev,
                            contentHash: cEntry.contentHash,
                            cloudModifiedAt: cEntry.modifiedAt,
                            localModifiedAt: localDate
                        )
                    } else {
                        pdfsToUpload.append((relPath, localFile.name))
                    }
                }
            } else {
                let prev = state.files[lower]
                if prev == nil && cloudEntry == nil {
                    pdfsToUpload.append((relPath, localFile.name))
                } else if let localDate = localFile.modifiedDate,
                          let prevLocal = prev?.localModifiedAt,
                          localDate > prevLocal.addingTimeInterval(2) {
                    let localURL = storageManager.localURL(for: relPath)
                    let localHash = (prev?.contentHash != nil) ? dropboxContentHash(for: localURL) : nil
                    if let pHash = prev?.contentHash, let lHash = localHash, pHash == lHash {
                        var updated = prev!
                        updated.localModifiedAt = localDate
                        state.files[lower] = updated
                    } else {
                        pdfsToUpload.append((relPath, localFile.name))
                    }
                }
            }
        }
        let queuedUploadPaths = Set(pdfsToUpload.map { $0.0 })
        for pendingUpload in state.pendingLocalPDFUploads where !queuedUploadPaths.contains(pendingUpload) {
            let name = URL(fileURLWithPath: pendingUpload).lastPathComponent
            if localPDFByLower["\(pdfPrefix)\(name.lowercased())"] != nil {
                pdfsToUpload.append((pendingUpload, name))
            } else {
                state.pendingLocalPDFUploads.remove(pendingUpload)
            }
        }

        if deferHeavyPDFDownloads && (!pdfsToDownload.isEmpty || !pdfsToUpload.isEmpty) {
            for (relPath, _) in pdfsToDownload {
                state.pendingCloudPDFs.insert(relPath)
                let fileName = URL(fileURLWithPath: relPath).lastPathComponent
                await MainActor.run {
                    self.fileSyncStatuses[fileName] = .downloading
                }
            }
            for (relPath, fileName) in pdfsToUpload {
                state.pendingLocalPDFUploads.insert(relPath)
                await MainActor.run {
                    self.fileSyncStatuses[fileName] = .uploading
                }
            }
            result.hasPendingHeavyPDFs = true
        } else {
            if !pdfsToDownload.isEmpty {
                await withTaskGroup(of: (String, DropboxStorageProvider.DropboxDeltaEntry?, Bool).self) { group in
                    for (relPath, entry) in pdfsToDownload {
                        let fileName = entry?.name ?? URL(fileURLWithPath: relPath).lastPathComponent
                        await MainActor.run {
                            self.fileSyncStatuses[fileName] = .downloading
                            self.fileTransferProgress[fileName] = 0.0
                        }
                        group.addTask {
                            print("[OfflineSyncEngine] ⬇️ Téléchargement du devoir en cache : \(fileName)")
                            let localURL = storageManager.localURL(for: relPath)
                            do {
                                try await dropbox.downloadFile(remotePath: relPath, to: localURL) { ratio in
                                    Task { @MainActor in
                                        self.fileTransferProgress[fileName] = ratio
                                    }
                                }
                                return (relPath, entry, true)
                            } catch {
                                return (relPath, entry, false)
                            }
                        }
                    }
                    var completed = 0
                    let total = pdfsToDownload.count
                    for await (relPath, entry, success) in group {
                        completed += 1
                        let fileName = entry?.name ?? URL(fileURLWithPath: relPath).lastPathComponent
                        onProgress?(
                            0.35 + 0.50 * (Double(completed) / Double(max(1, total))),
                            "Téléchargement de \(fileName) (\(completed)/\(total))..."
                        )
                        await MainActor.run {
                            self.fileSyncStatuses[fileName] = .synced
                            self.fileTransferProgress.removeValue(forKey: fileName)
                        }
                        if success {
                            state.pendingCloudPDFs.remove(relPath)
                            state.files[relPath.lowercased()] = SyncedFileRecord(
                                relativePath: relPath,
                                rev: entry?.rev,
                                contentHash: entry?.contentHash ?? dropboxContentHash(for: storageManager.localURL(for: relPath)),
                                cloudModifiedAt: entry?.modifiedAt,
                                localModifiedAt: localModificationDate(for: relPath, storageManager: storageManager)
                            )
                            result.changedScanNames.insert(fileName)
                        }
                    }
                }
            }

            if !pdfsToUpload.isEmpty {
                await withTaskGroup(of: (String, String, Bool).self) { group in
                    for (relPath, fileName) in pdfsToUpload {
                        await MainActor.run {
                            self.fileSyncStatuses[fileName] = .uploading
                            self.fileTransferProgress[fileName] = 0.0
                        }
                        group.addTask {
                            print("[OfflineSyncEngine] ⬆️ Upload du devoir vers Dropbox : \(fileName)")
                            let localURL = storageManager.localURL(for: relPath)
                            guard FileManager.default.fileExists(atPath: localURL.path) else {
                                return (relPath, fileName, false)
                            }
                            do {
                                _ = try await dropbox.uploadFile(localURL: localURL, remotePath: relPath) { ratio in
                                    Task { @MainActor in
                                        self.fileTransferProgress[fileName] = ratio
                                    }
                                }
                                return (relPath, fileName, true)
                            } catch {
                                return (relPath, fileName, false)
                            }
                        }
                    }
                    for await (relPath, fileName, success) in group {
                        await MainActor.run {
                            self.fileSyncStatuses[fileName] = .synced
                            self.fileTransferProgress.removeValue(forKey: fileName)
                        }
                        if success {
                            state.pendingLocalPDFUploads.remove(relPath)
                            let lower = relPath.lowercased()
                            var record = state.files[lower] ?? SyncedFileRecord(relativePath: relPath)
                            record.contentHash = dropboxContentHash(for: storageManager.localURL(for: relPath))
                            record.localModifiedAt = localModificationDate(for: relPath, storageManager: storageManager)
                            state.files[lower] = record
                        }
                    }
                }
            }
        }

        let refreshedLocalPDFs = (try? await storageManager.localCacheProvider.listContents(at: pdfFolder)) ?? []
        let activeLocalPDFs = refreshedLocalPDFs.filter { !$0.isDirectory && $0.name.lowercased().hasSuffix(".pdf") }

        // 4. Annotations Sidecar (`Configuration/Annotations/*.annotations.json`)
        let sidecarFolder = "Configuration/Annotations"
        let sidecarPrefix = "configuration/annotations/"
        let suffix = ".annotations.json"
        let activeScanNames = Set(activeLocalPDFs.map { $0.name })

        let localSidecars = ((try? await storageManager.localCacheProvider.listContents(at: sidecarFolder)) ?? [])
            .filter { !$0.isDirectory && $0.name.hasSuffix(suffix) }
        let localSidecarsByLower = Dictionary(
            uniqueKeysWithValues: localSidecars.map { ("\(sidecarPrefix)\($0.name.lowercased())", $0) }
        )

        var sidecarPathsToCheck: [(String, DropboxStorageProvider.DropboxDeltaEntry?)] = []

        // Sidecars modifiés ou supprimés côté Cloud
        for (lower, entry) in cloudChangesByLower where lower.hasPrefix(sidecarPrefix) && lower.hasSuffix(suffix) {
            let relPath = "\(sidecarFolder)/\(entry.name)"
            let rawScanName = String(entry.name.dropLast(suffix.count))

            if entry.kind == .deleted {
                if let prev = state.files[lower],
                   let localItem = localSidecarsByLower[lower] {
                    let localDate = localItem.modifiedDate ?? .distantPast
                    let prevLocalDate = prev.localModifiedAt ?? .distantPast
                    if localDate <= prevLocalDate.addingTimeInterval(1) && !protectedScanNames.contains(rawScanName) {
                        try? await storageManager.localCacheProvider.deleteItem(at: relPath)
                        state.files.removeValue(forKey: lower)
                        result.changedScanNames.insert(rawScanName)
                    }
                } else {
                    state.files.removeValue(forKey: lower)
                }
                continue
            }

            let prev = state.files[lower]
            let hasLocal = (localSidecarsByLower[lower] != nil)
            if !hasLocal || entry.rev != prev?.rev {
                sidecarPathsToCheck.append((relPath, entry))
            }
        }

        // Sidecars locaux nouveaux ou modifiés hors-ligne
        let queuedSidecarLowers = Set(sidecarPathsToCheck.map { $0.0.lowercased() })
        for (lower, localItem) in localSidecarsByLower where !queuedSidecarLowers.contains(lower) {
            let relPath = "\(sidecarFolder)/\(localItem.name)"
            let rawScanName = String(localItem.name.dropLast(suffix.count))
            guard activeScanNames.contains(rawScanName) else { continue }

            let prev = state.files[lower]
            let isNewLocal = (prev == nil)
            let isLocallyModified = localItem.modifiedDate.map { $0 > (prev?.localModifiedAt ?? .distantPast).addingTimeInterval(1) } ?? false

            if isNewLocal || isLocallyModified {
                sidecarPathsToCheck.append((relPath, nil))
            }
        }

        if !sidecarPathsToCheck.isEmpty {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601

            await withTaskGroup(of: (String, DropboxStorageProvider.DropboxDeltaEntry?, Data?, Bool).self) { group in
                for (relPath, entry) in sidecarPathsToCheck {
                    group.addTask {
                        let cloudData = (entry != nil) ? (try? await dropbox.readData(at: relPath)) : nil
                        return (relPath, entry, cloudData, false)
                    }
                }

                for await (relPath, entry, cloudData, _) in group {
                    let fileName = URL(fileURLWithPath: relPath).lastPathComponent
                    let rawScanName = String(fileName.dropLast(suffix.count))
                    let lower = relPath.lowercased()
                    let localData = try? await storageManager.localCacheProvider.readData(at: relPath)

                    let cloudSidecar = cloudData.flatMap { try? decoder.decode(ScanAnnotationSidecar.self, from: $0) }
                    let localSidecar = localData.flatMap { try? decoder.decode(ScanAnnotationSidecar.self, from: $0) }

                    switch (cloudSidecar, localSidecar) {
                    case (.some(let cSidecar), .some(let lSidecar)):
                        if cSidecar.lastModified > lSidecar.lastModified.addingTimeInterval(1),
                           !protectedScanNames.contains(rawScanName),
                           let cloudData {
                            try? await storageManager.localCacheProvider.writeData(cloudData, to: relPath)
                            result.changedScanNames.insert(rawScanName)
                        } else if lSidecar.lastModified > cSidecar.lastModified.addingTimeInterval(1),
                                  let localData {
                            try? await dropbox.writeData(localData, to: relPath)
                        }
                    case (.some, .none):
                        if !protectedScanNames.contains(rawScanName), let cloudData {
                            try? await storageManager.localCacheProvider.writeData(cloudData, to: relPath)
                            result.changedScanNames.insert(rawScanName)
                        }
                    case (.none, .some):
                        if activeScanNames.contains(rawScanName), let localData {
                            try? await dropbox.writeData(localData, to: relPath)
                        }
                    case (.none, .none):
                        break
                    }

                    state.files[lower] = SyncedFileRecord(
                        relativePath: relPath,
                        rev: entry?.rev ?? state.files[lower]?.rev,
                        cloudModifiedAt: entry?.modifiedAt ?? state.files[lower]?.cloudModifiedAt,
                        localModifiedAt: localModificationDate(for: relPath, storageManager: storageManager)
                    )
                }
            }
        }

        // Mettre à jour les statuts UI (en préservant les transferts différés encore en attente)
        let pendingCloudPDFs = state.pendingCloudPDFs
        let pendingLocalPDFUploads = state.pendingLocalPDFUploads
        await MainActor.run {
            for file in activeLocalPDFs {
                let relPath = "\(pdfFolder)/\(file.name)"
                if !pendingCloudPDFs.contains(relPath) && !pendingLocalPDFUploads.contains(relPath) {
                    self.fileSyncStatuses[file.name] = .synced
                }
            }
        }

        state.dropboxCursor = newCursor
        saveSyncState(state, storageManager: storageManager)
        return result
    }

    // MARK: - Chemin Générique (Nextcloud, OneDrive, Google Drive)

    private func syncConfigurationFiles(storageManager: StorageManager) async -> Bool {
        let configFiles = [
            "Configuration/eleves.json",
            "Configuration/settings.json",
            "Configuration/Icone Portail.png"
        ]

        return await withTaskGroup(of: Bool.self) { group in
            for path in configFiles {
                group.addTask {
                    if let cloudData = try? await storageManager.activeProvider.readData(at: path) {
                        let existingLocal = try? await storageManager.localCacheProvider.readData(at: path)
                        if existingLocal != cloudData {
                            try? await storageManager.localCacheProvider.writeData(cloudData, to: path)
                            return true
                        }
                    } else if let localData = try? await storageManager.localCacheProvider.readData(at: path) {
                        try? await storageManager.activeProvider.writeData(localData, to: path)
                    }
                    return false
                }
            }

            var changed = false
            for await itemChanged in group where itemChanged {
                changed = true
            }
            return changed
        }
    }

    @discardableResult
    private func syncEvaluationsMetadataFile(storageManager: StorageManager) async -> Bool {
        let path = "Configuration/evaluations.json"
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        let cloudData = try? await storageManager.activeProvider.readData(at: path)
        let localData = try? await storageManager.localCacheProvider.readData(at: path)

        let cloudDict = cloudData.flatMap { try? decoder.decode([String: EvaluationMetadata].self, from: $0) }
        let localDict = localData.flatMap { try? decoder.decode([String: EvaluationMetadata].self, from: $0) }

        switch (cloudDict, localDict) {
        case (.some(let cDict), .some(let lDict)):
            var merged: [String: EvaluationMetadata] = cDict
            for (key, localMeta) in lDict {
                if let cloudMeta = merged[key] {
                    if localMeta.lastModified > cloudMeta.lastModified {
                        merged[key] = localMeta
                    }
                } else {
                    merged[key] = localMeta
                }
            }
            if merged != cDict || merged != lDict {
                try? await storageManager.saveEvaluationsMetadata(merged)
                return merged != lDict
            }
            return false
        case (.some(let cDict), .none):
            try? await storageManager.saveEvaluationsMetadata(cDict)
            return true
        case (.none, .some(let lDict)):
            try? await storageManager.saveEvaluationsMetadata(lDict)
            return false
        case (.none, .none):
            try? await storageManager.saveEvaluationsMetadata([:])
            return false
        }
    }

    private func hasPendingEvaluationCopies(storageManager: StorageManager) async -> Bool {
        let folder = "Evaluations/A corriger"
        let cloudItems = (try? await storageManager.activeProvider.listContents(at: folder)) ?? []
        let cloudFiles = cloudItems.filter { !$0.isDirectory && $0.name.lowercased().hasSuffix(".pdf") }
        let localItems = (try? await storageManager.localCacheProvider.listContents(at: folder)) ?? []
        let localFiles = localItems.filter { !$0.isDirectory && $0.name.lowercased().hasSuffix(".pdf") }
        let localByName = Dictionary(uniqueKeysWithValues: localFiles.map { ($0.name, $0) })
        let cloudByName = Dictionary(uniqueKeysWithValues: cloudFiles.map { ($0.name, $0) })

        for cloudFile in cloudFiles {
            guard let localFile = localByName[cloudFile.name] else { return true }
            if let lDate = localFile.modifiedDate, let cDate = cloudFile.modifiedDate, cDate > lDate.addingTimeInterval(2) {
                return true
            }
        }
        for localFile in localFiles {
            guard let cloudFile = cloudByName[localFile.name] else { return true }
            if let lDate = localFile.modifiedDate, let cDate = cloudFile.modifiedDate, lDate > cDate.addingTimeInterval(2) {
                return true
            }
        }
        return false
    }

    private func syncEvaluationCopies(
        storageManager: StorageManager,
        onProgress: (@Sendable (Double, String) -> Void)? = nil
    ) async -> Set<String> {
        let folder = "Evaluations/A corriger"
        var changedNames = Set<String>()

        async let cloudTask = storageManager.activeProvider.listContents(at: folder)
        async let localTask = storageManager.localCacheProvider.listContents(at: folder)
        let cloudItems = (try? await cloudTask) ?? []
        let localItems = (try? await localTask) ?? []

        let cloudFiles = cloudItems.filter { !$0.isDirectory && $0.name.lowercased().hasSuffix(".pdf") }
        let localFiles = localItems.filter { !$0.isDirectory && $0.name.lowercased().hasSuffix(".pdf") }

        let localByName = Dictionary(uniqueKeysWithValues: localFiles.map { ($0.name, $0) })

        let toDownload: [CloudItem] = cloudFiles.filter { cloudFile in
            let matchingLocal = localByName[cloudFile.name]
            guard let matchingLocal else { return true }
            if let localDate = matchingLocal.modifiedDate, let cloudDate = cloudFile.modifiedDate {
                return cloudDate > localDate.addingTimeInterval(2)
            }
            return false
        }

        if !toDownload.isEmpty {
            let total = toDownload.count
            var completed = 0
            let maxConcurrent = 4

            await withTaskGroup(of: (String, Bool).self) { group in
                var iterator = toDownload.makeIterator()

                func enqueueNext() {
                    guard let cloudFile = iterator.next() else { return }
                    let fileName = cloudFile.name
                    let cloudDate = cloudFile.modifiedDate
                    group.addTask {
                        await MainActor.run {
                            self.fileSyncStatuses[fileName] = .downloading
                            self.fileTransferProgress[fileName] = 0.0
                        }
                        print("[OfflineSyncEngine] ⬇️ Téléchargement du devoir en cache : \(fileName)")
                        let cloudPath = "\(folder)/\(fileName)"
                        let localURL = storageManager.localURL(for: cloudPath)
                        var didDownload = false
                        do {
                            try await storageManager.activeProvider.downloadFile(remotePath: cloudPath, to: localURL) { ratio in
                                Task { @MainActor in
                                    self.fileTransferProgress[fileName] = ratio
                                }
                            }
                            if let cloudDate {
                                try? FileManager.default.setAttributes([.modificationDate: cloudDate], ofItemAtPath: localURL.path)
                            }
                            didDownload = true
                        } catch {
                            didDownload = false
                        }
                        await MainActor.run {
                            self.fileSyncStatuses[fileName] = .synced
                            self.fileTransferProgress.removeValue(forKey: fileName)
                        }
                        return (fileName, didDownload)
                    }
                }

                for _ in 0..<min(maxConcurrent, total) {
                    enqueueNext()
                }

                for await (fileName, didDownload) in group {
                    completed += 1
                    onProgress?(
                        0.35 + 0.50 * (Double(completed) / Double(total)),
                        "Téléchargement de \(fileName) (\(completed)/\(total))..."
                    )
                    if didDownload {
                        changedNames.insert(fileName)
                    }
                    enqueueNext()
                }
            }
        }

        let updatedLocalItems = (try? await storageManager.localCacheProvider.listContents(at: folder)) ?? []
        let updatedLocalFiles = updatedLocalItems.filter { !$0.isDirectory && $0.name.lowercased().hasSuffix(".pdf") }
        let cloudByName = Dictionary(uniqueKeysWithValues: cloudFiles.map { ($0.name, $0) })

        for localFile in updatedLocalFiles {
            let localPath = "\(folder)/\(localFile.name)"
            let matchingCloud = cloudByName[localFile.name]

            var shouldUpload = false
            if matchingCloud == nil {
                shouldUpload = true
            } else if let localDate = localFile.modifiedDate, let cloudDate = matchingCloud?.modifiedDate {
                if localDate > cloudDate.addingTimeInterval(2) {
                    shouldUpload = true
                }
            }

            if shouldUpload {
                print("[OfflineSyncEngine] ⬆️ Upload du devoir corrigé/annoté vers Cloud : \(localFile.name)")
                await MainActor.run {
                    self.fileSyncStatuses[localFile.name] = .uploading
                    self.fileTransferProgress[localFile.name] = 0.0
                }
                let localURL = storageManager.localURL(for: localPath)
                if FileManager.default.fileExists(atPath: localURL.path) {
                    _ = try? await storageManager.activeProvider.uploadFile(localURL: localURL, remotePath: localPath) { ratio in
                        Task { @MainActor in
                            self.fileTransferProgress[localFile.name] = ratio
                        }
                    }
                }
                await MainActor.run {
                    self.fileSyncStatuses[localFile.name] = .synced
                    self.fileTransferProgress.removeValue(forKey: localFile.name)
                }
            }
        }

        await MainActor.run {
            for file in updatedLocalFiles {
                self.fileSyncStatuses[file.name] = .synced
            }
            for file in cloudFiles {
                self.fileSyncStatuses[file.name] = .synced
            }
        }

        return changedNames
    }

    private func syncAnnotationSidecars(
        storageManager: StorageManager,
        protectedScanNames: Set<String>
    ) async -> Set<String> {
        let folder = "Configuration/Annotations"
        let suffix = ".annotations.json"
        var changedScanNames = Set<String>()

        let cloudItems = (try? await storageManager.activeProvider.listContents(at: folder)) ?? []
        let cloudFiles = cloudItems.filter { !$0.isDirectory && $0.name.hasSuffix(suffix) }

        let localItems = (try? await storageManager.localCacheProvider.listContents(at: folder)) ?? []
        let localFiles = localItems.filter { !$0.isDirectory && $0.name.hasSuffix(suffix) }

        let activeScanNames = Set(
            ((try? await storageManager.localCacheProvider.listContents(at: "Evaluations/A corriger")) ?? [])
                .filter { !$0.isDirectory && $0.name.lowercased().hasSuffix(".pdf") }
                .map { $0.name }
        )

        let cloudByName = Dictionary(uniqueKeysWithValues: cloudFiles.map { ($0.name, $0) })
        let localByName = Dictionary(uniqueKeysWithValues: localFiles.map { ($0.name, $0) })
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        let allNames = Set(cloudByName.keys).union(localByName.keys)
        for fileName in allNames {
            let relativePath = "\(folder)/\(fileName)"
            let rawScanName = String(fileName.dropLast(suffix.count))

            let cloudItem = cloudByName[fileName]
            let localItem = localByName[fileName]

            // Éviter le téléchargement si les deux versions existent et ont des dates identiques (à 2s près)
            if let cMod = cloudItem?.modifiedDate,
               let lMod = localItem?.modifiedDate,
               abs(cMod.timeIntervalSince(lMod)) <= 2 {
                continue
            }

            let cloudData = cloudItem != nil ? (try? await storageManager.activeProvider.readData(at: relativePath)) : nil
            let localData = localItem != nil ? (try? await storageManager.localCacheProvider.readData(at: relativePath)) : nil

            let cloudSidecar = cloudData.flatMap { try? decoder.decode(ScanAnnotationSidecar.self, from: $0) }
            let localSidecar = localData.flatMap { try? decoder.decode(ScanAnnotationSidecar.self, from: $0) }

            switch (cloudSidecar, localSidecar) {
            case (.some(let cSidecar), .some(let lSidecar)):
                if cSidecar.lastModified > lSidecar.lastModified.addingTimeInterval(1),
                   !protectedScanNames.contains(rawScanName),
                   let cloudData {
                    try? await storageManager.localCacheProvider.writeData(cloudData, to: relativePath)
                    if let cloudDate = cloudItem?.modifiedDate {
                        let localURL = storageManager.localURL(for: relativePath)
                        try? FileManager.default.setAttributes([.modificationDate: cloudDate], ofItemAtPath: localURL.path)
                    }
                    changedScanNames.insert(rawScanName)
                } else if lSidecar.lastModified > cSidecar.lastModified.addingTimeInterval(1), let localData {
                    try? await storageManager.activeProvider.writeData(localData, to: relativePath)
                }
            case (.some, .none):
                if !protectedScanNames.contains(rawScanName), let cloudData {
                    try? await storageManager.localCacheProvider.writeData(cloudData, to: relativePath)
                    if let cloudDate = cloudItem?.modifiedDate {
                        let localURL = storageManager.localURL(for: relativePath)
                        try? FileManager.default.setAttributes([.modificationDate: cloudDate], ofItemAtPath: localURL.path)
                    }
                    changedScanNames.insert(rawScanName)
                }
            case (.none, .some):
                if activeScanNames.contains(rawScanName), let localData {
                    try? await storageManager.activeProvider.writeData(localData, to: relativePath)
                }
            case (.none, .none):
                break
            }
        }

        return changedScanNames
    }
}
