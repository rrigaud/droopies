//
//  StorageManager.swift
//  Dropies
//
//  Gestionnaire centralisé de persistance des données.
//  Orchestre les opérations de haut niveau sur `eleves.json`, `settings.json`
//  et l'arborescence des dossiers élèves.
//

import Foundation
import Observation

@Observable
public final class StorageManager: @unchecked Sendable {
    public var activeProvider: StorageProvider
    public var isLoading: Bool = false
    public var lastErrorMessage: String?

    // MARK: - Cache Local Déterministe pour Mode Hors-Ligne
    public let localCacheURL: URL
    public let localCacheProvider: LocalStorageProvider

    /// Cache local effectif : redirige vers le dossier local actif (ex. mode Démo) afin de ne jamais
    /// mélanger les données de démonstration avec le cache Cloud réel.
    public var effectiveCacheProvider: LocalStorageProvider {
        if let local = activeProvider as? LocalStorageProvider, local.rootURL != nil {
            return local
        }
        return localCacheProvider
    }

    public static func makeSavedCloudProvider() -> StorageProvider {
        CloudAccountStore.resolveSavedActiveProvider()
    }

    public init(activeProvider: StorageProvider? = nil) {
        self.activeProvider = activeProvider ?? Self.makeSavedCloudProvider()

        // Emplacement dédié du cache local déterministe (Application Support ou Documents)
        let fileManager = FileManager.default
        let appSupport = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory())
        let cacheDir = appSupport.appendingPathComponent("DroopiesCache", isDirectory: true)
        if !fileManager.fileExists(atPath: cacheDir.path) {
            try? fileManager.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        }
        self.localCacheURL = cacheDir
        self.localCacheProvider = LocalStorageProvider(rootURL: cacheDir)
    }

    public func setProvider(_ provider: StorageProvider) {
        self.activeProvider = provider
    }

    // MARK: - Résolution de l'URL du dossier racine (Source)
    public var rootURL: URL {
        get {
            if let local = activeProvider as? LocalStorageProvider, let url = local.rootURL {
                return url
            }
            // Emplacement par défaut : Documents/Source
            let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first ?? URL(fileURLWithPath: NSHomeDirectory())
            return docs.appendingPathComponent("Source")
        }
        set {
            if let local = activeProvider as? LocalStorageProvider {
                local.setRootURL(newValue)
            } else {
                let local = LocalStorageProvider(rootURL: newValue)
                self.activeProvider = local
            }
        }
    }

    /// Résout l'URL locale absolue pour un chemin relatif.
    /// Si le fournisseur actif est Local, utilise rootURL ; sinon (Dropbox/Cloud/Hors-ligne),
    /// résout directement dans le cache local (localCacheURL).
    public func localURL(for relativePath: String) -> URL {
        let clean = relativePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if let local = activeProvider as? LocalStorageProvider, let root = local.rootURL {
            return clean.isEmpty ? root : root.appendingPathComponent(clean)
        }
        return clean.isEmpty ? localCacheURL : localCacheURL.appendingPathComponent(clean)
    }

    // MARK: - Gestion de `Configuration/eleves.json`

    /// Lecture synchrone et instantanée des élèves depuis le cache local (0 ms).
    public func loadLocalStudentsSync() -> [Student]? {
        let fileURL = localURL(for: "Configuration/eleves.json")
        guard let data = try? Data(contentsOf: fileURL) else { return nil }
        return try? JSONDecoder().decode([Student].self, from: data)
    }

    /// Charge et décode la liste officielle des élèves depuis `Configuration/eleves.json`
    /// (Miroir transparent : lit depuis le Cloud et met en cache local, ou lit directement depuis le cache local si hors-ligne).
    public func loadStudents() async throws -> [Student] {
        isLoading = true
        defer { isLoading = false }

        // S'assurer que le dossier Configuration existe dans le cache local
        try? await effectiveCacheProvider.createDirectory(at: "Configuration")

        // 1. Si en ligne avec un compte Cloud distant et connecté, interroger Dropbox
        if NetworkMonitor.shared.isOnline, !(activeProvider is LocalStorageProvider), activeProvider.isConnected {
            if let data = try? await activeProvider.readData(at: "Configuration/eleves.json") {
                try? await effectiveCacheProvider.writeData(data, to: "Configuration/eleves.json")

                let decoder = JSONDecoder()
                if let students = try? decoder.decode([Student].self, from: data) {
                    return students
                }
            }

            // Migration automatique depuis l'ancienne racine si Configuration/eleves.json est absent
            if let legacyData = try? await activeProvider.readData(at: "eleves.json") {
                let decoder = JSONDecoder()
                if let students = try? decoder.decode([Student].self, from: legacyData) {
                    try? await activeProvider.createDirectory(at: "Configuration")
                    try? await activeProvider.writeData(legacyData, to: "Configuration/eleves.json")
                    try? await effectiveCacheProvider.writeData(legacyData, to: "Configuration/eleves.json")
                    try? await activeProvider.deleteItem(at: "eleves.json")
                    return students
                }
            }
        }

        // 2. Si hors-ligne (ou échec Cloud), lire depuis le cache local déterministe
        if let localData = try? await effectiveCacheProvider.readData(at: "Configuration/eleves.json") {
            let decoder = JSONDecoder()
            if let students = try? decoder.decode([Student].self, from: localData) {
                print("[StorageManager] Base élèves chargée depuis le cache local (\(students.count) élèves).")
                return students
            }
        }

        // 3. Fallback en mode développement LocalStorageProvider
        if let local = activeProvider as? LocalStorageProvider {
            if let data = try? await local.readData(at: "Configuration/eleves.json") {
                if let students = try? JSONDecoder().decode([Student].self, from: data) {
                    return students
                }
            }
        }

        return []
    }

    /// Enregistre la liste des élèves dans `Configuration/eleves.json` avec indentation propre (2 espaces)
    /// Persiste toujours dans le cache local, et pousse vers le Cloud si en ligne.
    public func saveStudents(_ students: [Student]) async throws {
        isLoading = true
        defer { isLoading = false }

        try? await effectiveCacheProvider.createDirectory(at: "Configuration")

        // Réattribution d'ID croissants propres et déduplication stricte des identifiants
        var seenIds = Set<Int>()
        var nextAvailableId = 1
        var cleaned: [Student] = []
        for s in students {
            var copy = s
            if copy.id <= 0 || seenIds.contains(copy.id) {
                while seenIds.contains(nextAvailableId) {
                    nextAvailableId += 1
                }
                copy.id = nextAvailableId
            }
            seenIds.insert(copy.id)
            if copy.id >= nextAvailableId {
                nextAvailableId = copy.id + 1
            }
            cleaned.append(copy)
        }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(cleaned)

        // Sauvegarde impérative dans le cache local
        try await effectiveCacheProvider.writeData(data, to: "Configuration/eleves.json")

        // Sauvegarde vers le Cloud si en ligne
        if NetworkMonitor.shared.isOnline, !(activeProvider is LocalStorageProvider) {
            try? await activeProvider.createDirectory(at: "Configuration")
            try await activeProvider.writeData(data, to: "Configuration/eleves.json")

            if (try? await activeProvider.itemExists(at: "eleves.json")) == true {
                try? await activeProvider.deleteItem(at: "eleves.json")
            }
        }
    }

    // MARK: - Gestion de `Configuration/settings.json`

    /// Lecture synchrone et instantanée des réglages depuis le cache local (0 ms).
    public func loadLocalSettingsSync() -> AppSettings? {
        let fileURL = localURL(for: "Configuration/settings.json")
        guard let data = try? Data(contentsOf: fileURL) else { return nil }
        return try? JSONDecoder().decode(AppSettings.self, from: data)
    }

    /// Charge la configuration du portail depuis `Configuration/settings.json` (ou crée le fichier par défaut s'il est manquant)
    public func loadSettings() async throws -> AppSettings {
        try? await effectiveCacheProvider.createDirectory(at: "Configuration")

        // 1. Tenter depuis le Cloud si en ligne et connecté
        if NetworkMonitor.shared.isOnline, !(activeProvider is LocalStorageProvider), activeProvider.isConnected {
            if let data = try? await activeProvider.readData(at: "Configuration/settings.json") {
                try? await effectiveCacheProvider.writeData(data, to: "Configuration/settings.json")
                if let settings = try? JSONDecoder().decode(AppSettings.self, from: data) {
                    return settings
                }
            }

            // Migration automatique uniquement si Configuration/settings.json n'existe pas encore
            if let legacyData = try? await activeProvider.readData(at: "settings.json") {
                if let settings = try? JSONDecoder().decode(AppSettings.self, from: legacyData) {
                    try? await activeProvider.createDirectory(at: "Configuration")
                    try? await activeProvider.writeData(legacyData, to: "Configuration/settings.json")
                    try? await effectiveCacheProvider.writeData(legacyData, to: "Configuration/settings.json")
                    try? await activeProvider.deleteItem(at: "settings.json")
                    return settings
                }
            }
        }

        // 2. Si hors-ligne ou échec Cloud, lire le cache local
        if let localData = try? await effectiveCacheProvider.readData(at: "Configuration/settings.json") {
            if let settings = try? JSONDecoder().decode(AppSettings.self, from: localData) {
                return settings
            }
        }

        // 3. Configuration par défaut
        let defaultSettings = AppSettings()
        try? await saveSettings(defaultSettings)
        return defaultSettings
    }

    /// Sauvegarde les préférences dans `Configuration/settings.json`
    public func saveSettings(_ settings: AppSettings) async throws {
        try? await effectiveCacheProvider.createDirectory(at: "Configuration")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(settings)

        try await effectiveCacheProvider.writeData(data, to: "Configuration/settings.json")

        if NetworkMonitor.shared.isOnline, !(activeProvider is LocalStorageProvider) {
            try? await activeProvider.createDirectory(at: "Configuration")
            try await activeProvider.writeData(data, to: "Configuration/settings.json")
            if (try? await activeProvider.itemExists(at: "settings.json")) == true {
                try? await activeProvider.deleteItem(at: "settings.json")
            }
        }
    }

    // MARK: - Gestion des Tampons Personnalisés & Stickers PNG (`Configuration/stamps.json` + `Configuration/Stickers/`)

    public func loadLocalCustomStampsConfigSync() -> CustomStampsConfig {
        let localURL = localURL(for: "Configuration/stamps.json")
        guard let data = try? Data(contentsOf: localURL),
              let decoded = try? JSONDecoder().decode(CustomStampsConfig.self, from: data) else {
            return CustomStampsConfig()
        }
        return decoded
    }

    public func loadCustomStampsConfig() async -> CustomStampsConfig {
        let path = "Configuration/stamps.json"
        if NetworkMonitor.shared.isOnline,
           !(activeProvider is LocalStorageProvider),
           let remoteData = try? await activeProvider.readData(at: path),
           let decoded = try? JSONDecoder().decode(CustomStampsConfig.self, from: remoteData) {
            try? await effectiveCacheProvider.createDirectory(at: "Configuration")
            try? await effectiveCacheProvider.writeData(remoteData, to: path)
            return decoded
        }
        return loadLocalCustomStampsConfigSync()
    }

    public func saveCustomStampsConfig(_ config: CustomStampsConfig) async {
        try? await effectiveCacheProvider.createDirectory(at: "Configuration")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(config) else { return }
        try? await effectiveCacheProvider.writeData(data, to: "Configuration/stamps.json")
        if NetworkMonitor.shared.isOnline, !(activeProvider is LocalStorageProvider) {
            try? await activeProvider.createDirectory(at: "Configuration")
            try? await activeProvider.writeData(data, to: "Configuration/stamps.json")
        }
    }

    public func saveImportedSticker(data: Data, fileName: String) async throws -> String {
        let sanitized = fileName
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "\\", with: "_")
        let relPath = "Configuration/Stickers/\(sanitized)"
        try? await effectiveCacheProvider.createDirectory(at: "Configuration/Stickers")
        try await effectiveCacheProvider.writeData(data, to: relPath)
        if NetworkMonitor.shared.isOnline, !(activeProvider is LocalStorageProvider) {
            try? await activeProvider.createDirectory(at: "Configuration/Stickers")
            try await activeProvider.writeData(data, to: relPath)
        }
        return sanitized
    }

    public func deleteImportedSticker(fileName: String) async {
        let relPath = "Configuration/Stickers/\(fileName)"
        try? await effectiveCacheProvider.deleteItem(at: relPath)
        if NetworkMonitor.shared.isOnline, !(activeProvider is LocalStorageProvider) {
            try? await activeProvider.deleteItem(at: relPath)
        }
    }

    public func syncImportedStickersIfNeeded(_ fileNames: [String]) async {
        guard NetworkMonitor.shared.isOnline, !(activeProvider is LocalStorageProvider) else { return }
        try? await effectiveCacheProvider.createDirectory(at: "Configuration/Stickers")
        for name in fileNames {
            let relPath = "Configuration/Stickers/\(name)"
            let local = localURL(for: relPath)
            if !FileManager.default.fileExists(atPath: local.path),
               let data = try? await activeProvider.readData(at: relPath) {
                try? await effectiveCacheProvider.writeData(data, to: relPath)
            }
        }
    }

    public nonisolated func stickerImageData(for stamp: StampDefinition) -> Data? {
        guard let fileName = stamp.stickerFileName, !fileName.isEmpty else { return nil }
        if stamp.isBuiltInSticker == true {
            let base = (fileName as NSString).deletingPathExtension
            let ext = (fileName as NSString).pathExtension
            if let bundleURL = Bundle.main.url(forResource: base, withExtension: ext.isEmpty ? "png" : ext) {
                return try? Data(contentsOf: bundleURL)
            }
        }
        let local = localURL(for: "Configuration/Stickers/\(fileName)")
        return try? Data(contentsOf: local)
    }

    // MARK: - Gestion de `Configuration/evaluations.json` (Métadonnées & Progression)

    /// Charge de manière synchrone et instantanée les métadonnées depuis le cache local (0 ms de latence)
    public func loadLocalEvaluationsMetadataSync() -> [String: EvaluationMetadata] {
        let relativePath = "Configuration/evaluations.json"
        let fileURL = localURL(for: relativePath)
        guard let data = try? Data(contentsOf: fileURL) else {
            return [:]
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode([String: EvaluationMetadata].self, from: data)) ?? [:]
    }

    /// Charge les métadonnées depuis le Cloud si en ligne (avec mise en cache local), ou depuis le cache local si hors-ligne.
    /// Si le fichier n'existe ni sur le Cloud ni en local, initialise un `Configuration/evaluations.json` vide (`{}`).
    public func loadEvaluationsMetadata() async -> [String: EvaluationMetadata] {
        try? await effectiveCacheProvider.createDirectory(at: "Configuration")

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        // 1. Tenter depuis le Cloud si en ligne
        if NetworkMonitor.shared.isOnline, !(activeProvider is LocalStorageProvider), activeProvider.isConnected {
            if let cloudData = try? await activeProvider.readData(at: "Configuration/evaluations.json") {
                try? await effectiveCacheProvider.writeData(cloudData, to: "Configuration/evaluations.json")
                if let dict = try? decoder.decode([String: EvaluationMetadata].self, from: cloudData) {
                    return dict
                }
            }
        }

        // 2. Si hors-ligne ou absent du Cloud, lire depuis le cache local (et pousser vers le Cloud si en ligne)
        if let localData = try? await effectiveCacheProvider.readData(at: "Configuration/evaluations.json"),
           let dict = try? decoder.decode([String: EvaluationMetadata].self, from: localData) {
            if NetworkMonitor.shared.isOnline, !(activeProvider is LocalStorageProvider), activeProvider.isConnected {
                try? await activeProvider.writeData(localData, to: "Configuration/evaluations.json")
            }
            return dict
        }

        // 3. Nouveau dossier source vierge : initialiser un fichier `Configuration/evaluations.json` propre
        let empty: [String: EvaluationMetadata] = [:]
        try? await saveEvaluationsMetadata(empty)
        return empty
    }

    /// Sauvegarde les métadonnées dans `Configuration/evaluations.json` localement et sur le Cloud
    public func saveEvaluationsMetadata(_ metadata: [String: EvaluationMetadata]) async throws {
        try? await effectiveCacheProvider.createDirectory(at: "Configuration")

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(metadata)

        // Sauvegarde impérative dans le cache local
        try await effectiveCacheProvider.writeData(data, to: "Configuration/evaluations.json")

        // Sauvegarde vers le Cloud si en ligne
        if NetworkMonitor.shared.isOnline, !(activeProvider is LocalStorageProvider) {
            try? await activeProvider.createDirectory(at: "Configuration")
            try? await activeProvider.writeData(data, to: "Configuration/evaluations.json")
        }
    }

    // MARK: - Gestion des Annotations Sidecar (`Configuration/Annotations/<scan>.annotations.json`)

    public static func annotationsRelativePath(for rawFileName: String) -> String {
        let baseName = rawFileName.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return "Configuration/Annotations/\(baseName).annotations.json"
    }

    /// Charge instantanément le fichier sidecar d'annotations depuis le cache local (0 ms)
    public func loadLocalAnnotationSidecarSync(for rawFileName: String) -> ScanAnnotationSidecar? {
        let relativePath = Self.annotationsRelativePath(for: rawFileName)
        let fileURL = localURL(for: relativePath)
        guard let data = try? Data(contentsOf: fileURL) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(ScanAnnotationSidecar.self, from: data)
    }

    /// Charge le sidecar le plus récent entre le cache local et le Cloud (et synchronise en miroir).
    public func loadAnnotationSidecar(for rawFileName: String) async -> ScanAnnotationSidecar? {
        let relativePath = Self.annotationsRelativePath(for: rawFileName)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        let localSidecar = loadLocalAnnotationSidecarSync(for: rawFileName)

        if NetworkMonitor.shared.isOnline, !(activeProvider is LocalStorageProvider), activeProvider.isConnected {
            if let cloudData = try? await activeProvider.readData(at: relativePath),
               let cloudSidecar = try? decoder.decode(ScanAnnotationSidecar.self, from: cloudData) {
                if let localSidecar {
                    if cloudSidecar.lastModified > localSidecar.lastModified.addingTimeInterval(1) {
                        try? await effectiveCacheProvider.createDirectory(at: "Configuration/Annotations")
                        try? await effectiveCacheProvider.writeData(cloudData, to: relativePath)
                        return cloudSidecar
                    }
                    return localSidecar
                } else {
                    try? await effectiveCacheProvider.createDirectory(at: "Configuration/Annotations")
                    try? await effectiveCacheProvider.writeData(cloudData, to: relativePath)
                    return cloudSidecar
                }
            }
        }

        return localSidecar
    }

    /// Sauvegarde le fichier sidecar d'annotations en cache local, et le pousse vers le Cloud si en ligne.
    public func saveAnnotationSidecar(_ sidecar: ScanAnnotationSidecar, for rawFileName: String) async throws {
        let relativePath = Self.annotationsRelativePath(for: rawFileName)
        try? await effectiveCacheProvider.createDirectory(at: "Configuration/Annotations")

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(sidecar)

        try await effectiveCacheProvider.writeData(data, to: relativePath)

        if NetworkMonitor.shared.isOnline, !(activeProvider is LocalStorageProvider), activeProvider.isConnected {
            try await activeProvider.writeData(data, to: relativePath)
        }
    }

    /// Supprime le fichier sidecar d'annotations en local et dans le Cloud (ex: après distribution).
    public func deleteAnnotationSidecar(for rawFileName: String) async {
        let relativePath = Self.annotationsRelativePath(for: rawFileName)
        try? await effectiveCacheProvider.deleteItem(at: relativePath)
        if NetworkMonitor.shared.isOnline, !(activeProvider is LocalStorageProvider) {
            try? await activeProvider.deleteItem(at: relativePath)
        }
    }

    // MARK: - Gestion de l'icône personnalisée du portail (`Configuration/Icone Portail.png`)

    /// Charge les données de l'icône personnalisée du portail si disponible
    public func loadPortalIconData() async -> Data? {
        try? await effectiveCacheProvider.createDirectory(at: "Configuration")

        if NetworkMonitor.shared.isOnline, !(activeProvider is LocalStorageProvider) {
            if let data = try? await activeProvider.readData(at: "Configuration/Icone Portail.png"), !data.isEmpty {
                try? await effectiveCacheProvider.writeData(data, to: "Configuration/Icone Portail.png")
                return data
            }
        }

        if let localData = try? await effectiveCacheProvider.readData(at: "Configuration/Icone Portail.png"), !localData.isEmpty {
            return localData
        }

        return nil
    }

    /// Enregistre l'icône personnalisée du portail dans `Configuration/Icone Portail.png`
    public func savePortalIconData(_ data: Data) async throws {
        try? await effectiveCacheProvider.createDirectory(at: "Configuration")
        try await effectiveCacheProvider.writeData(data, to: "Configuration/Icone Portail.png")

        if NetworkMonitor.shared.isOnline, !(activeProvider is LocalStorageProvider) {
            try? await activeProvider.createDirectory(at: "Configuration")
            try await activeProvider.writeData(data, to: "Configuration/Icone Portail.png")
        }
    }

    /// Rétablit l'icône par défaut en supprimant l'icône personnalisée
    public func deletePortalIcon() async throws {
        try? await effectiveCacheProvider.deleteItem(at: "Configuration/Icone Portail.png")
        if NetworkMonitor.shared.isOnline, !(activeProvider is LocalStorageProvider) {
            try? await activeProvider.deleteItem(at: "Configuration/Icone Portail.png")
        }
    }

    // MARK: - Création et vérification de l'arborescence

    public static let requiredStructureDirectories = [
        "Configuration",
        "Configuration/Annotations",
        "Documents",
        "Evaluations",
        "Evaluations/A corriger",
        "Evaluations/Backup",
        "Evaluations/Eleves",
        "Exports"
    ]

    /// S'assure que les dossiers racines standards existent dans le cache local et dans le Cloud si en ligne.
    /// Utilise le cache de structure vérifiée ou `knownCloudDirs` pour éviter des appels réseau redondants.
    public func ensureSourceFolderStructure(
        knownCloudDirs: Set<String>? = nil,
        forceVerify: Bool = false,
        onProgress: (@Sendable (Double, String) -> Void)? = nil
    ) async throws {
        let directories = Self.requiredStructureDirectories

        // 1. Toujours s'assurer de l'arborescence dans le cache local (immédiat et non-bloquant)
        for (idx, dir) in directories.enumerated() {
            try? await effectiveCacheProvider.createDirectory(at: dir)
            let prog = Double(idx + 1) / Double(directories.count)
            onProgress?(prog, "Dossier \(dir) vérifié en local")
        }

        // Si hors-ligne ou si le fournisseur actif est local, s'arrêter ici
        guard NetworkMonitor.shared.isOnline, !(activeProvider is LocalStorageProvider) else {
            return
        }

        let rawRoot = (activeProvider as? any CloudAccountConfigurableProvider)?.rootFolderPath ?? ""
        let currentRoot = "\(activeProvider.providerType.rawValue)::\(rawRoot)"

        // Si la structure est déjà confirmée en cache local pour ce dossier source, éviter tout aller-retour inutile
        if !forceVerify,
           knownCloudDirs == nil,
           OfflineSyncEngine.shared.isStructureVerified(for: currentRoot, storageManager: self) {
            onProgress?(1.0, "Arborescence Cloud déjà vérifiée")
            return
        }

        // 2. En ligne : ne créer que les dossiers réellement absents
        var knownLower: Set<String>
        if let provided = knownCloudDirs {
            knownLower = Set(provided.map { $0.lowercased() })
        } else {
            let existingRoot = (try? await activeProvider.listContents(at: "")) ?? []
            knownLower = Set(existingRoot.filter { $0.isDirectory }.map { $0.name.lowercased() })
            if knownLower.contains("configuration") {
                let configItems = (try? await activeProvider.listContents(at: "Configuration")) ?? []
                for item in configItems where item.isDirectory {
                    knownLower.insert("configuration/\(item.name.lowercased())")
                }
            }
            if knownLower.contains("evaluations") {
                let evalItems = (try? await activeProvider.listContents(at: "Evaluations")) ?? []
                for item in evalItems where item.isDirectory {
                    knownLower.insert("evaluations/\(item.name.lowercased())")
                }
            }
        }

        for (idx, dir) in directories.enumerated() {
            if knownLower.contains(dir.lowercased()) {
                let prog = Double(idx + 1) / Double(directories.count)
                onProgress?(prog, "Dossier \(dir) vérifié dans le Cloud")
                continue
            }

            try? await activeProvider.createDirectory(at: dir)
            knownLower.insert(dir.lowercased())
            let prog = Double(idx + 1) / Double(directories.count)
            onProgress?(prog, "Dossier \(dir) initialisé dans le Cloud")
        }

        OfflineSyncEngine.shared.markStructureVerified(for: currentRoot, storageManager: self)
    }

    /// Crée immédiatement le dossier physique d'un élève dans le Cloud et génère son lien de partage
    public func ensureSingleStudentFolder(_ student: Student) async throws -> Student {
        guard !student.classe.isEmpty && !student.name.isEmpty else { return student }
        try await ensureSourceFolderStructure()

        guard NetworkMonitor.shared.isOnline, !(activeProvider is LocalStorageProvider) else {
            return student
        }

        let classFolder = "Evaluations/Eleves/\(Student.sanitizeFolderName(student.classe))"
        let studentFolder = "\(classFolder)/\(student.folderName)"

        // 1. Créer le dossier s'il n'existe pas
        try await activeProvider.createDirectory(at: studentFolder)

        // 2. Générer ou récupérer immédiatement le lien partagé si manquant
        var copy = student
        if copy.urlDropbox.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            do {
                let link = try await activeProvider.createSharedLink(for: studentFolder)
                copy.urlDropbox = link
            } catch {
                print("Avertissement génération lien partagé pour \(student.name): \(error)")
            }
        }
        return copy
    }

    /// Synchronisation automatique continue : Détecte les dossiers ou partages manquants,
    /// les génère et persiste `eleves.json` dans le Cloud, avec retour de progression granulaire par classe et élève.
    public func autoSyncAllStudents(
        students: [Student],
        knownCloudDirs: Set<String>? = nil,
        onProgress: (@Sendable (Double, String) -> Void)? = nil
    ) async throws -> [Student] {
        guard !students.isEmpty else { return [] }
        try await ensureSourceFolderStructure(knownCloudDirs: knownCloudDirs)

        guard NetworkMonitor.shared.isOnline, !(activeProvider is LocalStorageProvider) else {
            print("[StorageManager] Synchronisation fine des dossiers élèves ignorée en mode hors-ligne.")
            return students
        }

        var updatedStudents = students
        var hasChanges = false

        // Regrouper par classe
        let classNames = Array(Set(students.compactMap { $0.classe.isEmpty ? nil : Student.sanitizeFolderName($0.classe) })).sorted()
        var classContentsCache: [String: Set<String>] = [:]
        let totalClasses = max(1, classNames.count)

        if let knownCloudDirs {
            // Chemin ultra-rapide : on connaît déjà toute l'arborescence depuis le snapshot récursif !
            let lowerDirs = Set(knownCloudDirs.map { $0.lowercased() })
            for className in classNames {
                let prefix = "evaluations/eleves/\(className.lowercased())/"
                var studentFolders = Set<String>()
                for dir in lowerDirs where dir.hasPrefix(prefix) {
                    let remainder = String(dir.dropFirst(prefix.count))
                    if !remainder.isEmpty && !remainder.contains("/") {
                        studentFolders.insert(remainder)
                    }
                }
                classContentsCache[className] = studentFolders
            }
            onProgress?(0.50, "Dossiers de classes vérifiés (\(totalClasses)/\(totalClasses))")
        } else {
            // Phase 1 parallélisée : 1 requête `listContents` par classe en parallèle
            let provider = self.activeProvider
            await withTaskGroup(of: (String, Set<String>).self) { group in
                for className in classNames {
                    group.addTask {
                        let classFolder = "Evaluations/Eleves/\(className)"
                        let items = (try? await provider.listContents(at: classFolder)) ?? []
                        if items.isEmpty {
                            try? await provider.createDirectory(at: classFolder)
                        }
                        let names = Set(items.filter { $0.isDirectory }.map { $0.name.lowercased() })
                        return (className, names)
                    }
                }
                var completed = 0
                for await (className, names) in group {
                    completed += 1
                    classContentsCache[className] = names
                    let classProgress = Double(completed) / Double(totalClasses) * 0.50
                    onProgress?(classProgress, "Vérification Cloud • Classe \(className) (\(completed)/\(totalClasses))...")
                }
            }
            onProgress?(0.50, "Dossiers de classes synchronisés (\(totalClasses)/\(totalClasses))")
        }

        // Phase 2 : Vérification fine des dossiers et partages élèves (50% -> 100%)
        let totalStudents = max(1, students.count)
        for (index, student) in students.enumerated() {
            let studentFraction = 0.50 + (0.50 * (Double(index + 1) / Double(totalStudents)))

            guard !student.classe.isEmpty && !student.name.isEmpty else {
                continue
            }

            let cleanClass = Student.sanitizeFolderName(student.classe)
            let classFolder = "Evaluations/Eleves/\(cleanClass)"
            let studentFolder = "\(classFolder)/\(student.folderName)"
            let existingInClass = classContentsCache[cleanClass] ?? []

            // 1. Vérifier si le dossier physique existe déjà dans le cache local de la classe
            let folderAlreadyExists = existingInClass.contains(student.folderName.lowercased())
            if !folderAlreadyExists {
                onProgress?(studentFraction, "Création du dossier Cloud pour \(student.name)...")
                try? await activeProvider.createDirectory(at: studentFolder)
                classContentsCache[cleanClass]?.insert(student.folderName.lowercased())
            }

            // 2. S'assurer de l'existence du lien de partage actif
            if updatedStudents[index].urlDropbox.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                onProgress?(studentFraction, "Génération du lien partagé pour \(student.name)...")
                if let link = try? await activeProvider.createSharedLink(for: studentFolder) {
                    updatedStudents[index].urlDropbox = link
                    hasChanges = true
                }
            }

            // Notifier par paliers réguliers ou sur le dernier élève pour éviter de saturer l'UI
            if index == totalStudents - 1 || index % 5 == 0 {
                onProgress?(studentFraction, "Validation des élèves • \(index + 1)/\(totalStudents) (\(student.classe))")
            }
        }

        if hasChanges {
            try await saveStudents(updatedStudents)
        }
        onProgress?(1.0, "Synchronisation des élèves terminée")
        return updatedStudents
    }

    /// Vérifie si le dossier de l'élève existe réellement dans le stockage distant/local
    public func studentFolderExists(_ student: Student) async -> Bool {
        guard !student.classe.isEmpty && !student.name.isEmpty else { return false }
        guard NetworkMonitor.shared.isOnline, !(activeProvider is LocalStorageProvider) else { return true }
        let path = "Evaluations/Eleves/\(Student.sanitizeFolderName(student.classe))/\(student.folderName)"
        return (try? await activeProvider.itemExists(at: path)) ?? false
    }

    /// Supprime le dossier Cloud d'un élève
    public func deleteStudentFolder(_ student: Student) async throws {
        guard !student.classe.isEmpty && !student.name.isEmpty else { return }
        guard NetworkMonitor.shared.isOnline, !(activeProvider is LocalStorageProvider) else { return }
        let path = "Evaluations/Eleves/\(Student.sanitizeFolderName(student.classe))/\(student.folderName)"
        try? await activeProvider.deleteItem(at: path)
    }

    /// Compte le nombre de copies présentes dans le dossier Cloud de l'élève
    public func countStudentCopies(for student: Student) async -> Int {
        guard !student.classe.isEmpty && !student.name.isEmpty else { return 0 }
        guard NetworkMonitor.shared.isOnline, !(activeProvider is LocalStorageProvider) else { return 0 }
        let path = "Evaluations/Eleves/\(Student.sanitizeFolderName(student.classe))/\(student.folderName)"
        guard let items = try? await activeProvider.listContents(at: path) else { return 0 }
        return items.filter { !$0.isDirectory && $0.name.lowercased().hasSuffix(".pdf") }.count
    }

    public func ensureStudentFolders(students: [Student]) async throws -> [Student] {
        return try await autoSyncAllStudents(students: students)
    }

    /// Vérifie si le dossier d'un élève existe physiquement
    public func checkStudentFolderExists(for student: Student) async -> Bool {
        guard !student.classe.isEmpty && !student.name.isEmpty else { return false }
        guard NetworkMonitor.shared.isOnline, !(activeProvider is LocalStorageProvider) else { return true }
        let path = "Evaluations/Eleves/\(Student.sanitizeFolderName(student.classe))/\(student.folderName)"
        return (try? await activeProvider.itemExists(at: path)) ?? false
    }

    // MARK: - Gestion des Scans dans `Evaluations/A corriger`

    public struct ScanItem: Identifiable, Hashable, Sendable {
        public var id: String { path }
        public var name: String
        public var path: String

        /// URL locale du fichier PDF
        public var fileURL: URL {
            URL(fileURLWithPath: path)
        }

        /// Nom de fichier utilisé comme clé dans `Configuration/evaluations.json`
        public var rawFileName: String {
            name
        }

        /// Titre lisible affiché à l'enseignant (sans extension .pdf)
        public var cleanTitle: String {
            var title = name
            if title.lowercased().hasSuffix(".pdf") {
                title = String(title.dropLast(4))
            }
            return title
        }

        /// Clé canonique indépendante du préfixe de chemin ou de la normalisation Unicode (NFC/NFD)
        public var canonicalDocumentKey: String {
            let fileName = rawFileName.isEmpty
                ? URL(fileURLWithPath: path).lastPathComponent
                : rawFileName
            return fileName.precomposedStringWithCanonicalMapping.lowercased()
        }

        public func isSameDocument(as other: ScanItem) -> Bool {
            canonicalDocumentKey == other.canonicalDocumentKey
        }
    }

    /// Liste immédiatement tous les fichiers PDF en cache local de manière synchrone (0 ms, disponible dès l'init de la vue)
    public func listLocalScansSync() -> [ScanItem] {
        let folder = "Evaluations/A corriger"
        let folderURL = localURL(for: folder)
        guard let files = try? FileManager.default.contentsOfDirectory(at: folderURL, includingPropertiesForKeys: [.contentModificationDateKey], options: .skipsHiddenFiles) else {
            return []
        }
        return files
            .filter { $0.pathExtension.lowercased() == "pdf" }
            .map { fileURL in
                let name = fileURL.lastPathComponent
                return ScanItem(name: name, path: "\(folder)/\(name)")
            }
            .sorted { $0.name < $1.name }
    }

    /// Liste immédiatement tous les fichiers PDF en cache local (0 ms de latence, zéro blocage réseau).
    public func listLocalScans() async throws -> [ScanItem] {
        try? await effectiveCacheProvider.createDirectory(at: "Evaluations/A corriger")
        let providerToUse: StorageProvider = (activeProvider is LocalStorageProvider) ? activeProvider : localCacheProvider
        let items = (try? await providerToUse.listContents(at: "Evaluations/A corriger")) ?? []
        return items
            .filter { !$0.isDirectory && $0.name.lowercased().hasSuffix(".pdf") }
            .map { item in
                ScanItem(name: item.name, path: item.path)
            }
            .sorted { $0.name < $1.name }
    }

    /// Liste tous les fichiers PDF en attente dans `Evaluations/A corriger`
    /// (Interroge le cache local sécurisé, et synchronise au préalable avec le Cloud si en ligne).
    public func listScans() async throws -> [ScanItem] {
        try? await effectiveCacheProvider.createDirectory(at: "Evaluations/A corriger")

        if NetworkMonitor.shared.isOnline && !(activeProvider is LocalStorageProvider) {
            // Lancer la synchronisation déterministe en arrière-plan
            await OfflineSyncEngine.shared.performSync(storageManager: self, isOnline: true)
        }

        let providerToUse: StorageProvider = (activeProvider is LocalStorageProvider) ? activeProvider : localCacheProvider
        let items = (try? await providerToUse.listContents(at: "Evaluations/A corriger")) ?? []
        return items
            .filter { !$0.isDirectory && $0.name.lowercased().hasSuffix(".pdf") }
            .map { item in
                ScanItem(name: item.name, path: item.path)
            }
            .sorted { $0.name < $1.name }
    }

    // MARK: - Gestion des Évaluations passées (`Evaluations/Backup`)

    public struct ExistingBackup: Identifiable, Hashable, Sendable {
        public var id: String { fileName }
        public var fileName: String
        public var path: String
        public var date: Date?
        public var className: String
        public var evaluationTitle: String
    }

    /// Liste les évaluations déjà distribuées archivées dans `Evaluations/Backup`
    public func listExistingBackups() async throws -> [ExistingBackup] {
        let items = try await activeProvider.listContents(at: "Evaluations/Backup")
        return items
            .filter { !$0.isDirectory && $0.name.lowercased().hasSuffix(".pdf") }
            .compactMap { item in
                guard let parsed = Evaluation.parseBackupFileName(item.name) else { return nil }
                return ExistingBackup(
                    fileName: item.name,
                    path: item.path,
                    date: parsed.date,
                    className: parsed.className,
                    evaluationTitle: parsed.title
                )
            }
            .sorted { ($0.date ?? Date.distantPast) > ($1.date ?? Date.distantPast) }
    }

    // MARK: - Détection des élèves ayant déjà une évaluation

    /// Vérifie si un élève a déjà un PDF d'évaluation dans son dossier
    public func studentHasEvaluation(student: Student, evaluationTitle: String) async -> Bool {
        let classDir = Student.sanitizeFolderName(student.classe)
        let studentDir = student.folderName
        let path = "Evaluations/Eleves/\(classDir)/\(studentDir)"
        guard let files = try? await activeProvider.listContents(at: path) else { return false }
        let cleanTitle = Student.sanitizeFolderName(evaluationTitle).lowercased()
        return files.contains { file in
            let cleanFileName = file.name.lowercased()
            return cleanFileName.contains(cleanTitle) && cleanFileName.hasSuffix(".pdf")
        }
    }
}
