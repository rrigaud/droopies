//
//  AppState.swift
//  Dropies
//
//  État global réactif de l'application (@Observable).
//  Pilote les données d'élèves, la classe sélectionnée, la configuration Cloud
//  et les évaluations en cours.
//

import Foundation
import Observation
import PDFKit
import PencilKit

public enum PortalSyncStatus: Equatable {
    case checking
    case generating
    case upToDateOnline(String)
    case generatedReadyToUpload
    case needsGeneration
    case noStudents
}

@Observable
public final class AppState: @unchecked Sendable {
    public var storageManager: StorageManager
    public var students: [Student] = []
    public var settings: AppSettings = AppSettings()
    public var selectedClassId: String? = nil

    public var currentEvaluation: Evaluation? = nil
    public var isLoading: Bool = false
    public var errorMessage: String? = nil

    /// Indique si l'appareil est connecté à Internet (piloté par NetworkMonitor)
    public var isOnline: Bool = NetworkMonitor.shared.isOnline

    /// Chemin du dossier racine/source actuellement actif dans le Cloud (observé par l'interface)
    public var currentRootFolderPath: String = ""

    /// Indique si Droopies fonctionne actuellement sur l'espace de démonstration local isolé
    public var isDemoMode: Bool = DemoDataGenerator.isDemoModeSaved

    // MARK: - Déclencheurs de Modales Globales
    public var showAddStudentSheet: Bool = false
    public var showCSVImportSheet: Bool = false
    public var showCloudCopyWizard: Bool = false
    public var showPDFImporter: Bool = false

    // MARK: - Génération du Portail Web
    public var triggerPortalGeneration: Int = 0
    public var isPortalGenerating: Bool = false
    public var isPortalUpdateNeeded: Bool = false
    public var portalSyncStatus: PortalSyncStatus = .checking

    // MARK: - Atelier de Correction Multi-Onglets (Sans Modale)
    public var openCorrectionScans: [StorageManager.ScanItem] = [] {
        didSet {
            let deduped = Self.deduplicatedOpenScans(openCorrectionScans)
            if deduped.count != openCorrectionScans.count {
                openCorrectionScans = deduped
                return
            }
            if openCorrectionScans.isEmpty {
                lastActiveCorrectionScan = nil
            }
            saveOpenCorrectionSession()
        }
    }
    public var lastActiveCorrectionScan: StorageManager.ScanItem? = nil
    public var activeCorrectionScan: StorageManager.ScanItem? = nil {
        didSet {
            if let active = activeCorrectionScan {
                lastActiveCorrectionScan = active
            }
            saveOpenCorrectionSession()
        }
    }

    // MARK: - Tampons personnalisés & Stickers PNG
    public var customStampsConfig: CustomStampsConfig = CustomStampsConfig()

    private static func deduplicatedOpenScans(_ scans: [StorageManager.ScanItem]) -> [StorageManager.ScanItem] {
        var seen = Set<String>()
        var result: [StorageManager.ScanItem] = []
        result.reserveCapacity(scans.count)
        for scan in scans {
            if seen.insert(scan.canonicalDocumentKey).inserted {
                result.append(scan)
            }
        }
        return result
    }

    public func existingOpenCorrectionScan(matching scan: StorageManager.ScanItem) -> StorageManager.ScanItem? {
        openCorrectionScans.first { $0.isSameDocument(as: scan) }
    }

    @MainActor
    public func closeCorrectionTab(_ scan: StorageManager.ScanItem) {
        guard let idx = openCorrectionScans.firstIndex(where: { $0.isSameDocument(as: scan) }) else { return }
        let wasActive = activeCorrectionScan?.isSameDocument(as: scan) == true
        openCorrectionScans.remove(at: idx)

        if wasActive {
            if !openCorrectionScans.isEmpty {
                let nextIndex = min(idx, openCorrectionScans.count - 1)
                activeCorrectionScan = openCorrectionScans[nextIndex]
            } else {
                activeCorrectionScan = nil
            }
        } else if let last = lastActiveCorrectionScan, last.isSameDocument(as: scan) {
            lastActiveCorrectionScan = activeCorrectionScan ?? openCorrectionScans.last
        }
    }

    @MainActor
    public func closeAllCorrectionTabs() {
        openCorrectionScans.removeAll()
        activeCorrectionScan = nil
    }

    // MARK: - Paquets d'Évaluations Disponibles (Mosaïque)
    public var availableScans: [StorageManager.ScanItem] = []
    public var lastScansCloudCheck: Date? = nil
    public var isCheckingScansCloud: Bool = false
    public var scansRevision: UUID = UUID()
    public var lastChangedScanNames: Set<String> = []
    public var targetScanForDistribution: StorageManager.ScanItem? = nil

    // MARK: - Réception de PDF externes (.onOpenURL / Glisser-Déposer)
    public var pendingIncomingPDFURLs: [URL] = []
    public var lastImportToastMessage: String? = nil
    public var importToastRevision: UUID = UUID()

    // MARK: - Transition & Chargement d'Espace Cloud (Overlay plein écran)
    public var isTransitioningCloudSpace: Bool = false
    public var cloudTransitionProviderType: AppSettings.StorageProviderType = .dropbox
    public var cloudTransitionTitle: String = ""
    public var cloudTransitionSubtitle: String = ""
    public var cloudTransitionProgress: Double = 0.0
    public var cloudTransitionStepLabel: String = ""
    public var cloudTransitionToastMessage: String? = nil
    public var cloudTransitionToastRevision: UUID = UUID()

    // MARK: - Métadonnées de Progression et Reprise d'Évaluation (Configuration/evaluations.json)
    public var evaluationsMetadata: [String: EvaluationMetadata] = [:]
    private var metadataSaveTask: Task<Void, Never>? = nil

    public func updateEvaluationProgress(for rawFileName: String, viewedPage: Int? = nil, annotatedPage: Int? = nil, totalPages: Int? = nil) {
        var meta = evaluationsMetadata[rawFileName] ?? EvaluationMetadata()
        if let total = totalPages, total > 0 {
            meta.totalPages = total
        }
        if let viewed = viewedPage, viewed > 0 {
            meta.lastViewedPage = viewed
        }
        if let annotated = annotatedPage, annotated > 0 {
            meta.maxAnnotatedPage = max(meta.maxAnnotatedPage, annotated)
        }
        meta.lastModified = Date()
        evaluationsMetadata[rawFileName] = meta

        // Sauvegarde temporisée (debounce de 1.2s pour ne pas saturer les I/O)
        metadataSaveTask?.cancel()
        metadataSaveTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            guard let self = self, !Task.isCancelled else { return }
            let currentMeta = self.evaluationsMetadata
            try? await self.storageManager.saveEvaluationsMetadata(currentMeta)
        }
    }

    /// Réinitialise complètement la progression d'une évaluation (retour à la page 1, 0% corrigé)
    public func resetEvaluationProgress(for rawFileName: String) {
        var meta = evaluationsMetadata[rawFileName] ?? EvaluationMetadata()
        meta.lastViewedPage = 1
        meta.maxAnnotatedPage = 0
        meta.isCompleted = false
        meta.lastModified = Date()
        evaluationsMetadata[rawFileName] = meta

        metadataSaveTask?.cancel()
        metadataSaveTask = Task { [weak self] in
            guard let self = self else { return }
            let currentMeta = self.evaluationsMetadata
            try? await self.storageManager.saveEvaluationsMetadata(currentMeta)
        }
    }

    /// Marque une évaluation comme terminée / prête pour la distribution directement dans les métadonnées
    public func markEvaluationCompleted(for rawFileName: String, completed: Bool) {
        var meta = evaluationsMetadata[rawFileName] ?? EvaluationMetadata()
        meta.isCompleted = completed
        if completed && meta.totalPages > 0 {
            meta.maxAnnotatedPage = max(meta.maxAnnotatedPage, meta.totalPages)
        }
        meta.lastModified = Date()
        evaluationsMetadata[rawFileName] = meta

        metadataSaveTask?.cancel()
        metadataSaveTask = Task { [weak self] in
            guard let self = self else { return }
            let currentMeta = self.evaluationsMetadata
            try? await self.storageManager.saveEvaluationsMetadata(currentMeta)
        }
    }

    /// Supprime définitivement un scan distribué de `Evaluations/A corriger` (local + cloud),
    /// retire son entrée de `Configuration/evaluations.json` et purge les caches associés.
    @MainActor
    public func removeDistributedScan(relativePath: String) async {
        let fileName = URL(fileURLWithPath: relativePath).lastPathComponent
        let candidates = Set([
            relativePath,
            "Evaluations/A corriger/\(fileName)"
        ])

        for candidatePath in candidates {
            try? await storageManager.localCacheProvider.deleteItem(at: candidatePath)
            PDFThumbnailMemoryCache.shared.removeCache(for: storageManager.localURL(for: candidatePath))

            if isOnline && !(storageManager.activeProvider is LocalStorageProvider) {
                try? await storageManager.activeProvider.deleteItem(at: candidatePath)
            }
        }

        // Purge immédiate du fichier sidecar d'annotations et des métadonnées associées
        await storageManager.deleteAnnotationSidecar(for: fileName)
        metadataSaveTask?.cancel()
        evaluationsMetadata.removeValue(forKey: fileName)
        try? await storageManager.saveEvaluationsMetadata(evaluationsMetadata)

        let canonicalKey = fileName.precomposedStringWithCanonicalMapping.lowercased()

        // Mise à jour de la mosaïque et des onglets de correction ouverts
        availableScans.removeAll { scan in
            candidates.contains(scan.path) || scan.canonicalDocumentKey == canonicalKey
        }
        openCorrectionScans.removeAll { scan in
            candidates.contains(scan.path) || scan.canonicalDocumentKey == canonicalKey
        }
        if let active = activeCorrectionScan,
           candidates.contains(active.path) || active.canonicalDocumentKey == canonicalKey {
            activeCorrectionScan = nil
        }
        if let last = lastActiveCorrectionScan,
           candidates.contains(last.path) || last.canonicalDocumentKey == canonicalKey {
            lastActiveCorrectionScan = openCorrectionScans.last
        }
    }

    /// Nettoie les métadonnées orphelines dont le fichier n'existe plus
    public func cleanOrphanMetadata(existingRawFileNames: Set<String>, forceWhenEmpty: Bool = false) {
        guard forceWhenEmpty || !existingRawFileNames.isEmpty else { return }
        let initialCount = evaluationsMetadata.count
        evaluationsMetadata = evaluationsMetadata.filter { existingRawFileNames.contains($0.key) }
        if evaluationsMetadata.count != initialCount {
            metadataSaveTask?.cancel()
            Task {
                try? await storageManager.saveEvaluationsMetadata(evaluationsMetadata)
            }
        }
    }

    @MainActor
    public func refreshScans(forceCloud: Bool = false) async {
        // 1. Lecture instantanée en cache local (0 ms de latence)
        let localList = (try? await storageManager.listLocalScans()) ?? storageManager.listLocalScansSync()
        self.availableScans = localList
        self.cleanOrphanMetadata(
            existingRawFileNames: Set(localList.map { $0.rawFileName }),
            forceWhenEmpty: !isOnline || (storageManager.activeProvider is LocalStorageProvider)
        )

        // Analyse asynchrone des annotations externes (PDF Expert, Aperçu, etc.)
        self.detectExternalPDFAnnotations()

        // 2. Si hors-ligne ou si une vérification a eu lieu il y a moins de 2 minutes (sans forçage manuel)
        let now = Date()
        if !forceCloud, let lastCheck = lastScansCloudCheck, now.timeIntervalSince(lastCheck) < 120 {
            return
        }

        guard isOnline, !(storageManager.activeProvider is LocalStorageProvider) else {
            self.lastScansCloudCheck = now
            return
        }

        self.isCheckingScansCloud = true
        defer { self.isCheckingScansCloud = false }

        let sm = self.storageManager
        let protectedNames: Set<String> = activeCorrectionScan.map { [$0.rawFileName] } ?? []
        let syncResult = await OfflineSyncEngine.shared.performSync(
            storageManager: sm,
            isOnline: true,
            protectedScanNames: protectedNames
        )
        self.lastScansCloudCheck = Date()

        if syncResult.didUpdateConfig {
            if let sets = storageManager.loadLocalSettingsSync() {
                self.settings = sets
            }
            if let studs = storageManager.loadLocalStudentsSync() {
                self.students = studs
                if selectedClassId == nil, let first = classes.first {
                    self.selectedClassId = first.id
                }
            }
        }

        self.evaluationsMetadata = storageManager.loadLocalEvaluationsMetadataSync()

        let freshList = (try? await storageManager.listLocalScans()) ?? localList
        self.availableScans = freshList
        self.cleanOrphanMetadata(existingRawFileNames: Set(freshList.map { $0.rawFileName }), forceWhenEmpty: true)

        if !syncResult.changedScanNames.isEmpty {
            for scanName in syncResult.changedScanNames {
                let url = storageManager.localURL(for: "Evaluations/A corriger/\(scanName)")
                PDFThumbnailMemoryCache.shared.removeCache(for: url)
            }
            self.lastChangedScanNames = syncResult.changedScanNames
            self.scansRevision = UUID()
        }

        // Ré-analyse après synchronisation cloud si de nouveaux fichiers ont été téléchargés
        self.detectExternalPDFAnnotations()
    }

    // MARK: - Importation Unifiée de PDF (Sélecteur, .onOpenURL, Glisser-Déposer)

    /// Met en file d'attente un PDF reçu depuis l'extérieur (Partager, Ouvrir avec, Dock).
    /// Copie immédiatement le fichier en zone temporaire tant que l'accès security-scoped est actif.
    @MainActor
    public func enqueueIncomingPDFURL(_ url: URL) {
        guard url.isFileURL, url.pathExtension.lowercased() == "pdf" else { return }

        let gotAccess = url.startAccessingSecurityScopedResource()
        defer {
            if gotAccess { url.stopAccessingSecurityScopedResource() }
        }

        let fm = FileManager.default
        let safeName = url.lastPathComponent.isEmpty ? "Copie.pdf" : url.lastPathComponent
        let tempCopyURL = fm.temporaryDirectory.appendingPathComponent("DroopiesIncoming_\(UUID().uuidString)_\(safeName)")

        do {
            if fm.fileExists(atPath: tempCopyURL.path) {
                try fm.removeItem(at: tempCopyURL)
            }
            try fm.copyItem(at: url, to: tempCopyURL)
            pendingIncomingPDFURLs.append(tempCopyURL)

            // Nettoyer Documents/Inbox si iPadOS/iOS y a déposé une copie
            if url.path.contains("/Documents/Inbox/") {
                try? fm.removeItem(at: url)
            }
        } catch {
            print("[AppState] Erreur copie PDF entrant (\(safeName)) : \(error.localizedDescription)")
        }
    }

    /// Importe une liste de PDF dans `Evaluations/A corriger` (local + Cloud) et rafraîchit la mosaïque.
    @MainActor
    @discardableResult
    public func importPDFs(from urls: [URL], cleanupTempFiles: Bool = false) async -> Int {
        var importedCount = 0
        var importedNames = Set<String>()

        for url in urls {
            let gotAccess = url.startAccessingSecurityScopedResource()
            defer {
                if gotAccess { url.stopAccessingSecurityScopedResource() }
                if cleanupTempFiles {
                    try? FileManager.default.removeItem(at: url)
                }
            }

            if let data = try? Data(contentsOf: url), !data.isEmpty {
                let filename = url.lastPathComponent.hasSuffix(".pdf") ? url.lastPathComponent : "\(url.lastPathComponent).pdf"
                let targetPath = "Evaluations/A corriger/\(filename)"
                try? await storageManager.localCacheProvider.writeData(data, to: targetPath)
                if isOnline && !(storageManager.activeProvider is LocalStorageProvider) {
                    try? await storageManager.activeProvider.writeData(data, to: targetPath)
                }
                PDFThumbnailMemoryCache.shared.removeCache(for: storageManager.localURL(for: targetPath))
                importedNames.insert(filename)
                importedCount += 1
            }
        }

        if importedCount > 0 {
            await refreshScans(forceCloud: isOnline)
            self.lastChangedScanNames = importedNames
            self.scansRevision = UUID()
            self.lastImportToastMessage = "\(importedCount) \(importedCount > 1 ? "fichiers importés" : "fichier importé") avec succès"
            self.importToastRevision = UUID()
        }

        return importedCount
    }

    /// Traite tous les PDF externes en attente une fois l'interface prête.
    @MainActor
    public func processPendingIncomingPDFsIfNeeded() async {
        guard !pendingIncomingPDFURLs.isEmpty else { return }
        let urlsToImport = pendingIncomingPDFURLs
        pendingIncomingPDFURLs.removeAll()
        await importPDFs(from: urlsToImport, cleanupTempFiles: true)
    }

    // MARK: - Détection Automatique des Annotations Externes (PDF Expert, Aperçu, etc.)

    private var annotationDetectionTask: Task<Void, Never>? = nil

    /// Analyse en tâche de fond les fichiers PDF locaux et leurs sidecars Droopies pour détecter
    /// les annotations (externes ou sidecar) et synchroniser la progression / achèvement automatiquement.
    public func detectExternalPDFAnnotations() {
        annotationDetectionTask?.cancel()
        let scans = self.availableScans
        let currentMetadata = self.evaluationsMetadata
        let sm = self.storageManager

        annotationDetectionTask = Task.detached(priority: .utility) { [weak self] in
            guard let self = self else { return }
            var updatedMetadata: [String: EvaluationMetadata] = [:]

            for scan in scans {
                guard !Task.isCancelled else { return }
                let fileURL = sm.localURL(for: scan.path)
                guard FileManager.default.fileExists(atPath: fileURL.path) else { continue }

                guard let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path),
                      let fileModDate = attrs[.modificationDate] as? Date else { continue }

                let sidecarURL = sm.localURL(for: StorageManager.annotationsRelativePath(for: scan.rawFileName))
                let sidecarAttrs = try? FileManager.default.attributesOfItem(atPath: sidecarURL.path)
                let sidecarModDate = sidecarAttrs?[.modificationDate] as? Date
                let latestDiskDate = max(fileModDate, sidecarModDate ?? .distantPast)

                let existingMeta = currentMetadata[scan.rawFileName]
                var meta = existingMeta ?? EvaluationMetadata()

                let sidecar = (sidecarModDate != nil) ? sm.loadLocalAnnotationSidecarSync(for: scan.rawFileName) : nil
                let needsSidecarReconcile: Bool = {
                    guard let sidecar else { return false }
                    if existingMeta == nil { return true }
                    if sidecar.lastModified > meta.lastModified.addingTimeInterval(1) { return true }
                    // Rattrapage si evaluations.json avait 0 sans réinitialisation explicite (isCompleted == false)
                    if meta.maxAnnotatedPage == 0 && meta.isCompleted != false { return true }
                    return false
                }()

                let needsLegacyCompletionCleanup = (meta.totalPages > 0 && meta.maxAnnotatedPage < meta.totalPages && meta.isCompleted == true)
                let needsPDFInspect = (meta.totalPages == 0) || (fileModDate > meta.lastModified.addingTimeInterval(1))
                if !needsPDFInspect && !needsSidecarReconcile && !needsLegacyCompletionCleanup {
                    continue
                }

                // 1. Inspecter le PDF (nombre de pages + éventuelles annotations embarquées PDF Expert/Aperçu)
                var detectedMaxAnnotated = meta.maxAnnotatedPage
                if needsPDFInspect {
                    if let doc = PDFDocument(url: fileURL) {
                        let totalP = doc.pageCount
                        if totalP > 0 {
                            meta.totalPages = totalP
                            for pIdx in stride(from: totalP - 1, through: 0, by: -1) {
                                guard !Task.isCancelled else { return }
                                if let page = doc.page(at: pIdx) {
                                    let hasUserAnnotations = page.annotations.contains { ann in
                                        guard let type = ann.type else { return false }
                                        return type != "Link" && type != "Widget" && type != "Popup"
                                    }
                                    if hasUserAnnotations {
                                        detectedMaxAnnotated = max(detectedMaxAnnotated, pIdx + 1)
                                        break
                                    }
                                }
                            }
                        }
                    }
                }

                // 2. Inspecter le sidecar Droopies (tracés PKDrawing, tampons, textes)
                if needsSidecarReconcile, let sidecar {
                    var sidecarMaxPage = 0
                    for (key, payload) in sidecar.pages {
                        guard let idx = Int(key) else { continue }
                        let hasContent: Bool = !payload.stamps.isEmpty
                            || !payload.texts.isEmpty
                            || (payload.drawingData.flatMap { try? PKDrawing(data: $0) }?.strokes.isEmpty == false)
                        if hasContent {
                            sidecarMaxPage = max(sidecarMaxPage, idx + 1)
                        }
                    }
                    if sidecarMaxPage > 0 {
                        detectedMaxAnnotated = max(detectedMaxAnnotated, sidecarMaxPage)
                    }
                }

                guard meta.totalPages > 0 else { continue }

                if detectedMaxAnnotated != meta.maxAnnotatedPage {
                    meta.maxAnnotatedPage = detectedMaxAnnotated
                }

                if meta.isEffectivelyCompleted {
                    if meta.isCompleted != true {
                        meta.isCompleted = true
                    }
                } else if meta.isCompleted == true {
                    meta.isCompleted = false
                }

                if existingMeta == nil || meta != existingMeta {
                    meta.lastModified = max(meta.lastModified, latestDiskDate)
                    updatedMetadata[scan.rawFileName] = meta
                }
            }

            guard !Task.isCancelled, !updatedMetadata.isEmpty else { return }
            let finalUpdates = updatedMetadata

            await MainActor.run {
                for (key, newMeta) in finalUpdates {
                    if let existing = self.evaluationsMetadata[key] {
                        if newMeta.maxAnnotatedPage >= existing.maxAnnotatedPage || newMeta.totalPages != existing.totalPages {
                            self.evaluationsMetadata[key] = newMeta
                        }
                    } else {
                        self.evaluationsMetadata[key] = newMeta
                    }
                }
            }

            // Sauvegarde asynchrone des métadonnées
            let metaToSave = await MainActor.run { self.evaluationsMetadata }
            try? await sm.saveEvaluationsMetadata(metaToSave)
        }
    }

    /// Sauvegarde les onglets ouverts en session
    private func saveOpenCorrectionSession() {
        let paths = openCorrectionScans.map { $0.path }
        UserDefaults.standard.set(paths, forKey: "droopies_open_correction_paths")
        if let active = activeCorrectionScan ?? lastActiveCorrectionScan {
            UserDefaults.standard.set(active.path, forKey: "droopies_active_correction_path")
        } else {
            UserDefaults.standard.removeObject(forKey: "droopies_active_correction_path")
        }
    }

    /// Restaure la session d'évaluation si disponible
    public func restoreOpenCorrectionSession(from availableScans: [StorageManager.ScanItem]) {
        guard openCorrectionScans.isEmpty else { return }
        let savedPaths = UserDefaults.standard.stringArray(forKey: "droopies_open_correction_paths") ?? []
        let activePath = UserDefaults.standard.string(forKey: "droopies_active_correction_path")

        var restored: [StorageManager.ScanItem] = []
        for path in savedPaths {
            let pathKey = URL(fileURLWithPath: path).lastPathComponent.precomposedStringWithCanonicalMapping.lowercased()
            if let scan = availableScans.first(where: { $0.path == path || $0.canonicalDocumentKey == pathKey }),
               !restored.contains(where: { $0.isSameDocument(as: scan) }) {
                restored.append(scan)
            }
        }
        if !restored.isEmpty {
            self.openCorrectionScans = restored
            if let activeP = activePath {
                let activeKey = URL(fileURLWithPath: activeP).lastPathComponent.precomposedStringWithCanonicalMapping.lowercased()
                if let matched = restored.first(where: { $0.path == activeP || $0.canonicalDocumentKey == activeKey }) {
                    self.lastActiveCorrectionScan = matched
                } else {
                    self.lastActiveCorrectionScan = restored.last ?? restored.first
                }
            } else {
                self.lastActiveCorrectionScan = restored.last ?? restored.first
            }
            // Choix 1 : Au démarrage de l'app, toujours atterrir sur la Mosaïque d'accueil.
            // La dernière évaluation reste disponible en un clic via le bouton "Reprendre" dans la toolbar.
            self.activeCorrectionScan = nil
        }
    }

    // MARK: - Flux de Distribution (3 étapes)
    public var distributionStep: Int = 1
    public var canProceedDistributionStep1: Bool = false
    public var proceedDistributionStep1Trigger: Int = 0
    public var canProceedDistributionStep2: Bool = false
    public var proceedDistributionStep2Trigger: Int = 0
    public var canDistributeStep3: Bool = false
    public var isDistributingStep3: Bool = false
    public var isDistributionCompletedStep3: Bool = false
    public var triggerDistributeStep3: Int = 0
    public var triggerStep3CopyGrades: Int = 0
    public var triggerStep3CopyStudentsAndGrades: Int = 0
    public var triggerStep3ExportCSV: Int = 0
    public var step3CopyFeedback: String? = nil

    // MARK: - Flux d'Import CSV (3 étapes)
    public var csvImportStep: Int = 1
    public var csvImportHasData: Bool = false
    public var csvImportStep2Valid: Bool = false
    public var csvImportSelectedCount: Int = 0
    public var isCSVImporting: Bool = false
    public var triggerCSVImportNextStep: Int = 0
    public var triggerCSVImportExecute: Int = 0

    // MARK: - Flux de Copie entre deux Clouds (4 étapes)
    public var cloudCopyStep: Int = 1
    public var cloudCopySourceValid: Bool = false
    public var cloudCopyTargetValid: Bool = false
    public var cloudCopyContentValid: Bool = false
    public var isCloudCopying: Bool = false
    public var isCloudCopyCompleted: Bool = false
    public var triggerCloudCopyExecute: Int = 0

    // État d'historique Undo / Redo unifié pour la barre supérieure
    public var canUndoCorrection: Bool = false
    public var canRedoCorrection: Bool = false
    public var undoCorrectionTrigger: Int = 0
    public var redoCorrectionTrigger: Int = 0

    public var currentRootFolderName: String {
        let clean = currentRootFolderPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return clean.isEmpty ? "Racine" : URL(fileURLWithPath: clean).lastPathComponent
    }

    
    // MARK: - Localisation Dynamique Réactive
    public func t(_ key: L10nKey) -> String {
        L10n.t(key, lang: settings.language)
    }

    public init(storageManager: StorageManager = StorageManager()) {
        self.storageManager = storageManager
        self.isOnline = NetworkMonitor.shared.isOnline
        if let configurable = storageManager.activeProvider as? any CloudAccountConfigurableProvider {
            self.currentRootFolderPath = configurable.rootFolderPath
        } else {
            self.currentRootFolderPath = UserDefaults.standard.string(forKey: "droopies_selected_folder")
                ?? UserDefaults.standard.string(forKey: "droopies_dropbox_root_path")
                ?? ""
        }

        self.evaluationsMetadata = storageManager.loadLocalEvaluationsMetadataSync()
        let localScans = storageManager.listLocalScansSync()
        self.availableScans = localScans
        self.restoreOpenCorrectionSession(from: localScans)

        // Écoute réactive des transitions réseau (Hors-Ligne <-> En Ligne)
        NetworkMonitor.shared.onStatusChange = { [weak self] online in
            Task { @MainActor in
                guard let self = self else { return }
                let wasOffline = !self.isOnline
                self.isOnline = online
                if online && wasOffline {
                    print("[AppState] 🟢 Retour de la connexion Internet détecté : Synchronisation des devoirs")
                    await self.refreshScans(forceCloud: true)
                }
            }
        }
    }

    // MARK: - Classes calculées dynamiquement
    public var classes: [ClassGroup] {
        ClassGroup.groupStudents(students)
    }

    public var selectedClass: ClassGroup? {
        guard let id = selectedClassId else { return classes.first }
        return classes.first { $0.id == id }
    }

    public var studentsInSelectedClass: [Student] {
        selectedClass?.students ?? students
    }

    // MARK: - Initialisation des données (Cache-First + Synchro unifiée)

    /// Indique si un cache local utilisable existe déjà pour un démarrage instantané sans attendre le réseau.
    public var hasUsableLocalCache: Bool {
        let fm = FileManager.default
        let hasEleves = fm.fileExists(atPath: storageManager.localURL(for: "Configuration/eleves.json").path)
        let hasSettings = fm.fileExists(atPath: storageManager.localURL(for: "Configuration/settings.json").path)
        return hasEleves || hasSettings
    }

    /// Charge instantanément les réglages, élèves, métadonnées et scans depuis le cache local (0 ms de latence réseau).
    @MainActor
    public func loadLocalCacheSnapshot() {
        if let localSettings = storageManager.loadLocalSettingsSync() {
            self.settings = localSettings
        }
        self.customStampsConfig = storageManager.loadLocalCustomStampsConfigSync()
        if let localStudents = storageManager.loadLocalStudentsSync() {
            self.students = localStudents
        }
        self.evaluationsMetadata = storageManager.loadLocalEvaluationsMetadataSync()
        let localScans = storageManager.listLocalScansSync()
        self.availableScans = localScans
        self.restoreOpenCorrectionSession(from: localScans)
        if selectedClassId == nil, let first = classes.first {
            self.selectedClassId = first.id
        }
        self.detectExternalPDFAnnotations()
    }

    @ObservationIgnored
    private var activeSplashSyncTask: Task<Void, Never>? = nil

    @MainActor
    private func applySyncResult(_ syncResult: SyncCycleResult) async {
        self.lastScansCloudCheck = Date()

        if syncResult.didUpdateConfig || students.isEmpty {
            if let localSettings = storageManager.loadLocalSettingsSync() {
                self.settings = localSettings
            }
            if let localStudents = storageManager.loadLocalStudentsSync() {
                self.students = localStudents
                if selectedClassId == nil, let first = classes.first {
                    self.selectedClassId = first.id
                }
            }
        }

        let updatedMeta = storageManager.loadLocalEvaluationsMetadataSync()
        if updatedMeta != self.evaluationsMetadata {
            self.evaluationsMetadata = updatedMeta
        }

        let freshList = (try? await storageManager.listLocalScans()) ?? self.availableScans
        let listChanged = freshList.map(\.path) != self.availableScans.map(\.path)
        self.availableScans = freshList
        self.cleanOrphanMetadata(existingRawFileNames: Set(freshList.map { $0.rawFileName }), forceWhenEmpty: true)

        if !syncResult.changedScanNames.isEmpty || listChanged {
            for scanName in syncResult.changedScanNames {
                let url = storageManager.localURL(for: "Evaluations/A corriger/\(scanName)")
                PDFThumbnailMemoryCache.shared.removeCache(for: url)
            }
            self.lastChangedScanNames = syncResult.changedScanNames
            self.scansRevision = UUID()
        }

        self.detectExternalPDFAnnotations()
    }

    /// Synchronisation complète exécutée pendant le SplashScreen (élèves, métadonnées, nouveaux PDF et miniatures).
    /// S'exécute dans une tâche dédiée portée par `AppState` afin de pouvoir continuer proprement en arrière-plan
    /// si l'utilisateur choisit d'ouvrir l'application en mode local sur un réseau lent.
    @MainActor
    public func performLaunchSplashSync(onProgress: (@Sendable (Double, String) -> Void)? = nil) async {
        guard isOnline, !(storageManager.activeProvider is LocalStorageProvider), storageManager.activeProvider.isConnected else {
            onProgress?(1.0, "Cache local prêt")
            return
        }

        if let existingTask = activeSplashSyncTask {
            await existingTask.value
            onProgress?(1.0, "Espace synchronisé et à jour")
            return
        }

        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            self.isCheckingScansCloud = true
            defer {
                self.isCheckingScansCloud = false
                self.activeSplashSyncTask = nil
            }

            // Si un cycle précédent vient tout juste de se terminer, attendre brièvement la libération du verrou
            for _ in 0..<10 where OfflineSyncEngine.shared.isSyncing {
                try? await Task.sleep(nanoseconds: 50_000_000)
            }

            let sm = self.storageManager
            let protectedNames: Set<String> = self.activeCorrectionScan.map { [$0.rawFileName] } ?? []

            let syncResult = await OfflineSyncEngine.shared.performSync(
                storageManager: sm,
                isOnline: true,
                protectedScanNames: protectedNames,
                deferHeavyPDFDownloads: false
            ) { fraction, label in
                onProgress?(fraction * 0.78, label)
            }

            await self.applySyncResult(syncResult)

            if self.shouldAutoSyncStudents(knownCloudDirs: syncResult.knownCloudDirs) {
                let studs = self.students
                if let updated = try? await sm.autoSyncAllStudents(
                    students: studs,
                    knownCloudDirs: syncResult.knownCloudDirs,
                    onProgress: { subProgress, stepText in
                        onProgress?(0.78 + (subProgress * 0.08), stepText)
                    }
                ) {
                    self.students = updated
                }
            }

            await self.prewarmScanThumbnails { subProgress, label in
                onProgress?(0.86 + (subProgress * 0.13), label)
            }

            onProgress?(1.0, "Espace synchronisé et à jour")
        }

        self.activeSplashSyncTask = task
        await task.value
    }

    /// Synchronise avec le Cloud en tâche de fond après ouverture de l'interface.
    @MainActor
    public func syncInBackgroundAfterLaunch(knownCloudDirsOverride: Set<String>? = nil) async {
        guard isOnline, !(storageManager.activeProvider is LocalStorageProvider) else { return }
        guard !isCheckingScansCloud else { return }

        // Si une tâche Splash vient tout juste d'être annulée par timeout, laisser le `defer` réinitialiser `isSyncing`
        for _ in 0..<10 where OfflineSyncEngine.shared.isSyncing {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }

        self.isCheckingScansCloud = true
        defer { self.isCheckingScansCloud = false }

        let sm = self.storageManager
        let protectedNames: Set<String> = activeCorrectionScan.map { [$0.rawFileName] } ?? []
        let syncResult = await OfflineSyncEngine.shared.performSync(
            storageManager: sm,
            isOnline: true,
            protectedScanNames: protectedNames,
            deferHeavyPDFDownloads: false
        )
        await applySyncResult(syncResult)

        let dirs = syncResult.knownCloudDirs ?? knownCloudDirsOverride
        if shouldAutoSyncStudents(knownCloudDirs: dirs) {
            let studs = self.students
            if let updated = try? await storageManager.autoSyncAllStudents(students: studs, knownCloudDirs: dirs) {
                self.students = updated
            }
        }
    }

    private func shouldAutoSyncStudents(knownCloudDirs: Set<String>?) -> Bool {
        guard !students.isEmpty else { return false }
        if students.contains(where: { $0.urlDropbox.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) {
            return true
        }
        if let knownCloudDirs {
            for student in students where !student.classe.isEmpty && !student.name.isEmpty {
                let cleanClass = Student.sanitizeFolderName(student.classe).lowercased()
                let folderPath = "evaluations/eleves/\(cleanClass)/\(student.folderName.lowercased())"
                if !knownCloudDirs.contains(folderPath) {
                    return true
                }
            }
        }
        return false
    }

    /// Charge les données (utilisé lors du premier démarrage sans cache, d'un changement de dossier ou d'un rechargement manuel).
    /// Exécute une seule passe de synchronisation unifiée sans double téléchargement.
    @MainActor
    public func loadInitialData(onProgress: (@Sendable (Double, String) -> Void)? = nil) async {
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }

        do {
            onProgress?(0.10, "Lecture du cache local...")
            loadLocalCacheSnapshot()

            if isOnline, !(storageManager.activeProvider is LocalStorageProvider), storageManager.activeProvider.isConnected {
                onProgress?(0.25, "Synchronisation intelligente avec le Cloud...")
                self.isCheckingScansCloud = true
                let sm = self.storageManager
                let protectedNames: Set<String> = activeCorrectionScan.map { [$0.rawFileName] } ?? []
                let syncResult = await OfflineSyncEngine.shared.performSync(
                    storageManager: sm,
                    isOnline: true,
                    protectedScanNames: protectedNames,
                    onProgress: { subFraction, subLabel in
                        onProgress?(0.25 + (subFraction * 0.40), subLabel)
                    }
                )
                self.isCheckingScansCloud = false
                self.lastScansCloudCheck = Date()

                onProgress?(0.65, "Mise à jour des données...")
                if let sets = storageManager.loadLocalSettingsSync() {
                    self.settings = sets
                } else {
                    self.settings = try await storageManager.loadSettings()
                }
                let loadedStamps = await storageManager.loadCustomStampsConfig()
                self.customStampsConfig = loadedStamps
                await storageManager.syncImportedStickersIfNeeded(loadedStamps.importedStickerFiles)

                if let studs = storageManager.loadLocalStudentsSync() {
                    self.students = studs
                } else {
                    self.students = try await storageManager.loadStudents()
                }

                self.evaluationsMetadata = storageManager.loadLocalEvaluationsMetadataSync()
                let freshList = (try? await storageManager.listLocalScans()) ?? storageManager.listLocalScansSync()
                self.availableScans = freshList
                self.cleanOrphanMetadata(existingRawFileNames: Set(freshList.map { $0.rawFileName }), forceWhenEmpty: true)

                if !syncResult.changedScanNames.isEmpty {
                    for scanName in syncResult.changedScanNames {
                        let url = storageManager.localURL(for: "Evaluations/A corriger/\(scanName)")
                        PDFThumbnailMemoryCache.shared.removeCache(for: url)
                    }
                    self.lastChangedScanNames = syncResult.changedScanNames
                    self.scansRevision = UUID()
                }

                self.detectExternalPDFAnnotations()

                if selectedClassId == nil, let first = classes.first {
                    self.selectedClassId = first.id
                }

                // Ne synchroniser les dossiers élèves que s'il manque un lien ou un dossier
                if shouldAutoSyncStudents(knownCloudDirs: syncResult.knownCloudDirs) {
                    let updated = try await storageManager.autoSyncAllStudents(
                        students: self.students,
                        knownCloudDirs: syncResult.knownCloudDirs
                    ) { subProgress, stepText in
                        let fraction = 0.70 + (subProgress * 0.30)
                        onProgress?(fraction, stepText)
                    }
                    self.students = updated
                }

                onProgress?(1.0, "Données synchronisées")
            } else {
                // Hors-ligne ou stockage local pur
                if let local = storageManager.activeProvider as? LocalStorageProvider {
                    let sets = try await storageManager.loadSettings()
                    let studs = try await storageManager.loadStudents()
                    self.settings = sets
                    self.students = studs
                    self.evaluationsMetadata = await storageManager.loadEvaluationsMetadata()
                    let list = (try? await storageManager.listLocalScans()) ?? []
                    self.availableScans = list
                    _ = local
                }
                if selectedClassId == nil, let first = classes.first {
                    self.selectedClassId = first.id
                }
                onProgress?(1.0, isOnline ? "Base de données initialisée" : "Mode Hors-Ligne activé • Données locales prêtes")
            }
        } catch {
            self.isCheckingScansCloud = false
            self.errorMessage = "Impossible de charger les données : \(error.localizedDescription)"
        }
    }

    /// Pré-génère et met en cache les miniatures page 0 (avec leurs annotations sidecar)
    /// pendant l'écran de démarrage pour un affichage instantané de la mosaïque.
    @MainActor
    public func prewarmScanThumbnails(onProgress: (@Sendable (Double, String) -> Void)? = nil) async {
        let scans = self.availableScans
        guard !scans.isEmpty else {
            onProgress?(1.0, "Aucune évaluation à préparer")
            return
        }

        let sm = self.storageManager
        let total = scans.count

        await Task.detached(priority: .userInitiated) {
            for (idx, scan) in scans.enumerated() {
                let fileURL = sm.localURL(for: scan.path)
                let label = "Préparation des miniatures (\(idx + 1)/\(total))..."
                onProgress?(Double(idx) / Double(total), label)

                if PDFThumbnailMemoryCache.shared.image(for: fileURL) != nil {
                    continue
                }
                let sidecarURL = sm.localURL(for: StorageManager.annotationsRelativePath(for: scan.rawFileName))
                if PDFThumbnailMemoryCache.shared.diskCached(for: fileURL, sidecarURL: sidecarURL) != nil {
                    continue
                }

                guard let doc = PDFDocument(url: fileURL), let page = doc.page(at: 0) else {
                    continue
                }
                let sidecar = sm.loadLocalAnnotationSidecarSync(for: scan.rawFileName)
                let page0Payload = sidecar?.pagePayload(for: 0)

                if let thumb = PDFEngine.shared.renderPageThumbnail(page: page, payload: page0Payload) {
                    PDFThumbnailMemoryCache.shared.setImage(thumb, for: fileURL)
                    PDFThumbnailMemoryCache.shared.setPageCount(doc.pageCount, for: fileURL)
                    PDFThumbnailMemoryCache.shared.saveToDisk(thumb, pageCount: doc.pageCount, for: fileURL, sidecarURL: sidecarURL)
                }
            }
            onProgress?(1.0, "Miniatures prêtes (\(total)/\(total))")
        }.value
    }

    /// Bascule de dossier source avec rafraîchissement réactif instantané de l'interface et des données
    @MainActor
    public func switchSourceFolder(to newPath: String) async {
        let clean = newPath.trimmingCharacters(in: .whitespacesAndNewlines)
        self.currentRootFolderPath = clean
        UserDefaults.standard.set(clean, forKey: "droopies_selected_folder")

        if let dropbox = storageManager.activeProvider as? DropboxStorageProvider {
            if dropbox.profileID == nil {
                UserDefaults.standard.set(clean, forKey: "droopies_dropbox_root_path")
            }
            dropbox.setRootFolderPath(clean)
        } else if let configurable = storageManager.activeProvider as? any CloudAccountConfigurableProvider {
            configurable.setRootFolderPath(clean)
        }
        CloudAccountStore.shared.syncActiveProfileRootFolder(clean)

        await resetLocalEnvironmentAndReload(
            transitionTitle: "Changement de dossier sur \(storageManager.activeProvider.providerType.displayName)",
            showTransitionOverlay: true
        )
    }

    /// Bascule ou réinitialise l'espace de démonstration 100 % local (isolé du cache Cloud réel).
    @MainActor
    public func enterDemoMode(
        reset: Bool = false,
        onProgress: (@Sendable (Double, String) -> Void)? = nil
    ) async throws {
        let demoURL = try await DemoDataGenerator.generateIfNeededOrReset(
            reset: reset,
            language: settings.language,
            preferredTheme: settings.preferredTheme,
            onProgress: onProgress
        )

        self.isDemoMode = true
        DemoDataGenerator.isDemoModeSaved = true

        let localProvider = LocalStorageProvider(rootURL: demoURL)
        storageManager.setProvider(localProvider)
        self.currentRootFolderPath = demoURL.lastPathComponent

        if reset {
            self.selectedClassId = nil
            self.currentEvaluation = nil
            self.openCorrectionScans = []
            self.activeCorrectionScan = nil
            self.lastActiveCorrectionScan = nil
            PDFThumbnailMemoryCache.shared.clearDiskCache()
        }

        self.students = storageManager.loadLocalStudentsSync() ?? []
        if let demoSettings = storageManager.loadLocalSettingsSync() {
            var merged = demoSettings
            merged.language = self.settings.language
            merged.preferredTheme = self.settings.preferredTheme
            self.settings = merged
        }
        self.evaluationsMetadata = storageManager.loadLocalEvaluationsMetadataSync()
        self.customStampsConfig = storageManager.loadLocalCustomStampsConfigSync()
        let list = (try? await storageManager.listLocalScans()) ?? storageManager.listLocalScansSync()
        self.availableScans = list
        self.scansRevision = UUID()
        if selectedClassId == nil, let first = classes.first {
            self.selectedClassId = first.id
        }
        await prewarmScanThumbnails { subProgress, label in
            onProgress?(0.85 + (subProgress * 0.14), label)
        }
        onProgress?(1.0, t(.splashEnvReady))
    }

    /// Bascule de fournisseur Cloud (ou de compte Cloud) et réinitialise le cache local associé
    @MainActor
    public func switchCloudProvider(
        to newProvider: StorageProvider,
        rootFolderPath: String? = nil,
        transitionTitle: String? = nil,
        showTransitionOverlay: Bool = true
    ) async {
        let isRealCloud = !(newProvider is LocalStorageProvider)
        if isRealCloud {
            self.isDemoMode = false
            DemoDataGenerator.isDemoModeSaved = false
        }

        let resolvedRoot = (rootFolderPath ?? (newProvider as? any CloudAccountConfigurableProvider)?.rootFolderPath ?? currentRootFolderPath)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        UserDefaults.standard.set(newProvider.providerType.rawValue, forKey: "droopies_selected_provider")
        UserDefaults.standard.set(resolvedRoot, forKey: "droopies_selected_folder")
        if let configurable = newProvider as? any CloudAccountConfigurableProvider {
            configurable.setRootFolderPath(resolvedRoot)
        }
        storageManager.setProvider(newProvider)
        self.currentRootFolderPath = resolvedRoot

        await resetLocalEnvironmentAndReload(
            transitionTitle: transitionTitle ?? "Chargement de votre espace \(newProvider.providerType.displayName)",
            showTransitionOverlay: showTransitionOverlay
        )
    }

    /// Recharge intégralement l'espace actif (nettoyage du cache local puis re-téléchargement Cloud + miniatures).
    @MainActor
    public func reloadActiveCloudEnvironment(
        onProgress: (@Sendable (Double, String) -> Void)? = nil
    ) async {
        await resetLocalEnvironmentAndReload(
            transitionTitle: nil,
            showTransitionOverlay: false,
            onProgress: onProgress
        )
    }

    @MainActor
    private func resetLocalEnvironmentAndReload(
        transitionTitle: String? = nil,
        showTransitionOverlay: Bool = true,
        onProgress: (@Sendable (Double, String) -> Void)? = nil
    ) async {
        let startTime = Date()
        let providerType = storageManager.activeProvider.providerType
        let cleanRoot = currentRootFolderPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let displayRoot = cleanRoot.isEmpty ? "/" : "/\(cleanRoot)"

        if showTransitionOverlay {
            self.cloudTransitionProviderType = providerType
            self.cloudTransitionTitle = transitionTitle ?? "Chargement de votre espace \(providerType.displayName)"
            switch providerType {
            case .googleDrive:
                self.cloudTransitionSubtitle = "Dossier : Mon Drive › Droopies › \(cleanRoot.isEmpty ? "Racine" : cleanRoot)"
            case .nextcloud:
                self.cloudTransitionSubtitle = "Dossier : Nextcloud › Droopies › \(cleanRoot.isEmpty ? "Racine" : cleanRoot)"
            default:
                self.cloudTransitionSubtitle = "Dossier : \(displayRoot)"
            }
            self.cloudTransitionProgress = 0.05
            self.cloudTransitionStepLabel = "Nettoyage du cache local..."
            self.isTransitioningCloudSpace = true
        }
        onProgress?(0.05, "Nettoyage du cache local…")

        defer {
            if showTransitionOverlay {
                self.isTransitioningCloudSpace = false
            }
        }

        // Réinitialiser l'état courant et vider le cache local lié à l'ancien dossier source / fournisseur
        self.selectedClassId = nil
        self.currentEvaluation = nil
        self.evaluationsMetadata = [:]
        self.availableScans = []
        self.openCorrectionScans = []
        self.activeCorrectionScan = nil
        self.lastActiveCorrectionScan = nil
        self.lastScansCloudCheck = nil
        OfflineSyncEngine.shared.resetSyncState(storageManager: storageManager)
        PDFThumbnailMemoryCache.shared.clearDiskCache()

        for cachedFile in [
            "Configuration/evaluations.json",
            "Configuration/Annotations",
            "Configuration/eleves.json",
            "Configuration/settings.json",
            "Configuration/Icone Portail.png",
            "Evaluations/A corriger"
        ] {
            try? await storageManager.localCacheProvider.deleteItem(at: cachedFile)
        }

        if showTransitionOverlay {
            self.cloudTransitionProgress = 0.14
            self.cloudTransitionStepLabel = "Vérification de l'arborescence Cloud..."
        }
        onProgress?(0.14, "Vérification de l'arborescence Cloud…")

        // Créer l'arborescence standard si elle n'existe pas encore
        try? await storageManager.ensureSourceFolderStructure()

        // Recharger immédiatement les élèves, réglages et métadonnées du nouveau dossier
        await loadInitialData { progress, label in
            let scaled = 0.15 + (progress * 0.70)
            onProgress?(scaled, label)
            guard showTransitionOverlay else { return }
            Task { @MainActor in
                self.cloudTransitionProgress = max(self.cloudTransitionProgress, scaled)
                self.cloudTransitionStepLabel = label
            }
        }

        if showTransitionOverlay {
            self.cloudTransitionProgress = max(self.cloudTransitionProgress, 0.86)
            self.cloudTransitionStepLabel = "Préparation des miniatures..."
        }
        onProgress?(0.86, "Préparation des miniatures…")

        await prewarmScanThumbnails { progress, label in
            let scaled = 0.86 + (progress * 0.13)
            onProgress?(scaled, label)
            guard showTransitionOverlay else { return }
            Task { @MainActor in
                self.cloudTransitionProgress = max(self.cloudTransitionProgress, scaled)
                self.cloudTransitionStepLabel = label
            }
        }

        onProgress?(1.0, "Espace prêt !")

        if showTransitionOverlay {
            let elapsed = Date().timeIntervalSince(startTime)
            if elapsed < 0.70 {
                try? await Task.sleep(nanoseconds: UInt64((0.70 - elapsed) * 1_000_000_000))
            }
            self.cloudTransitionProgress = 1.0
            self.cloudTransitionStepLabel = "Espace prêt !"
            try? await Task.sleep(nanoseconds: 180_000_000)

            let studentLabel = students.count <= 1 ? "élève" : "élèves"
            let evalLabel = availableScans.count <= 1 ? "évaluation" : "évaluations"
            self.cloudTransitionToastMessage = "Espace \(providerType.displayName) (\(displayRoot)) chargé • \(students.count) \(studentLabel), \(availableScans.count) \(evalLabel)"
            self.cloudTransitionToastRevision = UUID()
        }
    }

    // MARK: - Opérations Élèves

    @MainActor
    public func addStudent(_ student: Student) async throws {
        var newStudent = student
        let nextId = (students.map { $0.id }.max() ?? 0) + 1
        newStudent.id = nextId

        // 1. Ajout optimiste immédiat dans la liste pour un affichage instantané dans le tableau
        var updated = students
        updated.append(newStudent)
        self.students = updated
        try await storageManager.saveStudents(updated)

        // 2. Création asynchrone du dossier et du partage Cloud en tâche de fond (sans figer l'interface)
        Task { [weak self, newStudent] in
            guard let self = self else { return }
            let synced = (try? await self.storageManager.ensureSingleStudentFolder(newStudent)) ?? newStudent
            await MainActor.run {
                if let idx = self.students.firstIndex(where: { $0.id == newStudent.id }) {
                    self.students[idx] = synced
                }
            }
            try? await self.storageManager.saveStudents(self.students)
        }
    }

    @MainActor
    public func updateStudent(_ student: Student, oldStudent: Student? = nil) async throws {
        guard let index = students.firstIndex(where: { $0.id == student.id }) else { return }
        let previous = oldStudent ?? students[index]

        let hasNameOrClassChanged = !previous.classe.isEmpty && !previous.name.isEmpty &&
            (previous.classe != student.classe || previous.name != student.name)

        if hasNameOrClassChanged {
            let oldClassFolder = "Evaluations/Eleves/\(Student.sanitizeFolderName(previous.classe))"
            let oldPath = "\(oldClassFolder)/\(previous.folderName)"

            let newClassFolder = "Evaluations/Eleves/\(Student.sanitizeFolderName(student.classe))"
            let newPath = "\(newClassFolder)/\(student.folderName)"

            try? await storageManager.ensureSourceFolderStructure()
            try? await storageManager.activeProvider.createDirectory(at: newClassFolder)

            let oldExists = (try? await storageManager.activeProvider.itemExists(at: oldPath)) ?? false
            if oldExists {
                // Si la destination existe déjà (résidu vide d'un test ou conflit), la nettoyer
                let newExists = (try? await storageManager.activeProvider.itemExists(at: newPath)) ?? false
                if newExists {
                    let contents = (try? await storageManager.activeProvider.listContents(at: newPath)) ?? []
                    if contents.isEmpty {
                        try? await storageManager.activeProvider.deleteItem(at: newPath)
                    }
                }

                do {
                    try await storageManager.activeProvider.moveItem(from: oldPath, to: newPath)
                } catch {
                    print("Erreur déplacement de \(oldPath) vers \(newPath): \(error)")
                }
            } else {
                // Si l'ancien dossier n'existait pas physiquement, créer le nouveau
                try? await storageManager.activeProvider.createDirectory(at: newPath)
            }
        }

        // S'assurer que le dossier Cloud et son partage existent pour la nouvelle configuration
        let synced = (try? await storageManager.ensureSingleStudentFolder(student)) ?? student

        // Mise à jour de la liste réactive et persistance
        var updated = students
        if let idx = updated.firstIndex(where: { $0.id == student.id }) {
            updated[idx] = synced
        }
        self.students = updated
        try await storageManager.saveStudents(updated)
    }

    public func ensureStudentFolder(for student: Student) async throws -> Student {
        let synced = try await storageManager.ensureSingleStudentFolder(student)
        if let idx = students.firstIndex(where: { $0.id == student.id }) {
            var updated = students
            updated[idx] = synced
            try await storageManager.saveStudents(updated)
            self.students = updated
        }
        return synced
    }

    /// Synchronisation automatique continue en tâche de fond
    public func autoSyncMissingFoldersAndShares() async {
        guard !students.isEmpty else { return }
        let hasMissingShares = students.contains { $0.urlDropbox.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        if hasMissingShares {
            do {
                let updated = try await storageManager.autoSyncAllStudents(students: students)
                await MainActor.run {
                    self.students = updated
                }
            } catch {
                print("Erreur autoSyncMissingFoldersAndShares : \(error)")
            }
        }
    }

    public func deleteStudent(_ student: Student) async throws {
        isLoading = true
        defer { isLoading = false }

        var updated = students
        updated.removeAll { $0.id == student.id }
        try await storageManager.saveStudents(updated)
        self.students = updated

        // Supprimer également le dossier Cloud correspondant
        try? await storageManager.deleteStudentFolder(student)
    }

    public func deleteStudents(ids: Set<Int>) async throws {
        isLoading = true
        defer { isLoading = false }

        let toDelete = students.filter { ids.contains($0.id) }
        var updated = students
        updated.removeAll { ids.contains($0.id) }
        try await storageManager.saveStudents(updated)
        self.students = updated

        for s in toDelete {
            try? await storageManager.deleteStudentFolder(s)
        }
    }

    public func applyPasswords(_ newPasswords: [Int: String]) async throws {
        isLoading = true
        defer { isLoading = false }

        var updated = students
        for i in 0..<updated.count {
            if let p = newPasswords[updated[i].id] {
                updated[i].password = p
            }
        }
        try await storageManager.saveStudents(updated)
        self.students = updated
    }

    // MARK: - Génération des dossiers physiques manquants

    public func generateMissingFolders() async throws {
        isLoading = true
        defer { isLoading = false }
        let updated = try await storageManager.ensureStudentFolders(students: students)
        self.students = updated
    }

    // MARK: - Génération de mots de passe aléatoires

    public func generateRandomPasswords(for targetStudents: [Student]? = nil) async throws {
        isLoading = true
        defer { isLoading = false }

        let wordList = [
            "pomme", "cerise", "nuage", "soleil", "étoile", "bateau", "fusée",
            "plage", "forêt", "rivière", "fleur", "oiseau", "tigre", "panda",
            "koala", "dauphin", "arbre", "jardin", "musique", "livre", "stylo"
        ]

        var updated = students
        let targetIds = Set((targetStudents ?? students).map { $0.id })

        for i in 0..<updated.count {
            if targetIds.contains(updated[i].id) {
                let word = wordList.randomElement() ?? "classe"
                let number = Int.random(in: 10...99)
                updated[i].password = "\(word)\(number)"
            }
        }

        try await storageManager.saveStudents(updated)
        self.students = updated
    }
}
