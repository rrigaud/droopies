//
//  CloudMigrationService.swift
//  Droopies
//
//  Service de migration non destructive d'un espace Cloud Droopies vers un autre
//  (ex. Dropbox <-> Google Drive) :
//  - Copie complète de la configuration, des annotations sidecar, des copies à corriger,
//    des sauvegardes (Backup) et des copies déjà distribuées aux élèves.
//  - Régénération automatique des liens de partage élèves sur le Cloud cible.
//  - Mise à jour optionnelle du Portail Web chiffré avec les nouveaux liens.
//

import Foundation

public struct CloudMigrationInventory: Sendable {
    public let studentCount: Int
    public let classesCount: Int
    public let activeScansCount: Int
    public let backupCount: Int
    public let hasPortal: Bool

    public var hasExistingData: Bool {
        studentCount > 0 || activeScansCount > 0 || backupCount > 0 || hasPortal
    }

    public init(studentCount: Int, classesCount: Int = 0, activeScansCount: Int, backupCount: Int, hasPortal: Bool) {
        self.studentCount = studentCount
        self.classesCount = classesCount
        self.activeScansCount = activeScansCount
        self.backupCount = backupCount
        self.hasPortal = hasPortal
    }
}

public struct CloudMigrationOptions: Sendable {
    public var includeActiveEvaluations: Bool = true
    public var includeBackupsAndStudentCopies: Bool = true
    public var regenerateStudentShares: Bool = true
    public var regeneratePortal: Bool = true

    public init(
        includeActiveEvaluations: Bool = true,
        includeBackupsAndStudentCopies: Bool = true,
        regenerateStudentShares: Bool = true,
        regeneratePortal: Bool = true
    ) {
        self.includeActiveEvaluations = includeActiveEvaluations
        self.includeBackupsAndStudentCopies = includeBackupsAndStudentCopies
        self.regenerateStudentShares = regenerateStudentShares
        self.regeneratePortal = regeneratePortal
    }
}

public struct CloudMigrationProgress: Sendable {
    public let fraction: Double
    public let phaseTitle: String
    public let detail: String

    public init(fraction: Double, phaseTitle: String, detail: String) {
        self.fraction = fraction
        self.phaseTitle = phaseTitle
        self.detail = detail
    }
}

public struct CloudMigrationReport: Sendable {
    public let targetProviderType: AppSettings.StorageProviderType
    public let targetRootFolder: String
    public let migratedStudentsCount: Int
    public let regeneratedSharesCount: Int
    public let shareWarningsCount: Int
    public let copiedActiveScansCount: Int
    public let copiedBackupsCount: Int
    public let copiedStudentFilesCount: Int
    public let copiedAnnotationsCount: Int
    public let portalRegenerated: Bool
}

public final class CloudMigrationService: Sendable {
    public static let shared = CloudMigrationService()

    private init() {}

    /// Analyse rapide d'un espace Cloud pour afficher un aperçu avant copie.
    public func inspectSource(
        provider: any StorageProvider,
        localCacheProvider: LocalStorageProvider?,
        knownStudentsCount: Int?,
        knownClassesCount: Int? = nil,
        knownSettings: AppSettings?
    ) async -> CloudMigrationInventory {
        async let activeTask: Int = {
            let localActive: [CloudItem]
            if let localCacheProvider {
                localActive = ((try? await localCacheProvider.listContents(at: "Evaluations/A corriger")) ?? [])
                    .filter { !$0.isDirectory && $0.name.lowercased().hasSuffix(".pdf") }
            } else {
                localActive = []
            }

            let cloudActive = ((try? await provider.listContents(at: "Evaluations/A corriger")) ?? [])
                .filter { !$0.isDirectory && $0.name.lowercased().hasSuffix(".pdf") }
            return Set(localActive.map(\.name)).union(cloudActive.map(\.name)).count
        }()

        async let backupTask: Int = {
            let backups = ((try? await provider.listContents(at: "Evaluations/Backup")) ?? [])
                .filter { !$0.isDirectory && $0.name.lowercased().hasSuffix(".pdf") }
            return backups.count
        }()

        async let studentsTask: (Int, Int) = {
            if let knownStudentsCount, let knownClassesCount {
                return (knownStudentsCount, knownClassesCount)
            }
            if let data = try? await provider.readData(at: "Configuration/eleves.json"),
               let decoded = try? JSONDecoder().decode([Student].self, from: data) {
                let classes = Set(decoded.map { $0.classe.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })
                return (knownStudentsCount ?? decoded.count, knownClassesCount ?? classes.count)
            }
            return (knownStudentsCount ?? 0, knownClassesCount ?? 0)
        }()

        async let portalTask: Bool = {
            if knownSettings?.portalLastGeneratedAt != nil {
                return true
            }
            return (try? await provider.itemExists(at: "Exports/Portail-Web/index.html")) ?? false
        }()

        let activeScansCount = await activeTask
        let backupCount = await backupTask
        let (resolvedStudentCount, resolvedClassesCount) = await studentsTask
        let portalExists = await portalTask

        return CloudMigrationInventory(
            studentCount: resolvedStudentCount,
            classesCount: resolvedClassesCount,
            activeScansCount: activeScansCount,
            backupCount: backupCount,
            hasPortal: portalExists
        )
    }

    /// Vérifie si le dossier cible sur le Cloud de destination contient déjà des données Droopies.
    public func targetHasExistingContent(
        provider: any CloudAccountConfigurableProvider,
        targetRootFolder: String
    ) async -> Bool {
        let previousRoot = provider.rootFolderPath
        provider.setRootFolderPath(targetRootFolder)
        defer { provider.setRootFolderPath(previousRoot) }

        let clean = targetRootFolder.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if !clean.isEmpty {
            let exists = (try? await provider.folderExists(at: clean)) ?? false
            guard exists else { return false }
        }

        let items = (try? await provider.listContents(at: "")) ?? []
        return !items.isEmpty
    }

    /// Exécute une copie complète non destructive de `sourceProvider` vers `targetProvider`.
    public func migrate(
        from sourceProvider: any StorageProvider,
        to targetProvider: any CloudAccountConfigurableProvider,
        targetRootFolder: String,
        storageManager: StorageManager,
        useLocalCache: Bool = true,
        localStudents: [Student],
        localSettings: AppSettings,
        localMetadata: [String: EvaluationMetadata],
        options: CloudMigrationOptions,
        replaceDestination: Bool = true,
        onProgress: @escaping @Sendable (CloudMigrationProgress) -> Void
    ) async throws -> CloudMigrationReport {
        targetProvider.setRootFolderPath(targetRootFolder)
        let localCache: LocalStorageProvider? = useLocalCache ? storageManager.localCacheProvider : nil

        // MARK: - 1. Nettoyage éventuel et création de l'arborescence cible (0% -> 8%)
        onProgress(CloudMigrationProgress(
            fraction: 0.02,
            phaseTitle: "Préparation de l'espace cible",
            detail: replaceDestination
                ? "Nettoyage de l'espace Droopies sur \(targetProvider.providerType.displayName)..."
                : "Création de l'arborescence sur \(targetProvider.providerType.displayName)..."
        ))
        try Task.checkCancellation()

        if replaceDestination {
            let managedRoots = ["Configuration", "Evaluations", "Documents", "Exports"]
            for (idx, rootDir) in managedRoots.enumerated() {
                try Task.checkCancellation()
                if (try? await targetProvider.itemExists(at: rootDir)) == true {
                    try? await targetProvider.deleteItem(at: rootDir)
                }
                let p = 0.02 + 0.02 * (Double(idx + 1) / Double(managedRoots.count))
                onProgress(CloudMigrationProgress(
                    fraction: p,
                    phaseTitle: "Préparation de l'espace cible",
                    detail: "Remise à zéro du dossier \(rootDir)..."
                ))
            }
        }

        for (idx, dir) in StorageManager.requiredStructureDirectories.enumerated() {
            try Task.checkCancellation()
            try await targetProvider.createDirectory(at: dir)
            let p = 0.04 + 0.04 * (Double(idx + 1) / Double(StorageManager.requiredStructureDirectories.count))
            onProgress(CloudMigrationProgress(
                fraction: p,
                phaseTitle: "Préparation de l'espace cible",
                detail: "Dossier \(dir) prêt"
            ))
        }

        // MARK: - 2. Configuration, métadonnées, icône et annotations sidecar (8% -> 22%)
        onProgress(CloudMigrationProgress(
            fraction: 0.09,
            phaseTitle: "Copie de la configuration",
            detail: "Réglages et métadonnées de progression..."
        ))
        try Task.checkCancellation()

        var settingsToMigrate = useLocalCache ? localSettings : AppSettings()
        if let cloudSettingsData = try? await sourceProvider.readData(at: "Configuration/settings.json"),
           let decoded = try? JSONDecoder().decode(AppSettings.self, from: cloudSettingsData) {
            if !useLocalCache || (decoded.studentsLastModifiedAt ?? "") > (settingsToMigrate.studentsLastModifiedAt ?? "") {
                settingsToMigrate = decoded
            }
        }
        let settingsEncoder = JSONEncoder()
        settingsEncoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let settingsData = try settingsEncoder.encode(settingsToMigrate)
        try await targetProvider.writeData(settingsData, to: "Configuration/settings.json")

        let metaEncoder = JSONEncoder()
        metaEncoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        metaEncoder.dateEncodingStrategy = .iso8601
        var mergedMetadata = useLocalCache ? localMetadata : [:]
        if let cloudMetaData = try? await sourceProvider.readData(at: "Configuration/evaluations.json") {
            let metaDecoder = JSONDecoder()
            metaDecoder.dateDecodingStrategy = .iso8601
            if let decoded = try? metaDecoder.decode([String: EvaluationMetadata].self, from: cloudMetaData) {
                for (k, v) in decoded {
                    if let existing = mergedMetadata[k] {
                        if v.lastModified > existing.lastModified {
                            mergedMetadata[k] = v
                        }
                    } else {
                        mergedMetadata[k] = v
                    }
                }
            }
        }
        let metaDataBytes = try metaEncoder.encode(mergedMetadata)
        try await targetProvider.writeData(metaDataBytes, to: "Configuration/evaluations.json")

        var customIconData: Data? = nil
        if let localCache,
           let localIcon = try? await localCache.readData(at: "Configuration/Icone Portail.png"),
           !localIcon.isEmpty {
            customIconData = localIcon
        } else if let cloudIcon = try? await sourceProvider.readData(at: "Configuration/Icone Portail.png"),
                  !cloudIcon.isEmpty {
            customIconData = cloudIcon
        }
        if let iconData = customIconData {
            try await targetProvider.writeData(iconData, to: "Configuration/Icone Portail.png")
        }

        // Annotations sidecar
        var copiedAnnotationsCount = 0
        if options.includeActiveEvaluations {
            let localSidecars: [CloudItem] = if let localCache {
                ((try? await localCache.listContents(at: "Configuration/Annotations")) ?? [])
                    .filter { !$0.isDirectory && $0.name.hasSuffix(".annotations.json") }
            } else {
                []
            }
            let cloudSidecars = ((try? await sourceProvider.listContents(at: "Configuration/Annotations")) ?? [])
                .filter { !$0.isDirectory && $0.name.hasSuffix(".annotations.json") }
            let allSidecarNames = Array(Set(localSidecars.map(\.name)).union(cloudSidecars.map(\.name))).sorted()

            for (idx, fileName) in allSidecarNames.enumerated() {
                try Task.checkCancellation()
                let relPath = "Configuration/Annotations/\(fileName)"
                if let data = try await bestAvailableData(
                    relativePath: relPath,
                    localCacheProvider: localCache,
                    sourceProvider: sourceProvider
                ) {
                    try await targetProvider.writeData(data, to: relPath)
                    copiedAnnotationsCount += 1
                }
                let p = 0.12 + 0.10 * (Double(idx + 1) / Double(max(1, allSidecarNames.count)))
                onProgress(CloudMigrationProgress(
                    fraction: p,
                    phaseTitle: "Copie des annotations",
                    detail: "\(idx + 1) / \(allSidecarNames.count) fichiers d'annotations"
                ))
            }
        }

        // Copie éventuelle des documents & exports non-portail
        for folder in ["Documents", "Exports"] {
            try Task.checkCancellation()
            let items = ((try? await sourceProvider.listContents(at: folder)) ?? [])
                .filter { !$0.isDirectory }
            for item in items {
                try Task.checkCancellation()
                let relPath = "\(folder)/\(item.name)"
                try? await transferFileStreaming(
                    relativePath: relPath,
                    from: sourceProvider,
                    useLocalCache: useLocalCache,
                    storageManager: storageManager,
                    to: targetProvider
                )
            }
        }

        // MARK: - 3. Copies en cours de correction (22% -> 45%)
        var copiedActiveScansCount = 0
        if options.includeActiveEvaluations {
            let localPDFs: [CloudItem] = if let localCache {
                ((try? await localCache.listContents(at: "Evaluations/A corriger")) ?? [])
                    .filter { !$0.isDirectory && $0.name.lowercased().hasSuffix(".pdf") }
            } else {
                []
            }
            let cloudPDFs = ((try? await sourceProvider.listContents(at: "Evaluations/A corriger")) ?? [])
                .filter { !$0.isDirectory && $0.name.lowercased().hasSuffix(".pdf") }
            let allPDFNames = Array(Set(localPDFs.map(\.name)).union(cloudPDFs.map(\.name))).sorted()

            for (idx, name) in allPDFNames.enumerated() {
                try Task.checkCancellation()
                let relPath = "Evaluations/A corriger/\(name)"
                onProgress(CloudMigrationProgress(
                    fraction: 0.22 + 0.23 * (Double(idx) / Double(max(1, allPDFNames.count))),
                    phaseTitle: "Transfert des évaluations à corriger",
                    detail: "\(name) (\(idx + 1)/\(allPDFNames.count))"
                ))
                try await transferFileStreaming(
                    relativePath: relPath,
                    from: sourceProvider,
                    useLocalCache: useLocalCache,
                    storageManager: storageManager,
                    to: targetProvider
                )
                copiedActiveScansCount += 1
            }
        }

        // MARK: - 4. Archives Backup et Copies Élèves (45% -> 72%)
        var copiedBackupsCount = 0
        var copiedStudentFilesCount = 0

        if options.includeBackupsAndStudentCopies {
            let backupItems = ((try? await sourceProvider.listContents(at: "Evaluations/Backup")) ?? [])
                .filter { !$0.isDirectory && $0.name.lowercased().hasSuffix(".pdf") }
                .sorted { $0.name < $1.name }

            for (idx, item) in backupItems.enumerated() {
                try Task.checkCancellation()
                let relPath = "Evaluations/Backup/\(item.name)"
                onProgress(CloudMigrationProgress(
                    fraction: 0.45 + 0.10 * (Double(idx) / Double(max(1, backupItems.count))),
                    phaseTitle: "Transfert des archives Backup",
                    detail: "\(item.name) (\(idx + 1)/\(backupItems.count))"
                ))
                try await transferFileStreaming(
                    relativePath: relPath,
                    from: sourceProvider,
                    useLocalCache: useLocalCache,
                    storageManager: storageManager,
                    to: targetProvider
                )
                copiedBackupsCount += 1
            }

            // Parcours des classes et dossiers élèves dans Evaluations/Eleves
            let classDirs = ((try? await sourceProvider.listContents(at: "Evaluations/Eleves")) ?? [])
                .filter { $0.isDirectory }
                .sorted { $0.name < $1.name }

            for (cIdx, classDir) in classDirs.enumerated() {
                try Task.checkCancellation()
                let classPath = "Evaluations/Eleves/\(classDir.name)"
                try await targetProvider.createDirectory(at: classPath)

                let studentDirs = ((try? await sourceProvider.listContents(at: classPath)) ?? [])
                    .filter { $0.isDirectory }

                for sDir in studentDirs {
                    try Task.checkCancellation()
                    let studentPath = "\(classPath)/\(sDir.name)"
                    try await targetProvider.createDirectory(at: studentPath)

                    let files = ((try? await sourceProvider.listContents(at: studentPath)) ?? [])
                        .filter { !$0.isDirectory }
                    for file in files {
                        try Task.checkCancellation()
                        let fileRelPath = "\(studentPath)/\(file.name)"
                        try await transferFileStreaming(
                            relativePath: fileRelPath,
                            from: sourceProvider,
                            useLocalCache: useLocalCache,
                            storageManager: storageManager,
                            to: targetProvider
                        )
                        copiedStudentFilesCount += 1
                    }
                }

                let p = 0.55 + 0.17 * (Double(cIdx + 1) / Double(max(1, classDirs.count)))
                onProgress(CloudMigrationProgress(
                    fraction: p,
                    phaseTitle: "Transfert des copies élèves",
                    detail: "Classe \(classDir.name) (\(cIdx + 1)/\(classDirs.count))"
                ))
            }
        }

        // MARK: - 5. Dossiers Élèves, Liens de Partage & `eleves.json` (72% -> 90%)
        var studentsToMigrate = useLocalCache ? localStudents : []
        if studentsToMigrate.isEmpty,
           let cloudStudentsData = try? await sourceProvider.readData(at: "Configuration/eleves.json"),
           let decoded = try? JSONDecoder().decode([Student].self, from: cloudStudentsData) {
            studentsToMigrate = decoded
        }

        var regeneratedSharesCount = 0
        var shareWarningsCount = 0

        if !studentsToMigrate.isEmpty {
            let total = studentsToMigrate.count
            for idx in studentsToMigrate.indices {
                try Task.checkCancellation()
                let student = studentsToMigrate[idx]
                guard !student.classe.isEmpty, !student.name.isEmpty else { continue }

                let studentFolder = "Evaluations/Eleves/\(Student.sanitizeFolderName(student.classe))/\(student.folderName)"
                try await targetProvider.createDirectory(at: studentFolder)

                if options.regenerateStudentShares {
                    do {
                        let newLink = try await targetProvider.createSharedLink(for: studentFolder)
                        studentsToMigrate[idx].urlDropbox = newLink
                        regeneratedSharesCount += 1
                    } catch {
                        // Éviter de conserver un lien obsolète pointant vers l'ancien Cloud
                        studentsToMigrate[idx].urlDropbox = ""
                        shareWarningsCount += 1
                    }
                }

                if idx == total - 1 || idx % 3 == 0 {
                    let p = 0.72 + 0.16 * (Double(idx + 1) / Double(total))
                    onProgress(CloudMigrationProgress(
                        fraction: p,
                        phaseTitle: options.regenerateStudentShares ? "Génération des nouveaux liens partagés" : "Création des dossiers élèves",
                        detail: "\(student.name) (\(idx + 1)/\(total))"
                    ))
                }
            }
        }

        let studentsEncoder = JSONEncoder()
        studentsEncoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let studentsData = try studentsEncoder.encode(studentsToMigrate)
        try await targetProvider.writeData(studentsData, to: "Configuration/eleves.json")

        onProgress(CloudMigrationProgress(
            fraction: 0.90,
            phaseTitle: "Base élèves enregistrée",
            detail: "\(studentsToMigrate.count) élèves transférés"
        ))

        // MARK: - 6. Portail Web Chiffré (90% -> 100%)
        var portalRegenerated = false
        let sourcePortalExists = (try? await sourceProvider.itemExists(at: "Exports/Portail-Web/index.html")) ?? false
        let hadPortal = (settingsToMigrate.portalLastGeneratedAt != nil) || sourcePortalExists

        if options.regeneratePortal && hadPortal && !studentsToMigrate.isEmpty {
            try Task.checkCancellation()
            onProgress(CloudMigrationProgress(
                fraction: 0.92,
                phaseTitle: "Mise à jour du Portail Web",
                detail: "Chiffrement des nouveaux liens élèves..."
            ))

            let useCustomIcon = (settingsToMigrate.portalIcon == "custom" && customIconData != nil)
            let portalResult = try await PortalGeneratorService.shared.generatePortal(
                provider: targetProvider,
                students: studentsToMigrate,
                title: settingsToMigrate.portalTitle,
                subtitle: settingsToMigrate.portalSubtitle,
                theme: settingsToMigrate.portalTheme,
                useCustomIcon: useCustomIcon
            ) { subProgress, subLabel in
                onProgress(CloudMigrationProgress(
                    fraction: 0.92 + 0.07 * subProgress,
                    phaseTitle: "Mise à jour du Portail Web",
                    detail: subLabel
                ))
            }

            settingsToMigrate.portalLastGeneratedAt = portalResult.generatedAt
            settingsToMigrate.touchModification()
            let refreshedSettingsData = try settingsEncoder.encode(settingsToMigrate)
            try await targetProvider.writeData(refreshedSettingsData, to: "Configuration/settings.json")
            portalRegenerated = true
        }

        onProgress(CloudMigrationProgress(
            fraction: 1.0,
            phaseTitle: "Migration terminée !",
            detail: "Espace \(targetProvider.providerType.displayName) prêt"
        ))

        return CloudMigrationReport(
            targetProviderType: targetProvider.providerType,
            targetRootFolder: targetRootFolder,
            migratedStudentsCount: studentsToMigrate.count,
            regeneratedSharesCount: regeneratedSharesCount,
            shareWarningsCount: shareWarningsCount,
            copiedActiveScansCount: copiedActiveScansCount,
            copiedBackupsCount: copiedBackupsCount,
            copiedStudentFilesCount: copiedStudentFilesCount,
            copiedAnnotationsCount: copiedAnnotationsCount,
            portalRegenerated: portalRegenerated
        )
    }

    // MARK: - Helpers de Transfert

    private func bestAvailableData(
        relativePath: String,
        localCacheProvider: LocalStorageProvider?,
        sourceProvider: any StorageProvider
    ) async throws -> Data? {
        if let localCacheProvider,
           let local = try? await localCacheProvider.readData(at: relativePath),
           !local.isEmpty {
            return local
        }
        return try? await sourceProvider.readData(at: relativePath)
    }

    private func transferFileStreaming(
        relativePath: String,
        from sourceProvider: any StorageProvider,
        useLocalCache: Bool,
        storageManager: StorageManager,
        to targetProvider: any StorageProvider
    ) async throws {
        // 1. Si le profil source est l'espace actif et le fichier est déjà en cache local, uploader depuis le disque
        let cachedURL = storageManager.localURL(for: relativePath)
        if useLocalCache,
           FileManager.default.fileExists(atPath: cachedURL.path),
           let attrs = try? FileManager.default.attributesOfItem(atPath: cachedURL.path),
           let size = attrs[.size] as? Int64, size > 0 {
            _ = try await targetProvider.uploadFile(localURL: cachedURL, remotePath: relativePath, progress: nil)
            return
        }

        // 2. Sinon télécharger dans un fichier temporaire puis streamer vers la destination
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("DroopiesMig_\(UUID().uuidString)_\(cachedURL.lastPathComponent)")
        defer { try? FileManager.default.removeItem(at: tempURL) }

        try await sourceProvider.downloadFile(remotePath: relativePath, to: tempURL)
        _ = try await targetProvider.uploadFile(localURL: tempURL, remotePath: relativePath, progress: nil)
    }
}
