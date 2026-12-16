//
//  Step1CorrectionStudioView.swift
//  Droopies
//
//  Étape 1 : Atelier de correction au stylet (Apple Pencil + PencilKit).
//  Architecture :
//  - Dashboard Mosaïque des Paquets (Évaluations à corriger et corrigées, synchro cloud, badges).
//  - Atelier Plein Écran immersif (.fullScreenCover) :
//      * Îlot 1 (Haut Gauche) : Bouton retour chevron + Onglets des paquets ouverts (sans extension .pdf, bouton croix de fermeture).
//      * Îlot 2 (Haut Centre) : 6 Outils avec popovers dédiés (Pastille couleur 6 disques, Stylet 5 arrêts + aperçu, Surligneur 3 fluos + largeurs, Texte 4 arrêts, Tampons pédagogiques en grille, Effaceur 5 arrêts).
//      * Îlot 3 (Haut Droite) : Annuler (Undo) et Rétablir (Redo) réactifs connectés à UndoManager.
//      * Toile interactive haute résolution au centre : zoom tactile 1.0x - 4.0x, double-tap zoom/reset, swipe horizontal pour changer de page, rejet de paume matériel (Apple Pencil exclusif).
//      * Bulle HUD Page en bas à droite ("3 / 48") avec fondu auto après 1.2s, clic pour ouvrir le ruban de navigation rapide.
//      * Ruban horizontal de prévisualisation miniature pour saut direct de page.
//

import SwiftUI
import PDFKit
import PencilKit
import UniformTypeIdentifiers
import CryptoKit
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

// MARK: - Modèles de Données Atelier

public enum CorrectionToolType: String, CaseIterable, Equatable {
    case pencil = "Stylet"
    case highlighter = "Surligneur"
    case text = "Texte"
    case stamp = "Tampon"
    case eraser = "Effaceur"
}

public enum EvaluationStatusFilter: String, CaseIterable, Identifiable {
    case all = "Toutes"
    case pending = "À corriger"
    case inProgress = "En cours"
    case completed = "Corrigées"

    public var id: String { rawValue }
}

private struct StudioColorOption: Identifiable {
    let id: String
    let name: String
    let color: Color
    let hex: String
}

private struct PencilWidthStop {
    let label: String
    let width: CGFloat
}

private struct FluoColorOption: Identifiable {
    let id: String
    let name: String
    let color: Color
    #if canImport(UIKit)
    let uiColor: UIColor
    #elseif canImport(AppKit)
    let nsColor: NSColor
    #endif
}

private struct TextSizeStop {
    let label: String
    let size: CGFloat
}

private struct EraserWidthStop {
    let label: String
    let width: CGFloat
}

// MARK: - Vue Principale : Step1CorrectionStudioView

public struct Step1CorrectionStudioView: View {
    @Bindable public var appState: AppState
    @Binding public var currentStep: Int
    public var onDistributeScan: ((StorageManager.ScanItem) -> Void)? = nil

    // État Mosaïque Dashboard
    private var availableScans: [StorageManager.ScanItem] { appState.availableScans }
    @State private var searchQuery: String = ""
    @State private var selectedClassFilter: String = "Toutes"
    @State private var selectedStatusFilter: EvaluationStatusFilter = .all
    @State private var showMarkedToast: String? = nil
    @State private var isLoadingScans: Bool = false
    @State private var importSuccessToast: String? = nil
    @State private var isDropTargeted: Bool = false
    @State private var scanPendingReset: StorageManager.ScanItem? = nil
    @State private var scanPendingDistribution: StorageManager.ScanItem? = nil
    @State private var processingScanId: String? = nil
    @State private var scanSyncStatuses: [String: ScanSyncStatus] = [:]
    @State private var isCheckingCloud: Bool = false
    @State private var thumbnailCacheVersion: UUID = UUID()
    @State private var thumbnailUpdateTask: Task<Void, Never>? = nil

    // MARK: - État Atelier de Correction Intégré (Non-Modal)
    @State private var pdfURL: URL? = nil
    @State private var pdfDocument: PDFDocument? = nil
    @State private var loadedScanName: String? = nil
    @State private var isLoadingStudioPDF: Bool = false
    @State private var showStudioLoadingOverlay: Bool = false
    @State private var studioLoadingTask: Task<Void, Never>? = nil
    @State private var studioLoadingDelayTask: Task<Void, Never>? = nil
    @State private var studioLoadToken: UUID = UUID()
    @State private var currentPageIndex: Int = 0
    @State private var currentDrawing: PKDrawing = PKDrawing()

    // Mémoire des annotations par paquet et par page (coordonnées canoniques PDF cropBox)
    @State private var scanDrawings: [String: [Int: PKDrawing]] = [:]
    @State private var scanStamps: [String: [Int: [PlacedStampItem]]] = [:]
    @State private var scanTexts: [String: [Int: [PlacedTextItem]]] = [:]
    @State private var sidecarSaveTasks: [String: Task<Void, Never>] = [:]
    @State private var dirtySidecarScans: Set<String> = []
    @State private var loadedSidecarTimestamps: [String: Date] = [:]

    // Moteur d'Historique Unifié (Pencil + Surligneur + Tampons + Textes)
    @State private var scanUndoStacks: [String: [CorrectionAction]] = [:]
    @State private var scanRedoStacks: [String: [CorrectionAction]] = [:]
    @State private var isPerformingUndoRedo: Bool = false

    // Outils actifs
    @State private var activeTool: CorrectionToolType = .pencil
    @State private var previousTool: CorrectionToolType = .pencil
    @State private var activeColor: Color = Color(hex: "EF4444") // Rouge par défaut
    @State private var pencilWidthIndex: Int = 1 // Fin (3.0 pt)
    @State private var highlighterColorIndex: Int = 0 // Jaune fluo
    @State private var highlighterWidthIndex: Int = 1 // Moyen (20 pt)
    @State private var textFontSizeIndex: Int = 1 // Moyen (16 pt)
    @State private var eraserWidthIndex: Int = 2 // Moyen (20 pt)

    // Popovers
    @State private var isPencilPopoverPresented: Bool = false
    @State private var isHighlighterPopoverPresented: Bool = false
    @State private var isTextPopoverPresented: Bool = false
    @State private var isStampPopoverPresented: Bool = false
    @State private var isEraserPopoverPresented: Bool = false

    // Dock vertical position & préférence gaucher/droitier
    @AppStorage("droopies_annotation_dock_on_right") private var isDockOnRight: Bool = false
    @State private var dockDragTranslationX: CGFloat = 0

    // Page HUD, Zoom & Barre de Progression / Scrubber
    @State private var isPageHUDVisible: Bool = false
    @State private var pageHUDTask: Task<Void, Never>? = nil
    @State private var canvasZoomScale: CGFloat = 1.0
    @State private var isScrubbingPages: Bool = false
    @State private var scrubPreviewPageIndex: Int = 0
    @State private var scrubVisualCenterX: CGFloat? = nil
    @State private var scrubDragOffsetX: CGFloat = 0
    @State private var didSnapToResume: Bool = false
    @State private var resumeSnapHapticTick: Int = 0
    @State private var isPencilDrawingActive: Bool = false
    @State private var pencilCooldownTask: Task<Void, Never>? = nil
    @FocusState private var isStudioFocused: Bool

    // Dialogue d'ajout / édition de texte
    @State private var newTextAlertPresented: Bool = false
    @State private var textAlertInput: String = ""
    @State private var editingTextId: UUID? = nil

    // Définitions des palettes et options d'outils
    private let studioColors: [StudioColorOption] = [
        StudioColorOption(id: "noir", name: "Noir", color: Color(hex: "1F2937"), hex: "1F2937"),
        StudioColorOption(id: "rouge", name: "Rouge", color: Color(hex: "EF4444"), hex: "EF4444"),
        StudioColorOption(id: "violet", name: "Violet", color: Color(hex: "8B5CF6"), hex: "8B5CF6"),
        StudioColorOption(id: "bleu", name: "Bleu", color: Color(hex: "3B82F6"), hex: "3B82F6"),
        StudioColorOption(id: "vert", name: "Vert", color: Color(hex: "10B981"), hex: "10B981"),
        StudioColorOption(id: "jaune", name: "Jaune", color: Color(hex: "F59E0B"), hex: "F59E0B")
    ]

    private let pencilStops: [PencilWidthStop] = [
        PencilWidthStop(label: "Très fin", width: 1.5),
        PencilWidthStop(label: "Fin", width: 3.0),
        PencilWidthStop(label: "Moyen", width: 5.0),
        PencilWidthStop(label: "Épais", width: 8.0),
        PencilWidthStop(label: "Très épais", width: 12.0)
    ]

    #if canImport(UIKit)
    private let fluoColors: [FluoColorOption] = [
        FluoColorOption(id: "jaune", name: "Jaune fluo", color: Color(hex: "FACC15"), uiColor: UIColor(red: 250/255, green: 204/255, blue: 21/255, alpha: 0.60)),
        FluoColorOption(id: "vert", name: "Vert fluo", color: Color(hex: "4ADE80"), uiColor: UIColor(red: 74/255, green: 222/255, blue: 128/255, alpha: 0.60)),
        FluoColorOption(id: "rose", name: "Rose fluo", color: Color(hex: "FB7185"), uiColor: UIColor(red: 251/255, green: 113/255, blue: 133/255, alpha: 0.60))
    ]
    #elseif canImport(AppKit)
    private let fluoColors: [FluoColorOption] = [
        FluoColorOption(id: "jaune", name: "Jaune fluo", color: Color(hex: "FACC15"), nsColor: NSColor(red: 250/255, green: 204/255, blue: 21/255, alpha: 0.60)),
        FluoColorOption(id: "vert", name: "Vert fluo", color: Color(hex: "4ADE80"), nsColor: NSColor(red: 74/255, green: 222/255, blue: 128/255, alpha: 0.60)),
        FluoColorOption(id: "rose", name: "Rose fluo", color: Color(hex: "FB7185"), nsColor: NSColor(red: 251/255, green: 113/255, blue: 133/255, alpha: 0.60))
    ]
    #endif

    private let highlighterWidths: [CGFloat] = [12.0, 20.0, 32.0]
    private let highlighterLabels: [String] = ["Fin (12pt)", "Moyen (20pt)", "Large (32pt)"]

    private let textStops: [TextSizeStop] = [
        TextSizeStop(label: "Petit", size: 13),
        TextSizeStop(label: "Moyen", size: 16),
        TextSizeStop(label: "Grand", size: 20),
        TextSizeStop(label: "Très grand", size: 26)
    ]

    private let eraserStops: [EraserWidthStop] = [
        EraserWidthStop(label: "Très fin", width: 20.0),
        EraserWidthStop(label: "Fin", width: 30.0),
        EraserWidthStop(label: "Moyen", width: 42.0),
        EraserWidthStop(label: "Épais", width: 56.0),
        EraserWidthStop(label: "Très épais", width: 70.0)
    ]

    private let availableStamps: [StampDefinition] = [
        StampDefinition(id: "excellent", title: "Excellent !", icon: "star.fill", bgHex: "10B981", fgHex: "FFFFFF"),
        StampDefinition(id: "tres_bien", title: "Très bien", icon: "hand.thumbsup.fill", bgHex: "3B82F6", fgHex: "FFFFFF"),
        StampDefinition(id: "soin", title: "Soin à revoir", icon: "exclamationmark.triangle.fill", bgHex: "F59E0B", fgHex: "FFFFFF"),
        StampDefinition(id: "calcul", title: "Erreur calcul", icon: "xmark.circle.fill", bgHex: "EF4444", fgHex: "FFFFFF"),
        StampDefinition(id: "justifier", title: "Justifier !", icon: "questionmark.circle.fill", bgHex: "8B5CF6", fgHex: "FFFFFF"),
        StampDefinition(id: "incomplet", title: "Incomplet", icon: "doc.text.badge.plus", bgHex: "EC4899", fgHex: "FFFFFF"),
        StampDefinition(id: "vu", title: "Vu 👀", icon: "eye.fill", bgHex: "64748B", fgHex: "FFFFFF"),
        StampDefinition(id: "note_max", title: "20 / 20", icon: "sparkles", bgHex: "D97706", fgHex: "FFFFFF")
    ]

    private func currentSyncStatus(for scan: StorageManager.ScanItem) -> ScanSyncStatus {
        if !appState.isOnline {
            return .offline
        }
        if let engineStatus = OfflineSyncEngine.shared.fileSyncStatuses[scan.name] {
            return engineStatus
        }
        if let localStatus = scanSyncStatuses[scan.name] {
            return localStatus
        }
        return .synced
    }

    public init(
        appState: AppState,
        currentStep: Binding<Int>,
        onDistributeScan: ((StorageManager.ScanItem) -> Void)? = nil
    ) {
        self.appState = appState
        self._currentStep = currentStep
        self.onDistributeScan = onDistributeScan

        let cached = appState.availableScans.isEmpty ? appState.storageManager.listLocalScansSync() : appState.availableScans
        var statuses: [String: ScanSyncStatus] = [:]
        for item in cached {
            statuses[item.name] = appState.isOnline ? .synced : .offline
        }
        self._scanSyncStatuses = State(initialValue: statuses)
        self._isCheckingCloud = State(initialValue: false)
    }

    private var totalPages: Int {
        pdfDocument?.pageCount ?? 0
    }

    // MARK: - Détection de Classe & Filtrage Mosaïque

    private func detectClass(from fileName: String) -> String? {
        let baseName = fileName.replacingOccurrences(of: ".pdf", with: "", options: [.caseInsensitive])
        let sortedClasses = appState.classes.sorted { $0.name.count > $1.name.count }

        for cls in sortedClasses {
            let rawName = cls.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !rawName.isEmpty else { continue }

            var variations: [String] = [
                rawName,
                rawName.replacingOccurrences(of: " ", with: "_"),
                rawName.replacingOccurrences(of: " ", with: "-"),
                rawName.replacingOccurrences(of: " ", with: "")
            ]

            if let regexNumLet = try? NSRegularExpression(pattern: "^(\\d+e)(\\d+|[A-Za-z])$", options: .caseInsensitive) {
                let range = NSRange(location: 0, length: rawName.utf16.count)
                if let match = regexNumLet.firstMatch(in: rawName, options: [], range: range) {
                    if let r1 = Range(match.range(at: 1), in: rawName),
                       let r2 = Range(match.range(at: 2), in: rawName) {
                        let part1 = String(rawName[r1])
                        let part2 = String(rawName[r2])
                        variations.append("\(part1) \(part2)")
                        variations.append("\(part1)_\(part2)")
                        variations.append("\(part1)-\(part2)")
                    }
                }
            }

            for variation in Set(variations) {
                let escaped = NSRegularExpression.escapedPattern(for: variation)
                let pattern = "(?i)(?:^|[\\s_\\-\\.\\[\\]()#])" + escaped + "(?:$|[\\s_\\-\\.\\[\\]()#])"
                if let regex = try? NSRegularExpression(pattern: pattern) {
                    let range = NSRange(location: 0, length: baseName.utf16.count)
                    if regex.firstMatch(in: baseName, options: [], range: range) != nil {
                        return cls.name
                    }
                }
            }
        }

        return nil
    }

    private func countForClass(_ className: String) -> Int {
        availableScans.filter { detectClass(from: $0.rawFileName) == className }.count
    }

    private var filteredEvaluations: [StorageManager.ScanItem] {
        var list = availableScans

        // 1. Filtre par recherche textuelle
        let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !query.isEmpty {
            list = list.filter {
                $0.cleanTitle.lowercased().contains(query) ||
                $0.name.lowercased().contains(query)
            }
        }

        // 2. Filtre par classe
        if selectedClassFilter != "Toutes" {
            list = list.filter { scan in
                detectClass(from: scan.rawFileName) == selectedClassFilter
            }
        }

        // 3. Filtre par statut
        switch selectedStatusFilter {
        case .all:
            break
        case .pending:
            list = list.filter { scan in
                let meta = appState.evaluationsMetadata[scan.rawFileName]
                let isEffectivelyDone = meta?.isEffectivelyCompleted == true
                let percent = meta?.progressPercent ?? 0
                let hasAnnotation = (meta?.maxAnnotatedPage ?? 0) > 0
                return !isEffectivelyDone && percent == 0 && !hasAnnotation
            }
        case .inProgress:
            list = list.filter { scan in
                let meta = appState.evaluationsMetadata[scan.rawFileName]
                let isEffectivelyDone = meta?.isEffectivelyCompleted == true
                let percent = meta?.progressPercent ?? 0
                let hasAnnotation = (meta?.maxAnnotatedPage ?? 0) > 0
                return !isEffectivelyDone && (percent > 0 || hasAnnotation)
            }
        case .completed:
            list = list.filter { scan in
                let meta = appState.evaluationsMetadata[scan.rawFileName]
                return meta?.isEffectivelyCompleted == true
            }
        }

        // Tri alphabétique naturel (style Finder, ex. DS 2 avant DS 10)
        return list.sorted {
            $0.cleanTitle.localizedStandardCompare($1.cleanTitle) == .orderedAscending
        }
    }

    private var responsiveGridColumns: [GridItem] {
        [GridItem(.adaptive(minimum: 220, maximum: 270), spacing: 16)]
    }

    // MARK: - Vue Principale (Mosaïque ou Atelier Intégré)

    public var body: some View {
        ZStack {
            Group {
                if let activeScan = appState.activeCorrectionScan, let doc = pdfDocument {
                    // MARK: - Atelier de Correction Intégré (Non-modal)
                    activeGradingStudioView(scan: activeScan, document: doc)
                } else if appState.activeCorrectionScan != nil {
                    // État de chargement initial lors d'une restauration de session
                    VStack(spacing: 14) {
                        ProgressView()
                            .controlSize(.large)
                        Text("Chargement de la copie...")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundColor(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    // MARK: - Page d'Accueil : Mosaïque des Paquets de Copies
                    correctionHomeDashboardView
                }
            }
            .blur(radius: showStudioLoadingOverlay ? 8 : 0)
            .allowsHitTesting(!isLoadingStudioPDF)

            if showStudioLoadingOverlay {
                Color.primary.opacity(0.04)
                    .ignoresSafeArea()
                    .contentShape(Rectangle())

                VStack(spacing: 14) {
                    ProgressView()
                        .controlSize(.large)
                        .tint(.blue)

                    VStack(spacing: 4) {
                        Text("Chargement de la copie...")
                            .font(.system(size: 14.5, weight: .bold, design: .rounded))
                            .foregroundColor(.primary)

                        Text("Préparation du document et des annotations")
                            .font(.system(size: 12))
                            .foregroundColor(.secondary)
                            .multilineTextAlignment(.center)
                    }
                }
                .padding(.horizontal, 28)
                .padding(.vertical, 22)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .stroke(Color.primary.opacity(0.10), lineWidth: 1)
                )
                .shadow(color: .black.opacity(0.12), radius: 20, x: 0, y: 8)
                .transition(.opacity.combined(with: .scale(scale: 0.96)))
                .zIndex(40)
            }

            // Toast de confirmation d'importation
            if let toast = importSuccessToast {
                VStack {
                    Spacer()
                    HStack(spacing: 8) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundColor(.green)
                        Text(toast)
                            .font(.system(size: 13, weight: .semibold))
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(Capsule().fill(.ultraThinMaterial))
                    .overlay(Capsule().stroke(Color.primary.opacity(0.12), lineWidth: 1))
                    .shadow(color: .black.opacity(0.18), radius: 10, y: 5)
                    .padding(.bottom, 80)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }
                .zIndex(50)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: showStudioLoadingOverlay)
        .task {
            for scan in appState.availableScans {
                self.scanSyncStatuses[scan.name] = OfflineSyncEngine.shared.fileSyncStatuses[scan.name] ?? (appState.isOnline ? .synced : .offline)
            }
            self.isCheckingCloud = appState.isCheckingScansCloud
            if let active = appState.activeCorrectionScan,
               !isLoadingStudioPDF,
               (loadedScanName != active.name || pdfDocument == nil) {
                loadScanPDF(active)
            }
        }
        .onChange(of: appState.scansRevision) { _, _ in
            self.thumbnailCacheVersion = UUID()
            for scan in appState.availableScans {
                self.scanSyncStatuses[scan.name] = OfflineSyncEngine.shared.fileSyncStatuses[scan.name] ?? (appState.isOnline ? .synced : .offline)
            }
            if let active = appState.activeCorrectionScan,
               !self.dirtySidecarScans.contains(active.name),
               appState.lastChangedScanNames.contains(active.rawFileName),
               let localSidecar = appState.storageManager.loadLocalAnnotationSidecarSync(for: active.rawFileName) {
                let currentLoaded = self.loadedSidecarTimestamps[active.name] ?? .distantPast
                if localSidecar.lastModified > currentLoaded.addingTimeInterval(1) {
                    self.applySidecar(localSidecar, for: active)
                    if self.loadedScanName == active.name {
                        self.currentDrawing = self.scanDrawings[active.name]?[self.currentPageIndex] ?? PKDrawing()
                    }
                }
            }
        }
        .onChange(of: appState.isCheckingScansCloud) { _, checking in
            self.isCheckingCloud = checking
            if !checking {
                for scan in appState.availableScans {
                    self.scanSyncStatuses[scan.name] = OfflineSyncEngine.shared.fileSyncStatuses[scan.name] ?? (appState.isOnline ? .synced : .offline)
                }
            }
        }
        .onChange(of: appState.importToastRevision) { _, _ in
            if let message = appState.lastImportToastMessage {
                self.importSuccessToast = message
                DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) {
                    if self.importSuccessToast == message {
                        self.importSuccessToast = nil
                    }
                }
            }
        }
        .onChange(of: appState.activeCorrectionScan) { oldScan, newScan in
            let sameDoc: Bool
            switch (oldScan, newScan) {
            case (.none, .none):
                sameDoc = true
            case let (.some(lhs), .some(rhs)):
                sameDoc = lhs.isSameDocument(as: rhs)
            default:
                sameDoc = false
            }

            if !sameDoc {
                if let newScan = newScan {
                    if loadedScanName?.precomposedStringWithCanonicalMapping.lowercased() == newScan.canonicalDocumentKey,
                       pdfDocument != nil {
                        syncUndoRedoState()
                        return
                    }
                    saveCurrentDrawing(for: oldScan)
                    if let oldScan { flushSidecarSave(for: oldScan) }
                    loadScanPDF(newScan, activateAfterLoad: false)
                    triggerPageHUD()
                } else {
                    studioLoadingTask?.cancel()
                    studioLoadingDelayTask?.cancel()
                    isLoadingStudioPDF = false
                    showStudioLoadingOverlay = false
                    saveCurrentDrawing(for: oldScan)
                    if let oldScan { flushSidecarSave(for: oldScan) }
                    loadedScanName = nil
                    pdfDocument = nil
                    pdfURL = nil
                    appState.canUndoCorrection = false
                    appState.canRedoCorrection = false
                }
            }
        }
        .onDisappear {
            if let active = appState.activeCorrectionScan {
                saveCurrentDrawing(for: active)
                flushSidecarSave(for: active)
            }
        }
        .onChange(of: appState.undoCorrectionTrigger) { _, _ in
            performUndo()
        }
        .onChange(of: appState.redoCorrectionTrigger) { _, _ in
            performRedo()
        }
        .onChange(of: appState.isOnline) { _, online in
            if !online {
                for scan in appState.availableScans {
                    self.scanSyncStatuses[scan.name] = .offline
                }
            }
        }
        .fileImporter(
            isPresented: $appState.showPDFImporter,
            allowedContentTypes: [.pdf],
            allowsMultipleSelection: true
        ) { result in
            switch result {
            case .success(let urls):
                handleImportedPDFs(urls)
            case .failure(let error):
                appState.errorMessage = "Erreur d'importation : \(error.localizedDescription)"
            }
        }
        .alert(
            "Réinitialiser la progression ?",
            isPresented: Binding(
                get: { scanPendingReset != nil },
                set: { if !$0 { scanPendingReset = nil } }
            ),
            presenting: scanPendingReset
        ) { scan in
            Button("Réinitialiser", role: .destructive) {
                let target = scan
                scanPendingReset = nil
                appState.resetEvaluationProgress(for: target.rawFileName)
            }
            Button("Annuler", role: .cancel) {
                scanPendingReset = nil
            }
        } message: { scan in
            Text("Voulez-vous remettre à zéro la progression de correction pour « \(scan.cleanTitle) » ?")
        }
        .alert(
            "Distribuer cette évaluation ?",
            isPresented: Binding(
                get: { scanPendingDistribution != nil },
                set: { if !$0 { scanPendingDistribution = nil } }
            ),
            presenting: scanPendingDistribution
        ) { scan in
            Button("Distribuer") {
                let target = scan
                scanPendingDistribution = nil
                onDistributeScan?(target)
            }
            Button("Annuler", role: .cancel) {
                scanPendingDistribution = nil
            }
        } message: { scan in
            Text("Voulez-vous passer à la distribution des copies pour « \(scan.cleanTitle) » ?")
        }
    }

    // MARK: - 0. Page d'Accueil Mosaïque (Dashboard Épuré 100% HIG avec Barre de Filtre)

    private var correctionHomeDashboardView: some View {
        GeometryReader { geometry in
            let isCompact = geometry.size.width < 960

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    // MARK: - Barre de Filtre Unifiée : Recherche, Classes & Statut
                    evaluationsFilterBar(isCompact: isCompact)
                        .padding(.horizontal, 24)
                        #if os(iOS)
                        .padding(.top, 8)
                        #else
                        .padding(.top, 12)
                        #endif

                    if availableScans.isEmpty {
                        VStack(spacing: 14) {
                            Image(systemName: "doc.badge.plus")
                                .font(.system(size: 44))
                                .foregroundColor(.secondary)
                            Text("Aucune évaluation disponible")
                                .font(.title3.bold())
                                .foregroundColor(.primary)
                            Text("Importez un document PDF de copies ou synchronisez votre dossier Cloud.")
                                .font(.subheadline)
                                .foregroundColor(.secondary)
                        }
                        .padding(48)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else if filteredEvaluations.isEmpty {
                        VStack(spacing: 12) {
                            Image(systemName: "line.3.horizontal.decrease.circle")
                                .font(.system(size: 40))
                                .foregroundColor(.secondary.opacity(0.4))
                            Text("Aucune évaluation trouvée")
                                .font(.headline)
                                .foregroundColor(.primary)
                            Text("Aucun devoir ne correspond à votre recherche ou aux filtres sélectionnés.")
                                .font(.subheadline)
                                .foregroundColor(.secondary)

                            Button("Réinitialiser les filtres") {
                                withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
                                    searchQuery = ""
                                    selectedClassFilter = "Toutes"
                                    selectedStatusFilter = .all
                                }
                            }
                            .buttonStyle(.bordered)
                            .clipShape(Capsule())
                            .padding(.top, 4)
                        }
                        .padding(48)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        LazyVGrid(columns: responsiveGridColumns, spacing: 20) {
                            ForEach(filteredEvaluations) { scan in
                                EvaluationScanCard(
                                    scan: scan,
                                    metadata: appState.evaluationsMetadata[scan.rawFileName],
                                    fileURL: appState.storageManager.localURL(for: scan.path),
                                    sidecarURL: appState.storageManager.localURL(for: StorageManager.annotationsRelativePath(for: scan.rawFileName)),
                                    isProcessing: processingScanId == scan.name,
                                    syncStatus: currentSyncStatus(for: scan),
                                    updateToken: thumbnailCacheVersion,
                                    onOpen: {
                                        openScanInStudio(scan)
                                    },
                                    onReset: {
                                        scanPendingReset = scan
                                    },
                                    onDistribute: {
                                        scanPendingDistribution = scan
                                    }
                                )
                            }
                        }
                        .padding(.horizontal, 24)
                        .padding(.bottom, 24)
                    }
                }
            }
            .refreshable {
                await refreshAvailableScans(autoSelectFirst: false, forceCloud: true)
            }
            .background(Color.clear)
            .overlay {
                if isDropTargeted {
                    ZStack {
                        RoundedRectangle(cornerRadius: 20, style: .continuous)
                            .fill(.ultraThinMaterial.opacity(0.85))
                            .overlay(
                                RoundedRectangle(cornerRadius: 20, style: .continuous)
                                    .strokeBorder(Color.blue, style: StrokeStyle(lineWidth: 2.5, dash: [8, 6]))
                            )
                        VStack(spacing: 10) {
                            Image(systemName: "arrow.down.doc.fill")
                                .font(.system(size: 36, weight: .semibold))
                                .foregroundColor(.blue)
                            Text("Déposez vos copies PDF ici pour les importer")
                                .font(.headline.bold())
                                .foregroundColor(.primary)
                        }
                    }
                    .padding(16)
                    .allowsHitTesting(false)
                    .transition(.opacity)
                }
            }
            .animation(.easeInOut(duration: 0.15), value: isDropTargeted)
            .onDrop(of: [UTType.fileURL, UTType.pdf], isTargeted: $isDropTargeted) { providers in
                handleDroppedPDFProviders(providers)
            }
        }
    }

    // MARK: - Barre Unifiée : Recherche, Filtre Classes & Statut (Style A : Segmented)

    private func evaluationsFilterBar(isCompact: Bool) -> some View {
        HStack(spacing: 10) {
            // MARK: - 1. Champ de Recherche à gauche
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .foregroundColor(.secondary)
                    .font(.system(size: 13))
                TextField(isCompact ? "Rechercher..." : "Rechercher une évaluation...", text: $searchQuery)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13))
                if !searchQuery.isEmpty {
                    Button {
                        searchQuery = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundColor(.secondary)
                            .font(.system(size: 12))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 6)
            .background(Color.primary.opacity(0.06))
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .frame(width: isCompact ? 160 : 220)

            Divider()
                .frame(height: 18)
                .opacity(0.4)

            // MARK: - 2. Sélecteur de classes (Capsules en paysage, Menu compact en portrait)
            if isCompact && appState.classes.count > 3 {
                Menu {
                    Button {
                        selectedClassFilter = "Toutes"
                    } label: {
                        HStack {
                            Text("Toutes les classes (\(availableScans.count))")
                            if selectedClassFilter == "Toutes" {
                                Image(systemName: "checkmark")
                            }
                        }
                    }

                    Divider()

                    ForEach(appState.classes) { group in
                        let count = countForClass(group.name)
                        Button {
                            selectedClassFilter = group.name
                        } label: {
                            HStack {
                                Text("\(group.name) (\(count))")
                                if selectedClassFilter == group.name {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "line.3.horizontal.decrease.circle")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundColor(.blue)

                        let currentCount = selectedClassFilter == "Toutes" ? availableScans.count : countForClass(selectedClassFilter)
                        Text(selectedClassFilter == "Toutes" ? "Toutes les classes" : "Classe : \(selectedClassFilter)")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundColor(.primary)

                        Text("\(currentCount)")
                            .font(.system(size: 11, weight: .bold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.blue.opacity(0.15))
                            .foregroundColor(.blue)
                            .clipShape(Capsule())

                        Image(systemName: "chevron.up.chevron.down")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundColor(.secondary)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(Color.primary.opacity(0.06))
                    .clipShape(Capsule())
                }
                .buttonStyle(.plain)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        classFilterChip(title: "Toutes", count: availableScans.count)

                        ForEach(appState.classes) { group in
                            classFilterChip(title: group.name, count: countForClass(group.name))
                        }
                    }
                    .padding(.vertical, 4)
                }
            }

            Spacer(minLength: 4)

            // MARK: - 3. Filtre de Statut (Style A : Picker Segmenté HIG)
            Picker("Statut", selection: $selectedStatusFilter) {
                ForEach(EvaluationStatusFilter.allCases) { status in
                    Text(status.rawValue).tag(status)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: isCompact ? 280 : 320)
        }
    }

    @ViewBuilder
    private func classFilterChip(title: String, count: Int) -> some View {
        let isSelected = selectedClassFilter == title
        Button {
            withAnimation(.spring(response: 0.25, dampingFraction: 0.8)) {
                selectedClassFilter = title
            }
        } label: {
            HStack(spacing: 6) {
                Text(title)
                    .fontWeight(isSelected ? .bold : .medium)
                Text("\(count)")
                    .font(.caption2)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(isSelected ? Color.white.opacity(0.3) : Color.secondary.opacity(0.15))
                    .clipShape(Capsule())
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(isSelected ? Color.blue : Color.primary.opacity(0.06))
            .foregroundColor(isSelected ? .white : .primary)
            .clipShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    // MARK: - ==========================================
    // MARK: - ATELIER DE CORRECTION INTÉGRÉ (NON-MODAL)
    // MARK: - ==========================================

    @ViewBuilder
    private func activeGradingStudioView(scan: StorageManager.ScanItem, document: PDFDocument) -> some View {
        ZStack {
            // 1. Toile Interactive PDF + Stylet Apple Pencil + Zoom tactile
            GeometryReader { canvasGeo in
                InteractivePDFCanvasView(
                    document: document,
                    pageIndex: currentPageIndex,
                    drawing: $currentDrawing,
                    zoomScale: $canvasZoomScale,
                    tool: activeTool,
                    activeColor: activeColor,
                    pencilWidth: pencilStops[pencilWidthIndex].width,
                    highlighterColor: fluoColors[highlighterColorIndex].color,
                    highlighterWidth: highlighterWidths[highlighterWidthIndex],
                    eraserWidth: eraserStops[eraserWidthIndex].width,
                    stamps: currentStampsForActivePage,
                    texts: currentTextsForActivePage,
                    isPerformingUndoRedo: isPerformingUndoRedo,
                    onStrokeFinished: { oldDrawing, newDrawing in
                        recordAction(.strokeDrawing(pageIndex: currentPageIndex, oldDrawing: oldDrawing, newDrawing: newDrawing))
                        currentDrawing = newDrawing
                        saveCurrentDrawing()
                        scheduleSidecarSave(for: scan)
                        appState.updateEvaluationProgress(for: scan.rawFileName, annotatedPage: currentPageIndex + 1, totalPages: totalPages)
                    },
                    onUpdateStamp: { updated, oldX, oldY in
                        if abs(oldX - CGFloat(updated.xRatio)) > 0.001 || abs(oldY - CGFloat(updated.yRatio)) > 0.001 {
                            recordAction(.moveStamp(pageIndex: currentPageIndex, id: updated.id, fromX: oldX, fromY: oldY, toX: CGFloat(updated.xRatio), toY: CGFloat(updated.yRatio)))
                        }
                        updatePlacedStamp(updated)
                    },
                    onDeleteStamp: { stampId in
                        deletePlacedStamp(id: stampId)
                    },
                    onUpdateText: { updated, oldX, oldY in
                        if abs(oldX - CGFloat(updated.xRatio)) > 0.001 || abs(oldY - CGFloat(updated.yRatio)) > 0.001 {
                            recordAction(.moveText(pageIndex: currentPageIndex, id: updated.id, fromX: oldX, fromY: oldY, toX: CGFloat(updated.xRatio), toY: CGFloat(updated.yRatio)))
                        }
                        updatePlacedText(updated)
                    },
                    onDeleteText: { textId in
                        deletePlacedText(id: textId)
                    },
                    onTapText: { item in
                        textAlertInput = item.text
                        editingTextId = item.id
                        newTextAlertPresented = true
                    },
                    onNextPage: {
                        if currentPageIndex < totalPages - 1 {
                            changePage(to: currentPageIndex + 1)
                        }
                    },
                    onPreviousPage: {
                        if currentPageIndex > 0 {
                            changePage(to: currentPageIndex - 1)
                        }
                    },
                    onPencilDoubleTap: {
                        handlePencilDoubleTap()
                    },
                    onPencilDrawingActiveChanged: { isActive in
                        handlePencilDrawingActiveChanged(isActive)
                    },
                    viewportSize: canvasGeo.size
                )
            }
            .ignoresSafeArea(edges: [.horizontal, .bottom])
            .onChange(of: activeTool) { oldTool, newTool in
                if oldTool != newTool {
                    previousTool = oldTool
                }
            }
            .onChange(of: currentDrawing) { _, newDrawing in
                guard currentPageIndex == 0, let url = pdfURL else { return }
                schedulePage0ThumbnailUpdate(doc: document, url: url, drawing: newDrawing)
            }

            // 2. Dock Vertical d'Annotation Flottant (Liquid Glass, déplaçable Gauche ↔ Droite)
            verticalAnnotationDock

            // 3. Barre de progression & navigation rapide pleine largeur + Contrôle de Zoom
            bottomNavigationAndZoomOverlay(scan: scan, document: document)
        }
        .focusable()
        .focusEffectDisabled()
        .focused($isStudioFocused)
        .onAppear {
            isStudioFocused = true
        }
        .onChange(of: loadedScanName) { _, _ in
            isStudioFocused = true
            cancelPageScrub()
        }
        .onKeyPress(phases: .down) { press in
            guard !newTextAlertPresented else { return .ignored }
            if press.modifiers.contains(.command) {
                switch press.characters {
                case "=", "+":
                    withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
                        canvasZoomScale = min(4.0, (canvasZoomScale + 0.25))
                    }
                    return .handled
                case "-":
                    withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
                        let next = max(1.0, canvasZoomScale - 0.25)
                        canvasZoomScale = (next < 1.03) ? 1.0 : next
                    }
                    return .handled
                case "0":
                    withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
                        canvasZoomScale = 1.0
                    }
                    return .handled
                default:
                    break
                }
            }
            switch press.key {
            case .rightArrow, .downArrow, .pageDown, .space:
                if currentPageIndex < totalPages - 1 {
                    changePage(to: currentPageIndex + 1)
                }
                return .handled
            case .leftArrow, .upArrow, .pageUp:
                if currentPageIndex > 0 {
                    changePage(to: currentPageIndex - 1)
                }
                return .handled
            case .escape:
                if isScrubbingPages {
                    cancelPageScrub()
                    return .handled
                }
                return .ignored
            default:
                return .ignored
            }
        }
        .alert(editingTextId == nil ? "Nouvelle annotation texte" : "Modifier l'annotation", isPresented: $newTextAlertPresented) {
            TextField("Votre remarque ou note...", text: $textAlertInput)
            Button(editingTextId == nil ? "Ajouter sur la copie" : "Valider") {
                let trimmed = textAlertInput.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    if let editId = editingTextId {
                        updateTextContent(id: editId, newText: trimmed)
                    } else {
                        addTextAnnotation(trimmed)
                    }
                }
                textAlertInput = ""
                editingTextId = nil
            }
            Button("Annuler", role: .cancel) {
                textAlertInput = ""
                editingTextId = nil
            }
        }
    }

    private func handlePencilDoubleTap() {
        #if canImport(UIKit)
        switch UIPencilInteraction.preferredTapAction {
        case .ignore:
            return
        case .switchEraser:
            toggleToolWithEraser()
        case .switchPrevious:
            let target = (previousTool == activeTool) ? .pencil : previousTool
            switchActiveTool(to: target)
        case .showColorPalette:
            closeAllToolPopovers()
            if activeTool == .highlighter {
                isHighlighterPopoverPresented.toggle()
            } else {
                if activeTool != .pencil { activeTool = .pencil }
                isPencilPopoverPresented.toggle()
            }
        case .showInkAttributes:
            closeAllToolPopovers()
            if activeTool == .highlighter {
                isHighlighterPopoverPresented.toggle()
            } else if activeTool == .eraser {
                isEraserPopoverPresented.toggle()
            } else {
                isPencilPopoverPresented.toggle()
            }
        case .showContextualPalette:
            closeAllToolPopovers()
            if activeTool == .highlighter {
                isHighlighterPopoverPresented.toggle()
            } else {
                if activeTool != .pencil { activeTool = .pencil }
                isPencilPopoverPresented.toggle()
            }
        case .runSystemShortcut:
            return
        @unknown default:
            toggleToolWithEraser()
        }
        #else
        toggleToolWithEraser()
        #endif
    }

    private func toggleToolWithEraser() {
        if activeTool == .eraser {
            let restore = (previousTool == .eraser) ? .pencil : previousTool
            switchActiveTool(to: restore)
        } else {
            switchActiveTool(to: .eraser)
        }
    }

    private func switchActiveTool(to newTool: CorrectionToolType) {
        closeAllToolPopovers()
        guard newTool != activeTool else { return }
        withAnimation(.spring(response: 0.2, dampingFraction: 0.85)) {
            activeTool = newTool
        }
    }

    private func closeAllToolPopovers() {
        isPencilPopoverPresented = false
        isHighlighterPopoverPresented = false
        isTextPopoverPresented = false
        isStampPopoverPresented = false
        isEraserPopoverPresented = false
    }

    // MARK: - Dock Vertical d'Annotations Flottant (Liquid Glass & Draggable)

    private var verticalAnnotationDock: some View {
        HStack {
            if isDockOnRight {
                Spacer()
            }

            VStack(spacing: 7) {
                // Poignée de déplacement et bouton bascule Gauche/Droite
                dockFlipHandle

                Divider()
                    .frame(width: 24)
                    .opacity(0.3)

                // 1. Stylet (1 clic = activer, pastille couleur dépliée dessous = réglages Couleur + Épaisseur)
                VStack(spacing: 6) {
                    Button {
                        switchActiveTool(to: .pencil)
                    } label: {
                        PDFExpertPenIcon(inkColor: activeColor)
                            .frame(width: 32, height: 32)
                    }
                    .buttonStyle(.plain)
                    .help("Stylet")

                    if activeTool == .pencil {
                        Button {
                            closeAllToolPopovers()
                            isPencilPopoverPresented.toggle()
                        } label: {
                            Circle()
                                .fill(activeColor)
                                .frame(width: 20, height: 20)
                                .overlay(
                                    Circle().stroke(Color.white.opacity(0.9), lineWidth: 2)
                                )
                                .shadow(color: activeColor.opacity(0.4), radius: 2.5, y: 1)
                        }
                        .buttonStyle(.plain)
                        .help("Couleur et épaisseur du stylet")
                        .transition(.scale(scale: 0.6).combined(with: .opacity))
                        .popover(isPresented: $isPencilPopoverPresented, arrowEdge: isDockOnRight ? .trailing : .leading) {
                            pencilPopoverContent
                        }
                    }
                }
                .padding(.vertical, activeTool == .pencil ? 5 : 0)
                .padding(.horizontal, activeTool == .pencil ? 3 : 0)
                .background(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(activeTool == .pencil ? Color.primary.opacity(0.08) : Color.clear)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(activeTool == .pencil ? Color.primary.opacity(0.10) : Color.clear, lineWidth: 1)
                )

                // 2. Surligneur fluo (1 clic = activer, pastille fluo dépliée dessous = réglages)
                VStack(spacing: 6) {
                    Button {
                        switchActiveTool(to: .highlighter)
                    } label: {
                        PDFExpertHighlighterIcon(fluoColor: fluoColors[highlighterColorIndex].color)
                            .frame(width: 32, height: 32)
                    }
                    .buttonStyle(.plain)
                    .help("Surligneur fluo")

                    if activeTool == .highlighter {
                        Button {
                            closeAllToolPopovers()
                            isHighlighterPopoverPresented.toggle()
                        } label: {
                            Circle()
                                .fill(fluoColors[highlighterColorIndex].color)
                                .frame(width: 20, height: 20)
                                .overlay(
                                    Circle().stroke(Color.white.opacity(0.9), lineWidth: 2)
                                )
                                .shadow(color: fluoColors[highlighterColorIndex].color.opacity(0.45), radius: 2.5, y: 1)
                        }
                        .buttonStyle(.plain)
                        .help("Couleur et largeur du surligneur")
                        .transition(.scale(scale: 0.6).combined(with: .opacity))
                        .popover(isPresented: $isHighlighterPopoverPresented, arrowEdge: isDockOnRight ? .trailing : .leading) {
                            highlighterPopoverContent
                        }
                    }
                }
                .padding(.vertical, activeTool == .highlighter ? 5 : 0)
                .padding(.horizontal, activeTool == .highlighter ? 3 : 0)
                .background(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(activeTool == .highlighter ? Color.primary.opacity(0.08) : Color.clear)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(activeTool == .highlighter ? Color.primary.opacity(0.10) : Color.clear, lineWidth: 1)
                )

                // 3. Gomme / Effaceur (1 clic = activer, rond gris déplié dessous = taille 20 -> 70 pt)
                VStack(spacing: 6) {
                    Button {
                        switchActiveTool(to: .eraser)
                    } label: {
                        PDFExpertEraserIcon()
                            .frame(width: 32, height: 32)
                    }
                    .buttonStyle(.plain)
                    .help("Gomme / Effaceur")

                    if activeTool == .eraser {
                        let dotSize: CGFloat = 5 + CGFloat(eraserWidthIndex) * 1.75
                        Button {
                            closeAllToolPopovers()
                            isEraserPopoverPresented.toggle()
                        } label: {
                            ZStack {
                                Circle()
                                    .fill(Color(hex: "94A3B8").opacity(0.32))
                                    .frame(width: 20, height: 20)
                                    .overlay(
                                        Circle().stroke(Color.white.opacity(0.85), lineWidth: 1.8)
                                    )
                                Circle()
                                    .fill(Color(hex: "475569"))
                                    .frame(width: dotSize, height: dotSize)
                            }
                            .shadow(color: Color.black.opacity(0.12), radius: 2, y: 1)
                        }
                        .buttonStyle(.plain)
                        .help("Taille de la gomme (20 à 70 pt)")
                        .transition(.scale(scale: 0.6).combined(with: .opacity))
                        .popover(isPresented: $isEraserPopoverPresented, arrowEdge: isDockOnRight ? .trailing : .leading) {
                            eraserPopoverContent
                        }
                    }
                }
                .padding(.vertical, activeTool == .eraser ? 5 : 0)
                .padding(.horizontal, activeTool == .eraser ? 3 : 0)
                .background(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(activeTool == .eraser ? Color.primary.opacity(0.08) : Color.clear)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(activeTool == .eraser ? Color.primary.opacity(0.10) : Color.clear, lineWidth: 1)
                )

                Divider()
                    .frame(width: 24)
                    .opacity(0.25)

                // 4. Texte dactylographié
                Button {
                    let wasAlreadyText = (activeTool == .text)
                    closeAllToolPopovers()
                    withAnimation(.spring(response: 0.2, dampingFraction: 0.85)) {
                        activeTool = .text
                    }
                    isTextPopoverPresented = wasAlreadyText ? !isTextPopoverPresented : true
                } label: {
                    PDFExpertTextIcon(accentColor: activeColor, isActive: activeTool == .text)
                        .frame(width: 32, height: 32)
                        .background(activeTool == .text ? Color.primary.opacity(0.09) : Color.clear)
                        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                }
                .buttonStyle(.plain)
                .help("Ajouter une annotation texte")
                .popover(isPresented: $isTextPopoverPresented, arrowEdge: isDockOnRight ? .trailing : .leading) {
                    textPopoverContent
                }

                // 5. Tampon / Sticker
                Button {
                    let wasAlreadyStamp = (activeTool == .stamp)
                    closeAllToolPopovers()
                    withAnimation(.spring(response: 0.2, dampingFraction: 0.85)) {
                        activeTool = .stamp
                    }
                    isStampPopoverPresented = wasAlreadyStamp ? !isStampPopoverPresented : true
                } label: {
                    PDFExpertStampIcon(isActive: activeTool == .stamp)
                        .frame(width: 32, height: 32)
                        .background(activeTool == .stamp ? Color(hex: "10B981").opacity(0.16) : Color.clear)
                        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                }
                .buttonStyle(.plain)
                .help("Tampons et stickers d'évaluation")
                .popover(isPresented: $isStampPopoverPresented, arrowEdge: isDockOnRight ? .trailing : .leading) {
                    stampPopoverContent
                }

                Divider()
                    .frame(width: 22)
                    .padding(.vertical, 2)

                // 6. Annuler (Undo)
                Button {
                    performUndo()
                } label: {
                    Image(systemName: "arrow.uturn.backward")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(appState.canUndoCorrection ? .primary : .secondary.opacity(0.4))
                        .frame(width: 32, height: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!appState.canUndoCorrection)
                .help("Annuler")

                // 7. Rétablir (Redo)
                Button {
                    performRedo()
                } label: {
                    Image(systemName: "arrow.uturn.forward")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(appState.canRedoCorrection ? .primary : .secondary.opacity(0.4))
                        .frame(width: 32, height: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!appState.canRedoCorrection)
                .help("Rétablir")
            }
            .animation(.spring(response: 0.25, dampingFraction: 0.82), value: activeTool)
            .padding(.horizontal, 6)
            .padding(.vertical, 10)
            .glassCapsule(strokeOpacity: 0.4)
            .shadow(color: Color.black.opacity(0.16), radius: 12, x: isDockOnRight ? -3 : 3, y: 4)
            .offset(x: dockDragTranslationX)
            .gesture(
                DragGesture()
                    .onChanged { value in
                        dockDragTranslationX = value.translation.width
                    }
                    .onEnded { value in
                        withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                            if !isDockOnRight && value.translation.width > 80 {
                                isDockOnRight = true
                            } else if isDockOnRight && value.translation.width < -80 {
                                isDockOnRight = false
                            }
                            dockDragTranslationX = 0
                        }
                    }
            )
            .padding(.horizontal, 16)

            if !isDockOnRight {
                Spacer()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .allowsHitTesting(true)
    }

    private var dockFlipHandle: some View {
        Button {
            withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                isDockOnRight.toggle()
            }
        } label: {
            VStack(spacing: 2) {
                Capsule()
                    .fill(Color.primary.opacity(0.3))
                    .frame(width: 18, height: 3.5)
                Image(systemName: isDockOnRight ? "arrow.left.to.line" : "arrow.right.to.line")
                    .font(.system(size: 8.5, weight: .bold))
                    .foregroundColor(.secondary)
            }
            .frame(width: 28, height: 18)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(isDockOnRight ? "Déplacer la barre d'outils à gauche" : "Déplacer la barre d'outils à droite (pour gauchers)")
    }

    // MARK: - Popovers pour chacun des outils

    private var pencilPopoverContent: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Couleur du stylet")
                .font(.system(size: 13, weight: .semibold))

            HStack(spacing: 10) {
                ForEach(studioColors) { opt in
                    Button {
                        activeColor = opt.color
                    } label: {
                        ZStack {
                            Circle()
                                .fill(opt.color)
                                .frame(width: 30, height: 30)
                                .shadow(color: opt.color.opacity(0.35), radius: 2.5, y: 1)

                            if activeColor == opt.color {
                                Circle()
                                    .strokeBorder(Color.white, lineWidth: 2.5)
                                    .frame(width: 30, height: 30)
                                Image(systemName: "checkmark")
                                    .font(.system(size: 11, weight: .bold))
                                    .foregroundColor(.white)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                    .help(opt.name)
                }
            }

            Divider()

            HStack {
                Text("Épaisseur :")
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
                Text(pencilStops[pencilWidthIndex].label)
                    .font(.system(size: 13, weight: .bold))
                    .foregroundColor(activeColor)
            }

            Slider(
                value: Binding(
                    get: { Double(pencilWidthIndex) },
                    set: { pencilWidthIndex = Int(round($0)) }
                ),
                in: 0...4,
                step: 1
            )
            .tint(activeColor)

            HStack {
                Text("Très fin (1.5pt)")
                    .font(.system(size: 10))
                    .foregroundColor(.secondary)
                Spacer()
                Text("Très épais (12pt)")
                    .font(.system(size: 10))
                    .foregroundColor(.secondary)
            }

            Divider()

            VStack(alignment: .leading, spacing: 4) {
                Text("Aperçu du trait")
                    .font(.caption)
                    .foregroundColor(.secondary)

                ZStack {
                    RoundedRectangle(cornerRadius: 8)
                        .fill(Color.primary.opacity(0.04))
                        .frame(height: 36)

                    RoundedRectangle(cornerRadius: pencilStops[pencilWidthIndex].width / 2)
                        .fill(activeColor)
                        .frame(width: 140, height: pencilStops[pencilWidthIndex].width)
                }
            }
        }
        .padding(14)
        .frame(width: 265)
    }

    private var highlighterPopoverContent: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Couleur fluo")
                .font(.system(size: 13, weight: .semibold))

            HStack(spacing: 12) {
                #if canImport(UIKit)
                ForEach(0..<fluoColors.count, id: \.self) { idx in
                    let opt = fluoColors[idx]
                    Button {
                        highlighterColorIndex = idx
                    } label: {
                        ZStack {
                            Circle()
                                .fill(opt.color)
                                .frame(width: 32, height: 32)
                                .shadow(color: opt.color.opacity(0.4), radius: 3, y: 1)

                            if highlighterColorIndex == idx {
                                Circle()
                                    .strokeBorder(Color.primary, lineWidth: 2)
                                    .frame(width: 32, height: 32)
                                Image(systemName: "checkmark")
                                    .font(.system(size: 12, weight: .bold))
                                    .foregroundColor(.primary)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                    .help(opt.name)
                }
                #endif
            }

            Divider()

            HStack {
                Text("Largeur :")
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
                Text(highlighterLabels[highlighterWidthIndex])
                    .font(.system(size: 13, weight: .bold))
                    .foregroundColor(.yellow)
            }

            Slider(
                value: Binding(
                    get: { Double(highlighterWidthIndex) },
                    set: { highlighterWidthIndex = Int(round($0)) }
                ),
                in: 0...2,
                step: 1
            )
            .tint(.yellow)
        }
        .padding(14)
        .frame(width: 250)
    }

    private var textPopoverContent: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Couleur du texte")
                .font(.system(size: 13, weight: .semibold))

            HStack(spacing: 10) {
                ForEach(studioColors) { opt in
                    Button {
                        activeColor = opt.color
                    } label: {
                        ZStack {
                            Circle()
                                .fill(opt.color)
                                .frame(width: 28, height: 28)

                            if activeColor == opt.color {
                                Circle()
                                    .strokeBorder(Color.white, lineWidth: 2)
                                    .frame(width: 28, height: 28)
                                Image(systemName: "checkmark")
                                    .font(.system(size: 10, weight: .bold))
                                    .foregroundColor(.white)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                    .help(opt.name)
                }
            }

            Divider()

            HStack {
                Text("Taille du texte :")
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
                Text("\(textStops[textFontSizeIndex].label) (\(Int(textStops[textFontSizeIndex].size))pt)")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundColor(.blue)
            }

            Slider(
                value: Binding(
                    get: { Double(textFontSizeIndex) },
                    set: { textFontSizeIndex = Int(round($0)) }
                ),
                in: 0...3,
                step: 1
            )
            .tint(.blue)

            HStack {
                Text("Petit (13pt)")
                    .font(.system(size: 10))
                    .foregroundColor(.secondary)
                Spacer()
                Text("Très grand (26pt)")
                    .font(.system(size: 10))
                    .foregroundColor(.secondary)
            }

            Divider()

            Button {
                isTextPopoverPresented = false
                textAlertInput = ""
                editingTextId = nil
                newTextAlertPresented = true
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "plus.circle.fill")
                    Text("Ajouter une note de texte")
                }
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(.white)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
                .background(LinearGradient.electricBlue)
                .clipShape(Capsule())
            }
            .buttonStyle(.plain)
        }
        .padding(14)
        .frame(width: 270)
    }

    private var stampPopoverContent: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Tampons d'évaluation")
                .font(.system(size: 13, weight: .bold))

            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 8) {
                ForEach(availableStamps) { stamp in
                    Button {
                        addStamp(stamp)
                        isStampPopoverPresented = false
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: stamp.icon)
                                .font(.system(size: 11, weight: .bold))
                            Text(stamp.title)
                                .font(.system(size: 11.5, weight: .bold))
                                .lineLimit(1)
                        }
                        .foregroundColor(.white)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                        .padding(.horizontal, 10)
                        .background(Color(hex: stamp.bgHex))
                        .clipShape(Capsule())
                        .shadow(color: Color(hex: stamp.bgHex).opacity(0.35), radius: 3, y: 1)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(14)
        .frame(width: 280)
    }

    private var eraserPopoverContent: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Gomme :")
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
                Text("\(eraserStops[eraserWidthIndex].label) (\(Int(eraserStops[eraserWidthIndex].width))pt)")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundColor(.red)
            }

            Slider(
                value: Binding(
                    get: { Double(eraserWidthIndex) },
                    set: { eraserWidthIndex = Int(round($0)) }
                ),
                in: 0...4,
                step: 1
            )
            .tint(.red)

            HStack {
                Text("Fin (20pt)")
                    .font(.system(size: 10))
                    .foregroundColor(.secondary)
                Spacer()
                Text("Très large (70pt)")
                    .font(.system(size: 10))
                    .foregroundColor(.secondary)
            }

            Divider()

            VStack(alignment: .leading, spacing: 4) {
                Text("Aperçu diamètre")
                    .font(.caption)
                    .foregroundColor(.secondary)

                ZStack {
                    RoundedRectangle(cornerRadius: 8)
                        .fill(Color.primary.opacity(0.04))
                        .frame(height: 82)

                    Circle()
                        .strokeBorder(Color.secondary, lineWidth: 2)
                        .background(Circle().fill(Color.secondary.opacity(0.22)))
                        .frame(width: eraserStops[eraserWidthIndex].width, height: eraserStops[eraserWidthIndex].width)
                }
            }
        }
        .padding(14)
        .frame(width: 260)
    }

    // MARK: - Barre de Progression & Scrubber Pleine Largeur + Zoom

    private func handlePencilDrawingActiveChanged(_ isActive: Bool) {
        pencilCooldownTask?.cancel()
        if isActive {
            if !isPencilDrawingActive {
                withAnimation(.easeOut(duration: 0.15)) {
                    isPencilDrawingActive = true
                }
            }
            if isScrubbingPages {
                cancelPageScrub()
            }
        } else {
            pencilCooldownTask = Task {
                try? await Task.sleep(nanoseconds: 280_000_000)
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    withAnimation(.easeInOut(duration: 0.22)) {
                        self.isPencilDrawingActive = false
                    }
                }
            }
        }
    }

    private func beginPageScrub(atX rawX: CGFloat, metrics: ScrubberTrackMetrics, currentThumbX: CGFloat) {
        guard metrics.totalPages > 1 else { return }
        #if canImport(UIKit)
        // Sur iPad, on conserve le décalage doigt/curseur pour un glissement 1:1 sans saut
        scrubDragOffsetX = abs(rawX - currentThumbX) <= 44 ? (currentThumbX - rawX) : 0
        #else
        // Sur Mac, un clic ailleurs sur la piste saute directement sous la souris
        scrubDragOffsetX = abs(rawX - currentThumbX) <= 34 ? (currentThumbX - rawX) : 0
        #endif
        let resolved = metrics.resolveDrag(atX: rawX + scrubDragOffsetX)
        didSnapToResume = resolved.snappedToResume
        scrubPreviewPageIndex = resolved.pageIndex
        scrubVisualCenterX = resolved.centerX
        withAnimation(.spring(response: 0.22, dampingFraction: 0.78)) {
            isScrubbingPages = true
        }
    }

    private func updatePageScrub(atX rawX: CGFloat, metrics: ScrubberTrackMetrics) {
        guard metrics.totalPages > 1 else { return }
        if !isScrubbingPages {
            beginPageScrub(atX: rawX, metrics: metrics, currentThumbX: metrics.centerX(for: currentPageIndex))
            return
        }
        let resolved = metrics.resolveDrag(atX: rawX + scrubDragOffsetX)
        if !didSnapToResume && resolved.snappedToResume {
            resumeSnapHapticTick &+= 1
        }
        didSnapToResume = resolved.snappedToResume
        scrubPreviewPageIndex = resolved.pageIndex
        scrubVisualCenterX = resolved.centerX
    }

    private func endPageScrub(atX rawX: CGFloat, metrics: ScrubberTrackMetrics) {
        guard isScrubbingPages else { return }
        let resolved = metrics.resolveDrag(atX: rawX + scrubDragOffsetX)
        let targetPage = resolved.pageIndex
        withAnimation(.spring(response: 0.26, dampingFraction: 0.82)) {
            isScrubbingPages = false
            scrubVisualCenterX = nil
            didSnapToResume = false
            scrubDragOffsetX = 0
        }
        if targetPage != currentPageIndex {
            changePage(to: targetPage)
        } else {
            triggerPageHUD()
        }
    }

    private func cancelPageScrub() {
        guard isScrubbingPages || scrubVisualCenterX != nil else { return }
        withAnimation(.spring(response: 0.24, dampingFraction: 0.84)) {
            isScrubbingPages = false
            scrubVisualCenterX = nil
            didSnapToResume = false
            scrubDragOffsetX = 0
        }
    }

    @ViewBuilder
    private func bottomNavigationAndZoomOverlay(scan: StorageManager.ScanItem, document: PDFDocument) -> some View {
        VStack(spacing: 8) {
            Spacer()

            HStack {
                Spacer()
                zoomOverlaySection
            }
            .padding(.trailing, 20)
            .allowsHitTesting(!isScrubbingPages && !isPencilDrawingActive)

            correctionProgressScrubberBar(scan: scan, document: document)
                .padding(.horizontal, 16)
                .padding(.bottom, 4)
        }
        .zIndex(30)
    }

    @ViewBuilder
    private var zoomOverlaySection: some View {
        #if os(macOS)
        zoomControlPillMac
        #else
        if canvasZoomScale > 1.05 {
            Button {
                withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
                    canvasZoomScale = 1.0
                }
            } label: {
                HStack(spacing: 4) {
                    Text("\(Int((canvasZoomScale * 100).rounded())) %")
                        .font(.system(size: 11.5, weight: .bold, design: .monospaced))
                    Image(systemName: "arrow.counterclockwise")
                        .font(.system(size: 10, weight: .bold))
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .foregroundColor(.primary)
                .modifier(AdaptiveGlassCapsuleModifier(isInteractive: true))
                .shadow(color: .black.opacity(0.12), radius: 6, y: 2)
            }
            .buttonStyle(.plain)
            .opacity(isPencilDrawingActive ? 0.25 : 1.0)
            .transition(.scale(scale: 0.85).combined(with: .opacity))
        }
        #endif
    }

    @ViewBuilder
    private func correctionProgressScrubberBar(scan: StorageManager.ScanItem, document: PDFDocument) -> some View {
        let pageCount = max(1, document.pageCount)
        let meta = appState.evaluationsMetadata[scan.rawFileName]
        let rawMaxAnnotated = meta?.maxAnnotatedPage ?? 0
        let effectiveAnnotated = (meta?.isCompleted == true && rawMaxAnnotated == 0) ? pageCount : min(pageCount, rawMaxAnnotated)
        let resumePageIndex: Int? = effectiveAnnotated > 0 ? max(0, min(pageCount - 1, effectiveAnnotated - 1)) : nil
        let isComplete = (meta?.isCompleted == true) || (pageCount > 0 && effectiveAnnotated >= pageCount)
        let cursorWidth: CGFloat = pageCount >= 100 ? 74 : 64
        let activeDisplayPage = isScrubbingPages ? scrubPreviewPageIndex : currentPageIndex

        #if os(macOS)
        let idleBarOpacity: Double = 0.86
        #else
        let idleBarOpacity: Double = 0.72
        #endif
        let barOpacity: Double = isPencilDrawingActive ? 0.22 : ((isPageHUDVisible || isScrubbingPages) ? 1.0 : idleBarOpacity)

        HStack(spacing: 6) {
            Button {
                if currentPageIndex > 0 {
                    changePage(to: currentPageIndex - 1)
                }
            } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 11, weight: .bold))
                    .frame(width: 26, height: 26)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .disabled(currentPageIndex <= 0 || isScrubbingPages)
            .opacity(currentPageIndex <= 0 ? 0.30 : 0.90)
            .help("Page précédente (←)")

            GeometryReader { trackGeo in
                let metrics = ScrubberTrackMetrics(
                    trackWidth: trackGeo.size.width,
                    totalPages: pageCount,
                    resumePageIndex: resumePageIndex,
                    cursorWidth: cursorWidth
                )
                let cursorX = (isScrubbingPages ? scrubVisualCenterX : nil) ?? metrics.centerX(for: activeDisplayPage)
                let progressColors: [Color] = [Color(hex: "10B981"), Color(hex: "059669")]

                ZStack(alignment: .leading) {
                    // Piste de fond
                    Capsule()
                        .fill(Color.primary.opacity(0.11))
                        .frame(width: max(0, trackGeo.size.width), height: isScrubbingPages ? 7 : 5)
                        .allowsHitTesting(false)

                    // Barre de progression corrigée (jusqu'à maxAnnotatedPage, sans point parasite)
                    Capsule()
                        .fill(LinearGradient(colors: progressColors, startPoint: .leading, endPoint: .trailing))
                        .frame(width: max(0, metrics.progressFillWidth), height: isScrubbingPages ? 7 : 5)
                        .allowsHitTesting(false)

                    // Curseur Liquid Glass déplaçable (discret au repos, s'agrandit au toucher)
                    HStack(spacing: 3) {
                        if didSnapToResume && isScrubbingPages {
                            Image(systemName: "dot.scope")
                                .font(.system(size: 9, weight: .bold))
                                .foregroundColor(isComplete ? Color(hex: "10B981") : Color(hex: "2563EB"))
                        }
                        Text("\(activeDisplayPage + 1)/\(pageCount)")
                            .font(.system(size: 11, weight: .bold, design: .monospaced))
                            .foregroundColor(.primary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                    }
                    .frame(width: cursorWidth, height: 24)
                    .modifier(AdaptiveGlassCapsuleModifier(isInteractive: true, strokeOpacity: isScrubbingPages ? 0.35 : 0.18))
                    .overlay(
                        Capsule()
                            .stroke(
                                didSnapToResume && isScrubbingPages
                                    ? (isComplete ? Color(hex: "10B981") : Color(hex: "3B82F6"))
                                    : Color.clear,
                                lineWidth: 1.5
                            )
                    )
                    .shadow(color: .black.opacity(isScrubbingPages ? 0.24 : 0.12), radius: isScrubbingPages ? 8 : 3, y: isScrubbingPages ? 3 : 1)
                    .scaleEffect(isScrubbingPages ? 1.18 : 1.0)
                    .position(x: cursorX, y: trackGeo.size.height * 0.5)
                    .allowsHitTesting(false)

                    // Capteur tactile filtré sur iPadOS (rejet de paume) / souris sur macOS
                    #if canImport(UIKit)
                    ScrubberPalmSafeThumbOverlay(
                        isEnabled: pageCount > 1 && !isPencilDrawingActive,
                        thumbCenterX: cursorX,
                        thumbHitHalfWidth: max(40, cursorWidth * 0.65),
                        onBegan: { x in
                            beginPageScrub(atX: x, metrics: metrics, currentThumbX: cursorX)
                        },
                        onChanged: { x in
                            updatePageScrub(atX: x, metrics: metrics)
                        },
                        onEnded: { x in
                            endPageScrub(atX: x, metrics: metrics)
                        },
                        onCancelled: {
                            cancelPageScrub()
                        }
                    )
                    .frame(width: trackGeo.size.width, height: trackGeo.size.height)
                    #elseif canImport(AppKit)
                    Color.clear
                        .contentShape(Rectangle())
                        .gesture(
                            DragGesture(minimumDistance: 0, coordinateSpace: .local)
                                .onChanged { value in
                                    updatePageScrub(atX: value.location.x, metrics: metrics)
                                }
                                .onEnded { value in
                                    endPageScrub(atX: value.location.x, metrics: metrics)
                                }
                        )
                    #endif
                }
                .overlay(alignment: .bottomLeading) {
                    if isScrubbingPages {
                        let previewHalfW: CGFloat = 55
                        let clampedPreviewX = max(previewHalfW - 22, min(trackGeo.size.width - previewHalfW + 22, cursorX))
                        scrubberPreviewBubble(
                            scan: scan,
                            document: document,
                            pageIndex: scrubPreviewPageIndex,
                            totalPages: pageCount,
                            isResumePage: resumePageIndex == scrubPreviewPageIndex && scrubPreviewPageIndex != currentPageIndex,
                            isComplete: isComplete
                        )
                        .offset(x: clampedPreviewX - previewHalfW, y: -42)
                        .transition(.scale(scale: 0.86, anchor: .bottom).combined(with: .opacity))
                        .allowsHitTesting(false)
                        .zIndex(50)
                    }
                }
            }
            .frame(height: 28)

            Button {
                if currentPageIndex < pageCount - 1 {
                    changePage(to: currentPageIndex + 1)
                }
            } label: {
                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .bold))
                    .frame(width: 26, height: 26)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .disabled(currentPageIndex >= pageCount - 1 || isScrubbingPages)
            .opacity(currentPageIndex >= pageCount - 1 ? 0.30 : 0.90)
            .help("Page suivante (→)")
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .frame(height: 32)
        .modifier(AdaptiveGlassCapsuleModifier(isInteractive: false, strokeOpacity: 0.14))
        .shadow(color: .black.opacity(0.12), radius: 8, y: 2)
        .opacity(barOpacity)
        .allowsHitTesting(!isPencilDrawingActive)
        .animation(.easeInOut(duration: 0.20), value: isPageHUDVisible)
        .animation(.easeInOut(duration: 0.18), value: isPencilDrawingActive)
        .sensoryFeedback(.selection, trigger: resumeSnapHapticTick)
    }

    @ViewBuilder
    private func scrubberPreviewBubble(
        scan: StorageManager.ScanItem,
        document: PDFDocument,
        pageIndex: Int,
        totalPages: Int,
        isResumePage: Bool,
        isComplete: Bool
    ) -> some View {
        let hasDrawing = !(scanDrawings[scan.name]?[pageIndex]?.strokes.isEmpty ?? true)
        let hasStamps = !(scanStamps[scan.name]?[pageIndex]?.isEmpty ?? true)
        let hasTexts = !(scanTexts[scan.name]?[pageIndex]?.isEmpty ?? true)
        let isPageAnnotated = hasDrawing || hasStamps || hasTexts

        VStack(spacing: 6) {
            ZStack(alignment: .topTrailing) {
                ScrubberCachedThumbnailView(doc: document, pageIndex: pageIndex)
                    .frame(width: 92, height: 124)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .stroke(
                                didSnapToResume
                                    ? (isComplete ? Color(hex: "10B981") : Color(hex: "3B82F6"))
                                    : Color.primary.opacity(0.14),
                                lineWidth: didSnapToResume ? 2 : 1
                            )
                    )

                if isPageAnnotated {
                    Image(systemName: "pencil.tip.crop.circle.fill")
                        .font(.system(size: 14))
                        .foregroundStyle(.white, Color(hex: "3B82F6"))
                        .padding(4)
                }
            }

            VStack(spacing: 2) {
                Text("Page \(pageIndex + 1) / \(totalPages)")
                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                    .foregroundColor(.primary)

                if isResumePage {
                    Text("Reprise")
                        .font(.system(size: 9.5, weight: .bold))
                        .foregroundColor(isComplete ? Color(hex: "10B981") : Color(hex: "2563EB"))
                }
            }
        }
        .padding(8)
        .frame(width: 110)
        .modifier(AdaptiveGlassRoundedModifier(cornerRadius: 14))
        .shadow(color: .black.opacity(0.22), radius: 14, y: 5)
    }

    #if os(macOS)
    private var zoomControlPillMac: some View {
        VStack(spacing: 2) {
            Button {
                withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
                    canvasZoomScale = min(4.0, canvasZoomScale + 0.25)
                }
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 11.5, weight: .bold))
                    .frame(width: 40, height: 26)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(canvasZoomScale >= 3.98)
            .opacity(canvasZoomScale >= 3.98 ? 0.35 : 1.0)
            .help("Zoom avant (⌘+)")

            Divider()
                .frame(width: 26)
                .opacity(0.35)

            Button {
                withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
                    canvasZoomScale = 1.0
                }
            } label: {
                Text("\(Int((canvasZoomScale * 100).rounded()))%")
                    .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                    .frame(width: 42, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Réinitialiser le zoom à 100 % (⌘0)")

            Divider()
                .frame(width: 26)
                .opacity(0.35)

            Button {
                withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
                    let next = max(1.0, canvasZoomScale - 0.25)
                    canvasZoomScale = (next < 1.03) ? 1.0 : next
                }
            } label: {
                Image(systemName: "minus")
                    .font(.system(size: 11.5, weight: .bold))
                    .frame(width: 40, height: 26)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(canvasZoomScale <= 1.02)
            .opacity(canvasZoomScale <= 1.02 ? 0.35 : 1.0)
            .help("Zoom arrière (⌘-)")
        }
        .padding(.vertical, 4)
        .foregroundColor(.primary)
        .modifier(AdaptiveGlassCapsuleModifier(isInteractive: true))
        .shadow(color: .black.opacity(0.12), radius: 6, y: 2)
        .opacity(canvasZoomScale > 1.02 || isPageHUDVisible || isScrubbingPages ? 1.0 : 0.78)
    }
    #endif

    // MARK: - Actions & Logique Métier

    private var activeScanName: String {
        appState.activeCorrectionScan?.name ?? ""
    }

    private var currentStampsForActivePage: [PlacedStampItem] {
        let name = activeScanName
        guard !name.isEmpty else { return [] }
        return scanStamps[name]?[currentPageIndex] ?? []
    }

    private var currentTextsForActivePage: [PlacedTextItem] {
        let name = activeScanName
        guard !name.isEmpty else { return [] }
        return scanTexts[name]?[currentPageIndex] ?? []
    }

    // MARK: - Moteur d'Historique Unifié (Tracés Pencil + Surligneur + Tampons + Textes)

    private enum CorrectionAction {
        case strokeDrawing(pageIndex: Int, oldDrawing: PKDrawing, newDrawing: PKDrawing)
        case addStamp(pageIndex: Int, stamp: PlacedStampItem)
        case deleteStamp(pageIndex: Int, stamp: PlacedStampItem)
        case moveStamp(pageIndex: Int, id: UUID, fromX: CGFloat, fromY: CGFloat, toX: CGFloat, toY: CGFloat)
        case addText(pageIndex: Int, text: PlacedTextItem)
        case deleteText(pageIndex: Int, text: PlacedTextItem)
        case editText(pageIndex: Int, id: UUID, oldText: String, newText: String)
        case moveText(pageIndex: Int, id: UUID, fromX: CGFloat, fromY: CGFloat, toX: CGFloat, toY: CGFloat)
    }

    private func recordAction(_ action: CorrectionAction) {
        let name = activeScanName
        guard !name.isEmpty else { return }
        if scanUndoStacks[name] == nil { scanUndoStacks[name] = [] }
        scanUndoStacks[name]?.append(action)
        scanRedoStacks[name]?.removeAll()
        syncUndoRedoState()
    }

    private func performUndo() {
        let name = activeScanName
        guard !name.isEmpty, var undoStack = scanUndoStacks[name], let action = undoStack.popLast() else { return }
        scanUndoStacks[name] = undoStack

        if scanRedoStacks[name] == nil { scanRedoStacks[name] = [] }
        scanRedoStacks[name]?.append(action)

        applyAction(action, isUndo: true)
        syncUndoRedoState()
        if let active = appState.activeCorrectionScan {
            scheduleSidecarSave(for: active)
        }
    }

    private func performRedo() {
        let name = activeScanName
        guard !name.isEmpty, var redoStack = scanRedoStacks[name], let action = redoStack.popLast() else { return }
        scanRedoStacks[name] = redoStack

        if scanUndoStacks[name] == nil { scanUndoStacks[name] = [] }
        scanUndoStacks[name]?.append(action)

        applyAction(action, isUndo: false)
        syncUndoRedoState()
        if let active = appState.activeCorrectionScan {
            scheduleSidecarSave(for: active)
        }
    }

    private func syncUndoRedoState() {
        let name = activeScanName
        appState.canUndoCorrection = !(scanUndoStacks[name]?.isEmpty ?? true)
        appState.canRedoCorrection = !(scanRedoStacks[name]?.isEmpty ?? true)
    }

    private func applyAction(_ action: CorrectionAction, isUndo: Bool) {
        let name = activeScanName
        guard !name.isEmpty else { return }

        isPerformingUndoRedo = true
        defer { isPerformingUndoRedo = false }

        switch action {
        case .strokeDrawing(let pageIndex, let oldDrawing, let newDrawing):
            if currentPageIndex != pageIndex {
                changePage(to: pageIndex)
            }
            let targetDrawing = isUndo ? oldDrawing : newDrawing
            currentDrawing = targetDrawing
            if scanDrawings[name] == nil { scanDrawings[name] = [:] }
            scanDrawings[name]?[pageIndex] = targetDrawing

        case .addStamp(let pageIndex, let stamp):
            if currentPageIndex != pageIndex {
                changePage(to: pageIndex)
            }
            if isUndo {
                scanStamps[name]?[pageIndex]?.removeAll(where: { $0.id == stamp.id })
            } else {
                if scanStamps[name] == nil { scanStamps[name] = [:] }
                if scanStamps[name]?[pageIndex] == nil { scanStamps[name]?[pageIndex] = [] }
                scanStamps[name]?[pageIndex]?.append(stamp)
            }

        case .deleteStamp(let pageIndex, let stamp):
            if currentPageIndex != pageIndex {
                changePage(to: pageIndex)
            }
            if isUndo {
                if scanStamps[name] == nil { scanStamps[name] = [:] }
                if scanStamps[name]?[pageIndex] == nil { scanStamps[name]?[pageIndex] = [] }
                scanStamps[name]?[pageIndex]?.append(stamp)
            } else {
                scanStamps[name]?[pageIndex]?.removeAll(where: { $0.id == stamp.id })
            }

        case .moveStamp(let pageIndex, let id, let fromX, let fromY, let toX, let toY):
            if currentPageIndex != pageIndex {
                changePage(to: pageIndex)
            }
            if let idx = scanStamps[name]?[pageIndex]?.firstIndex(where: { $0.id == id }) {
                scanStamps[name]?[pageIndex]?[idx].xRatio = Double(isUndo ? fromX : toX)
                scanStamps[name]?[pageIndex]?[idx].yRatio = Double(isUndo ? fromY : toY)
            }

        case .addText(let pageIndex, let text):
            if currentPageIndex != pageIndex {
                changePage(to: pageIndex)
            }
            if isUndo {
                scanTexts[name]?[pageIndex]?.removeAll(where: { $0.id == text.id })
            } else {
                if scanTexts[name] == nil { scanTexts[name] = [:] }
                if scanTexts[name]?[pageIndex] == nil { scanTexts[name]?[pageIndex] = [] }
                scanTexts[name]?[pageIndex]?.append(text)
            }

        case .deleteText(let pageIndex, let text):
            if currentPageIndex != pageIndex {
                changePage(to: pageIndex)
            }
            if isUndo {
                if scanTexts[name] == nil { scanTexts[name] = [:] }
                if scanTexts[name]?[pageIndex] == nil { scanTexts[name]?[pageIndex] = [] }
                scanTexts[name]?[pageIndex]?.append(text)
            } else {
                scanTexts[name]?[pageIndex]?.removeAll(where: { $0.id == text.id })
            }

        case .editText(let pageIndex, let id, let oldText, let newText):
            if currentPageIndex != pageIndex {
                changePage(to: pageIndex)
            }
            if let idx = scanTexts[name]?[pageIndex]?.firstIndex(where: { $0.id == id }) {
                scanTexts[name]?[pageIndex]?[idx].text = isUndo ? oldText : newText
            }

        case .moveText(let pageIndex, let id, let fromX, let fromY, let toX, let toY):
            if currentPageIndex != pageIndex {
                changePage(to: pageIndex)
            }
            if let idx = scanTexts[name]?[pageIndex]?.firstIndex(where: { $0.id == id }) {
                scanTexts[name]?[pageIndex]?[idx].xRatio = Double(isUndo ? fromX : toX)
                scanTexts[name]?[pageIndex]?[idx].yRatio = Double(isUndo ? fromY : toY)
            }
        }
    }

    private func addStamp(_ stamp: StampDefinition) {
        let name = activeScanName
        guard !name.isEmpty else { return }
        var list = scanStamps[name]?[currentPageIndex] ?? []
        let newItem = PlacedStampItem(stamp: stamp, xRatio: 0.5, yRatio: 0.4)
        recordAction(.addStamp(pageIndex: currentPageIndex, stamp: newItem))
        list.append(newItem)
        if scanStamps[name] == nil { scanStamps[name] = [:] }
        scanStamps[name]?[currentPageIndex] = list
        if let scan = appState.activeCorrectionScan {
            appState.updateEvaluationProgress(for: scan.rawFileName, annotatedPage: currentPageIndex + 1, totalPages: totalPages)
            scheduleSidecarSave(for: scan)
            refreshPage0ThumbnailIfNeeded()
        }
    }

    private func updatePlacedStamp(_ item: PlacedStampItem) {
        let name = activeScanName
        guard !name.isEmpty, var list = scanStamps[name]?[currentPageIndex] else { return }
        if let idx = list.firstIndex(where: { $0.id == item.id }) {
            list[idx] = item
            scanStamps[name]?[currentPageIndex] = list
            if let scan = appState.activeCorrectionScan {
                scheduleSidecarSave(for: scan)
                refreshPage0ThumbnailIfNeeded()
            }
        }
    }

    private func deletePlacedStamp(id: UUID) {
        let name = activeScanName
        guard !name.isEmpty, var list = scanStamps[name]?[currentPageIndex] else { return }
        if let item = list.first(where: { $0.id == id }) {
            recordAction(.deleteStamp(pageIndex: currentPageIndex, stamp: item))
        }
        list.removeAll(where: { $0.id == id })
        scanStamps[name]?[currentPageIndex] = list
        if let scan = appState.activeCorrectionScan {
            scheduleSidecarSave(for: scan)
            refreshPage0ThumbnailIfNeeded()
        }
    }

    private func addTextAnnotation(_ text: String) {
        let name = activeScanName
        guard !name.isEmpty else { return }
        var list = scanTexts[name]?[currentPageIndex] ?? []
        let hex = studioColors.first(where: { $0.color == activeColor })?.hex ?? "EF4444"
        let newItem = PlacedTextItem(
            text: text,
            fontSize: Double(textStops[textFontSizeIndex].size),
            colorHex: hex,
            xRatio: 0.5,
            yRatio: 0.45
        )
        recordAction(.addText(pageIndex: currentPageIndex, text: newItem))
        list.append(newItem)
        if scanTexts[name] == nil { scanTexts[name] = [:] }
        scanTexts[name]?[currentPageIndex] = list
        if let scan = appState.activeCorrectionScan {
            appState.updateEvaluationProgress(for: scan.rawFileName, annotatedPage: currentPageIndex + 1, totalPages: totalPages)
            scheduleSidecarSave(for: scan)
            refreshPage0ThumbnailIfNeeded()
        }
    }

    private func updatePlacedText(_ item: PlacedTextItem) {
        let name = activeScanName
        guard !name.isEmpty, var list = scanTexts[name]?[currentPageIndex] else { return }
        if let idx = list.firstIndex(where: { $0.id == item.id }) {
            list[idx] = item
            scanTexts[name]?[currentPageIndex] = list
            if let scan = appState.activeCorrectionScan {
                scheduleSidecarSave(for: scan)
                refreshPage0ThumbnailIfNeeded()
            }
        }
    }

    private func updateTextContent(id: UUID, newText: String) {
        let name = activeScanName
        guard !name.isEmpty, var list = scanTexts[name]?[currentPageIndex] else { return }
        if let idx = list.firstIndex(where: { $0.id == id }) {
            let oldText = list[idx].text
            if oldText != newText {
                recordAction(.editText(pageIndex: currentPageIndex, id: id, oldText: oldText, newText: newText))
            }
            list[idx].text = newText
            scanTexts[name]?[currentPageIndex] = list
            if let scan = appState.activeCorrectionScan {
                scheduleSidecarSave(for: scan)
                refreshPage0ThumbnailIfNeeded()
            }
        }
    }

    private func deletePlacedText(id: UUID) {
        let name = activeScanName
        guard !name.isEmpty, var list = scanTexts[name]?[currentPageIndex] else { return }
        if let item = list.first(where: { $0.id == id }) {
            recordAction(.deleteText(pageIndex: currentPageIndex, text: item))
        }
        list.removeAll(where: { $0.id == id })
        scanTexts[name]?[currentPageIndex] = list
        if let scan = appState.activeCorrectionScan {
            scheduleSidecarSave(for: scan)
            refreshPage0ThumbnailIfNeeded()
        }
    }

    private func openScanInStudio(_ scan: StorageManager.ScanItem) {
        let existingTab = appState.existingOpenCorrectionScan(matching: scan)
        let targetScan = existingTab ?? scan

        if let existingTab,
           loadedScanName?.precomposedStringWithCanonicalMapping.lowercased() == existingTab.canonicalDocumentKey,
           pdfDocument != nil {
            if appState.activeCorrectionScan?.isSameDocument(as: existingTab) != true {
                appState.activeCorrectionScan = existingTab
            }
            syncUndoRedoState()
            triggerPageHUD()
            return
        }

        loadScanPDF(targetScan, activateAfterLoad: true)
    }

    private func loadScanPDF(_ scan: StorageManager.ScanItem, activateAfterLoad: Bool = false) {
        let url = appState.storageManager.localURL(for: scan.path)
        loadPDFFromURL(url, targetScan: scan, activateAfterLoad: activateAfterLoad)
    }

    private func triggerPageHUD() {
        isPageHUDVisible = true
        pageHUDTask?.cancel()
        pageHUDTask = Task {
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                withAnimation(.easeInOut(duration: 0.35)) {
                    self.isPageHUDVisible = false
                }
            }
        }
    }

    private func refreshAvailableScans(autoSelectFirst: Bool = false, forceCloud: Bool = false) async {
        await appState.refreshScans(forceCloud: forceCloud)
        await MainActor.run {
            if forceCloud {
                for scan in appState.availableScans {
                    let localURL = appState.storageManager.localURL(for: scan.path)
                    PDFThumbnailMemoryCache.shared.removeCache(for: localURL)
                }
            }
            self.thumbnailCacheVersion = UUID()
            self.isLoadingScans = false
            self.isCheckingCloud = appState.isCheckingScansCloud
            for scan in appState.availableScans {
                self.scanSyncStatuses[scan.name] = appState.isOnline ? .synced : .offline
            }
            if autoSelectFirst && appState.activeCorrectionScan == nil, let first = appState.availableScans.first {
                openScanInStudio(first)
            }
        }
    }

    private func loadPDFFromURL(_ url: URL, targetScan: StorageManager.ScanItem, activateAfterLoad: Bool) {
        studioLoadingTask?.cancel()
        studioLoadingDelayTask?.cancel()

        let token = UUID()
        studioLoadToken = token
        isLoadingStudioPDF = true

        // Filet de sécurité différé (150 ms) : aucun flash sur les PDF normaux, flou + spinner si document lourd
        studioLoadingDelayTask = Task {
            try? await Task.sleep(nanoseconds: 150_000_000)
            guard !Task.isCancelled, studioLoadToken == token else { return }
            withAnimation(.easeInOut(duration: 0.2)) {
                showStudioLoadingOverlay = true
            }
        }

        studioLoadingTask = Task {
            let doc: PDFDocument? = await Task.detached(priority: .userInitiated) {
                let isAccessing = url.startAccessingSecurityScopedResource()
                defer {
                    if isAccessing { url.stopAccessingSecurityScopedResource() }
                }
                return try? PDFEngine.shared.loadDocument(from: url)
            }.value

            guard !Task.isCancelled, studioLoadToken == token else { return }

            studioLoadingDelayTask?.cancel()
            showStudioLoadingOverlay = false
            isLoadingStudioPDF = false

            let resolvedTarget: StorageManager.ScanItem
            if activateAfterLoad {
                saveCurrentDrawing()
                if let active = appState.activeCorrectionScan {
                    flushSidecarSave(for: active)
                }
                if let existing = appState.existingOpenCorrectionScan(matching: targetScan) {
                    resolvedTarget = existing
                } else {
                    appState.openCorrectionScans.append(targetScan)
                    resolvedTarget = targetScan
                }
            } else {
                resolvedTarget = targetScan
            }

            if let doc = doc {
                self.loadedScanName = resolvedTarget.name
                self.pdfURL = url
                self.pdfDocument = doc

                if !self.dirtySidecarScans.contains(resolvedTarget.name),
                   let localSidecar = appState.storageManager.loadLocalAnnotationSidecarSync(for: resolvedTarget.rawFileName) {
                    let currentLoaded = self.loadedSidecarTimestamps[resolvedTarget.name] ?? .distantPast
                    if localSidecar.lastModified > currentLoaded.addingTimeInterval(1) {
                        self.applySidecar(localSidecar, for: resolvedTarget)
                    }
                }

                let saved = appState.evaluationsMetadata[resolvedTarget.rawFileName]?.lastViewedPage ?? 1
                let targetPage = max(0, min(doc.pageCount - 1, saved - 1))
                self.currentPageIndex = targetPage
                self.canvasZoomScale = 1.0
                self.currentDrawing = scanDrawings[resolvedTarget.name]?[targetPage] ?? PKDrawing()
                appState.updateEvaluationProgress(for: resolvedTarget.rawFileName, viewedPage: targetPage + 1, totalPages: doc.pageCount)

                let rawFileName = resolvedTarget.rawFileName
                let scanName = resolvedTarget.name
                Task {
                    if let remoteSidecar = await appState.storageManager.loadAnnotationSidecar(for: rawFileName) {
                        await MainActor.run {
                            guard !self.dirtySidecarScans.contains(scanName) else { return }
                            let currentLoaded = self.loadedSidecarTimestamps[scanName] ?? .distantPast
                            if remoteSidecar.lastModified > currentLoaded.addingTimeInterval(1) {
                                self.applySidecar(remoteSidecar, for: resolvedTarget)
                                if self.loadedScanName == scanName {
                                    self.currentDrawing = self.scanDrawings[scanName]?[self.currentPageIndex] ?? PKDrawing()
                                }
                            }
                        }
                    }
                }
            }

            if activateAfterLoad {
                appState.activeCorrectionScan = resolvedTarget
                syncUndoRedoState()
                triggerPageHUD()
            } else {
                syncUndoRedoState()
            }
        }
    }

    private func changePage(to newIndex: Int) {
        guard newIndex >= 0, newIndex < totalPages else { return }
        saveCurrentDrawing()
        if let scan = appState.activeCorrectionScan {
            flushSidecarSave(for: scan)
        }
        currentPageIndex = newIndex
        canvasZoomScale = 1.0
        if let scan = appState.activeCorrectionScan {
            currentDrawing = scanDrawings[scan.name]?[newIndex] ?? PKDrawing()
            appState.updateEvaluationProgress(for: scan.rawFileName, viewedPage: newIndex + 1, totalPages: totalPages)
        }
        triggerPageHUD()
    }

    private func saveCurrentDrawing(for explicitScan: StorageManager.ScanItem? = nil) {
        guard let scan = explicitScan ?? appState.activeCorrectionScan else { return }
        guard loadedScanName?.precomposedStringWithCanonicalMapping.lowercased() == scan.canonicalDocumentKey,
              currentPageIndex >= 0,
              currentPageIndex < totalPages else { return }
        if scanDrawings[scan.name] == nil {
            scanDrawings[scan.name] = [:]
        }
        scanDrawings[scan.name]?[currentPageIndex] = currentDrawing

        if !currentDrawing.strokes.isEmpty {
            appState.updateEvaluationProgress(for: scan.rawFileName, annotatedPage: currentPageIndex + 1, totalPages: totalPages)
        }

        if currentPageIndex == 0 {
            refreshPage0ThumbnailIfNeeded(for: scan.name)
        }
    }

    private func refreshPage0ThumbnailIfNeeded(for scanName: String? = nil) {
        guard currentPageIndex == 0, let doc = pdfDocument, let url = pdfURL else { return }
        let targetName = scanName ?? activeScanName
        guard !targetName.isEmpty else { return }
        thumbnailUpdateTask?.cancel()
        let drawingToRender = (targetName == activeScanName) ? currentDrawing : (scanDrawings[targetName]?[0] ?? PKDrawing())
        let stampsToRender = scanStamps[targetName]?[0] ?? []
        let textsToRender = scanTexts[targetName]?[0] ?? []
        Task {
            await generateAndCachePage0Thumbnail(
                doc: doc,
                url: url,
                drawing: drawingToRender,
                stamps: stampsToRender,
                texts: textsToRender
            )
        }
    }

    // MARK: - Persistance Sidecar des Annotations (Local + Cloud)

    private func applySidecar(_ sidecar: ScanAnnotationSidecar, for scan: StorageManager.ScanItem) {
        var drawings: [Int: PKDrawing] = [:]
        var stamps: [Int: [PlacedStampItem]] = [:]
        var texts: [Int: [PlacedTextItem]] = [:]

        for (key, payload) in sidecar.pages {
            guard let pageIdx = Int(key) else { continue }
            if let data = payload.drawingData, let drawing = try? PKDrawing(data: data), !drawing.strokes.isEmpty {
                drawings[pageIdx] = drawing
            }
            if !payload.stamps.isEmpty {
                stamps[pageIdx] = payload.stamps
            }
            if !payload.texts.isEmpty {
                texts[pageIdx] = payload.texts
            }
        }

        scanDrawings[scan.name] = drawings
        scanStamps[scan.name] = stamps
        scanTexts[scan.name] = texts
        loadedSidecarTimestamps[scan.name] = sidecar.lastModified

        // Réconcilier immédiatement la progression si le sidecar contient une page annotée plus élevée
        if let maxIndex = Set(drawings.keys).union(stamps.keys).union(texts.keys).max() {
            let existingMeta = appState.evaluationsMetadata[scan.rawFileName]
            let shouldReconcile = existingMeta == nil
                || sidecar.lastModified > (existingMeta?.lastModified ?? .distantPast).addingTimeInterval(1)
                || (existingMeta?.maxAnnotatedPage == 0 && existingMeta?.isCompleted != false)
            if shouldReconcile {
                let docPages = (loadedScanName == scan.name ? pdfDocument?.pageCount : nil) ?? existingMeta?.totalPages ?? 0
                appState.updateEvaluationProgress(
                    for: scan.rawFileName,
                    annotatedPage: maxIndex + 1,
                    totalPages: docPages > 0 ? docPages : nil
                )
            }
        }
    }

    private func buildSidecar(for scanName: String) -> ScanAnnotationSidecar {
        let drawingPages = scanDrawings[scanName] ?? [:]
        let stampPages = scanStamps[scanName] ?? [:]
        let textPages = scanTexts[scanName] ?? [:]

        let allIndices = Set(drawingPages.keys).union(stampPages.keys).union(textPages.keys)
        var sidecar = ScanAnnotationSidecar(version: 1, lastModified: Date(), pages: [:])

        for pageIdx in allIndices {
            let drawing = drawingPages[pageIdx]
            let drawingData: Data? = (drawing != nil && !drawing!.strokes.isEmpty) ? drawing!.dataRepresentation() : nil
            let stamps = stampPages[pageIdx] ?? []
            let texts = textPages[pageIdx] ?? []
            let payload = PageAnnotationPayload(drawingData: drawingData, stamps: stamps, texts: texts)
            sidecar.setPayload(payload, for: pageIdx)
        }

        return sidecar
    }

    private func scheduleSidecarSave(for scan: StorageManager.ScanItem) {
        dirtySidecarScans.insert(scan.name)
        let sidecar = buildSidecar(for: scan.name)
        loadedSidecarTimestamps[scan.name] = sidecar.lastModified

        sidecarSaveTasks[scan.name]?.cancel()
        let sm = appState.storageManager
        let rawFileName = scan.rawFileName
        let scanName = scan.name
        sidecarSaveTasks[scan.name] = Task {
            try? await Task.sleep(nanoseconds: 700_000_000)
            guard !Task.isCancelled else { return }
            try? await sm.saveAnnotationSidecar(sidecar, for: rawFileName)
            await MainActor.run {
                _ = self.dirtySidecarScans.remove(scanName)
            }
        }
    }

    private func flushSidecarSave(for scan: StorageManager.ScanItem) {
        guard dirtySidecarScans.contains(scan.name) || sidecarSaveTasks[scan.name] != nil else { return }
        sidecarSaveTasks[scan.name]?.cancel()
        sidecarSaveTasks.removeValue(forKey: scan.name)
        let sidecar = buildSidecar(for: scan.name)
        loadedSidecarTimestamps[scan.name] = sidecar.lastModified

        let sm = appState.storageManager
        let rawFileName = scan.rawFileName
        let scanName = scan.name
        Task {
            try? await sm.saveAnnotationSidecar(sidecar, for: rawFileName)
            await MainActor.run {
                _ = self.dirtySidecarScans.remove(scanName)
            }
        }
    }

    private func schedulePage0ThumbnailUpdate(doc: PDFDocument, url: URL, drawing: PKDrawing) {
        thumbnailUpdateTask?.cancel()
        thumbnailUpdateTask = Task {
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            guard !Task.isCancelled else { return }
            let stamps = appState.activeCorrectionScan.flatMap { scanStamps[$0.name]?[0] } ?? []
            let texts = appState.activeCorrectionScan.flatMap { scanTexts[$0.name]?[0] } ?? []
            await generateAndCachePage0Thumbnail(doc: doc, url: url, drawing: drawing, stamps: stamps, texts: texts)
        }
    }

    private func generateAndCachePage0Thumbnail(
        doc: PDFDocument,
        url: URL,
        drawing: PKDrawing,
        stamps: [PlacedStampItem] = [],
        texts: [PlacedTextItem] = []
    ) async {
        guard let page = doc.page(at: 0) else { return }
        let pageCount = doc.pageCount
        let payload = PageAnnotationPayload(
            drawingData: drawing.strokes.isEmpty ? nil : drawing.dataRepresentation(),
            stamps: stamps,
            texts: texts
        )

        let renderedImage = await Task.detached(priority: .userInitiated) {
            PDFEngine.shared.renderPageThumbnail(page: page, payload: payload)
        }.value

        if let img = renderedImage {
            PDFThumbnailMemoryCache.shared.setImage(img, for: url)
            PDFThumbnailMemoryCache.shared.setPageCount(pageCount, for: url)
            let sidecarURL = appState.storageManager.localURL(for: StorageManager.annotationsRelativePath(for: url.lastPathComponent))
            PDFThumbnailMemoryCache.shared.saveToDisk(img, pageCount: pageCount, for: url, sidecarURL: sidecarURL)
            await MainActor.run {
                self.thumbnailCacheVersion = UUID()
            }
        }
    }

    private func handleImportedPDFs(_ urls: [URL]) {
        Task {
            await appState.importPDFs(from: urls)
        }
    }

    private func handleDroppedPDFProviders(_ providers: [NSItemProvider]) -> Bool {
        let relevant = providers.filter {
            $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) ||
            $0.hasItemConformingToTypeIdentifier(UTType.pdf.identifier)
        }
        guard !relevant.isEmpty else { return false }

        Task {
            var tempURLs: [URL] = []
            for provider in relevant {
                if let extracted = await extractDroppedPDFURL(from: provider) {
                    tempURLs.append(extracted)
                }
            }
            if !tempURLs.isEmpty {
                await appState.importPDFs(from: tempURLs, cleanupTempFiles: true)
            }
        }
        return true
    }

    private func extractDroppedPDFURL(from provider: NSItemProvider) async -> URL? {
        if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            let fileURL: URL? = await withCheckedContinuation { continuation in
                provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                    if let url = item as? URL {
                        continuation.resume(returning: url)
                    } else if let data = item as? Data,
                              let url = URL(dataRepresentation: data, relativeTo: nil) {
                        continuation.resume(returning: url)
                    } else {
                        continuation.resume(returning: nil)
                    }
                }
            }
            if let fileURL, fileURL.pathExtension.lowercased() == "pdf" {
                let gotAccess = fileURL.startAccessingSecurityScopedResource()
                defer {
                    if gotAccess { fileURL.stopAccessingSecurityScopedResource() }
                }
                let tempURL = FileManager.default.temporaryDirectory
                    .appendingPathComponent("DroopiesDrop_\(UUID().uuidString)_\(fileURL.lastPathComponent)")
                if (try? FileManager.default.copyItem(at: fileURL, to: tempURL)) != nil {
                    return tempURL
                }
            }
        }

        if provider.hasItemConformingToTypeIdentifier(UTType.pdf.identifier) {
            let suggested = provider.suggestedName ?? "Copie"
            let filename = suggested.lowercased().hasSuffix(".pdf") ? suggested : "\(suggested).pdf"
            return await withCheckedContinuation { continuation in
                provider.loadDataRepresentation(forTypeIdentifier: UTType.pdf.identifier) { data, _ in
                    guard let data, !data.isEmpty else {
                        continuation.resume(returning: nil)
                        return
                    }
                    let tempURL = FileManager.default.temporaryDirectory
                        .appendingPathComponent("DroopiesDrop_\(UUID().uuidString)_\(filename)")
                    do {
                        try data.write(to: tempURL, options: .atomic)
                        continuation.resume(returning: tempURL)
                    } catch {
                        continuation.resume(returning: nil)
                    }
                }
            }
        }

        return nil
    }
}

// MARK: - Carte Mosaïque pour un Paquet d'Évaluation

private struct EvaluationScanCard: View {
    let scan: StorageManager.ScanItem
    let metadata: EvaluationMetadata?
    let fileURL: URL
    let sidecarURL: URL
    let isProcessing: Bool
    let syncStatus: ScanSyncStatus
    let updateToken: UUID
    let onOpen: () -> Void
    let onReset: () -> Void
    let onDistribute: () -> Void

    private var isComplete: Bool {
        metadata?.isEffectivelyCompleted == true
    }

    private var isBlocked: Bool {
        isProcessing || syncStatus == .uploading
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            // 1. Nom du fichier PDF au-dessus du thumbnail (sans .pdf)
            HStack(spacing: 5) {
                Image(systemName: isComplete ? "checkmark.circle.fill" : "doc.text.fill")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundColor(isComplete ? Color(hex: "10B981") : Color.blue)

                Text(scan.cleanTitle)
                    .font(.system(size: 12, weight: .bold, design: .rounded))
                    .foregroundColor(.primary)
                    .lineLimit(1)
                    .truncationMode(.middle)

                Spacer(minLength: 0)
            }
            .padding(.horizontal, 4)

            // 2. Thumbnail / Prévisualisation de la 1ère page (Cliquable pour ouvrir directement le document)
            Button {
                guard !isBlocked else { return }
                onOpen()
            } label: {
                PDFScanThumbnailView(
                    url: fileURL,
                    sidecarURL: sidecarURL,
                    updateToken: updateToken,
                    syncStatus: syncStatus
                )
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.plain)
            .disabled(isBlocked)
            .help("Cliquer pour ouvrir le document dans l'atelier")

            // 3. Ligne d'action unifiée : [ ↺ ] [ ===== % ===== ] [ ✈️ ]
            if isProcessing || syncStatus == .uploading {
                HStack(spacing: 6) {
                    ProgressView()
                        .controlSize(.mini)
                    Text("Modification en cours...")
                        .font(.system(size: 10.5, weight: .semibold))
                }
                .frame(maxWidth: .infinity)
                .frame(height: 32)
                .background(Color.primary.opacity(0.06))
                .foregroundColor(.secondary)
                .clipShape(Capsule())
                .overlay(
                    Capsule()
                        .strokeBorder(Color.primary.opacity(0.12), lineWidth: 1)
                )
            } else {
                unifiedActionRow
            }
        }
        .padding(10)
        .background(
            isComplete
                ? Color(hex: "10B981").opacity(0.04)
                : Color(white: 0.5, opacity: 0.05)
        )
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(
                    isComplete
                        ? Color(hex: "10B981").opacity(0.35)
                        : Color.primary.opacity(0.08),
                    lineWidth: 1
                )
        )
    }

    private var unifiedActionRow: some View {
        let percent = isComplete ? 100 : (metadata?.progressPercent ?? 0)
        let ratio: Double = isComplete ? 1.0 : (metadata?.progressRatio ?? (Double(percent) / 100.0))

        return HStack(spacing: 6) {
            // Jauge de progression centrale Liquid Glass (hauteur 32)
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.primary.opacity(0.06))

                    if ratio > 0 {
                        Capsule()
                            .fill(
                                LinearGradient(
                                    colors: isComplete
                                        ? [Color(hex: "10B981"), Color(hex: "059669")]
                                        : [Color.blue, Color(hex: "38BDF8")],
                                    startPoint: .leading,
                                    endPoint: .trailing
                                )
                            )
                            .frame(width: max(14, geo.size.width * CGFloat(min(1.0, ratio))))
                    }

                    // Label centré : uniquement le pourcentage ou "Non commencé", pas de parenthèses de pages
                    HStack {
                        Spacer(minLength: 0)
                        if percent == 0 {
                            Text("Non commencé")
                                .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                                .foregroundColor(.secondary)
                        } else if isComplete {
                            Text("100 %")
                                .font(.system(size: 11, weight: .bold, design: .rounded))
                                .foregroundColor(.white)
                        } else {
                            Text("\(percent) %")
                                .font(.system(size: 11, weight: .bold, design: .rounded))
                                .foregroundColor(ratio >= 0.5 ? .white : .primary)
                        }
                        Spacer(minLength: 0)
                    }
                }
            }
            .frame(height: 32)
            .clipShape(Capsule())
            .overlay(
                Capsule()
                    .strokeBorder(
                        isComplete
                            ? Color(hex: "10B981").opacity(0.35)
                            : Color.primary.opacity(0.10),
                        lineWidth: 1
                    )
            )

            // Bouton Distribuer (Capsule verte dépolie)
            Button {
                onDistribute()
            } label: {
                ZStack {
                    Capsule()
                        .fill(Color(hex: "10B981").opacity(0.14))
                    Image(systemName: "paperplane.fill")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundColor(Color(hex: "10B981"))
                }
                .frame(width: 34, height: 32)
                .overlay(
                    Capsule()
                        .strokeBorder(Color(hex: "10B981").opacity(0.35), lineWidth: 1)
                )
            }
            .buttonStyle(.plain)
            .help("Distribuer les copies de cette évaluation")
        }
    }
}

// MARK: - Composant de Prévisualisation de Miniature PDF (Asynchrone + Cache Mémoire)

final class PDFThumbnailMemoryCache: @unchecked Sendable {
    static let shared = PDFThumbnailMemoryCache()
    #if canImport(UIKit)
    private let imageCache = NSCache<NSURL, UIImage>()
    #elseif canImport(AppKit)
    private let imageCache = NSCache<NSURL, NSImage>()
    #endif
    private let pageCountCache = NSCache<NSURL, NSNumber>()
    private let diskCacheDir: URL

    private struct DiskMeta: Codable {
        let pageCount: Int
        let pdfMtime: TimeInterval
        let sidecarMtime: TimeInterval
    }

    private init() {
        #if canImport(UIKit)
        imageCache.countLimit = 80
        #endif
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = caches.appendingPathComponent("DroopiesThumbnails", isDirectory: true)
        if !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        self.diskCacheDir = dir
    }

    private func diskKey(for url: URL) -> String {
        let digest = SHA256.hash(data: Data(url.standardizedFileURL.path.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private func imageFileURL(for key: String) -> URL {
        diskCacheDir.appendingPathComponent("\(key).jpg")
    }

    private func metaFileURL(for key: String) -> URL {
        diskCacheDir.appendingPathComponent("\(key).meta")
    }

    private func mtime(of url: URL?) -> TimeInterval {
        guard let url,
              let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let date = attrs[.modificationDate] as? Date else {
            return 0
        }
        return date.timeIntervalSince1970
    }

    func copyCache(from oldURL: URL, to newURL: URL) {
        if let img = image(for: oldURL) {
            setImage(img, for: newURL)
        }
        if let count = pageCount(for: oldURL) {
            setPageCount(count, for: newURL)
        }
    }

    func removeCache(for url: URL) {
        imageCache.removeObject(forKey: url as NSURL)
        pageCountCache.removeObject(forKey: url as NSURL)
        let key = diskKey(for: url)
        try? FileManager.default.removeItem(at: imageFileURL(for: key))
        try? FileManager.default.removeItem(at: metaFileURL(for: key))
    }

    func clearDiskCache() {
        imageCache.removeAllObjects()
        pageCountCache.removeAllObjects()
        try? FileManager.default.removeItem(at: diskCacheDir)
        try? FileManager.default.createDirectory(at: diskCacheDir, withIntermediateDirectories: true)
    }

    #if canImport(UIKit)
    func image(for url: URL) -> UIImage? {
        imageCache.object(forKey: url as NSURL)
    }

    func setImage(_ image: UIImage, for url: URL) {
        imageCache.setObject(image, forKey: url as NSURL)
    }

    func diskCached(for url: URL, sidecarURL: URL?) -> (image: UIImage, pageCount: Int)? {
        let key = diskKey(for: url)
        guard let metaData = try? Data(contentsOf: metaFileURL(for: key)),
              let meta = try? JSONDecoder().decode(DiskMeta.self, from: metaData) else {
            return nil
        }
        let currentPdfMtime = mtime(of: url)
        let currentSidecarMtime = mtime(of: sidecarURL)
        guard abs(meta.pdfMtime - currentPdfMtime) < 0.5,
              abs(meta.sidecarMtime - currentSidecarMtime) < 0.5,
              let imgData = try? Data(contentsOf: imageFileURL(for: key)),
              let img = UIImage(data: imgData) else {
            return nil
        }
        setImage(img, for: url)
        setPageCount(meta.pageCount, for: url)
        return (img, meta.pageCount)
    }

    func saveToDisk(_ image: UIImage, pageCount: Int, for url: URL, sidecarURL: URL?) {
        let key = diskKey(for: url)
        guard let jpegData = image.jpegData(compressionQuality: 0.85) else { return }
        let meta = DiskMeta(
            pageCount: pageCount,
            pdfMtime: mtime(of: url),
            sidecarMtime: mtime(of: sidecarURL)
        )
        if let metaData = try? JSONEncoder().encode(meta) {
            try? jpegData.write(to: imageFileURL(for: key), options: .atomic)
            try? metaData.write(to: metaFileURL(for: key), options: .atomic)
        }
    }
    #elseif canImport(AppKit)
    func image(for url: URL) -> NSImage? {
        imageCache.object(forKey: url as NSURL)
    }

    func setImage(_ image: NSImage, for url: URL) {
        imageCache.setObject(image, forKey: url as NSURL)
    }

    func diskCached(for url: URL, sidecarURL: URL?) -> (image: NSImage, pageCount: Int)? {
        let key = diskKey(for: url)
        guard let metaData = try? Data(contentsOf: metaFileURL(for: key)),
              let meta = try? JSONDecoder().decode(DiskMeta.self, from: metaData) else {
            return nil
        }
        let currentPdfMtime = mtime(of: url)
        let currentSidecarMtime = mtime(of: sidecarURL)
        guard abs(meta.pdfMtime - currentPdfMtime) < 0.5,
              abs(meta.sidecarMtime - currentSidecarMtime) < 0.5,
              let imgData = try? Data(contentsOf: imageFileURL(for: key)),
              let img = NSImage(data: imgData) else {
            return nil
        }
        setImage(img, for: url)
        setPageCount(meta.pageCount, for: url)
        return (img, meta.pageCount)
    }

    func saveToDisk(_ image: NSImage, pageCount: Int, for url: URL, sidecarURL: URL?) {
        let key = diskKey(for: url)
        guard let tiff = image.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff),
              let jpegData = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.85]) else {
            return
        }
        let meta = DiskMeta(
            pageCount: pageCount,
            pdfMtime: mtime(of: url),
            sidecarMtime: mtime(of: sidecarURL)
        )
        if let metaData = try? JSONEncoder().encode(meta) {
            try? jpegData.write(to: imageFileURL(for: key), options: .atomic)
            try? metaData.write(to: metaFileURL(for: key), options: .atomic)
        }
    }
    #endif

    func pageCount(for url: URL) -> Int? {
        pageCountCache.object(forKey: url as NSURL)?.intValue
    }

    func setPageCount(_ count: Int, for url: URL) {
        pageCountCache.setObject(NSNumber(value: count), forKey: url as NSURL)
    }
}

private struct PDFScanThumbnailView: View {
    let url: URL
    let sidecarURL: URL
    let updateToken: UUID
    let syncStatus: ScanSyncStatus

    #if canImport(UIKit)
    @State private var thumbnailImage: UIImage? = nil
    #elseif canImport(AppKit)
    @State private var thumbnailImage: NSImage? = nil
    #endif
    @State private var pageCount: Int = 0
    @State private var loadFailed: Bool = false

    var body: some View {
        ZStack(alignment: .bottom) {
            ZStack {
                Color.white

                #if canImport(UIKit)
                if let img = thumbnailImage {
                    Image(uiImage: img)
                        .resizable()
                        .scaledToFit()
                } else if loadFailed {
                    VStack(spacing: 6) {
                        Image(systemName: "doc.text")
                            .font(.system(size: 24, weight: .light))
                            .foregroundColor(.secondary)
                        Text("Aperçu indisponible")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundColor(.secondary)
                    }
                } else {
                    ProgressView()
                        .controlSize(.small)
                }
                #elseif canImport(AppKit)
                if let img = thumbnailImage {
                    Image(nsImage: img)
                        .resizable()
                        .scaledToFit()
                } else if loadFailed {
                    VStack(spacing: 6) {
                        Image(systemName: "doc.text")
                            .font(.system(size: 24, weight: .light))
                            .foregroundColor(.secondary)
                        Text("Aperçu indisponible")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundColor(.secondary)
                    }
                } else {
                    ProgressView()
                        .controlSize(.small)
                }
                #endif
            }
            .aspectRatio(1 / 1.38, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .stroke(Color.black.opacity(0.12), lineWidth: 1)
            )
            .shadow(color: Color.black.opacity(0.14), radius: 6, x: 0, y: 3)

            if syncStatus == .uploading || syncStatus == .downloading {
                ZStack {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(.ultraThinMaterial)

                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.black.opacity(0.32))

                    VStack(spacing: 8) {
                        ProgressView()
                            .controlSize(.regular)
                            .tint(.white)

                        Text(overlayLabel(for: syncStatus))
                            .font(.system(size: 11, weight: .bold, design: .rounded))
                            .foregroundColor(.white)
                            .shadow(color: .black.opacity(0.7), radius: 4)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 6)
                    }
                }
                .aspectRatio(1 / 1.38, contentMode: .fit)
                .transition(.opacity)
            }

            if pageCount > 0 {
                HStack {
                    Spacer()
                    HStack(spacing: 3) {
                        Image(systemName: "doc.on.doc")
                            .font(.system(size: 8))
                        Text("\(pageCount) p.")
                            .font(.system(size: 9, weight: .bold))
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(Color.black.opacity(0.72))
                    .foregroundColor(.white)
                    .clipShape(Capsule())
                }
                .padding(6)
            }
        }
        .task(id: "\(url.path)_\(updateToken.uuidString)") {
            loadThumbnail()
        }
    }

    private func overlayLabel(for status: ScanSyncStatus) -> String {
        switch status {
        case .downloading:
            return "Téléchargement..."
        case .uploading:
            return "Envoi vers Dropbox..."
        default:
            return ""
        }
    }

    private func loadThumbnail() {
        loadFailed = false

        if let cached = PDFThumbnailMemoryCache.shared.image(for: url) {
            self.thumbnailImage = cached
            self.pageCount = PDFThumbnailMemoryCache.shared.pageCount(for: url) ?? 0
            return
        }

        let targetURL = url
        let targetSidecarURL = sidecarURL
        Task.detached(priority: .userInitiated) {
            // 1. Vérifier le cache disque (JPEG + mtime PDF/sidecar) avant de parser le PDF (< 5 ms)
            if let diskHit = PDFThumbnailMemoryCache.shared.diskCached(for: targetURL, sidecarURL: targetSidecarURL) {
                await MainActor.run {
                    self.thumbnailImage = diskHit.image
                    self.pageCount = diskHit.pageCount
                    self.loadFailed = false
                }
                return
            }

            // 2. Sinon, rendre la page 0 + annotations et persister en RAM et sur disque
            guard let doc = PDFDocument(url: targetURL), let page = doc.page(at: 0) else {
                await MainActor.run {
                    self.loadFailed = true
                }
                return
            }
            let count = doc.pageCount

            var page0Payload: PageAnnotationPayload? = nil
            if let sidecarData = try? Data(contentsOf: targetSidecarURL) {
                let decoder = JSONDecoder()
                decoder.dateDecodingStrategy = .iso8601
                if let sidecar = try? decoder.decode(ScanAnnotationSidecar.self, from: sidecarData) {
                    page0Payload = sidecar.pagePayload(for: 0)
                }
            }

            if let thumb = PDFEngine.shared.renderPageThumbnail(page: page, payload: page0Payload) {
                PDFThumbnailMemoryCache.shared.setImage(thumb, for: targetURL)
                PDFThumbnailMemoryCache.shared.setPageCount(count, for: targetURL)
                PDFThumbnailMemoryCache.shared.saveToDisk(thumb, pageCount: count, for: targetURL, sidecarURL: targetSidecarURL)
                await MainActor.run {
                    self.thumbnailImage = thumb
                    self.pageCount = count
                    self.loadFailed = false
                }
            } else {
                await MainActor.run {
                    self.loadFailed = true
                }
            }
        }
    }
}

// MARK: - Helpers Liquid Glass, Prévisualisation Scrubber & Rejet de Paume

private struct AdaptiveGlassCapsuleModifier: ViewModifier {
    var isInteractive: Bool = false
    var strokeOpacity: Double = 0.16

    func body(content: Content) -> some View {
        if #available(iOS 26.0, macOS 26.0, *) {
            if isInteractive {
                content.glassEffect(.regular.interactive(), in: Capsule())
            } else {
                content.glassEffect(.regular, in: Capsule())
            }
        } else {
            content
                .background(.ultraThinMaterial, in: Capsule())
                .overlay(
                    Capsule()
                        .stroke(Color.primary.opacity(strokeOpacity), lineWidth: 1)
                )
        }
    }
}

private struct AdaptiveGlassRoundedModifier: ViewModifier {
    let cornerRadius: CGFloat

    func body(content: Content) -> some View {
        if #available(iOS 26.0, macOS 26.0, *) {
            content.glassEffect(.regular, in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        } else {
            content
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .stroke(Color.primary.opacity(0.15), lineWidth: 1)
                )
        }
    }
}

private struct ScrubberTrackMetrics {
    let trackWidth: CGFloat
    let totalPages: Int
    let resumePageIndex: Int?
    let cursorWidth: CGFloat

    var minX: CGFloat {
        min(trackWidth * 0.5, cursorWidth * 0.5 + 2)
    }

    var maxX: CGFloat {
        max(minX, trackWidth - (cursorWidth * 0.5 + 2))
    }

    var usableWidth: CGFloat {
        max(1, maxX - minX)
    }

    func centerX(for pageIndex: Int) -> CGFloat {
        guard totalPages > 1 else { return trackWidth * 0.5 }
        let clamped = max(0, min(totalPages - 1, pageIndex))
        return minX + (CGFloat(clamped) / CGFloat(totalPages - 1)) * usableWidth
    }

    var progressFillWidth: CGFloat {
        guard let rIdx = resumePageIndex else { return 0 }
        if totalPages <= 1 || rIdx >= totalPages - 1 {
            return trackWidth
        }
        return centerX(for: rIdx)
    }

    func resolveDrag(atX rawX: CGFloat) -> (centerX: CGFloat, pageIndex: Int, snappedToResume: Bool) {
        guard totalPages > 1 else {
            return (trackWidth * 0.5, 0, resumePageIndex == 0)
        }
        let clampedX = min(maxX, max(minX, rawX))
        let snapRadius: CGFloat = 14
        if let rIdx = resumePageIndex {
            let resumeX = centerX(for: rIdx)
            if abs(clampedX - resumeX) <= snapRadius {
                return (resumeX, rIdx, true)
            }
        }
        let norm = (clampedX - minX) / usableWidth
        let page = max(0, min(totalPages - 1, Int((norm * CGFloat(totalPages - 1)).rounded())))
        return (clampedX, page, false)
    }
}

private actor ScrubberThumbnailRenderer {
    static let shared = ScrubberThumbnailRenderer()
    #if canImport(UIKit)
    private let cache = NSCache<NSString, UIImage>()
    #elseif canImport(AppKit)
    private let cache = NSCache<NSString, NSImage>()
    #endif

    init() {
        cache.countLimit = 120
    }

    private func key(for doc: PDFDocument, pageIndex: Int) -> NSString {
        "\(ObjectIdentifier(doc).hashValue)_\(pageIndex)" as NSString
    }

    #if canImport(UIKit)
    func renderThumbnail(for doc: PDFDocument, pageIndex: Int) -> UIImage? {
        let k = key(for: doc, pageIndex: pageIndex)
        if let hit = cache.object(forKey: k) { return hit }
        guard let page = doc.page(at: pageIndex) else { return nil }
        let thumb = page.thumbnail(of: CGSize(width: 180, height: 240), for: .cropBox)
        cache.setObject(thumb, forKey: k)
        return thumb
    }
    #elseif canImport(AppKit)
    func renderThumbnail(for doc: PDFDocument, pageIndex: Int) -> NSImage? {
        let k = key(for: doc, pageIndex: pageIndex)
        if let hit = cache.object(forKey: k) { return hit }
        guard let page = doc.page(at: pageIndex) else { return nil }
        let thumb = page.thumbnail(of: CGSize(width: 180, height: 240), for: .cropBox)
        cache.setObject(thumb, forKey: k)
        return thumb
    }
    #endif
}

private struct ScrubberCachedThumbnailView: View {
    let doc: PDFDocument
    let pageIndex: Int
    #if canImport(UIKit)
    @State private var thumbImage: UIImage? = nil
    #elseif canImport(AppKit)
    @State private var thumbImage: NSImage? = nil
    #endif
    @State private var loadedPageIndex: Int = -1

    var body: some View {
        ZStack {
            Color.white
            if let img = thumbImage {
                #if canImport(UIKit)
                Image(uiImage: img)
                    .resizable()
                    .scaledToFit()
                    .opacity(loadedPageIndex == pageIndex ? 1.0 : 0.45)
                #elseif canImport(AppKit)
                Image(nsImage: img)
                    .resizable()
                    .scaledToFit()
                    .opacity(loadedPageIndex == pageIndex ? 1.0 : 0.45)
                #endif
            } else {
                ProgressView()
                    .controlSize(.mini)
            }
        }
        .task(id: pageIndex) {
            let rendered = await ScrubberThumbnailRenderer.shared.renderThumbnail(for: doc, pageIndex: pageIndex)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                self.thumbImage = rendered
                self.loadedPageIndex = pageIndex
            }
        }
    }
}

#if canImport(UIKit)
private final class PalmSafeThumbCatcherView: UIView {
    var thumbHitMinX: CGFloat = 0
    var thumbHitMaxX: CGFloat = 0
    var isScrubInteractionEnabled: Bool = true

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard isScrubInteractionEnabled, !isHidden, alpha > 0.01 else { return nil }
        guard bounds.contains(point) else { return nil }
        guard point.x >= thumbHitMinX && point.x <= thumbHitMaxX else { return nil }
        return self
    }
}

private struct ScrubberPalmSafeThumbOverlay: UIViewRepresentable {
    let isEnabled: Bool
    let thumbCenterX: CGFloat
    let thumbHitHalfWidth: CGFloat
    let onBegan: (CGFloat) -> Void
    let onChanged: (CGFloat) -> Void
    let onEnded: (CGFloat) -> Void
    let onCancelled: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeUIView(context: Context) -> PalmSafeThumbCatcherView {
        let view = PalmSafeThumbCatcherView()
        view.backgroundColor = .clear
        view.isMultipleTouchEnabled = false
        view.thumbHitMinX = thumbCenterX - thumbHitHalfWidth
        view.thumbHitMaxX = thumbCenterX + thumbHitHalfWidth
        view.isScrubInteractionEnabled = isEnabled

        let pan = UIPanGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handlePan(_:)))
        pan.minimumNumberOfTouches = 1
        pan.maximumNumberOfTouches = 1
        pan.allowedTouchTypes = [
            NSNumber(value: UITouch.TouchType.direct.rawValue),
            NSNumber(value: UITouch.TouchType.pencil.rawValue)
        ]
        pan.delegate = context.coordinator
        view.addGestureRecognizer(pan)
        context.coordinator.panRecognizer = pan
        return view
    }

    func updateUIView(_ uiView: PalmSafeThumbCatcherView, context: Context) {
        context.coordinator.parent = self
        uiView.isScrubInteractionEnabled = isEnabled
        uiView.thumbHitMinX = thumbCenterX - thumbHitHalfWidth
        uiView.thumbHitMaxX = thumbCenterX + thumbHitHalfWidth
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var parent: ScrubberPalmSafeThumbOverlay
        weak var panRecognizer: UIPanGestureRecognizer?

        init(_ parent: ScrubberPalmSafeThumbOverlay) {
            self.parent = parent
        }

        @objc func handlePan(_ pan: UIPanGestureRecognizer) {
            guard let view = pan.view else { return }
            let x = pan.location(in: view).x
            switch pan.state {
            case .began:
                parent.onBegan(x)
            case .changed:
                parent.onChanged(x)
            case .ended:
                parent.onEnded(x)
            case .cancelled, .failed:
                parent.onCancelled()
            default:
                break
            }
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            guard parent.isEnabled, let view = gestureRecognizer.view else { return false }
            // Rejeter toute touche directe large typique d'une paume ou d'un poignet
            if touch.type == .direct && touch.majorRadius > 32 {
                return false
            }
            let x = touch.location(in: view).x
            return abs(x - parent.thumbCenterX) <= parent.thumbHitHalfWidth + 4
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard parent.isEnabled,
                  let pan = gestureRecognizer as? UIPanGestureRecognizer,
                  let view = pan.view else { return false }
            let vel = pan.velocity(in: view)
            // Laisser passer un balayage vertical rapide vers le haut (geste système barre d'accueil)
            if abs(vel.y) > abs(vel.x) * 1.6 && abs(vel.y) > 140 {
                return false
            }
            return true
        }
    }
}
#endif

// MARK: - ===============================================================
// MARK: - TOILE INTERACTIVE HAUTE RÉSOLUTION (UIKit UIScrollView + PencilKit)
// MARK: - ===============================================================

#if canImport(UIKit)
final class CenteringScrollView: UIScrollView {
    weak var containerView: UIView?
    var isAnimatingPageTransition: Bool = false
    var topClearance: CGFloat = 12
    var bottomClearance: CGFloat = 44

    override func layoutSubviews() {
        super.layoutSubviews()
        centerContent()
    }

    func centerContent() {
        guard !isAnimatingPageTransition, let container = containerView else { return }
        let boundsSize = bounds.size
        guard boundsSize.width > 0, boundsSize.height > 0 else { return }

        var frameToCenter = container.frame

        if frameToCenter.size.width < boundsSize.width {
            frameToCenter.origin.x = (boundsSize.width - frameToCenter.size.width) * 0.5
        } else {
            frameToCenter.origin.x = 0
        }

        // Centrage asymétrique au repos pour garder la copie entièrement au-dessus de la barre du bas,
        // tout en laissant le PDF s'étendre librement dessous lors d'un zoom.
        let usefulHeight = max(0, boundsSize.height - topClearance - bottomClearance)
        if frameToCenter.size.height <= usefulHeight {
            frameToCenter.origin.y = topClearance + (usefulHeight - frameToCenter.size.height) * 0.5
        } else if frameToCenter.size.height < boundsSize.height {
            let transitionSpan = max(1, boundsSize.height - usefulHeight)
            let progress = (boundsSize.height - frameToCenter.size.height) / transitionSpan
            frameToCenter.origin.y = max(0, topClearance * progress)
        } else {
            frameToCenter.origin.y = 0
        }

        container.frame = frameToCenter
    }
}

public struct InteractivePDFCanvasView: UIViewRepresentable {
    public let document: PDFDocument?
    public let pageIndex: Int
    @Binding public var drawing: PKDrawing
    @Binding public var zoomScale: CGFloat
    public let tool: CorrectionToolType
    public let activeColor: Color
    public let pencilWidth: CGFloat
    public let highlighterColor: Color
    public let highlighterWidth: CGFloat
    public let eraserWidth: CGFloat
    public let stamps: [PlacedStampItem]
    public let texts: [PlacedTextItem]
    public let isPerformingUndoRedo: Bool
    public let onStrokeFinished: (PKDrawing, PKDrawing) -> Void
    public let onUpdateStamp: (PlacedStampItem, CGFloat, CGFloat) -> Void
    public let onDeleteStamp: (UUID) -> Void
    public let onUpdateText: (PlacedTextItem, CGFloat, CGFloat) -> Void
    public let onDeleteText: (UUID) -> Void
    public let onTapText: (PlacedTextItem) -> Void
    public let onNextPage: () -> Void
    public let onPreviousPage: () -> Void
    public var onPencilDoubleTap: (() -> Void)? = nil
    public var onPencilDrawingActiveChanged: ((Bool) -> Void)? = nil
    public var viewportSize: CGSize = .zero

    public func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    public func makeUIView(context: Context) -> UIScrollView {
        let scrollView = CenteringScrollView()
        scrollView.contentInsetAdjustmentBehavior = .never
        scrollView.minimumZoomScale = 1.0
        scrollView.maximumZoomScale = 4.0
        scrollView.bouncesZoom = true
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.showsVerticalScrollIndicator = false
        scrollView.backgroundColor = .clear
        scrollView.delegate = context.coordinator
        context.coordinator.scrollView = scrollView

        let containerView = UIView()
        containerView.backgroundColor = .white
        containerView.layer.shadowColor = UIColor.black.cgColor
        containerView.layer.shadowOpacity = 0.22
        containerView.layer.shadowRadius = 16
        containerView.layer.shadowOffset = CGSize(width: 0, height: 6)
        scrollView.addSubview(containerView)
        scrollView.containerView = containerView
        context.coordinator.containerView = containerView

        let imageView = UIImageView()
        imageView.contentMode = .scaleAspectFit
        imageView.backgroundColor = .white
        containerView.addSubview(imageView)
        context.coordinator.imageView = imageView

        let canvasView = PKCanvasView()
        canvasView.backgroundColor = .clear
        canvasView.isOpaque = false
        canvasView.delegate = context.coordinator
        #if targetEnvironment(simulator)
        canvasView.drawingPolicy = .anyInput
        #else
        canvasView.drawingPolicy = .pencilOnly
        #endif
        containerView.addSubview(canvasView)
        context.coordinator.canvasView = canvasView

        let stampsOverlay = PassThroughOverlayView()
        stampsOverlay.backgroundColor = .clear
        containerView.addSubview(stampsOverlay)
        context.coordinator.stampsOverlay = stampsOverlay

        // Double-tap pour zoomer / réinitialiser
        let doubleTap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleDoubleTap(_:)))
        doubleTap.numberOfTapsRequired = 2
        scrollView.addGestureRecognizer(doubleTap)

        // Swipes horizontaux pour changer de page (quand zoom == 1.0)
        let swipeLeft = UISwipeGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleSwipeLeft(_:)))
        swipeLeft.direction = .left
        swipeLeft.delegate = context.coordinator
        scrollView.addGestureRecognizer(swipeLeft)
        context.coordinator.swipeLeft = swipeLeft

        let swipeRight = UISwipeGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleSwipeRight(_:)))
        swipeRight.direction = .right
        swipeRight.delegate = context.coordinator
        scrollView.addGestureRecognizer(swipeRight)
        context.coordinator.swipeRight = swipeRight

        // Double-tap matériel sur l'Apple Pencil (2e gén. / Pro)
        let pencilInteraction = UIPencilInteraction()
        pencilInteraction.delegate = context.coordinator
        scrollView.addInteraction(pencilInteraction)

        return scrollView
    }

    public func updateUIView(_ scrollView: UIScrollView, context: Context) {
        context.coordinator.parent = self

        guard let doc = document, let page = doc.page(at: pageIndex) else { return }
        let coordinator = context.coordinator

        // 1. Mise à jour de la page affichée (et adaptation lors d'une rotation d'écran)
        let resolvedViewport: CGSize = (viewportSize.width > 0 && viewportSize.height > 0)
            ? viewportSize
            : scrollView.bounds.size
        guard resolvedViewport.width > 0, resolvedViewport.height > 0 else { return }

        let viewportChanged = (
            abs(resolvedViewport.width - coordinator.lastViewportSize.width) > 2 ||
            abs(resolvedViewport.height - coordinator.lastViewportSize.height) > 2
        )
        let previousPageIndex = coordinator.lastLoadedPageIndex
        let isPageTurn = (coordinator.lastDocument === doc)
            && previousPageIndex >= 0
            && previousPageIndex != pageIndex
            && !viewportChanged

        var outgoingSnapshot: UIView? = nil
        if isPageTurn, let container = coordinator.containerView {
            let centeringScrollView = scrollView as? CenteringScrollView
            centeringScrollView?.isAnimatingPageTransition = false
            container.layer.removeAllAnimations()
            scrollView.setZoomScale(1.0, animated: false)
            container.transform = .identity
            container.alpha = 1.0
            centeringScrollView?.centerContent()

            coordinator.activeTransitionSnapshot?.removeFromSuperview()
            if let snap = container.snapshotView(afterScreenUpdates: false) {
                snap.frame = container.frame
                snap.isUserInteractionEnabled = false
                scrollView.insertSubview(snap, belowSubview: container)
                coordinator.activeTransitionSnapshot = snap
                outgoingSnapshot = snap
            }
        }

        let resolvedBottomClearance = computeBottomClearance(for: scrollView)
        let clearanceChanged = abs(resolvedBottomClearance - coordinator.lastBottomClearance) > 1
        let shouldRender = (coordinator.lastLoadedPageIndex != pageIndex || coordinator.lastDocument !== doc) || viewportChanged || clearanceChanged
        if shouldRender {
            coordinator.lastLoadedPageIndex = pageIndex
            coordinator.lastDocument = doc
            coordinator.lastViewportSize = resolvedViewport
            coordinator.lastBottomClearance = resolvedBottomClearance
            coordinator.isProgrammaticZoomUpdate = true
            scrollView.setZoomScale(1.0, animated: false)
            coordinator.isProgrammaticZoomUpdate = false

            renderPage(page, in: scrollView, viewportSize: resolvedViewport, coordinator: coordinator)
        } else if !coordinator.isZoomingFromUser, abs(scrollView.zoomScale - zoomScale) > 0.02 {
            coordinator.isProgrammaticZoomUpdate = true
            scrollView.setZoomScale(min(4.0, max(1.0, zoomScale)), animated: true)
            coordinator.isProgrammaticZoomUpdate = false
        }

        // 2. Synchronisation du tracé PencilKit (coordonnées canoniques pageBounds <-> vue canvas)
        if let canvasView = coordinator.canvasView {
            let needsCanvasSync = (drawing != coordinator.committedCanonicalDrawing) || shouldRender
            if needsCanvasSync {
                let viewDrawing = coordinator.denormalizeDrawing(drawing, toViewSize: coordinator.currentViewSize)
                coordinator.isProgrammaticUpdate = true
                canvasView.drawing = viewDrawing
                coordinator.committedCanonicalDrawing = drawing
                coordinator.isProgrammaticUpdate = false
            }

            // Outil actif
            switch tool {
            case .pencil:
                canvasView.isUserInteractionEnabled = true
                let color = UIColor(activeColor)
                canvasView.tool = PKInkingTool(.pen, color: color, width: pencilWidth)
            case .highlighter:
                canvasView.isUserInteractionEnabled = true
                let color = UIColor(highlighterColor).withAlphaComponent(0.60)
                canvasView.tool = PKInkingTool(.marker, color: color, width: highlighterWidth)
            case .eraser:
                canvasView.isUserInteractionEnabled = true
                if #available(iOS 14.0, *) {
                    canvasView.tool = PKEraserTool(.bitmap, width: eraserWidth)
                } else {
                    canvasView.tool = PKEraserTool(.vector)
                }
            case .text, .stamp:
                canvasView.isUserInteractionEnabled = false
            }
        }

        // 3. Synchronisation des tampons et textes
        coordinator.syncStampsAndTexts(stamps: stamps, texts: texts)

        // 4. Effet "copie qui glisse" lors du changement de page
        if isPageTurn, let container = coordinator.containerView {
            let movingForward = pageIndex > previousPageIndex
            let travel = max(scrollView.bounds.width * 0.55, 220)
            let incomingOffsetX = movingForward ? travel : -travel
            let outgoingOffsetX = movingForward ? -(travel * 0.35) : (travel * 0.35)

            coordinator.transitionGeneration += 1
            let currentGen = coordinator.transitionGeneration
            (scrollView as? CenteringScrollView)?.isAnimatingPageTransition = true

            container.transform = CGAffineTransform(translationX: incomingOffsetX, y: 0)
                .scaledBy(x: 0.985, y: 0.985)
            container.alpha = 0.92
            scrollView.bringSubviewToFront(container)

            UIView.animate(
                withDuration: 0.25,
                delay: 0,
                usingSpringWithDamping: 0.88,
                initialSpringVelocity: 0.55,
                options: [.allowUserInteraction, .curveEaseOut]
            ) {
                container.transform = .identity
                container.alpha = 1.0

                outgoingSnapshot?.transform = CGAffineTransform(translationX: outgoingOffsetX, y: 0)
                    .scaledBy(x: 0.96, y: 0.96)
                outgoingSnapshot?.alpha = 0.0
            } completion: { _ in
                outgoingSnapshot?.removeFromSuperview()
                if coordinator.activeTransitionSnapshot === outgoingSnapshot {
                    coordinator.activeTransitionSnapshot = nil
                }
                if coordinator.transitionGeneration == currentGen {
                    container.transform = .identity
                    container.alpha = 1.0
                    let centering = scrollView as? CenteringScrollView
                    centering?.isAnimatingPageTransition = false
                    centering?.centerContent()
                }
            }
        }
    }

    private func computeBottomClearance(for scrollView: UIScrollView) -> CGFloat {
        let activeWindow = scrollView.window
            ?? UIApplication.shared.connectedScenes
                .compactMap { $0 as? UIWindowScene }
                .flatMap(\.windows)
                .first(where: \.isKeyWindow)
        let bottomInset = max(scrollView.safeAreaInsets.bottom, activeWindow?.safeAreaInsets.bottom ?? 0)
        return max(44, bottomInset + 44)
    }

    private func renderPage(_ page: PDFPage, in scrollView: UIScrollView, viewportSize: CGSize, coordinator: Coordinator) {
        let pageBounds = page.bounds(for: .cropBox)
        guard pageBounds.width > 0, pageBounds.height > 0,
              viewportSize.width > 0, viewportSize.height > 0 else { return }

        let viewportW = viewportSize.width
        let viewportH = viewportSize.height
        let topMargin: CGFloat = 12
        let bottomClearance = computeBottomClearance(for: scrollView)

        if let centering = scrollView as? CenteringScrollView {
            centering.topClearance = topMargin
            centering.bottomClearance = bottomClearance
        }

        // Réservation asymétrique : ~12pt en haut, ~64pt en bas sur iPad moderne pour garder 100% de la copie au-dessus de la barre
        let availableW = viewportW - 48
        let availableH = max(120, viewportH - topMargin - bottomClearance)
        let fitScale = min(availableW / pageBounds.width, availableH / pageBounds.height)
        let displayW = round(pageBounds.width * fitScale)
        let displayH = round(pageBounds.height * fitScale)

        let targetFrame = CGRect(x: 0, y: 0, width: displayW, height: displayH)
        coordinator.currentPageSize = pageBounds.size
        coordinator.currentViewSize = targetFrame.size
        coordinator.containerView?.frame = targetFrame
        coordinator.imageView?.frame = targetFrame
        coordinator.canvasView?.frame = targetFrame
        coordinator.stampsOverlay?.frame = targetFrame
        scrollView.contentSize = targetFrame.size
        scrollView.contentInset = .zero
        scrollView.contentOffset = .zero

        (scrollView as? CenteringScrollView)?.centerContent()

        // Rendu Retina net
        let format = UIGraphicsImageRendererFormat()
        format.scale = 2.0
        let renderer = UIGraphicsImageRenderer(size: targetFrame.size, format: format)
        let rendered = renderer.image { ctx in
            UIColor.white.setFill()
            ctx.fill(CGRect(origin: .zero, size: targetFrame.size))
            let cg = ctx.cgContext
            cg.saveGState()
            cg.translateBy(x: 0, y: displayH)
            cg.scaleBy(x: displayW / pageBounds.width, y: -displayH / pageBounds.height)
            page.draw(with: .cropBox, to: cg)
            cg.restoreGState()
        }
        coordinator.imageView?.image = rendered
    }

    public final class Coordinator: NSObject, UIScrollViewDelegate, PKCanvasViewDelegate, UIGestureRecognizerDelegate, UIPencilInteractionDelegate {
        var parent: InteractivePDFCanvasView
        weak var scrollView: UIScrollView?
        weak var containerView: UIView?
        weak var imageView: UIImageView?
        weak var canvasView: PKCanvasView?
        weak var stampsOverlay: UIView?
        var lastLoadedPageIndex: Int = -1
        weak var lastDocument: PDFDocument?
        var lastViewportSize: CGSize = .zero
        var lastBottomClearance: CGFloat = 44
        var currentPageSize: CGSize = CGSize(width: 595.2, height: 841.8)
        var currentViewSize: CGSize = CGSize(width: 595.2, height: 841.8)
        var committedCanonicalDrawing: PKDrawing = PKDrawing()
        var isProgrammaticUpdate: Bool = false
        var isProgrammaticZoomUpdate: Bool = false
        var isZoomingFromUser: Bool = false
        weak var swipeLeft: UISwipeGestureRecognizer?
        weak var swipeRight: UISwipeGestureRecognizer?
        weak var activeTransitionSnapshot: UIView?
        var transitionGeneration: Int = 0

        init(_ parent: InteractivePDFCanvasView) {
            self.parent = parent
            self.committedCanonicalDrawing = parent.drawing
            super.init()
        }

        func canonicalizeDrawing(_ viewDrawing: PKDrawing, fromViewSize viewSize: CGSize) -> PKDrawing {
            guard viewSize.width > 0, viewSize.height > 0,
                  currentPageSize.width > 0, currentPageSize.height > 0,
                  !viewDrawing.strokes.isEmpty else {
                return viewDrawing
            }
            let transform = CGAffineTransform(
                scaleX: currentPageSize.width / viewSize.width,
                y: currentPageSize.height / viewSize.height
            )
            return viewDrawing.transformed(using: transform)
        }

        func denormalizeDrawing(_ canonicalDrawing: PKDrawing, toViewSize viewSize: CGSize) -> PKDrawing {
            guard viewSize.width > 0, viewSize.height > 0,
                  currentPageSize.width > 0, currentPageSize.height > 0,
                  !canonicalDrawing.strokes.isEmpty else {
                return canonicalDrawing
            }
            let transform = CGAffineTransform(
                scaleX: viewSize.width / currentPageSize.width,
                y: viewSize.height / currentPageSize.height
            )
            return canonicalDrawing.transformed(using: transform)
        }

        public func viewForZooming(in scrollView: UIScrollView) -> UIView? {
            return containerView
        }

        public func scrollViewWillBeginZooming(_ scrollView: UIScrollView, with view: UIView?) {
            isZoomingFromUser = true
        }

        public func scrollViewDidEndZooming(_ scrollView: UIScrollView, with view: UIView?, atScale scale: CGFloat) {
            isZoomingFromUser = false
            let snapped = (scale < 1.03) ? 1.0 : scale
            if abs(parent.zoomScale - snapped) > 0.005 {
                DispatchQueue.main.async {
                    self.parent.zoomScale = snapped
                }
            }
        }

        public func scrollViewDidZoom(_ scrollView: UIScrollView) {
            let centering = scrollView as? CenteringScrollView
            let bottomInset: CGFloat = scrollView.zoomScale > 1.02 ? (centering?.bottomClearance ?? 64) : 0
            if abs(scrollView.contentInset.bottom - bottomInset) > 0.5 {
                scrollView.contentInset = UIEdgeInsets(top: 0, left: 0, bottom: bottomInset, right: 0)
            }
            centering?.centerContent()
            if !isProgrammaticZoomUpdate && abs(parent.zoomScale - scrollView.zoomScale) > 0.005 {
                let currentScale = scrollView.zoomScale
                DispatchQueue.main.async {
                    self.parent.zoomScale = currentScale
                }
            }
        }

        public func canvasViewDidBeginUsingTool(_ canvasView: PKCanvasView) {
            parent.onPencilDrawingActiveChanged?(true)
        }

        public func canvasViewDidEndUsingTool(_ canvasView: PKCanvasView) {
            parent.onPencilDrawingActiveChanged?(false)
        }

        public func canvasViewDrawingDidChange(_ canvasView: PKCanvasView) {
            guard !isProgrammaticUpdate, !parent.isPerformingUndoRedo else { return }
            let oldCanonical = committedCanonicalDrawing
            let newCanonical = canonicalizeDrawing(canvasView.drawing, fromViewSize: canvasView.bounds.size)
            if oldCanonical != newCanonical {
                committedCanonicalDrawing = newCanonical
                parent.drawing = newCanonical
                parent.onStrokeFinished(oldCanonical, newCanonical)
            }
        }

        @objc func handleDoubleTap(_ gesture: UITapGestureRecognizer) {
            guard let sv = scrollView, let container = containerView else { return }
            if sv.zoomScale > 1.05 {
                sv.setZoomScale(1.0, animated: true)
            } else {
                let point = gesture.location(in: container)
                let zoomRect = CGRect(
                    x: point.x - (sv.bounds.width / 4.4),
                    y: point.y - (sv.bounds.height / 4.4),
                    width: sv.bounds.width / 2.2,
                    height: sv.bounds.height / 2.2
                )
                sv.zoom(to: zoomRect, animated: true)
            }
        }

        @objc func handleSwipeLeft(_ gesture: UISwipeGestureRecognizer) {
            if (scrollView?.zoomScale ?? 1.0) <= 1.05 {
                parent.onNextPage()
            }
        }

        @objc func handleSwipeRight(_ gesture: UISwipeGestureRecognizer) {
            if (scrollView?.zoomScale ?? 1.0) <= 1.05 {
                parent.onPreviousPage()
            }
        }

        public func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            if gestureRecognizer == swipeLeft || gestureRecognizer == swipeRight {
                return (scrollView?.zoomScale ?? 1.0) <= 1.05
            }
            return true
        }

        public func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            return false
        }

        public func pencilInteractionDidTap(_ interaction: UIPencilInteraction) {
            parent.onPencilDoubleTap?()
        }

        func syncStampsAndTexts(stamps: [PlacedStampItem], texts: [PlacedTextItem]) {
            guard let overlay = stampsOverlay, let container = containerView else { return }
            let w = container.bounds.width
            let h = container.bounds.height
            guard w > 0, h > 0 else { return }

            overlay.subviews.forEach { $0.removeFromSuperview() }

            // Dessin des tampons
            for item in stamps {
                let badge = StampBadgeUIKitView(item: item, containerBounds: container.bounds) { [weak self] newX, newY in
                    var updated = item
                    let oldX = CGFloat(item.xRatio)
                    let oldY = CGFloat(item.yRatio)
                    updated.xRatio = Double(newX)
                    updated.yRatio = Double(newY)
                    self?.parent.onUpdateStamp(updated, oldX, oldY)
                } onDelete: { [weak self] in
                    self?.parent.onDeleteStamp(item.id)
                }
                overlay.addSubview(badge)
            }

            // Dessin des textes
            for item in texts {
                let textBadge = TextBadgeUIKitView(item: item, containerBounds: container.bounds) { [weak self] newX, newY in
                    var updated = item
                    let oldX = CGFloat(item.xRatio)
                    let oldY = CGFloat(item.yRatio)
                    updated.xRatio = Double(newX)
                    updated.yRatio = Double(newY)
                    self?.parent.onUpdateText(updated, oldX, oldY)
                } onDelete: { [weak self] in
                    self?.parent.onDeleteText(item.id)
                } onTap: { [weak self] in
                    self?.parent.onTapText(item)
                }
                overlay.addSubview(textBadge)
            }
        }
    }
}

// Vue superposée transparente qui laisse passer les touches s'il n'y a pas de sous-vue touchée
public final class PassThroughOverlayView: UIView {
    public override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let view = super.hitTest(point, with: event)
        return view == self ? nil : view
    }
}

// Badge UIKit pour un Tampon pédagogique draggable
private final class StampBadgeUIKitView: UIView {
    let item: PlacedStampItem
    let onMoved: (CGFloat, CGFloat) -> Void
    let onDelete: () -> Void

    init(item: PlacedStampItem, containerBounds: CGRect, onMoved: @escaping (CGFloat, CGFloat) -> Void, onDelete: @escaping () -> Void) {
        self.item = item
        self.onMoved = onMoved
        self.onDelete = onDelete
        super.init(frame: .zero)

        backgroundColor = UIColor(hexString: item.stamp.bgHex)
        layer.cornerRadius = 14
        layer.masksToBounds = true
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOpacity = 0.25
        layer.shadowRadius = 4
        layer.shadowOffset = CGSize(width: 0, height: 2)

        let hStack = UIStackView()
        hStack.axis = .horizontal
        hStack.spacing = 6
        hStack.alignment = .center
        hStack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(hStack)

        let iconView = UIImageView(image: UIImage(systemName: item.stamp.icon))
        iconView.tintColor = .white
        iconView.contentMode = .scaleAspectFit
        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.widthAnchor.constraint(equalToConstant: 14).isActive = true
        iconView.heightAnchor.constraint(equalToConstant: 14).isActive = true
        hStack.addArrangedSubview(iconView)

        let label = UILabel()
        label.text = item.stamp.title
        label.textColor = .white
        label.font = UIFont.systemFont(ofSize: 12.5, weight: .bold)
        hStack.addArrangedSubview(label)

        let deleteBtn = UIButton(type: .system)
        deleteBtn.setImage(UIImage(systemName: "xmark.circle.fill"), for: .normal)
        deleteBtn.tintColor = UIColor.white.withAlphaComponent(0.85)
        deleteBtn.addTarget(self, action: #selector(deleteTapped), for: .touchUpInside)
        deleteBtn.translatesAutoresizingMaskIntoConstraints = false
        deleteBtn.widthAnchor.constraint(equalToConstant: 16).isActive = true
        deleteBtn.heightAnchor.constraint(equalToConstant: 16).isActive = true
        hStack.addArrangedSubview(deleteBtn)

        NSLayoutConstraint.activate([
            hStack.topAnchor.constraint(equalTo: topAnchor, constant: 5),
            hStack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -5),
            hStack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            hStack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8)
        ])

        let size = systemLayoutSizeFitting(UIView.layoutFittingCompressedSize)
        frame = CGRect(
            x: CGFloat(item.xRatio) * containerBounds.width - size.width / 2,
            y: CGFloat(item.yRatio) * containerBounds.height - size.height / 2,
            width: size.width,
            height: size.height
        )

        let pan = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
        addGestureRecognizer(pan)
    }

    required init?(coder: NSCoder) { fatalError() }

    @objc func deleteTapped() {
        onDelete()
    }

    @objc func handlePan(_ gesture: UIPanGestureRecognizer) {
        guard let superview = superview else { return }
        let translation = gesture.translation(in: superview)
        center = CGPoint(x: center.x + translation.x, y: center.y + translation.y)
        gesture.setTranslation(.zero, in: superview)

        if gesture.state == .ended {
            let xRatio = max(0.05, min(0.95, center.x / superview.bounds.width))
            let yRatio = max(0.05, min(0.95, center.y / superview.bounds.height))
            onMoved(xRatio, yRatio)
        }
    }
}

// Badge UIKit pour une Annotation Texte draggable
private final class TextBadgeUIKitView: UIView {
    let item: PlacedTextItem
    let onMoved: (CGFloat, CGFloat) -> Void
    let onDelete: () -> Void
    let onTap: () -> Void

    init(item: PlacedTextItem, containerBounds: CGRect, onMoved: @escaping (CGFloat, CGFloat) -> Void, onDelete: @escaping () -> Void, onTap: @escaping () -> Void) {
        self.item = item
        self.onMoved = onMoved
        self.onDelete = onDelete
        self.onTap = onTap
        super.init(frame: .zero)

        backgroundColor = UIColor.systemBackground.withAlphaComponent(0.85)
        layer.cornerRadius = 8
        layer.borderWidth = 1
        layer.borderColor = UIColor(hexString: item.colorHex).withAlphaComponent(0.45).cgColor
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOpacity = 0.12
        layer.shadowRadius = 4
        layer.shadowOffset = CGSize(width: 0, height: 2)

        let hStack = UIStackView()
        hStack.axis = .horizontal
        hStack.spacing = 6
        hStack.alignment = .center
        hStack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(hStack)

        let label = UILabel()
        label.text = item.text
        label.textColor = UIColor(hexString: item.colorHex)
        label.font = UIFont.systemFont(ofSize: CGFloat(item.fontSize), weight: .semibold)
        hStack.addArrangedSubview(label)

        let deleteBtn = UIButton(type: .system)
        deleteBtn.setImage(UIImage(systemName: "xmark.circle.fill"), for: .normal)
        deleteBtn.tintColor = UIColor.secondaryLabel
        deleteBtn.addTarget(self, action: #selector(deleteTapped), for: .touchUpInside)
        deleteBtn.translatesAutoresizingMaskIntoConstraints = false
        deleteBtn.widthAnchor.constraint(equalToConstant: 16).isActive = true
        deleteBtn.heightAnchor.constraint(equalToConstant: 16).isActive = true
        hStack.addArrangedSubview(deleteBtn)

        NSLayoutConstraint.activate([
            hStack.topAnchor.constraint(equalTo: topAnchor, constant: 4),
            hStack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -4),
            hStack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            hStack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6)
        ])

        let size = systemLayoutSizeFitting(UIView.layoutFittingCompressedSize)
        frame = CGRect(
            x: CGFloat(item.xRatio) * containerBounds.width - size.width / 2,
            y: CGFloat(item.yRatio) * containerBounds.height - size.height / 2,
            width: size.width,
            height: size.height
        )

        let pan = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
        addGestureRecognizer(pan)

        let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap))
        addGestureRecognizer(tap)
    }

    required init?(coder: NSCoder) { fatalError() }

    @objc func deleteTapped() {
        onDelete()
    }

    @objc func handleTap() {
        onTap()
    }

    @objc func handlePan(_ gesture: UIPanGestureRecognizer) {
        guard let superview = superview else { return }
        let translation = gesture.translation(in: superview)
        center = CGPoint(x: center.x + translation.x, y: center.y + translation.y)
        gesture.setTranslation(.zero, in: superview)

        if gesture.state == .ended {
            let xRatio = max(0.05, min(0.95, center.x / superview.bounds.width))
            let yRatio = max(0.05, min(0.95, center.y / superview.bounds.height))
            onMoved(xRatio, yRatio)
        }
    }
}

// Extension utilitaire UIColor Hex
private extension UIColor {
    convenience init(hexString: String) {
        let hex = hexString.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        var int: UInt64 = 0
        Scanner(string: hex).scanHexInt64(&int)
        let a, r, g, b: UInt64
        switch hex.count {
        case 6:
            (a, r, g, b) = (255, int >> 16, int >> 8 & 0xFF, int & 0xFF)
        default:
            (a, r, g, b) = (255, 0, 0, 0)
        }
        self.init(
            red: CGFloat(r) / 255,
            green: CGFloat(g) / 255,
            blue: CGFloat(b) / 255,
            alpha: CGFloat(a) / 255
        )
    }
}
#elseif canImport(AppKit) && !canImport(UIKit)
private final class MacPDFPageNSView: NSView {
    var page: PDFPage? {
        didSet { needsDisplay = true }
    }
    var isZoomed: Bool = false
    var onNextPage: (() -> Void)?
    var onPreviousPage: (() -> Void)?
    var onZoomDelta: ((CGFloat) -> Void)?
    var onDoubleClick: (() -> Void)?

    private var accumulatedDelta: CGFloat = 0
    private var lastTurnTimestamp: TimeInterval = 0
    private var didTurnDuringGesture: Bool = false

    override var isOpaque: Bool { true }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 {
            onDoubleClick?()
        } else {
            super.mouseDown(with: event)
        }
    }

    override func scrollWheel(with event: NSEvent) {
        // ⌘ + molette / trackpad : zoom fluide
        if event.modifierFlags.contains(.command) {
            let step: CGFloat = event.hasPreciseScrollingDeltas ? 0.012 : 0.08
            let factor = max(0.85, min(1.15, 1.0 + event.scrollingDeltaY * step))
            if abs(factor - 1.0) > 0.001 {
                onZoomDelta?(factor)
            }
            return
        }

        // Si la page est zoomée, laisser le ScrollView parent faire défiler l'intérieur de la copie
        if isZoomed {
            super.scrollWheel(with: event)
            return
        }

        // Ignorer l'inertie de fin de geste trackpad pour ne tourner qu'une seule page par geste
        if !event.momentumPhase.isEmpty {
            return
        }

        if event.phase == .began {
            accumulatedDelta = 0
            didTurnDuringGesture = false
        } else if event.phase == .ended || event.phase == .cancelled {
            accumulatedDelta = 0
            didTurnDuringGesture = false
            return
        }

        guard !didTurnDuringGesture else { return }

        let now = CFAbsoluteTimeGetCurrent()
        guard now - lastTurnTimestamp >= 0.25 else { return }

        let dx = event.scrollingDeltaX
        let dy = event.scrollingDeltaY
        let dominantDelta = abs(dx) > abs(dy) ? dx : dy
        let threshold: CGFloat = event.hasPreciseScrollingDeltas ? 24.0 : 1.5

        accumulatedDelta += dominantDelta
        if accumulatedDelta <= -threshold {
            accumulatedDelta = 0
            lastTurnTimestamp = now
            if !event.phase.isEmpty { didTurnDuringGesture = true }
            onNextPage?()
        } else if accumulatedDelta >= threshold {
            accumulatedDelta = 0
            lastTurnTimestamp = now
            if !event.phase.isEmpty { didTurnDuringGesture = true }
            onPreviousPage?()
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.white.setFill()
        bounds.fill()

        guard let page, let ctx = NSGraphicsContext.current?.cgContext else { return }
        let pageBox = page.bounds(for: .cropBox)
        guard pageBox.width > 0, pageBox.height > 0, bounds.width > 0, bounds.height > 0 else { return }

        ctx.saveGState()
        ctx.scaleBy(x: bounds.width / pageBox.width, y: bounds.height / pageBox.height)
        page.draw(with: .cropBox, to: ctx)
        ctx.restoreGState()
    }
}

private struct MacPDFPageRepresentable: NSViewRepresentable {
    let page: PDFPage
    let isZoomed: Bool
    let onNextPage: () -> Void
    let onPreviousPage: () -> Void
    let onZoomDelta: (CGFloat) -> Void
    let onDoubleClick: () -> Void

    func makeNSView(context: Context) -> MacPDFPageNSView {
        let view = MacPDFPageNSView()
        view.page = page
        view.isZoomed = isZoomed
        view.onNextPage = onNextPage
        view.onPreviousPage = onPreviousPage
        view.onZoomDelta = onZoomDelta
        view.onDoubleClick = onDoubleClick
        return view
    }

    func updateNSView(_ nsView: MacPDFPageNSView, context: Context) {
        nsView.isZoomed = isZoomed
        nsView.onNextPage = onNextPage
        nsView.onPreviousPage = onPreviousPage
        nsView.onZoomDelta = onZoomDelta
        nsView.onDoubleClick = onDoubleClick
        if nsView.page !== page {
            nsView.page = page
        }
    }
}

private func macHexColor(_ hexString: String) -> Color {
    let hex = hexString.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
    var int: UInt64 = 0
    Scanner(string: hex).scanHexInt64(&int)
    let r, g, b: UInt64
    switch hex.count {
    case 6:
        (r, g, b) = (int >> 16, int >> 8 & 0xFF, int & 0xFF)
    default:
        (r, g, b) = (0, 0, 0)
    }
    return Color(red: Double(r) / 255.0, green: Double(g) / 255.0, blue: Double(b) / 255.0)
}

public struct InteractivePDFCanvasView: View {
    public let document: PDFDocument?
    public let pageIndex: Int
    @Binding public var drawing: PKDrawing
    @Binding public var zoomScale: CGFloat
    public let tool: CorrectionToolType
    public let activeColor: Color
    public let pencilWidth: CGFloat
    public let highlighterColor: Color
    public let highlighterWidth: CGFloat
    public let eraserWidth: CGFloat
    public let stamps: [PlacedStampItem]
    public let texts: [PlacedTextItem]
    public let isPerformingUndoRedo: Bool
    public let onStrokeFinished: (PKDrawing, PKDrawing) -> Void
    public let onUpdateStamp: (PlacedStampItem, CGFloat, CGFloat) -> Void
    public let onDeleteStamp: (UUID) -> Void
    public let onUpdateText: (PlacedTextItem, CGFloat, CGFloat) -> Void
    public let onDeleteText: (UUID) -> Void
    public let onTapText: (PlacedTextItem) -> Void
    public let onNextPage: () -> Void
    public let onPreviousPage: () -> Void
    public let onPencilDoubleTap: (() -> Void)?
    public let onPencilDrawingActiveChanged: ((Bool) -> Void)?
    public let viewportSize: CGSize

    @State private var stampDragOffsets: [UUID: CGSize] = [:]
    @State private var textDragOffsets: [UUID: CGSize] = [:]
    @State private var pinchBaseZoom: CGFloat? = nil

    public init(
        document: PDFDocument?,
        pageIndex: Int,
        drawing: Binding<PKDrawing>,
        zoomScale: Binding<CGFloat> = .constant(1.0),
        tool: CorrectionToolType,
        activeColor: Color,
        pencilWidth: CGFloat,
        highlighterColor: Color,
        highlighterWidth: CGFloat,
        eraserWidth: CGFloat,
        stamps: [PlacedStampItem],
        texts: [PlacedTextItem],
        isPerformingUndoRedo: Bool,
        onStrokeFinished: @escaping (PKDrawing, PKDrawing) -> Void,
        onUpdateStamp: @escaping (PlacedStampItem, CGFloat, CGFloat) -> Void,
        onDeleteStamp: @escaping (UUID) -> Void,
        onUpdateText: @escaping (PlacedTextItem, CGFloat, CGFloat) -> Void,
        onDeleteText: @escaping (UUID) -> Void,
        onTapText: @escaping (PlacedTextItem) -> Void,
        onNextPage: @escaping () -> Void,
        onPreviousPage: @escaping () -> Void,
        onPencilDoubleTap: (() -> Void)? = nil,
        onPencilDrawingActiveChanged: ((Bool) -> Void)? = nil,
        viewportSize: CGSize = .zero
    ) {
        self.document = document
        self.pageIndex = pageIndex
        self._drawing = drawing
        self._zoomScale = zoomScale
        self.tool = tool
        self.activeColor = activeColor
        self.pencilWidth = pencilWidth
        self.highlighterColor = highlighterColor
        self.highlighterWidth = highlighterWidth
        self.eraserWidth = eraserWidth
        self.stamps = stamps
        self.texts = texts
        self.isPerformingUndoRedo = isPerformingUndoRedo
        self.onStrokeFinished = onStrokeFinished
        self.onUpdateStamp = onUpdateStamp
        self.onDeleteStamp = onDeleteStamp
        self.onUpdateText = onUpdateText
        self.onDeleteText = onDeleteText
        self.onTapText = onTapText
        self.onNextPage = onNextPage
        self.onPreviousPage = onPreviousPage
        self.onPencilDoubleTap = onPencilDoubleTap
        self.onPencilDrawingActiveChanged = onPencilDrawingActiveChanged
        self.viewportSize = viewportSize
    }

    public var body: some View {
        GeometryReader { geo in
            if let doc = document,
               pageIndex >= 0,
               pageIndex < doc.pageCount,
               let page = doc.page(at: pageIndex) {
                let pageBounds = page.bounds(for: .cropBox)
                let fittedSize = fittedPageSize(for: pageBounds.size, inside: geo.size)
                let clampedZoom = min(4.0, max(1.0, zoomScale))
                let zoomedSize = CGSize(
                    width: fittedSize.width * clampedZoom,
                    height: fittedSize.height * clampedZoom
                )

                ScrollView([.horizontal, .vertical], showsIndicators: clampedZoom > 1.02) {
                    ZStack {
                        Color.clear

                        ZStack {
                            MacPDFPageRepresentable(
                                page: page,
                                isZoomed: clampedZoom > 1.02,
                                onNextPage: onNextPage,
                                onPreviousPage: onPreviousPage,
                                onZoomDelta: { factor in
                                    let next = min(4.0, max(1.0, zoomScale * factor))
                                    zoomScale = (next < 1.03) ? 1.0 : next
                                },
                                onDoubleClick: {
                                    withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
                                        zoomScale = (zoomScale > 1.05) ? 1.0 : 2.0
                                    }
                                }
                            )
                            .frame(width: zoomedSize.width, height: zoomedSize.height)

                            if !drawing.bounds.isEmpty, pageBounds.width > 0, pageBounds.height > 0 {
                                let inkImage = drawing.image(
                                    from: CGRect(origin: .zero, size: pageBounds.size),
                                    scale: min(4.0, 2.0 * clampedZoom)
                                )
                                Image(nsImage: inkImage)
                                    .resizable()
                                    .interpolation(.high)
                                    .frame(width: zoomedSize.width, height: zoomedSize.height)
                                    .allowsHitTesting(false)
                            }

                            ZStack {
                                ForEach(stamps) { item in
                                    macStampOverlay(item: item, canvasSize: fittedSize)
                                }

                                ForEach(texts) { item in
                                    macTextOverlay(item: item, canvasSize: fittedSize)
                                }
                            }
                            .frame(width: fittedSize.width, height: fittedSize.height)
                            .scaleEffect(clampedZoom)
                        }
                        .frame(width: zoomedSize.width, height: zoomedSize.height)
                        .background(Color.white)
                        .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                        .shadow(color: Color.black.opacity(0.14), radius: 12, x: 0, y: 4)
                        .padding(.top, clampedZoom > 1.02 ? 16 : 12)
                        .padding(.horizontal, clampedZoom > 1.02 ? 16 : 12)
                        .padding(.bottom, clampedZoom > 1.02 ? 56 : 44)
                    }
                    .frame(
                        minWidth: geo.size.width,
                        minHeight: geo.size.height
                    )
                }
                .scrollDisabled(clampedZoom <= 1.02)
                .gesture(
                    MagnifyGesture()
                        .onChanged { value in
                            let base = pinchBaseZoom ?? zoomScale
                            if pinchBaseZoom == nil {
                                pinchBaseZoom = base
                            }
                            let next = min(4.0, max(1.0, base * value.magnification))
                            zoomScale = (next < 1.03) ? 1.0 : next
                        }
                        .onEnded { _ in
                            pinchBaseZoom = nil
                        }
                )
            } else {
                Color.clear
            }
        }
    }

    private func fittedPageSize(for pageSize: CGSize, inside containerSize: CGSize) -> CGSize {
        guard pageSize.width > 0, pageSize.height > 0,
              containerSize.width > 24, containerSize.height > 56 else {
            return .zero
        }
        let availableW = containerSize.width - 24
        let availableH = containerSize.height - 56 // 12pt en haut + 44pt réservés au-dessus de la barre du bas
        let scale = min(availableW / pageSize.width, availableH / pageSize.height)
        return CGSize(width: pageSize.width * scale, height: pageSize.height * scale)
    }

    @ViewBuilder
    private func macStampOverlay(item: PlacedStampItem, canvasSize: CGSize) -> some View {
        let fgColor = macHexColor(item.stamp.fgHex)
        let bgColor = macHexColor(item.stamp.bgHex)
        let dragOffset = stampDragOffsets[item.id] ?? .zero

        HStack(spacing: 5) {
            Image(systemName: item.stamp.icon)
                .font(.system(size: 13, weight: .bold))
                .foregroundColor(fgColor)
            Text(item.stamp.title)
                .font(.system(size: 13, weight: .bold))
                .foregroundColor(fgColor)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(bgColor)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(fgColor.opacity(0.6), lineWidth: 1.5)
        )
        .position(
            x: CGFloat(item.xRatio) * canvasSize.width + dragOffset.width,
            y: CGFloat(item.yRatio) * canvasSize.height + dragOffset.height
        )
        .gesture(
            DragGesture()
                .onChanged { value in
                    stampDragOffsets[item.id] = value.translation
                }
                .onEnded { value in
                    let finalX = CGFloat(item.xRatio) * canvasSize.width + value.translation.width
                    let finalY = CGFloat(item.yRatio) * canvasSize.height + value.translation.height
                    stampDragOffsets.removeValue(forKey: item.id)
                    guard canvasSize.width > 0, canvasSize.height > 0 else { return }
                    let newX = max(0.05, min(0.95, finalX / canvasSize.width))
                    let newY = max(0.05, min(0.95, finalY / canvasSize.height))
                    onUpdateStamp(item, newX, newY)
                }
        )
        .contextMenu {
            Button(role: .destructive) {
                onDeleteStamp(item.id)
            } label: {
                Label("Supprimer le tampon", systemImage: "trash")
            }
        }
    }

    @ViewBuilder
    private func macTextOverlay(item: PlacedTextItem, canvasSize: CGSize) -> some View {
        let color = macHexColor(item.colorHex)
        let dragOffset = textDragOffsets[item.id] ?? .zero

        Text(item.text)
            .font(.system(size: CGFloat(item.fontSize), weight: .semibold))
            .foregroundColor(color)
            .multilineTextAlignment(.leading)
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(Color.white.opacity(0.88))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .stroke(color.opacity(0.35), lineWidth: 1)
            )
            .position(
                x: CGFloat(item.xRatio) * canvasSize.width + dragOffset.width,
                y: CGFloat(item.yRatio) * canvasSize.height + dragOffset.height
            )
            .onTapGesture {
                onTapText(item)
            }
            .gesture(
                DragGesture()
                    .onChanged { value in
                        textDragOffsets[item.id] = value.translation
                    }
                    .onEnded { value in
                        let finalX = CGFloat(item.xRatio) * canvasSize.width + value.translation.width
                        let finalY = CGFloat(item.yRatio) * canvasSize.height + value.translation.height
                        textDragOffsets.removeValue(forKey: item.id)
                        guard canvasSize.width > 0, canvasSize.height > 0 else { return }
                        let newX = max(0.05, min(0.95, finalX / canvasSize.width))
                        let newY = max(0.05, min(0.95, finalY / canvasSize.height))
                        onUpdateText(item, newX, newY)
                    }
            )
            .contextMenu {
                Button {
                    onTapText(item)
                } label: {
                    Label("Modifier", systemImage: "pencil")
                }
                Button(role: .destructive) {
                    onDeleteText(item.id)
                } label: {
                    Label("Supprimer le texte", systemImage: "trash")
                }
            }
    }
}
#endif

// MARK: - Icônes Vectorielles Atelier (Style PDF Expert avec Couleur Dynamique)

private struct PDFExpertPenIcon: View {
    let inkColor: Color

    var body: some View {
        ZStack {
            VStack(spacing: 0) {
                // Corps du feutre / stylet (haut)
                RoundedRectangle(cornerRadius: 2.2, style: .continuous)
                    .fill(Color(red: 0.24, green: 0.27, blue: 0.32))
                    .frame(width: 7.5, height: 11)
                    .overlay(
                        RoundedRectangle(cornerRadius: 2.2, style: .continuous)
                            .stroke(Color.primary.opacity(0.18), lineWidth: 0.7)
                    )

                // Collerette métallisée / séparateur
                Rectangle()
                    .fill(Color.secondary.opacity(0.45))
                    .frame(width: 7.5, height: 1.4)

                // Pointe conique colorée (bas -> orientée bas-gauche après rotation 45°)
                PenTipTriangle()
                    .fill(inkColor)
                    .frame(width: 7.5, height: 6.5)
                    .overlay(
                        PenTipTriangle()
                            .stroke(Color.primary.opacity(0.25), lineWidth: 0.7)
                    )
            }
            .rotationEffect(.degrees(45))
        }
        .frame(width: 24, height: 24)
        .accessibilityLabel("Stylet")
    }
}

private struct PenTipTriangle: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.midX + 0.8, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.midX - 0.8, y: rect.maxY))
        path.closeSubpath()
        return path
    }
}

private struct PDFExpertHighlighterIcon: View {
    let fluoColor: Color

    var body: some View {
        ZStack {
            VStack(spacing: 0) {
                // Corps large du surligneur
                ZStack(alignment: .bottom) {
                    RoundedRectangle(cornerRadius: 2.2, style: .continuous)
                        .fill(Color(red: 0.26, green: 0.29, blue: 0.34))
                        .frame(width: 9, height: 11.5)
                        .overlay(
                            RoundedRectangle(cornerRadius: 2.2, style: .continuous)
                                .stroke(Color.primary.opacity(0.18), lineWidth: 0.7)
                        )

                    // Bande fluo autour du corps
                    Rectangle()
                        .fill(fluoColor)
                        .frame(width: 9, height: 3.5)
                        .padding(.bottom, 1.5)
                }

                // Bague intermédiaire
                RoundedRectangle(cornerRadius: 0.8)
                    .fill(Color.secondary.opacity(0.45))
                    .frame(width: 8, height: 1.5)

                // Pointe biseautée fluo
                HighlighterChiselTip()
                    .fill(fluoColor)
                    .frame(width: 6.4, height: 5.5)
                    .overlay(
                        HighlighterChiselTip()
                            .stroke(Color.primary.opacity(0.25), lineWidth: 0.7)
                    )
            }
            .rotationEffect(.degrees(45))
        }
        .frame(width: 24, height: 24)
        .accessibilityLabel("Surligneur")
    }
}

private struct HighlighterChiselTip: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX - 0.5, y: rect.maxY - 2.2))
        path.addLine(to: CGPoint(x: rect.minX + 0.5, y: rect.maxY))
        path.closeSubpath()
        return path
    }
}

private struct PDFExpertEraserIcon: View {
    var body: some View {
        ZStack {
            VStack(spacing: 0) {
                // Manche sombre (haut)
                TopRoundedRectShape(radius: 2.4)
                    .fill(Color(red: 0.24, green: 0.27, blue: 0.32))
                    .frame(width: 9.5, height: 9.5)

                // Partie gomme claire (bas -> bas-gauche après rotation 45°)
                BottomRoundedRectShape(radius: 2.2)
                    .fill(Color(red: 0.94, green: 0.95, blue: 0.97))
                    .frame(width: 9.5, height: 7.5)
            }
            .overlay(
                RoundedRectangle(cornerRadius: 2.4, style: .continuous)
                    .stroke(Color.primary.opacity(0.32), lineWidth: 1.0)
            )
            .rotationEffect(.degrees(45))
        }
        .frame(width: 24, height: 24)
        .accessibilityLabel("Gomme")
    }
}

private struct TopRoundedRectShape: Shape {
    let radius: CGFloat
    func path(in rect: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: rect.minX, y: rect.maxY))
        p.addLine(to: CGPoint(x: rect.minX, y: rect.minY + radius))
        p.addQuadCurve(to: CGPoint(x: rect.minX + radius, y: rect.minY), control: CGPoint(x: rect.minX, y: rect.minY))
        p.addLine(to: CGPoint(x: rect.maxX - radius, y: rect.minY))
        p.addQuadCurve(to: CGPoint(x: rect.maxX, y: rect.minY + radius), control: CGPoint(x: rect.maxX, y: rect.minY))
        p.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        p.closeSubpath()
        return p
    }
}

private struct BottomRoundedRectShape: Shape {
    let radius: CGFloat
    func path(in rect: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: rect.minX, y: rect.minY))
        p.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
        p.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - radius))
        p.addQuadCurve(to: CGPoint(x: rect.maxX - radius, y: rect.maxY), control: CGPoint(x: rect.maxX, y: rect.maxY))
        p.addLine(to: CGPoint(x: rect.minX + radius, y: rect.maxY))
        p.addQuadCurve(to: CGPoint(x: rect.minX, y: rect.maxY - radius), control: CGPoint(x: rect.minX, y: rect.maxY))
        p.closeSubpath()
        return p
    }
}

private struct PDFExpertTextIcon: View {
    let accentColor: Color
    let isActive: Bool

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                .stroke(Color.primary.opacity(isActive ? 0.55 : 0.35), lineWidth: 1.1)
                .frame(width: 17, height: 17)

            // 4 petits repères d'angle discrets comme PDF Expert
            ForEach([-1, 1], id: \.self) { sx in
                ForEach([-1, 1], id: \.self) { sy in
                    Circle()
                        .fill(isActive ? accentColor : Color.primary.opacity(0.65))
                        .frame(width: 3, height: 3)
                        .offset(x: CGFloat(sx) * 8.5, y: CGFloat(sy) * 8.5)
                }
            }

            Text("T")
                .font(.system(size: 12, weight: .bold, design: .serif))
                .foregroundColor(isActive ? accentColor : .primary)
        }
        .frame(width: 24, height: 24)
        .accessibilityLabel("Texte")
    }
}

private struct PDFExpertStampIcon: View {
    let isActive: Bool

    var body: some View {
        let fg = isActive ? Color(hex: "10B981") : Color.primary.opacity(0.82)
        ZStack {
            VStack(spacing: 1) {
                // Poignée arrondie du tampon
                Circle()
                    .fill(fg)
                    .frame(width: 7.5, height: 7.5)
                    .padding(.bottom, -2)

                // Col resserré
                Rectangle()
                    .fill(fg)
                    .frame(width: 3.6, height: 4.5)

                // Socle élargi
                TopRoundedRectShape(radius: 2)
                    .fill(fg)
                    .frame(width: 16, height: 4.5)

                // Semelle encreur
                RoundedRectangle(cornerRadius: 0.8)
                    .fill(fg.opacity(0.65))
                    .frame(width: 14, height: 1.8)
            }
        }
        .frame(width: 24, height: 24)
        .accessibilityLabel("Tampon")
    }
}
