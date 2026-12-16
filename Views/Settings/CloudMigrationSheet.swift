//
//  CloudMigrationSheet.swift
//  Droopies
//
//  Assistant grand écran en 4 étapes pour copier intégralement un espace Cloud vers un autre :
//  1. Cloud Source  →  2. Cloud Destination  →  3. Contenu & confirmation  →  4. Copie
//

import SwiftUI

public struct CloudMigrationSheet: View {
    @Bindable public var appState: AppState
    @State private var accountStore = CloudAccountStore.shared

    // Sélection Source (Step 1) & Destination (Step 2)
    @State private var sourceProfileID: UUID?
    @State private var targetProfileID: UUID?

    // Inventaires asynchrones par profil
    @State private var inventories: [UUID: CloudMigrationInventory] = [:]
    @State private var loadingProfileIDs: Set<UUID> = []

    // Options & confirmation (Step 3)
    @State private var options = CloudMigrationOptions()
    @State private var confirmOverwrite: Bool = false

    // Progression & Résultat (Step 4)
    @State private var progress = CloudMigrationProgress(
        fraction: 0,
        phaseTitle: "Préparation",
        detail: "Initialisation de la copie…"
    )
    @State private var copyTask: Task<Void, Never>?
    @State private var copyErrorMessage: String?
    @State private var report: CloudMigrationReport?
    @State private var isSwitchingToTarget: Bool = false

    public init(appState: AppState) {
        self.appState = appState
    }

    private var eligibleProfiles: [CloudAccountProfile] {
        accountStore.connectedProfiles.filter {
            !$0.rootFolderPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    private var sourceProfile: CloudAccountProfile? {
        eligibleProfiles.first { $0.id == sourceProfileID }
    }

    private var targetProfile: CloudAccountProfile? {
        eligibleProfiles.first { $0.id == targetProfileID }
    }

    private var targetHasExistingData: Bool {
        guard let targetProfileID else { return false }
        return inventories[targetProfileID]?.hasExistingData ?? false
    }

    private var targetInventoryLoaded: Bool {
        guard let targetProfileID else { return false }
        return inventories[targetProfileID] != nil
    }

    public var body: some View {
        ZStack {
            Color.clear

            switch appState.cloudCopyStep {
            case 1:
                step1SourceView
                    .transition(.opacity)
            case 2:
                step2DestinationView
                    .transition(.opacity)
            case 3:
                step3ContentView
                    .transition(.opacity)
            case 4:
                step4ProgressView
                    .transition(.opacity)
            default:
                EmptyView()
            }
        }
        .animation(.spring(response: 0.35, dampingFraction: 0.85), value: appState.cloudCopyStep)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear {
            initializeWizardState()
        }
        .onDisappear {
            copyTask?.cancel()
            copyTask = nil
        }
        .onChange(of: sourceProfileID) { _, _ in
            syncValidationFlags()
        }
        .onChange(of: targetProfileID) { _, _ in
            confirmOverwrite = false
            syncValidationFlags()
        }
        .onChange(of: confirmOverwrite) { _, _ in
            syncValidationFlags()
        }
        .onChange(of: inventories.count) { _, _ in
            syncValidationFlags()
        }
        .onChange(of: appState.triggerCloudCopyExecute) { _, _ in
            guard appState.showCloudCopyWizard, !appState.isCloudCopying else { return }
            appState.cloudCopyStep = 4
            startCopy()
        }
    }

    // MARK: - Étape 1 : Sélection du Cloud Source

    private var step1SourceView: some View {
        ScrollView {
            VStack(spacing: 22) {
                VStack(spacing: 8) {
                    Text("Choisissez le Cloud source")
                        .font(.title2.bold())
                    Text("Sélectionnez l'espace Cloud dont vous souhaitez copier les données.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .padding(.top, 12)

                if eligibleProfiles.count < 2 {
                    insufficientProfilesCard
                } else {
                    VStack(spacing: 14) {
                        ForEach(eligibleProfiles) { profile in
                            CloudCopySelectionCard(
                                profile: profile,
                                isActiveWorkspaceProfile: profile.id == accountStore.activeProfileID,
                                isSelected: sourceProfileID == profile.id,
                                accentColor: .blue,
                                disabledReason: nil,
                                inventory: inventories[profile.id],
                                isLoadingInventory: loadingProfileIDs.contains(profile.id)
                            ) {
                                withAnimation(.easeInOut(duration: 0.18)) {
                                    sourceProfileID = profile.id
                                    if targetProfileID == profile.id {
                                        targetProfileID = eligibleProfiles.first(where: { $0.id != profile.id })?.id
                                    }
                                }
                            }
                        }
                    }
                    .frame(maxWidth: 680)
                }
            }
            .padding(24)
            .frame(maxWidth: .infinity)
        }
    }

    // MARK: - Étape 2 : Sélection du Cloud Destination

    private var step2DestinationView: some View {
        ScrollView {
            VStack(spacing: 22) {
                VStack(spacing: 8) {
                    Text("Choisissez le Cloud de destination")
                        .font(.title2.bold())
                    if let sourceProfile {
                        Text("Les données de « \(sourceProfile.effectiveLabel) » seront copiées vers l'espace sélectionné ci-dessous.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                }
                .padding(.top, 12)

                VStack(spacing: 14) {
                    ForEach(eligibleProfiles) { profile in
                        let isSource = (profile.id == sourceProfileID)
                        let hasData = inventories[profile.id]?.hasExistingData == true
                        CloudCopySelectionCard(
                            profile: profile,
                            isActiveWorkspaceProfile: profile.id == accountStore.activeProfileID,
                            isSelected: targetProfileID == profile.id,
                            accentColor: hasData ? .orange : Color(hex: "10B981"),
                            disabledReason: isSource ? "Sélectionné comme source" : nil,
                            inventory: inventories[profile.id],
                            isLoadingInventory: loadingProfileIDs.contains(profile.id)
                        ) {
                            withAnimation(.easeInOut(duration: 0.18)) {
                                targetProfileID = profile.id
                            }
                        }
                    }
                }
                .frame(maxWidth: 680)

                if let targetProfile, let targetInv = inventories[targetProfile.id], targetInv.hasExistingData {
                    HStack(alignment: .top, spacing: 12) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.title3)
                            .foregroundStyle(.orange)
                        VStack(alignment: .leading, spacing: 4) {
                            Text("« \(targetProfile.effectiveLabel) » contient déjà des données Droopies")
                                .font(.subheadline.weight(.semibold))
                            Text("\(targetInv.studentCount) élève(s), \(targetInv.classesCount) classe(s), \(targetInv.activeScansCount) copie(s) en cours et \(targetInv.backupCount) archive(s) seront entièrement remplacés par la copie de la source (vos autres dossiers sur ce Cloud restent intacts).")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                    }
                    .padding(14)
                    .frame(maxWidth: 680, alignment: .leading)
                    .background(Color.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .strokeBorder(Color.orange.opacity(0.35), lineWidth: 1)
                    )
                }
            }
            .padding(24)
            .frame(maxWidth: .infinity)
        }
    }

    private var insufficientProfilesCard: some View {
        VStack(spacing: 14) {
            Image(systemName: "externaldrive.badge.exclamationmark")
                .font(.system(size: 40))
                .foregroundStyle(.orange)
            Text("Deux profils Cloud connectés et configurés sont nécessaires")
                .font(.headline)
            Text("Connectez au moins deux services Cloud avec un dossier racine défini dans les Réglages avant de lancer une copie.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 480)
        }
        .padding(32)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
    }

    // MARK: - Étape 3 : Résumé, Flèche Source ➔ Destination & Confirmation

    private var step3ContentView: some View {
        ScrollView {
            VStack(spacing: 22) {
                VStack(spacing: 8) {
                    Text("Contenu et confirmation")
                        .font(.title2.bold())
                    Text("Vérifiez le sens du transfert et les éléments inclus avant de lancer la copie.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .padding(.top, 12)

                transferBannerView(maxWidth: 760)

                VStack(alignment: .leading, spacing: 14) {
                    Text("Éléments inclus dans la copie")
                        .font(.headline)

                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(Color(hex: "10B981"))
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Base élèves, classes, réglages et suivi de progression")
                                .font(.subheadline.weight(.medium))
                            Text("Copiés systématiquement pour garantir un espace complet et exploitable.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    Divider()

                    Toggle(isOn: $options.includeActiveEvaluations) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Évaluations en cours (« A corriger »)")
                                .font(.subheadline.weight(.medium))
                            Text("Copie les PDF et annotations associés en cours de correction.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    Toggle(isOn: $options.includeBackupsAndStudentCopies) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Copies archivées et dossiers individuels élèves")
                                .font(.subheadline.weight(.medium))
                            Text("Copie l'historique « Backup » et les copies déposées dans « Eleves ».")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    Toggle(isOn: $options.regenerateStudentShares) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Recréer les liens de partage élèves sur la destination")
                                .font(.subheadline.weight(.medium))
                            Text("Génère de nouveaux liens de partage adaptés au fournisseur de destination.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    Toggle(isOn: $options.regeneratePortal) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Régénérer le Portail Web sur la destination")
                                .font(.subheadline.weight(.medium))
                            Text("Le portail doit être régénéré avec les nouveaux liens de partage élèves.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .disabled(!options.regenerateStudentShares && options.regeneratePortal == false)
                }
                .padding(20)
                .frame(maxWidth: 760, alignment: .leading)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
                )

                if targetHasExistingData, let targetProfile {
                    VStack(alignment: .leading, spacing: 12) {
                        HStack(spacing: 10) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.title3)
                                .foregroundStyle(.orange)
                            Text("Remplacement des données existantes requis")
                                .font(.headline)
                        }

                        Text("La destination « \(targetProfile.effectiveLabel) » (\(targetProfile.folderDisplayLabel)) contient déjà des données Droopies. Pour éviter tout conflit ou mélange, son arborescence Droopies sera réinitialisée avant la copie.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)

                        Toggle(isOn: $confirmOverwrite) {
                            Text("Je confirme vouloir remplacer les données Droopies existantes sur « \(targetProfile.effectiveLabel) »")
                                .font(.subheadline.weight(.semibold))
                        }
                        .tint(.orange)
                    }
                    .padding(20)
                    .frame(maxWidth: 760, alignment: .leading)
                    .background(Color.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 20, style: .continuous)
                            .strokeBorder(Color.orange.opacity(0.4), lineWidth: 1.5)
                    )
                }
            }
            .padding(24)
            .frame(maxWidth: .infinity)
        }
    }

    @ViewBuilder
    private func transferBannerView(maxWidth: CGFloat) -> some View {
        if let sourceProfile, let targetProfile {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 16) {
                    compactRecapCard(
                        role: "SOURCE",
                        profile: sourceProfile,
                        inventory: inventories[sourceProfile.id],
                        accent: .blue
                    )

                    VStack(spacing: 4) {
                        Image(systemName: "arrow.right.circle.fill")
                            .font(.system(size: 32))
                            .foregroundStyle(.blue)
                            .symbolRenderingMode(.hierarchical)
                    }

                    compactRecapCard(
                        role: "DESTINATION",
                        profile: targetProfile,
                        inventory: inventories[targetProfile.id],
                        accent: (targetHasExistingData && !appState.isCloudCopyCompleted) ? .orange : Color(hex: "10B981")
                    )
                }

                VStack(spacing: 12) {
                    compactRecapCard(
                        role: "SOURCE",
                        profile: sourceProfile,
                        inventory: inventories[sourceProfile.id],
                        accent: .blue
                    )

                    Image(systemName: "arrow.down.circle.fill")
                        .font(.system(size: 28))
                        .foregroundStyle(.blue)
                        .symbolRenderingMode(.hierarchical)

                    compactRecapCard(
                        role: "DESTINATION",
                        profile: targetProfile,
                        inventory: inventories[targetProfile.id],
                        accent: (targetHasExistingData && !appState.isCloudCopyCompleted) ? .orange : Color(hex: "10B981")
                    )
                }
            }
            .frame(maxWidth: maxWidth)
        }
    }

    private func compactRecapCard(
        role: String,
        profile: CloudAccountProfile,
        inventory: CloudMigrationInventory?,
        accent: Color
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(role)
                .font(.caption2.weight(.bold))
                .tracking(0.8)
                .foregroundStyle(accent)

            HStack(spacing: 10) {
                CloudBrandIconView(type: profile.providerType, size: 34, isSelected: false)
                VStack(alignment: .leading, spacing: 2) {
                    Text(profile.effectiveLabel)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                    Text(profile.providerType.displayName)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Label(profile.folderDisplayLabel, systemImage: "folder")
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)

            if let inventory {
                Text("\(inventory.studentCount) élèves · \(inventory.classesCount) classes · \(inventory.activeScansCount) à corriger · \(inventory.backupCount) archivées")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(accent.opacity(0.35), lineWidth: 1)
        )
    }

    // MARK: - Étape 4 : Copie en cours / Résultat

    private var step4ProgressView: some View {
        ScrollView {
            VStack(spacing: 22) {
                transferBannerView(maxWidth: 720)
                    .padding(.top, 12)

                if appState.isCloudCopying {
                    VStack(spacing: 18) {
                        ProgressView(value: progress.fraction)
                            .progressViewStyle(.linear)
                            .tint(.blue)
                            .frame(maxWidth: 460)

                        Text("\(Int((progress.fraction * 100).rounded())) %")
                            .font(.title.weight(.bold).monospacedDigit())

                        Text(progress.phaseTitle)
                            .font(.headline)

                        Text(progress.detail)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: 520)

                        Button(role: .cancel) {
                            copyTask?.cancel()
                            copyTask = nil
                            appState.isCloudCopying = false
                            copyErrorMessage = "La copie a été annulée par l'utilisateur."
                        } label: {
                            Label("Annuler la copie", systemImage: "xmark.circle")
                        }
                        .buttonStyle(.bordered)
                        .padding(.top, 8)
                    }
                    .padding(32)
                    .frame(maxWidth: 720)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
                } else if let copyErrorMessage {
                    VStack(spacing: 16) {
                        Image(systemName: "exclamationmark.octagon.fill")
                            .font(.system(size: 44))
                            .foregroundStyle(.red)
                        Text("La copie ne s'est pas terminée")
                            .font(.title3.bold())
                        Text(copyErrorMessage)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: 500)

                        HStack(spacing: 12) {
                            Button("Modifier les options") {
                                self.copyErrorMessage = nil
                                appState.cloudCopyStep = 3
                            }
                            .buttonStyle(.bordered)

                            Button("Réessayer") {
                                startCopy()
                            }
                            .buttonStyle(.borderedProminent)
                        }
                    }
                    .padding(32)
                    .frame(maxWidth: 720)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
                } else if let report, let targetProfile {
                    VStack(spacing: 20) {
                        Image(systemName: "checkmark.seal.fill")
                            .font(.system(size: 48))
                            .foregroundStyle(Color(hex: "10B981"))

                        VStack(spacing: 6) {
                            Text("Copie terminée avec succès")
                                .font(.title2.bold())
                            Text("« \(targetProfile.effectiveLabel) » (\(targetProfile.providerType.displayName) › \(targetProfile.folderDisplayLabel)) est prêt.")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                        }

                        VStack(spacing: 10) {
                            reportRow(label: "Élèves migrés", value: "\(report.migratedStudentsCount)")
                            reportRow(label: "Évaluations en cours copiées", value: "\(report.copiedActiveScansCount)")
                            reportRow(label: "Copies archivées (Backup)", value: "\(report.copiedBackupsCount)")
                            reportRow(label: "Fichiers dans dossiers élèves", value: "\(report.copiedStudentFilesCount)")
                            reportRow(label: "Fichiers d'annotations", value: "\(report.copiedAnnotationsCount)")
                            reportRow(label: "Liens de partage recréés", value: "\(report.regeneratedSharesCount)")
                            if report.shareWarningsCount > 0 {
                                reportRow(label: "Avertissements de partage", value: "\(report.shareWarningsCount)")
                            }
                            reportRow(label: "Portail Web régénéré", value: report.portalRegenerated ? "Oui" : "Non")
                        }
                        .padding(18)
                        .frame(maxWidth: 520)
                        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 16, style: .continuous))

                        if targetProfile.id == accountStore.activeProfileID {
                            HStack(spacing: 8) {
                                Image(systemName: "internaldrive.fill")
                                    .foregroundStyle(Color(hex: "10B981"))
                                Text("Votre espace actif « \(targetProfile.effectiveLabel) » et son cache local sont à jour.")
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .background(Color(hex: "10B981").opacity(0.08), in: Capsule())
                        } else {
                            VStack(spacing: 8) {
                                Button {
                                    switchToTargetProfile(targetProfile)
                                } label: {
                                    HStack(spacing: 8) {
                                        if isSwitchingToTarget {
                                            ProgressView().controlSize(.small)
                                        } else {
                                            Image(systemName: "arrow.triangle.2.circlepath.circle.fill")
                                        }
                                        Text("Basculer maintenant sur « \(targetProfile.effectiveLabel) »")
                                    }
                                    .frame(maxWidth: 360)
                                }
                                .buttonStyle(.borderedProminent)
                                .tint(.blue)
                                .disabled(isSwitchingToTarget)

                                Text("Votre espace actif actuel reste inchangé tant que vous ne basculez pas sur « \(targetProfile.effectiveLabel) ».")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .padding(32)
                    .frame(maxWidth: 720)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
                }
            }
            .padding(24)
            .frame(maxWidth: .infinity)
        }
    }

    private func reportRow(label: String, value: String) -> some View {
        HStack {
            Text(label)
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Spacer()
            Text(value)
                .font(.subheadline.weight(.semibold).monospacedDigit())
        }
    }

    // MARK: - Logique d'initialisation & d'exécution

    private func initializeWizardState() {
        appState.cloudCopyStep = 1
        appState.isCloudCopying = false
        appState.isCloudCopyCompleted = false
        copyErrorMessage = nil
        report = nil
        confirmOverwrite = false

        let profiles = eligibleProfiles
        if let activeID = accountStore.activeProfileID, profiles.contains(where: { $0.id == activeID }) {
            sourceProfileID = activeID
        } else {
            sourceProfileID = profiles.first?.id
        }

        targetProfileID = profiles.first(where: { $0.id != sourceProfileID })?.id
        syncValidationFlags()
        loadAllInventories()
    }

    private func syncValidationFlags() {
        appState.cloudCopySourceValid = (sourceProfileID != nil && eligibleProfiles.count >= 2)
        let validPair = (sourceProfileID != nil && targetProfileID != nil && sourceProfileID != targetProfileID)
        appState.cloudCopyTargetValid = validPair && targetInventoryLoaded
        appState.cloudCopyContentValid = validPair && targetInventoryLoaded && (!targetHasExistingData || confirmOverwrite)
    }

    private func loadAllInventories() {
        let profiles = eligibleProfiles
        let activeID = accountStore.activeProfileID
        let localCount = appState.students.count
        let localClasses = Set(
            appState.students
                .map { $0.classe.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        ).count
        let localSettings = appState.settings
        let localCache = appState.storageManager.localCacheProvider

        for profile in profiles {
            loadingProfileIDs.insert(profile.id)
        }

        Task {
            await withTaskGroup(of: (UUID, CloudMigrationInventory).self) { group in
                for profile in profiles {
                    let provider = accountStore.makeProvider(for: profile)
                    let isActive = (profile.id == activeID)
                    group.addTask {
                        let inv = await CloudMigrationService.shared.inspectSource(
                            provider: provider,
                            localCacheProvider: isActive ? localCache : nil,
                            knownStudentsCount: isActive ? localCount : nil,
                            knownClassesCount: isActive ? localClasses : nil,
                            knownSettings: isActive ? localSettings : nil
                        )
                        return (profile.id, inv)
                    }
                }

                for await (id, inv) in group {
                    await MainActor.run {
                        inventories[id] = inv
                        loadingProfileIDs.remove(id)
                        syncValidationFlags()
                    }
                }
            }
        }
    }

    private func startCopy() {
        guard let sourceProfile, let targetProfile, sourceProfile.id != targetProfile.id else { return }

        copyTask?.cancel()
        copyErrorMessage = nil
        report = nil
        appState.isCloudCopying = true
        appState.isCloudCopyCompleted = false
        progress = CloudMigrationProgress(
            fraction: 0.01,
            phaseTitle: "Préparation de la copie",
            detail: "Connexion à « \(sourceProfile.effectiveLabel) » et « \(targetProfile.effectiveLabel) »…"
        )

        let sourceProvider = accountStore.makeProvider(for: sourceProfile)
        let targetProvider = accountStore.makeProvider(for: targetProfile)
        let targetRoot = targetProfile.rootFolderPath
        let sourceIsActive = (sourceProfile.id == accountStore.activeProfileID)
        let targetIsActive = (targetProfile.id == accountStore.activeProfileID)
        let storageManager = appState.storageManager
        let localStudents = appState.students
        let localSettings = appState.settings
        let localMetadata = appState.evaluationsMetadata
        let chosenOptions = options
        let shouldReplaceDestination = inventories[targetProfile.id]?.hasExistingData ?? true

        copyTask = Task {
            do {
                let result = try await CloudMigrationService.shared.migrate(
                    from: sourceProvider,
                    to: targetProvider,
                    targetRootFolder: targetRoot,
                    storageManager: storageManager,
                    useLocalCache: sourceIsActive,
                    localStudents: localStudents,
                    localSettings: localSettings,
                    localMetadata: localMetadata,
                    options: chosenOptions,
                    replaceDestination: shouldReplaceDestination
                ) { update in
                    Task { @MainActor in
                        let scaledFraction = targetIsActive ? (update.fraction * 0.80) : update.fraction
                        progress = CloudMigrationProgress(
                            fraction: scaledFraction,
                            phaseTitle: update.phaseTitle,
                            detail: update.detail
                        )
                    }
                }

                // Si le Cloud de destination est l'espace actuellement actif,
                // télécharger immédiatement ses données dans le cache local avant de terminer.
                if targetIsActive {
                    try Task.checkCancellation()
                    await appState.reloadActiveCloudEnvironment { subFraction, subLabel in
                        Task { @MainActor in
                            progress = CloudMigrationProgress(
                                fraction: 0.80 + (subFraction * 0.20),
                                phaseTitle: "Synchronisation du cache local",
                                detail: subLabel
                            )
                        }
                    }

                    await MainActor.run {
                        progress = CloudMigrationProgress(
                            fraction: 1.0,
                            phaseTitle: "Copie et mise en cache terminées !",
                            detail: "Espace « \(targetProfile.effectiveLabel) » prêt à l'emploi"
                        )
                    }
                }

                await MainActor.run {
                    let sourceClassesCount = inventories[sourceProfile.id]?.classesCount ?? 0
                    inventories[targetProfile.id] = CloudMigrationInventory(
                        studentCount: result.migratedStudentsCount,
                        classesCount: sourceClassesCount,
                        activeScansCount: result.copiedActiveScansCount,
                        backupCount: result.copiedBackupsCount,
                        hasPortal: result.portalRegenerated
                    )
                    report = result
                    appState.isCloudCopying = false
                    appState.isCloudCopyCompleted = true
                }
            } catch is CancellationError {
                await MainActor.run {
                    appState.isCloudCopying = false
                    copyErrorMessage = "La copie a été annulée."
                }
            } catch {
                await MainActor.run {
                    appState.isCloudCopying = false
                    copyErrorMessage = error.localizedDescription
                }
            }
        }
    }

    private func switchToTargetProfile(_ profile: CloudAccountProfile) {
        isSwitchingToTarget = true
        Task {
            await accountStore.activateProfile(profile.id, using: appState, showTransitionOverlay: true)
            await MainActor.run {
                isSwitchingToTarget = false
                appState.showCloudCopyWizard = false
            }
        }
    }
}

// MARK: - Grande Carte Liquid Glass de Sélection d'un Cloud

private struct CloudCopySelectionCard: View {
    let profile: CloudAccountProfile
    let isActiveWorkspaceProfile: Bool
    let isSelected: Bool
    let accentColor: Color
    let disabledReason: String?
    let inventory: CloudMigrationInventory?
    let isLoadingInventory: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 14) {
                    CloudBrandIconView(type: profile.providerType, size: 42, isSelected: false)

                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Text(profile.effectiveLabel)
                                .font(.headline)
                                .foregroundStyle(.primary)
                                .lineLimit(1)

                            if isActiveWorkspaceProfile {
                                Text("Actif")
                                    .font(.caption2.weight(.semibold))
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(Color.blue.opacity(0.14), in: Capsule())
                                    .foregroundStyle(.blue)
                            }
                        }

                        Text(accountSubtitle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }

                    Spacer()

                    if isSelected {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.title2)
                            .foregroundStyle(accentColor)
                    } else if let disabledReason {
                        Text(disabledReason)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                    } else {
                        Image(systemName: "circle")
                            .font(.title2)
                            .foregroundStyle(.tertiary)
                    }
                }

                Label(profile.folderDisplayLabel, systemImage: "folder")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

                Divider()
                    .opacity(0.5)

                if isLoadingInventory && inventory == nil {
                    HStack(spacing: 8) {
                        ProgressView()
                            .controlSize(.small)
                        Text("Analyse des données…")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                    }
                    .frame(height: 24)
                } else if let inventory {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 8) {
                            statPill(icon: "person.2", value: inventory.studentCount, label: "élèves")
                            statPill(icon: "building.2", value: inventory.classesCount, label: "classes")
                            statPill(icon: "pencil.and.outline", value: inventory.activeScansCount, label: "à corriger")
                            statPill(icon: "archivebox", value: inventory.backupCount, label: "archivées")
                        }

                        LazyVGrid(
                            columns: [
                                GridItem(.flexible(), spacing: 8),
                                GridItem(.flexible(), spacing: 8)
                            ],
                            alignment: .leading,
                            spacing: 6
                        ) {
                            statPill(icon: "person.2", value: inventory.studentCount, label: "élèves")
                            statPill(icon: "building.2", value: inventory.classesCount, label: "classes")
                            statPill(icon: "pencil.and.outline", value: inventory.activeScansCount, label: "à corriger")
                            statPill(icon: "archivebox", value: inventory.backupCount, label: "archivées")
                        }
                    }
                }
            }
            .padding(18)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .strokeBorder(
                        isSelected ? accentColor : Color.primary.opacity(0.08),
                        lineWidth: isSelected ? 2 : 1
                    )
            )
            .shadow(color: isSelected ? accentColor.opacity(0.15) : .clear, radius: 10, y: 4)
            .opacity(disabledReason != nil ? 0.5 : 1.0)
        }
        .buttonStyle(.plain)
        .disabled(disabledReason != nil)
    }

    private var accountSubtitle: String {
        if let email = profile.accountEmail, !email.isEmpty {
            return "\(profile.providerType.displayName) · \(email)"
        }
        return profile.providerType.displayName
    }

    private func statPill(icon: String, value: Int, label: String) -> some View {
        HStack(spacing: 5) {
            Image(systemName: icon)
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text("\(value)")
                .font(.caption.weight(.semibold).monospacedDigit())
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(Color.primary.opacity(0.05), in: Capsule())
    }
}
