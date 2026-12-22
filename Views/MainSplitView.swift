//
//  MainSplitView.swift
//  Droopies
//
//  Architecture d'interface "Liquid Glass" inspirée de PDF Expert (Readdle) :
//  - 100% Plein Écran sans barre latérale rigide permanente
//  - Toolbar 1 flottante en haut à gauche (Bouton Sidebar + Sélecteur Correction / Distribution)
//  - Toolbar 2 flottante en haut à droite (Widget Cloud discret avec menu contextuel)
//  - Sidebar flottante en verre dépoli (Liquid Glass Drawer) qui se déploie à gauche
//    et disparaît en cliquant sur le contenu de fond.
//

import SwiftUI

public enum AppScreen: String, Hashable, CaseIterable {
    case mosaic = "Évaluations"
    case distribution = "Distribution"
    case students = "Gestion des Élèves"
    case portal = "Portail Élèves"
    case settings = "Réglages & Cloud"

    public var icon: String {
        switch self {
        case .mosaic: return "doc.text.fill"
        case .distribution: return "paperplane.fill"
        case .students: return "person.2.fill"
        case .portal: return "globe"
        case .settings: return "gearshape.fill"
        }
    }

    public var tintColor: Color {
        switch self {
        case .mosaic: return Color(red: 0.15, green: 0.45, blue: 1.0)
        case .distribution: return Color(red: 0.05, green: 0.72, blue: 0.55)
        case .students: return Color(red: 0.55, green: 0.35, blue: 0.95)
        case .portal: return Color(red: 0.05, green: 0.75, blue: 0.45)
        case .settings: return Color(white: 0.45)
        }
    }
}

public struct MainSplitView: View {
    @Bindable public var appState: AppState

    // Écran actif (Mosaïque par défaut, le Hub de base)
    @State private var activeScreen: AppScreen = .mosaic

    // État d'ouverture de la sidebar flottante
    @State private var isSidebarOpen: Bool = false

    // Boîtes de dialogue Cloud
    @State private var showFolderPicker: Bool = false
    @State private var showCloudSetupSheet: Bool = false
    @State private var pendingSidebarCloudSwitch: CloudAccountProfile? = nil
    @State private var pendingDistributionFromStudio: StorageManager.ScanItem? = nil
    @State private var incomingImportTask: Task<Void, Never>? = nil
    @State private var visibleCloudToast: String? = nil
    @State private var cloudToastTask: Task<Void, Never>? = nil
    @State private var showResetDemoAlert: Bool = false
    @State private var isResettingDemo: Bool = false

    @Namespace private var toolbarNamespace
    #if os(macOS)
    @State private var macWindowWidth: CGFloat = 1150
    #endif

    public init(appState: AppState) {
        self.appState = appState
    }

    private var activeRootPath: String {
        let clean = appState.currentRootFolderPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return clean.isEmpty ? "/" : "/\(clean)"
    }

    public var body: some View {
        GeometryReader { geometry in
            NavigationStack {
                ZStack(alignment: .topLeading) {
                    // MARK: - 1. Fond Ambiant Liquid Glass & Contenu Plein Écran
                    LiquidGlassBackground()

                    // Contenu principal occupant 100% de la fenêtre (architecture native Apple)
                    Group {
                        switch activeScreen {
                        case .mosaic:
                            Step1CorrectionStudioView(
                                appState: appState,
                                currentStep: .constant(1),
                                onDistributeScan: { scan in
                                    startDistribution(for: scan)
                                }
                            )
                        case .distribution:
                            CorrectionWorkflowView(appState: appState)
                        case .students:
                            if appState.showCSVImportSheet {
                                CSVImportWizardSheet(appState: appState)
                            } else {
                                StudentsManagementView(appState: appState)
                            }
                        case .portal:
                            PortalSettingsView(appState: appState)
                        case .settings:
                            if appState.showCloudCopyWizard {
                                CloudMigrationSheet(appState: appState)
                            } else {
                                AppSettingsView(appState: appState)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .safeAreaInset(edge: .top, spacing: 0) {
                        if appState.isDemoMode && !(activeScreen == .mosaic && appState.activeCorrectionScan != nil) {
                            demoModeBanner(isCompact: geometry.size.width < 760)
                        }
                    }

                    // MARK: - 2. Fond Estompé (Dimmer) pour fermer la sidebar en cliquant ailleurs
                    if isSidebarOpen {
                        Color.black.opacity(0.3)
                            .ignoresSafeArea()
                            .transition(.opacity)
                            .onTapGesture {
                                withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                                    isSidebarOpen = false
                                }
                            }
                            .zIndex(10)
                    }

                    // MARK: - 3. Sidebar Flottante en Liquid Glass (Se déploie à gauche)
                    if isSidebarOpen {
                        floatingSidebarDrawer
                            .transition(.move(edge: .leading).combined(with: .opacity))
                            .zIndex(20)
                    }

                    // MARK: - 4. Toast de confirmation après changement de Cloud / Dossier
                    if let toast = visibleCloudToast, !appState.isTransitioningCloudSpace {
                        VStack {
                            Spacer()
                            HStack(spacing: 8) {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundColor(.green)
                                Text(toast)
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundColor(.primary)
                            }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 10)
                            .background(.regularMaterial, in: Capsule())
                            .overlay(Capsule().stroke(Color.primary.opacity(0.12), lineWidth: 1))
                            .shadow(color: .black.opacity(0.15), radius: 12, y: 5)
                            .padding(.bottom, 24)
                            .frame(maxWidth: .infinity)
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                        }
                        .allowsHitTesting(false)
                        .zIndex(45)
                    }

                    // MARK: - 5. Overlay Plein Écran de Transition Cloud (Mini-Splashscreen)
                    if appState.isTransitioningCloudSpace {
                        cloudTransitionOverlay
                            .transition(.opacity)
                            .zIndex(100)
                    }
                }
                .animation(.easeInOut(duration: 0.22), value: appState.isTransitioningCloudSpace)
                .animation(.spring(response: 0.35, dampingFraction: 0.8), value: visibleCloudToast)
                .navigationTitle(currentNavigationTitle)
                #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
                #endif
                .toolbar {
                    mainToolbarContent
                }
                #if os(macOS)
                .toolbarBackground(.hidden, for: .windowToolbar)
                .onAppear {
                    if let w = NSApp.keyWindow?.frame.width, w > 400 {
                        macWindowWidth = w
                    }
                }
                .onReceive(NotificationCenter.default.publisher(for: NSWindow.didEndLiveResizeNotification)) { notification in
                    if let window = notification.object as? NSWindow, window.frame.width > 400 {
                        macWindowWidth = window.frame.width
                    }
                }
                #endif
            }
        }
        .sheet(isPresented: $showFolderPicker) {
            CloudFolderPickerSheet(
                provider: appState.storageManager.activeProvider,
                initialPath: appState.currentRootFolderPath
            ) { chosenPath in
                Task {
                    await appState.switchSourceFolder(to: chosenPath)
                }
            }
        }
        .sheet(isPresented: $showCloudSetupSheet) {
            NavigationStack {
                SplashSetupView(appState: appState, isSwitcherMode: true) {
                    showCloudSetupSheet = false
                    if let configurable = appState.storageManager.activeProvider as? any CloudAccountConfigurableProvider {
                        appState.currentRootFolderPath = configurable.rootFolderPath
                    }
                    Task {
                        await appState.loadInitialData()
                    }
                }
            }
        }
        .sheet(isPresented: $appState.showAddStudentSheet) {
            StudentEditSheet(appState: appState)
        }
        .alert(
            pendingSidebarCloudSwitch?.switchAlertTitle ?? "",
            isPresented: Binding(
                get: { pendingSidebarCloudSwitch != nil },
                set: { if !$0 { pendingSidebarCloudSwitch = nil } }
            ),
            presenting: pendingSidebarCloudSwitch
        ) { target in
            Button(appState.t(.actionSwitch)) {
                let chosen = target
                pendingSidebarCloudSwitch = nil
                withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                    isSidebarOpen = false
                }
                Task {
                    await CloudAccountStore.shared.activateProfile(
                        chosen.id,
                        using: appState,
                        showTransitionOverlay: true
                    )
                }
            }
            Button(appState.t(.actionCancel), role: .cancel) {
                pendingSidebarCloudSwitch = nil
            }
        }
        .alert(
            appState.t(.demoResetConfirmTitle),
            isPresented: $showResetDemoAlert
        ) {
            Button(appState.t(.actionReset), role: .destructive) {
                resetDemoDataAction()
            }
            Button(appState.t(.actionCancel), role: .cancel) {}
        } message: {
            Text(appState.t(.demoResetConfirmMessage))
        }
        .alert(
            appState.t(.distributeEvalConfirmTitle),
            isPresented: Binding(
                get: { pendingDistributionFromStudio != nil },
                set: { if !$0 { pendingDistributionFromStudio = nil } }
            ),
            presenting: pendingDistributionFromStudio
        ) { scan in
            Button(appState.t(.actionDistribute)) {
                pendingDistributionFromStudio = nil
                appState.activeCorrectionScan = nil
                startDistribution(for: scan)
            }
            Button(appState.t(.actionCancel), role: .cancel) {
                pendingDistributionFromStudio = nil
            }
        } message: { scan in
            Text(String(format: appState.t(.distributeConfirmFmt), scan.cleanTitle))
        }
        .task {
            if !appState.pendingIncomingPDFURLs.isEmpty {
                activeScreen = .mosaic
                appState.activeCorrectionScan = nil
                await appState.processPendingIncomingPDFsIfNeeded()
            }
        }
        .onChange(of: appState.cloudTransitionToastRevision) { _, _ in
            guard let msg = appState.cloudTransitionToastMessage else { return }
            cloudToastTask?.cancel()
            visibleCloudToast = msg
            cloudToastTask = Task {
                try? await Task.sleep(nanoseconds: 3_600_000_000)
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    if self.visibleCloudToast == msg {
                        self.visibleCloudToast = nil
                    }
                }
            }
        }
        .onChange(of: appState.pendingIncomingPDFURLs.count) { _, newCount in
            guard newCount > 0 else { return }
            incomingImportTask?.cancel()
            incomingImportTask = Task {
                // Regrouper plusieurs fichiers envoyés simultanément depuis le Finder / Dock
                try? await Task.sleep(nanoseconds: 150_000_000)
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    activeScreen = .mosaic
                    appState.activeCorrectionScan = nil
                }
                await appState.processPendingIncomingPDFsIfNeeded()
            }
        }
    }

    // MARK: - Toolbar Haut-Gauche (Dynamique : Bouton Sidebar sur Mosaïque, Bouton Retour Flèche seule partout ailleurs)

    @ViewBuilder
    private var leadingToolbarItem: some View {
        if activeScreen == .students && appState.showCSVImportSheet {
            Button {
                withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                    appState.showCSVImportSheet = false
                }
            } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 14, weight: .semibold))
                    .frame(width: 32, height: 32)
                    .contentShape(Circle())
            }
            .disabled(appState.isCSVImporting)
            .help(appState.t(.backToStudents))
        } else if activeScreen == .settings && appState.showCloudCopyWizard {
            Button {
                withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                    appState.showCloudCopyWizard = false
                }
            } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 14, weight: .semibold))
                    .frame(width: 32, height: 32)
                    .contentShape(Circle())
            }
            .disabled(appState.isCloudCopying)
            .help(appState.t(.backToSettings))
        } else if activeScreen != .mosaic || appState.activeCorrectionScan != nil {
            Button {
                withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                    if activeScreen != .mosaic {
                        activeScreen = .mosaic
                    }
                    if appState.activeCorrectionScan != nil {
                        appState.activeCorrectionScan = nil
                    }
                }
            } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 14, weight: .semibold))
                    .frame(width: 32, height: 32)
                    .contentShape(Circle())
            }
            .help(appState.t(.backToEvaluations))
        } else {
            sidebarToggleButton
        }
    }

    private var sidebarToggleButton: some View {
        Button {
            withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                isSidebarOpen.toggle()
            }
        } label: {
            Image(systemName: isSidebarOpen ? "sidebar.left" : "sidebar.leading")
                .font(.system(size: 14, weight: .medium))
                .frame(width: 32, height: 32)
                .contentShape(Circle())
        }
        .help(appState.t(.toggleSidebarHelp))
    }

    // MARK: - Titre de Navigation Natif (100% HIG Apple, centré sans bulle)

    private var currentNavigationTitle: String {
        switch activeScreen {
        case .mosaic:
            if appState.activeCorrectionScan != nil {
                return ""
            } else {
                return String(format: appState.t(.navEvaluationsCountFmt), appState.availableScans.count)
            }
        case .distribution:
            return ""
        case .students:
            return appState.showCSVImportSheet ? "" : appState.t(.studentsTitle)
        case .portal:
            return appState.t(.navPortal)
        case .settings:
            return appState.showCloudCopyWizard ? "" : appState.t(.settingsTitle)
        }
    }

    private var hasPrincipalToolbarItem: Bool {
        switch activeScreen {
        case .mosaic:
            #if os(macOS)
            return false
            #else
            return appState.activeCorrectionScan != nil
            #endif
        case .distribution:
            return appState.isOnline
        case .students:
            return appState.showCSVImportSheet
        case .settings:
            return appState.showCloudCopyWizard
        default:
            return false
        }
    }

    // MARK: - Toolbar Centre : Document ou Stepper (Uniquement contrôles interactifs)

    @ViewBuilder
    private var principalToolbarItem: some View {
        switch activeScreen {
        case .mosaic:
            if let activeScan = appState.activeCorrectionScan {
                #if os(iOS)
                if (2...3).contains(appState.openCorrectionScans.count) {
                    correctionDocumentSegmentedPicker(activeScan: activeScan)
                } else {
                    correctionDocumentTitleMenu(activeScan: activeScan)
                }
                #else
                correctionDocumentTitleMenu(activeScan: activeScan)
                #endif
            }
        case .distribution:
            if appState.isOnline {
                distributionStepperToolbar(isCompact: false)
            }
        case .students:
            if appState.showCSVImportSheet {
                csvImportStepperToolbar
            }
        case .settings:
            if appState.showCloudCopyWizard {
                cloudCopyStepperToolbar
            }
        default:
            EmptyView()
        }
    }

    // MARK: - Toolbar Centre : Menu Titre Document d'Évaluation (Approche 1 Aperçu / Pages)

    private var correctionMenuIdentity: String {
        let activeKey = appState.activeCorrectionScan?.canonicalDocumentKey ?? "none"
        let openKeys = appState.openCorrectionScans.map(\.canonicalDocumentKey).joined(separator: "|")
        return "\(activeKey)#\(openKeys)"
    }

    private func correctionDocumentTitleMenu(activeScan: StorageManager.ScanItem) -> some View {
        Menu {
            Section(String(format: appState.t(.openEvaluationsFmt), appState.openCorrectionScans.count)) {
                ForEach(appState.openCorrectionScans) { scan in
                    Button {
                        withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                            if appState.activeCorrectionScan?.isSameDocument(as: scan) != true {
                                appState.activeCorrectionScan = scan
                            }
                            activeScreen = .mosaic
                            if isSidebarOpen {
                                isSidebarOpen = false
                            }
                        }
                    } label: {
                        let scanCompleted = appState.evaluationsMetadata[scan.rawFileName]?.isEffectivelyCompleted == true
                        HStack {
                            Label(scan.cleanTitle, systemImage: scanCompleted ? "checkmark.seal.fill" : "doc.text.fill")
                            if appState.activeCorrectionScan?.isSameDocument(as: scan) == true {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            }

            Divider()

            Button(role: .destructive) {
                if let currentActive = appState.activeCorrectionScan {
                    closeCorrectionTab(currentActive)
                }
            } label: {
                Label(appState.t(.closeThisEvaluation), systemImage: "xmark")
            }

            if appState.openCorrectionScans.count > 1 {
                Button(role: .destructive) {
                    closeAllCorrectionTabs()
                } label: {
                    Label(appState.t(.closeAllEvaluations), systemImage: "xmark.circle")
                }
            }

            Divider()

            Button {
                withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                    appState.activeCorrectionScan = nil
                    activeScreen = .mosaic
                    if isSidebarOpen {
                        isSidebarOpen = false
                    }
                }
            } label: {
                Label(appState.t(.backToEvaluations), systemImage: "doc.text")
            }
        } label: {
            let activeCompleted = appState.evaluationsMetadata[activeScan.rawFileName]?.isEffectivelyCompleted == true
            HStack(spacing: 6) {
                Image(systemName: activeCompleted ? "checkmark.seal.fill" : "doc.text.fill")
                    .foregroundColor(activeCompleted ? Color(hex: "10B981") : .accentColor)
                Text(activeScan.cleanTitle)
                    .fontWeight(.semibold)
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.caption2.bold())
                    .foregroundColor(.secondary)
            }
        }
        .id(correctionMenuIdentity)
        .help(appState.t(.evalMenuHelp))
    }

    #if os(iOS)
    private func correctionDocumentSegmentedPicker(activeScan: StorageManager.ScanItem) -> some View {
        Picker(appState.t(.openEvaluationsTitle), selection: Binding(
            get: { activeScan.canonicalDocumentKey },
            set: { newKey in
                if let chosen = appState.openCorrectionScans.first(where: { $0.canonicalDocumentKey == newKey }),
                   appState.activeCorrectionScan?.isSameDocument(as: chosen) != true {
                    withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                        appState.activeCorrectionScan = chosen
                        activeScreen = .mosaic
                        if isSidebarOpen {
                            isSidebarOpen = false
                        }
                    }
                }
            }
        )) {
            ForEach(appState.openCorrectionScans) { scan in
                Text(" \(scan.cleanTitle) ")
                    .lineLimit(1)
                    .tag(scan.canonicalDocumentKey)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .frame(maxWidth: 520)
        .id(correctionMenuIdentity)
        .contextMenu {
            Button(role: .destructive) {
                if let currentActive = appState.activeCorrectionScan {
                    closeCorrectionTab(currentActive)
                }
            } label: {
                Label(appState.t(.closeThisEvaluation), systemImage: "xmark")
            }

            if appState.openCorrectionScans.count > 1 {
                Button(role: .destructive) {
                    closeAllCorrectionTabs()
                } label: {
                    Label(appState.t(.closeAllEvaluations), systemImage: "xmark.circle")
                }
            }
        }
        .help(appState.t(.switchEvalHelp))
    }
    #endif

    @ToolbarContentBuilder
    private var mainToolbarContent: some ToolbarContent {
        #if os(macOS)
        if activeScreen == .mosaic, let activeScan = appState.activeCorrectionScan, !appState.openCorrectionScans.isEmpty {
            ToolbarItemGroup(placement: .navigation) {
                leadingToolbarItem
                macCloseActiveTabButton(activeScan: activeScan)
                macCorrectionToggleTabs(activeScan: activeScan)
            }
        } else {
            ToolbarItem(placement: .navigation) {
                leadingToolbarItem
            }
        }
        #else
        if activeScreen == .mosaic, let activeScan = appState.activeCorrectionScan {
            ToolbarItemGroup(placement: .topBarLeading) {
                leadingToolbarItem
                Button {
                    closeCorrectionTab(activeScan)
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 13, weight: .semibold))
                }
                .help(appState.t(.closeThisEvaluation))
            }
        } else {
            ToolbarItem(placement: .topBarLeading) {
                leadingToolbarItem
            }
        }
        #endif

        if hasPrincipalToolbarItem {
            ToolbarItem(placement: .principal) {
                principalToolbarItem
            }
        }

        if activeScreen == .mosaic && appState.activeCorrectionScan == nil {
            if appState.isCheckingScansCloud || OfflineSyncEngine.shared.isSyncing {
                ToolbarItem(placement: .primaryAction) {
                    HStack(spacing: 5) {
                        ProgressView()
                            .controlSize(.small)
                        Text(appState.t(.syncingShort))
                            .font(.caption.weight(.medium))
                            .foregroundColor(.secondary)
                    }
                    .padding(.horizontal, 8)
                }
            }

            ToolbarItem(placement: .primaryAction) {
                Button {
                    appState.showPDFImporter = true
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "plus")
                        Text(appState.t(.actionImport))
                    }
                }
                .help(appState.t(.importPdfHelp))
            }

            if !appState.openCorrectionScans.isEmpty {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        resumeLastOpenEvaluation()
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "pencil.and.outline")
                            Text(String(format: appState.t(.resumeCountFmt), appState.openCorrectionScans.count))
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .help(appState.t(.resumeCorrectionHelp))
                }
            }
        } else if activeScreen == .mosaic, let activeScan = appState.activeCorrectionScan {
            let isEvaluationComplete = appState.evaluationsMetadata[activeScan.rawFileName]?.isEffectivelyCompleted == true
            ToolbarItem(placement: .primaryAction) {
                Button {
                    pendingDistributionFromStudio = activeScan
                } label: {
                    Label(appState.t(.actionDistribute), systemImage: "paperplane.fill")
                }
                #if os(macOS)
                .labelStyle(.titleAndIcon)
                #else
                .labelStyle(.iconOnly)
                #endif
                .buttonStyle(.borderedProminent)
                .tint(isEvaluationComplete ? Color(hex: "10B981") : nil)
                .disabled(!appState.isOnline)
                .help(appState.isOnline ? appState.t(.distributeEvalHelp) : appState.t(.distributeOfflineHelp))
            }
        } else {
            ToolbarItemGroup(placement: .primaryAction) {
                trailingToolbarItem
            }
        }
    }

    private func resumeLastOpenEvaluation() {
        let candidate = appState.activeCorrectionScan
            ?? appState.lastActiveCorrectionScan
            ?? appState.openCorrectionScans.last
            ?? appState.openCorrectionScans.first
        if let scanToResume = candidate {
            withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                appState.activeCorrectionScan = scanToResume
            }
        }
    }

    private func startDistribution(for scan: StorageManager.ScanItem) {
        appState.targetScanForDistribution = scan
        appState.isDistributionCompletedStep3 = false
        appState.canDistributeStep3 = false
        appState.step3CopyFeedback = nil
        withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
            activeScreen = .distribution
            appState.distributionStep = 1
        }
    }

    private func closeAllCorrectionTabs() {
        withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
            appState.closeAllCorrectionTabs()
        }
    }

    private func closeCorrectionTab(_ scan: StorageManager.ScanItem) {
        withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
            appState.closeCorrectionTab(scan)
        }
    }

    #if os(macOS)
    private func macCloseActiveTabButton(activeScan: StorageManager.ScanItem) -> some View {
        Button {
            closeCorrectionTab(activeScan)
        } label: {
            Image(systemName: "xmark")
                .font(.system(size: 13, weight: .semibold))
        }
        .help(appState.t(.closeThisEvaluation))
    }

    @ViewBuilder
    private func macCorrectionToggleTabs(activeScan: StorageManager.ScanItem) -> some View {
        let allScans = appState.openCorrectionScans
        let availableWidth = max(160, macWindowWidth - 520)
        let maxVisible = max(1, min(6, Int(availableWidth / 145)))
        let visibleScans: [StorageManager.ScanItem] = {
            guard allScans.count > maxVisible else { return allScans }
            var slice = Array(allScans.prefix(maxVisible))
            if !slice.contains(where: { $0.isSameDocument(as: activeScan) }) {
                slice[maxVisible - 1] = activeScan
            }
            return slice
        }()
        let hiddenScans = allScans.filter { candidate in
            !visibleScans.contains(where: { $0.isSameDocument(as: candidate) })
        }

        ForEach(visibleScans) { scan in
            let isSelected = activeScan.isSameDocument(as: scan)
            Toggle(
                isOn: Binding(
                    get: { isSelected },
                    set: { newValue in
                        if newValue && !isSelected {
                            withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                                appState.activeCorrectionScan = scan
                                activeScreen = .mosaic
                                if isSidebarOpen { isSidebarOpen = false }
                            }
                        }
                    }
                )
            ) {
                let scanCompleted = appState.evaluationsMetadata[scan.rawFileName]?.isEffectivelyCompleted == true
                HStack(spacing: 5) {
                    Image(systemName: scanCompleted ? "checkmark.seal.fill" : "doc.text.fill")
                    Text(scan.cleanTitle)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .frame(maxWidth: 145, alignment: .leading)
            }
            .toggleStyle(.button)
            .help(scan.cleanTitle)
            .contextMenu {
                Button(role: .destructive) {
                    closeCorrectionTab(scan)
                } label: {
                    Label(appState.t(.closeThisEvaluation), systemImage: "xmark")
                }
                if allScans.count > 1 {
                    Button(role: .destructive) {
                        closeAllCorrectionTabs()
                    } label: {
                        Label(appState.t(.closeAllEvaluations), systemImage: "xmark.circle")
                    }
                }
            }
        }

        if !hiddenScans.isEmpty {
            Menu {
                Section(String(format: appState.t(.otherOpenEvaluationsFmt), hiddenScans.count)) {
                    ForEach(hiddenScans) { scan in
                        Button {
                            withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                                appState.activeCorrectionScan = scan
                                activeScreen = .mosaic
                                if isSidebarOpen { isSidebarOpen = false }
                            }
                        } label: {
                            let scanCompleted = appState.evaluationsMetadata[scan.rawFileName]?.isEffectivelyCompleted == true
                            Label(scan.cleanTitle, systemImage: scanCompleted ? "checkmark.seal.fill" : "doc.text.fill")
                        }
                    }
                }
                Divider()
                Button(role: .destructive) {
                    closeAllCorrectionTabs()
                } label: {
                    Label(appState.t(.closeAllEvaluations), systemImage: "xmark.circle")
                }
            } label: {
                Text("+\(hiddenScans.count)")
                    .fontWeight(.semibold)
            }
            .help(String(format: appState.t(.showOtherOpenEvaluationsFmt), hiddenScans.count))
        }
    }
    #endif

    // MARK: - Toolbar Haut-Droite (Actions Contextuelles Primaires 100% Natives)

    @ViewBuilder
    private var trailingToolbarItem: some View {
        switch activeScreen {
        case .mosaic:
            EmptyView()

        case .distribution:
            if appState.isOnline && appState.distributionStep == 1 {
                Button {
                    appState.proceedDistributionStep1Trigger += 1
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "scissors")
                        Text(appState.t(.actionIdentify))
                        Image(systemName: "chevron.right")
                            .font(.system(size: 11, weight: .bold))
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(Color(hex: "10B981"))
                .disabled(!appState.canProceedDistributionStep1)
                .help(appState.canProceedDistributionStep1 ? appState.t(.stepSplitIdentifyHelp) : appState.t(.stepCompleteInfoHelp))
            } else if appState.isOnline && appState.distributionStep == 2 {
                Button {
                    appState.proceedDistributionStep2Trigger += 1
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "paperplane.fill")
                        Text(appState.t(.actionSend))
                        Image(systemName: "chevron.right")
                            .font(.system(size: 11, weight: .bold))
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(Color(hex: "10B981"))
                .disabled(!appState.canProceedDistributionStep2)
                .help(appState.canProceedDistributionStep2
                      ? appState.t(.stepSendDistributeHelp)
                      : appState.t(.stepResolveDuplicatesHelp))
            } else if appState.distributionStep == 3 && (appState.isOnline || appState.isDistributionCompletedStep3) {
                Menu {
                    Button {
                        appState.triggerStep3CopyGrades += 1
                    } label: {
                        Label(appState.t(.copyGrades), systemImage: "list.number")
                    }

                    Button {
                        appState.triggerStep3CopyStudentsAndGrades += 1
                    } label: {
                        Label(appState.t(.copyStudentsAndGrades), systemImage: "tablecells")
                    }

                    Divider()

                    Button {
                        appState.triggerStep3ExportCSV += 1
                    } label: {
                        Label(appState.t(.exportCsvDots), systemImage: "doc.text")
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: appState.step3CopyFeedback != nil ? "checkmark.circle.fill" : "square.and.arrow.up")
                        #if os(macOS)
                        Text(appState.t(.exportGradesDots))
                        #endif
                    }
                    .foregroundStyle(appState.step3CopyFeedback != nil ? Color(hex: "10B981") : .primary)
                    .accessibilityLabel(appState.t(.exportGradesDots))
                }
                .tint(.primary)
                .help(appState.t(.exportGradesHelp))

                if appState.isDistributionCompletedStep3 && !appState.isDistributingStep3 {
                    Button {
                        appState.currentEvaluation = nil
                        appState.distributionStep = 1
                        appState.canDistributeStep3 = false
                        appState.isDistributionCompletedStep3 = false
                        appState.step3CopyFeedback = nil
                        withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                            activeScreen = .mosaic
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "checkmark.circle.fill")
                            Text(appState.t(.actionClose))
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(Color(hex: "10B981"))
                    .help(appState.t(.closeReturnMosaicHelp))
                } else {
                    Button {
                        appState.triggerDistributeStep3 += 1
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: appState.isDistributingStep3 ? "arrow.triangle.2.circlepath" : "icloud.and.arrow.up.fill")
                            #if os(macOS)
                            Text(appState.isDistributingStep3 ? "Envoi…" : "Distribuer les copies")
                            #else
                            Text(appState.isDistributingStep3 ? appState.t(.verifyingDots) : appState.t(.actionDistribute))
                            #endif
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(Color(hex: "10B981"))
                    .disabled(!appState.canDistributeStep3 || appState.isDistributingStep3)
                    .help(appState.isDistributingStep3
                          ? appState.t(.distributingDots)
                          : appState.t(.stepDistributeToCloudHelp))
                }
            }

        case .students:
            if appState.showCSVImportSheet {
                csvImportTrailingToolbar
            } else {
                studentsActionToolbar
            }

        case .portal:
            portalActionToolbar

        case .settings:
            if appState.showCloudCopyWizard {
                cloudCopyTrailingToolbar
            }
        }
    }

    // MARK: - Toolbar : Historique Undo/Redo Dédié à la Correction

    private var topTrailingHistoryToolbar: some View {
        ControlGroup {
            Button {
                appState.undoCorrectionTrigger += 1
            } label: {
                Label(appState.t(.toolUndo), systemImage: "arrow.uturn.backward")
            }
            .disabled(!appState.canUndoCorrection)
            .help(appState.t(.undoActionHelp))

            Button {
                appState.redoCorrectionTrigger += 1
            } label: {
                Label(appState.t(.toolRedo), systemImage: "arrow.uturn.forward")
            }
            .disabled(!appState.canRedoCorrection)
            .help(appState.t(.redoActionHelp))
        }
    }

    // MARK: - Center Toolbar : Stepper Flottant de Distribution

    private var distributionStepperBinding: Binding<Int> {
        Binding(
            get: { appState.distributionStep },
            set: { newStep in
                guard !appState.isDistributingStep3,
                      !appState.isDistributionCompletedStep3,
                      newStep != appState.distributionStep else { return }
                let hasCopies = !(appState.currentEvaluation?.copies.isEmpty ?? true)
                switch newStep {
                case 1:
                    withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                        appState.distributionStep = 1
                    }
                case 2:
                    if appState.distributionStep == 1 {
                        if appState.canProceedDistributionStep1 {
                            appState.proceedDistributionStep1Trigger += 1
                        }
                    } else if hasCopies {
                        withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                            appState.distributionStep = 2
                        }
                    }
                case 3:
                    if appState.distributionStep == 2 && appState.canProceedDistributionStep2 {
                        appState.proceedDistributionStep2Trigger += 1
                    }
                default:
                    break
                }
            }
        )
    }

    private func distributionStepperToolbar(isCompact: Bool) -> some View {
        Picker(appState.t(.stepLabel), selection: distributionStepperBinding) {
            Text(isCompact ? "1. Fichier" : "1. Chargement").tag(1)
            Text(isCompact ? appState.t(.stepStudentsLabel) : "2. \(appState.t(.correctionStep3))").tag(2)
            Text(appState.t(.step3Send)).tag(3)
        }
        .pickerStyle(.segmented)
        .fixedSize()
    }

    // MARK: - Toolbar Import CSV (Inline Liquid Glass)

    private var csvImportStepperBinding: Binding<Int> {
        Binding(
            get: { appState.csvImportStep },
            set: { newStep in
                guard !appState.isCSVImporting, newStep != appState.csvImportStep else { return }
                switch newStep {
                case 1:
                    withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                        appState.csvImportStep = 1
                    }
                case 2:
                    if appState.csvImportHasData {
                        withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                            appState.csvImportStep = 2
                        }
                    }
                case 3:
                    if appState.csvImportHasData && appState.csvImportStep2Valid {
                        appState.triggerCSVImportNextStep += 1
                    }
                default:
                    break
                }
            }
        )
    }

    private var csvImportStepperToolbar: some View {
        Picker(appState.t(.stepLabel), selection: csvImportStepperBinding) {
            Text(appState.t(.csvStep1)).tag(1)
            Text(appState.t(.csvStep2)).tag(2)
            Text(appState.t(.csvStep3)).tag(3)
        }
        .pickerStyle(.segmented)
        .fixedSize()
    }

    @ViewBuilder
    private var csvImportTrailingToolbar: some View {
        switch appState.csvImportStep {
        case 2:
            Button {
                appState.triggerCSVImportNextStep += 1
            } label: {
                HStack(spacing: 6) {
                    #if os(macOS)
                    Text(appState.t(.selectStudents))
                    #else
                    Text(appState.t(.actionNext))
                    #endif
                    Image(systemName: "chevron.right")
                        .font(.system(size: 11, weight: .bold))
                }
            }
            .buttonStyle(.borderedProminent)
            .tint(Color(hex: "10B981"))
            .disabled(!appState.csvImportStep2Valid)
            .help(appState.csvImportStep2Valid
                  ? appState.t(.stepCheckStudentsHelp)
                  : appState.t(.csvStep2Hint))
        case 3:
            Button {
                appState.triggerCSVImportExecute += 1
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: appState.isCSVImporting ? "arrow.triangle.2.circlepath" : "person.badge.plus")
                    Text(appState.csvImportSelectedCount > 0 ? "Importer (\(appState.csvImportSelectedCount))" : "Importer")
                }
            }
            .buttonStyle(.borderedProminent)
            .tint(Color(hex: "10B981"))
            .disabled(appState.csvImportSelectedCount == 0 || appState.isCSVImporting)
            .help(appState.t(.importStudentsCloudHelp))
        default:
            EmptyView()
        }
    }

    // MARK: - Toolbar Copie entre deux Clouds (Inline Liquid Glass)

    private var cloudCopyStepperBinding: Binding<Int> {
        Binding(
            get: { appState.cloudCopyStep },
            set: { newStep in
                guard !appState.isCloudCopying,
                      !appState.isCloudCopyCompleted,
                      newStep != appState.cloudCopyStep else { return }
                switch newStep {
                case 1:
                    withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                        appState.cloudCopyStep = 1
                    }
                case 2:
                    if appState.cloudCopySourceValid {
                        withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                            appState.cloudCopyStep = 2
                        }
                    }
                case 3:
                    if appState.cloudCopyTargetValid {
                        withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                            appState.cloudCopyStep = 3
                        }
                    }
                case 4:
                    if appState.cloudCopyStep == 3 && appState.cloudCopyContentValid {
                        appState.triggerCloudCopyExecute += 1
                    }
                default:
                    break
                }
            }
        )
    }

    private var cloudCopyStepperToolbar: some View {
        Picker(appState.t(.stepLabel), selection: cloudCopyStepperBinding) {
            Text(appState.t(.migStep1)).tag(1)
            Text(appState.t(.migStep2)).tag(2)
            Text(appState.t(.migStep3)).tag(3)
            Text(appState.t(.migStep4)).tag(4)
        }
        .pickerStyle(.segmented)
        .fixedSize()
    }

    @ViewBuilder
    private var cloudCopyTrailingToolbar: some View {
        switch appState.cloudCopyStep {
        case 1:
            Button {
                withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                    appState.cloudCopyStep = 2
                }
            } label: {
                HStack(spacing: 6) {
                    Text(appState.t(.actionNext))
                    Image(systemName: "chevron.right")
                        .font(.system(size: 11, weight: .bold))
                }
            }
            .buttonStyle(.borderedProminent)
            .tint(.blue)
            .disabled(!appState.cloudCopySourceValid)
            .help(appState.t(.chooseDestCloud))
        case 2:
            Button {
                withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                    appState.cloudCopyStep = 3
                }
            } label: {
                HStack(spacing: 6) {
                    Text(appState.t(.actionNext))
                    Image(systemName: "chevron.right")
                        .font(.system(size: 11, weight: .bold))
                }
            }
            .buttonStyle(.borderedProminent)
            .tint(.blue)
            .disabled(!appState.cloudCopyTargetValid)
            .help(appState.cloudCopyTargetValid
                  ? appState.t(.migChooseContentHelp)
                  : appState.t(.migSelectDifferentCloudHelp))
        case 3:
            Button {
                appState.triggerCloudCopyExecute += 1
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "doc.on.doc.fill")
                    Text(appState.t(.launchCopy))
                }
            }
            .buttonStyle(.borderedProminent)
            .tint(Color(hex: "10B981"))
            .disabled(!appState.cloudCopyContentValid || appState.isCloudCopying)
            .help(appState.cloudCopyContentValid
                  ? appState.t(.migStartCopyHelp)
                  : appState.t(.migConfirmReplaceHelp))
        case 4:
            if appState.isCloudCopyCompleted {
                Button {
                    withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                        appState.showCloudCopyWizard = false
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "checkmark")
                            .font(.system(size: 11, weight: .bold))
                        Text(appState.t(.actionFinish))
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(Color(hex: "10B981"))
            }
        default:
            EmptyView()
        }
    }

    // MARK: - Actions Gestion des Élèves (Modale)

    private var studentsActionToolbar: some View {
        ControlGroup {
            Button {
                if appState.isOnline {
                    appState.showAddStudentSheet = true
                }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "person.badge.plus")
                    Text(appState.t(.actionAdd))
                }
            }
            .disabled(!appState.isOnline)
            .help(appState.isOnline ? appState.t(.addStudentHelp) : appState.t(.onlineOnlyHelp))

            Button {
                if appState.isOnline {
                    appState.showCSVImportSheet = true
                }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "arrow.down.doc")
                    Text(appState.t(.actionImport))
                }
            }
            .disabled(!appState.isOnline)
            .help(appState.isOnline ? appState.t(.importCsvHelp) : appState.t(.onlineOnlyHelp))
        }
    }

    // MARK: - Actions Portail Élèves (Modale)

    private var portalActionToolbar: some View {
        Button {
            if appState.isOnline && !appState.isPortalGenerating && !appState.students.isEmpty {
                appState.triggerPortalGeneration += 1
            }
        } label: {
            HStack(spacing: 6) {
                switch appState.portalSyncStatus {
                case .generating:
                    ProgressView().controlSize(.small)
                    Text(appState.t(.generatingDots))
                case .upToDateOnline:
                    Image(systemName: "checkmark.circle.fill")
                    Text(appState.t(.portalUpToDate))
                case .generatedReadyToUpload:
                    Image(systemName: "arrow.up.circle.fill")
                    Text(appState.t(.publishOnline))
                default:
                    Image(systemName: "bolt.badge.clock.fill")
                    Text(appState.t(.generatePortal))
                }
            }
        }
        .disabled(!appState.isOnline || appState.isPortalGenerating || appState.students.isEmpty)
        .help(!appState.isOnline
            ? appState.t(.onlineOnlyHelp)
            : (appState.students.isEmpty
               ? appState.t(.importStudentsFirstHelp)
               : (appState.portalSyncStatus == .generatedReadyToUpload
                  ? appState.t(.portalReadyReuploadHelp)
                  : appState.t(.portalGeneratePublishHelp))))
    }

    // MARK: - 4. Sidebar Flottante en Liquid Glass (Tiroir suspendu)

    private var floatingSidebarDrawer: some View {
        VStack(alignment: .leading, spacing: 16) {
            // En-tête avec mascotte Droopies et bouton de fermeture
            HStack(spacing: 12) {
                DroopiesMascotView(size: 38, hasShadow: true)

                VStack(alignment: .leading, spacing: 2) {
                    Text("Droopies")
                        .font(.system(.headline, design: .rounded, weight: .bold))
                    Text(appState.t(.navStudioTeacher))
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }

                Spacer()

                Button {
                    withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                        isSidebarOpen = false
                    }
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 18))
                        .foregroundColor(.secondary.opacity(0.6))
                }
                .buttonStyle(.plain)
            }
            .padding(.bottom, 6)
            .overlay(
                Rectangle()
                    .fill(Color.primary.opacity(0.08))
                    .frame(height: 1)
                    .padding(.top, 44),
                alignment: .bottom
            )

            // Bloc d'information et d'actions Cloud & Connexion
            sidebarCloudSection

            // Liste de navigation
            VStack(alignment: .leading, spacing: 18) {
                // Section Administration Scolaire
                VStack(alignment: .leading, spacing: 4) {
                    Text(appState.t(.navSchoolAdmin).uppercased())
                        .font(.system(size: 10, weight: .bold))
                        .foregroundColor(.secondary.opacity(0.8))
                        .padding(.horizontal, 8)

                    sidebarActionRow(
                        icon: "person.2.fill",
                        tintColor: Color(red: 0.55, green: 0.35, blue: 0.95),
                        title: appState.t(.navStudents),
                        badgeText: "\(appState.students.count)",
                        isSelected: activeScreen == .students
                    ) {
                        withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                            activeScreen = .students
                            isSidebarOpen = false
                        }
                    }

                    sidebarActionRow(
                        icon: "globe",
                        tintColor: Color(red: 0.05, green: 0.75, blue: 0.45),
                        title: appState.t(.navPortal),
                        isSelected: activeScreen == .portal
                    ) {
                        withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                            activeScreen = .portal
                            isSidebarOpen = false
                        }
                    }
                }

                // Section Configuration
                VStack(alignment: .leading, spacing: 4) {
                    Text(appState.t(.navConfiguration).uppercased())
                        .font(.system(size: 10, weight: .bold))
                        .foregroundColor(.secondary.opacity(0.8))
                        .padding(.horizontal, 8)

                    sidebarActionRow(
                        icon: "gearshape.fill",
                        tintColor: Color(white: 0.45),
                        title: appState.t(.navSettings),
                        isSelected: activeScreen == .settings
                    ) {
                        withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                            activeScreen = .settings
                            isSidebarOpen = false
                        }
                    }
                }
            }

            Spacer()

            // Pied de Sidebar
            HStack {
                Text("Droopies Native")
                    .font(.caption2)
                    .foregroundColor(.secondary)
                Spacer()
                Text("v1.0")
                    .font(.caption2.bold())
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.secondary.opacity(0.12))
                    .clipShape(Capsule())
            }
        }
        .padding(18)
        .frame(width: 290)
        .frame(maxHeight: .infinity)
        .glassCard(cornerRadius: 24, strokeOpacity: 0.5)
        .padding(.leading, 12)
        .padding(.top, 10)
        .padding(.bottom, 16)
        .shadow(color: Color.black.opacity(0.25), radius: 24, x: 8, y: 12)
    }

    @ViewBuilder
    private func sidebarActionRow(
        icon: String,
        tintColor: Color,
        title: String,
        badgeText: String? = nil,
        isSelected: Bool = false,
        isAvailable: Bool = true,
        action: @escaping () -> Void
    ) -> some View {
        Button {
            guard isAvailable else { return }
            action()
        } label: {
            HStack(spacing: 10) {
                Image(systemName: icon)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(.white)
                    .frame(width: 28, height: 28)
                    .background(
                        LinearGradient(
                            colors: [tintColor, tintColor.opacity(0.8)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .shadow(color: tintColor.opacity(isSelected ? 0.4 : 0.15), radius: 3, y: 1)

                Text(title)
                    .font(.system(size: 13, weight: isSelected ? .bold : .medium))
                    .foregroundColor(isSelected ? .primary : (isAvailable ? .secondary : .secondary.opacity(0.4)))

                Spacer()

                if !isAvailable {
                    Text(appState.t(.statusOffline))
                        .font(.system(size: 9.5, weight: .semibold))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.orange.opacity(0.15))
                        .foregroundColor(.orange)
                        .clipShape(Capsule())
                } else if let badge = badgeText {
                    Text(badge)
                        .font(.caption2.bold())
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.secondary.opacity(0.12))
                        .clipShape(Capsule())
                }
            }
            .opacity(isAvailable ? 1.0 : 0.55)
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(
                Group {
                    if isSelected {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(Color.primary.opacity(0.08))
                    } else {
                        Color.clear
                    }
                }
            )
        }
        .buttonStyle(.plain)
        .disabled(!isAvailable)
    }

    // MARK: - Sélecteur d'espace Cloud (Sidebar)

    // MARK: - Bandeau & Carte Sidebar Mode Démo (Zéro impact sur la toolbar native)

    private func demoModeBanner(isCompact: Bool) -> some View {
        HStack(spacing: 10) {
            HStack(spacing: 5) {
                Image(systemName: "play.circle.fill")
                    .font(.system(size: 11, weight: .bold))
                Text(appState.t(.demoBadge).uppercased())
                    .font(.system(size: 10, weight: .heavy, design: .rounded))
            }
            .foregroundColor(.orange)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(Color.orange.opacity(0.16), in: Capsule())

            Text(isCompact ? appState.t(.demoBannerTextShort) : appState.t(.demoBannerText))
                .font(.system(size: 12, weight: .medium))
                .foregroundColor(.primary.opacity(0.85))
                .lineLimit(1)

            Spacer(minLength: 6)

            Button {
                showResetDemoAlert = true
            } label: {
                if isResettingDemo {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Image(systemName: "arrow.counterclockwise")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(.secondary)
                        .frame(width: 26, height: 26)
                        .background(Color.primary.opacity(0.06), in: Circle())
                }
            }
            .buttonStyle(.plain)
            .disabled(isResettingDemo)
            .help(appState.t(.demoResetButton))

            Button {
                showCloudSetupSheet = true
            } label: {
                Text(appState.t(.demoConnectCloudButton))
                    .font(.system(size: 11.5, weight: .semibold, design: .rounded))
                    .foregroundColor(.white)
                    .padding(.horizontal, 11)
                    .padding(.vertical, 5)
                    .background(Color.orange, in: Capsule())
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .background(.ultraThinMaterial)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(Color.orange.opacity(0.28))
                .frame(height: 1)
        }
    }

    private var sidebarDemoCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.orange.opacity(0.16))
                        .frame(width: 28, height: 28)
                    Image(systemName: "play.circle.fill")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundColor(.orange)
                }

                VStack(alignment: .leading, spacing: 1) {
                    Text(appState.t(.demoSidebarTitle))
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundColor(.primary)
                    Text(appState.t(.demoSidebarSubtitle))
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }

                Spacer()
            }

            HStack(spacing: 8) {
                Button {
                    isSidebarOpen = false
                    showCloudSetupSheet = true
                } label: {
                    Text(appState.t(.demoConnectCloudButton))
                        .font(.caption.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                        .background(Color.orange, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .foregroundColor(.white)
                }
                .buttonStyle(.plain)

                Button {
                    isSidebarOpen = false
                    showResetDemoAlert = true
                } label: {
                    Image(systemName: "arrow.counterclockwise")
                        .font(.caption.weight(.semibold))
                        .frame(width: 30, height: 27)
                        .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .foregroundColor(.primary)
                }
                .buttonStyle(.plain)
                .help(appState.t(.demoResetButton))
            }
        }
        .padding(10)
        .background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(Color.orange.opacity(0.28), lineWidth: 1)
        )
    }

    private func resetDemoDataAction() {
        guard !isResettingDemo else { return }
        isResettingDemo = true
        Task {
            do {
                try await appState.enterDemoMode(reset: true)
            } catch {
                await MainActor.run {
                    appState.errorMessage = error.localizedDescription
                }
            }
            await MainActor.run {
                self.isResettingDemo = false
            }
        }
    }

    private var sidebarCloudSection: some View {
        let store = CloudAccountStore.shared
        let connected = store.connectedProfiles

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(appState.t(.cloudSpaceHeader))
                    .font(.system(size: 10, weight: .bold))
                    .foregroundColor(.secondary.opacity(0.8))

                if appState.isCheckingScansCloud || OfflineSyncEngine.shared.isSyncing {
                    ProgressView()
                        .controlSize(.mini)
                } else if !appState.isOnline {
                    Image(systemName: "bolt.slash.fill")
                        .font(.system(size: 10))
                        .foregroundColor(.orange)
                }

                Spacer()

                if appState.isOnline && appState.storageManager.activeProvider.isConnected {
                    Button {
                        Task { await appState.refreshScans(forceCloud: true) }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundColor(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help(appState.t(.reloadCloudData))
                }
            }
            .padding(.horizontal, 8)

            if appState.isDemoMode {
                sidebarDemoCard
            } else if connected.isEmpty {
                Button {
                    withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                        activeScreen = .settings
                        isSidebarOpen = false
                    }
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "icloud.slash")
                            .font(.system(size: 15))
                            .foregroundColor(.orange)
                        Text(appState.t(.configureCloudDots))
                            .font(.system(size: 13, weight: .medium))
                            .foregroundColor(.primary)
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
                .buttonStyle(.plain)
            } else {
                VStack(spacing: 4) {
                    ForEach(connected) { profile in
                        let isSelected = (store.activeProfileID == profile.id)
                        Button {
                            guard !isSelected else { return }
                            pendingSidebarCloudSwitch = profile
                        } label: {
                            HStack(spacing: 10) {
                                CloudBrandIconView(
                                    type: profile.providerType,
                                    size: 18,
                                    isSelected: false
                                )

                                Text(profile.effectiveLabel)
                                    .font(.system(size: 13.5, weight: isSelected ? .semibold : .medium))
                                    .foregroundColor(.primary)
                                    .lineLimit(1)

                                Spacer()

                                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                    .font(.system(size: 15))
                                    .foregroundColor(isSelected ? .accentColor : .secondary.opacity(0.45))
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)
                            .background(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .fill(isSelected ? Color.accentColor.opacity(0.12) : Color.clear)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .stroke(isSelected ? Color.accentColor.opacity(0.28) : Color.primary.opacity(0.06), lineWidth: 1)
                            )
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    // MARK: - Overlay Plein Écran de Transition Cloud

    private var cloudTransitionOverlay: some View {
        ZStack {
            LiquidGlassBackground()
            Rectangle()
                .fill(.ultraThinMaterial)
                .ignoresSafeArea()

            VStack(spacing: 20) {
                ZStack {
                    Circle()
                        .fill(Color.primary.opacity(0.05))
                        .frame(width: 92, height: 92)
                    CloudBrandIconView(type: appState.cloudTransitionProviderType, size: 46, isSelected: false)
                }

                VStack(spacing: 6) {
                    Text(appState.cloudTransitionTitle)
                        .font(.system(size: 18, weight: .bold, design: .rounded))
                        .foregroundColor(.primary)
                        .multilineTextAlignment(.center)

                    if !appState.cloudTransitionSubtitle.isEmpty {
                        Text(appState.cloudTransitionSubtitle)
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }

                VStack(spacing: 8) {
                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Capsule()
                                .fill(Color.primary.opacity(0.10))
                            Capsule()
                                .fill(
                                    LinearGradient(
                                        colors: [Color(hex: "0284C7"), Color(hex: "38BDF8")],
                                        startPoint: .leading,
                                        endPoint: .trailing
                                    )
                                )
                                .frame(width: max(0, geo.size.width * CGFloat(min(1.0, max(0.0, appState.cloudTransitionProgress)))))
                                .animation(.easeOut(duration: 0.25), value: appState.cloudTransitionProgress)
                        }
                    }
                    .frame(width: 300, height: 8)

                    HStack {
                        Text(appState.cloudTransitionStepLabel)
                            .font(.system(size: 12, weight: .medium, design: .rounded))
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)

                        Spacer()

                        Text("\(Int(min(1.0, max(0.0, appState.cloudTransitionProgress)) * 100)) %")
                            .font(.system(size: 12, weight: .bold, design: .monospaced))
                            .foregroundColor(Color(hex: "0284C7"))
                    }
                    .frame(width: 300)
                }
            }
            .padding(32)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 24, style: .continuous)
                    .stroke(Color.primary.opacity(0.12), lineWidth: 1)
            )
            .shadow(color: .black.opacity(0.18), radius: 28, y: 10)
            .padding(24)
        }
        .contentShape(Rectangle())
    }
}
