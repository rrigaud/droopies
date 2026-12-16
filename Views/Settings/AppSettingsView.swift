//
//  AppSettingsView.swift
//  Droopies
//
//  Réglages complets de l'application :
//  - Langue & Région (tout en haut)
//  - Bloc de configuration des 4 Services Cloud (style Splashscreen avec radio buttons et logos officiels)
//  - Synchronisation & Diagnostic local
//  - À Propos & RGPD
//

import SwiftUI
import AuthenticationServices

public struct AppSettingsView: View {
    private struct CloudConfigSheetContext: Identifiable {
        let id = UUID()
        let profile: CloudAccountProfile
        let isNewDraft: Bool
        let autoActivate: Bool
    }

    @Bindable public var appState: AppState

    private var store: CloudAccountStore { CloudAccountStore.shared }

    @State private var selectedLanguage: AppSettings.AppLanguage = .automatic

    // Modales Cloud (dossier source, configuration)
    @State private var folderPickerProfile: CloudAccountProfile? = nil
    @State private var configSheetContext: CloudConfigSheetContext? = nil

    // Popover Accès & Confirmations
    @State private var activePopoverProfileID: UUID? = nil
    @State private var pendingSwitchProfile: CloudAccountProfile? = nil
    @State private var pendingDisconnectProfile: CloudAccountProfile? = nil
    @State private var pendingDeleteProfile: CloudAccountProfile? = nil
    @State private var connectingProfileID: UUID? = nil
    @State private var cloudActionError: String? = nil

    // Statistiques de diagnostic
    @State private var backupEvaluationsCount: Int? = nil
    @State private var isLoadingBackupCount: Bool = false

    public init(appState: AppState) {
        self.appState = appState
        let savedLang = UserDefaults.standard.string(forKey: "droopies_app_language") ?? "auto"
        _selectedLanguage = State(initialValue: AppSettings.AppLanguage(rawValue: savedLang) ?? .automatic)
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                // 1. Général & Langue
                generalLangCard

                // 2. Stockage & Services Cloud
                cloudStorageCard

                // 3. Synchronisation & Diagnostic Local
                syncDiagnosticCard

                // 4. À Propos & Confidentialité
                aboutPrivacyCard
            }
            .padding(.horizontal, 24)
            #if os(iOS)
            .padding(.top, 8)
            #else
            .padding(.top, 12)
            #endif
            .padding(.bottom, 36)
        }
        .background(Color.clear)
        .sheet(item: $folderPickerProfile) { targetProfile in
            CloudFolderPickerSheet(
                provider: store.makeProvider(for: targetProfile),
                initialPath: targetProfile.rootFolderPath
            ) { chosenPath in
                Task {
                    await store.updateRootFolderPath(chosenPath, for: targetProfile.id, using: appState)
                }
            }
        }
        .sheet(item: $configSheetContext) { context in
            CloudAccountConfigSheet(
                profile: context.profile,
                isNewDraft: context.isNewDraft,
                autoActivateAfterConnect: context.autoActivate,
                onCancelUnconnectedDraft: {
                    store.removeProfile(context.profile.id)
                }
            )
            .environment(appState)
        }
        .alert(
            pendingSwitchProfile?.switchAlertTitle ?? "",
            isPresented: Binding(
                get: { pendingSwitchProfile != nil },
                set: { if !$0 { pendingSwitchProfile = nil } }
            ),
            presenting: pendingSwitchProfile
        ) { target in
            Button("Basculer") {
                let chosen = target
                pendingSwitchProfile = nil
                Task {
                    await store.activateProfile(chosen.id, using: appState, showTransitionOverlay: true)
                }
            }
            Button("Annuler", role: .cancel) {
                pendingSwitchProfile = nil
            }
        }
        .alert(
            "Se déconnecter de \(pendingDisconnectProfile?.displayTitle ?? "") ?",
            isPresented: Binding(
                get: { pendingDisconnectProfile != nil },
                set: { if !$0 { pendingDisconnectProfile = nil } }
            ),
            presenting: pendingDisconnectProfile
        ) { target in
            Button("Se déconnecter", role: .destructive) {
                let chosen = target
                pendingDisconnectProfile = nil
                Task {
                    await disconnectProfileRow(chosen)
                }
            }
            Button("Annuler", role: .cancel) {
                pendingDisconnectProfile = nil
            }
        } message: { target in
            Text("Vos fichiers déjà synchronisés sur le Cloud ne sont pas supprimés. Vous pourrez vous reconnecter à tout moment.")
        }
        .alert(
            "Retirer \(pendingDeleteProfile?.displayTitle ?? "") ?",
            isPresented: Binding(
                get: { pendingDeleteProfile != nil },
                set: { if !$0 { pendingDeleteProfile = nil } }
            ),
            presenting: pendingDeleteProfile
        ) { target in
            Button("Retirer de la liste", role: .destructive) {
                let chosen = target
                pendingDeleteProfile = nil
                store.removeProfile(chosen.id)
            }
            Button("Annuler", role: .cancel) {
                pendingDeleteProfile = nil
            }
        } message: { _ in
            Text("Cette ligne sera retirée des réglages de Droopies. Vos fichiers stockés sur le Cloud restent intacts.")
        }
    }

    // MARK: - 0. En-tête de page Liquid Glass

    private var settingsPageHeader: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(appState.t(.settingsTitle))
                .font(.system(size: 28, weight: .bold, design: .rounded))
                .foregroundColor(.primary)

            Text("Paramètres généraux, stockage Cloud et diagnostic")
                .font(.system(size: 13.5))
                .foregroundColor(.secondary)
        }
        .padding(.bottom, 2)
    }

    // MARK: - 1. Carte Langue & Région

    private var generalLangCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label(appState.t(.settingsGeneralLang), systemImage: "globe")
                .font(.system(size: 15, weight: .bold))
                .foregroundColor(.primary)

            HStack {
                Text(appState.t(.settingsInterfaceLang))
                    .font(.system(size: 13.5))
                    .foregroundColor(.primary)
                Spacer()
                Picker(appState.t(.settingsInterfaceLang), selection: $selectedLanguage) {
                    ForEach(AppSettings.AppLanguage.allCases) { lang in
                        Text(lang.displayName).tag(lang)
                    }
                }
                .pickerStyle(.menu)
                .onChange(of: selectedLanguage) { _, newLang in
                    UserDefaults.standard.set(newLang.rawValue, forKey: "droopies_app_language")
                    appState.settings.language = newLang
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(Color(white: 0.5, opacity: 0.05))
            .clipShape(RoundedRectangle(cornerRadius: 10))
        }
        .padding(18)
        .background(Color(white: 0.5, opacity: 0.04))
        .clipShape(RoundedRectangle(cornerRadius: 16))
        .overlay(
            RoundedRectangle(cornerRadius: 16)
                .stroke(Color.primary.opacity(0.08), lineWidth: 1)
        )
    }

    // MARK: - 2. Carte Stockage & Services Cloud (Tableau Natif Multi-Comptes)

    private var cloudStorageCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            // En-tête : Titre + Actions (Copier / Ajouter un service Cloud)
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .center, spacing: 12) {
                    Label(appState.t(.settingsCloudStorage), systemImage: "icloud.fill")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundColor(.primary)

                    Spacer(minLength: 12)

                    cloudHeaderActions
                }

                VStack(alignment: .leading, spacing: 10) {
                    Label(appState.t(.settingsCloudStorage), systemImage: "icloud.fill")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundColor(.primary)

                    cloudHeaderActions
                }
            }

            if let cloudActionError {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                    Text(cloudActionError)
                        .font(.caption)
                        .foregroundStyle(.red)
                    Spacer()
                    Button("Fermer") {
                        self.cloudActionError = nil
                    }
                    .font(.caption2)
                }
                .padding(10)
                .background(Color.red.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
            }

            // Tableau pleine largeur avec en-têtes explicites et lignes fines (style Tableau des Élèves)
            if store.profiles.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "icloud.slash")
                        .font(.title2)
                        .foregroundStyle(.secondary)
                    Text("Aucun service Cloud configuré.")
                        .font(.subheadline.weight(.medium))
                    Text("Cliquez sur « Ajouter un service Cloud » en haut à droite pour connecter un compte Dropbox ou Google Drive.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 24)
                .background(Color.primary.opacity(0.03), in: RoundedRectangle(cornerRadius: 12))
            } else {
                cloudAccountsTable
            }

            // Bandeau de réassurance Confidentialité / Zéro serveur tiers (sous le tableau)
            HStack(spacing: 10) {
                Image(systemName: "checkmark.shield.fill")
                    .font(.subheadline)
                    .foregroundStyle(.green)

                Text("Droopies fonctionne à 100 % avec votre cloud personnel ou institutionnel (aucun serveur tiers n'est impliqué).")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(Color.green.opacity(0.07), in: RoundedRectangle(cornerRadius: 10))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(18)
        .background(Color(white: 0.5, opacity: 0.04))
        .clipShape(RoundedRectangle(cornerRadius: 16))
        .overlay(
            RoundedRectangle(cornerRadius: 16)
                .stroke(Color.primary.opacity(0.08), lineWidth: 1)
        )
    }

    private var eligibleCloudCopyCount: Int {
        store.connectedProfiles.filter {
            !$0.rootFolderPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }.count
    }

    private var cloudHeaderActions: some View {
        HStack(spacing: 8) {
            if !store.profiles.isEmpty {
                Button {
                    withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                        appState.showCloudCopyWizard = true
                    }
                } label: {
                    Label("Copier un Cloud", systemImage: "doc.on.doc.fill")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(eligibleCloudCopyCount < 2)
                .help(eligibleCloudCopyCount >= 2
                      ? "Copier un espace Cloud vers un autre"
                      : "Connectez au moins deux services Cloud avec un dossier configuré pour copier")
            }

            Menu {
                ForEach(CloudAccountStore.supportedProviders) { providerType in
                    Button {
                        let draft = store.addDraftProfile(providerType: providerType)
                        configSheetContext = CloudConfigSheetContext(
                            profile: draft,
                            isNewDraft: true,
                            autoActivate: false
                        )
                    } label: {
                        CloudBrandIconView.menuLabel(for: providerType)
                    }
                }
            } label: {
                Label("Ajouter un service Cloud", systemImage: "plus.circle.fill")
                    .font(.caption.weight(.semibold))
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
        }
    }

    // MARK: - Tableau Natif Multi-Comptes Cloud (Auto-dimensionné et 100 % pleine largeur)

    private var cloudAccountsTable: some View {
        Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 8) {
            // En-tête des colonnes
            GridRow {
                Text("Service")
                    .fixedSize(horizontal: true, vertical: false)

                Text("Profil")
                    .frame(minWidth: 60, maxWidth: .infinity, alignment: .leading)

                Text("Dossier")
                    .fixedSize(horizontal: true, vertical: false)

                Text("Accès")
                    .fixedSize(horizontal: true, vertical: false)
                    .gridColumnAlignment(.center)

                Text("Connecté")
                    .fixedSize(horizontal: true, vertical: false)
                    .gridColumnAlignment(.center)

                Color.clear
                    .frame(width: 24, height: 1)
                    .fixedSize()
                    .gridColumnAlignment(.trailing)
            }
            .font(.caption.bold())
            .foregroundColor(.secondary)

            ForEach(store.profiles) { profile in
                Divider()
                    .gridCellUnsizedAxes(.horizontal)
                    .opacity(0.5)

                cloudGridRow(for: profile)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Color.primary.opacity(0.025), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(Color.primary.opacity(0.07), lineWidth: 1)
        )
    }

    private func cloudGridRow(for profile: CloudAccountProfile) -> some View {
        let isConnected = store.isConnected(profile)
        let isActive = (store.activeProfileID == profile.id && isConnected)
        let isBusyConnecting = (connectingProfileID == profile.id)

        return GridRow(alignment: .center) {
            // 1. Service (icône officielle + nom du service)
            HStack(spacing: 7) {
                CloudBrandIconView(type: profile.providerType, size: 19, isSelected: false)

                Text(profile.providerType.displayName)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
            }
            .fixedSize(horizontal: true, vertical: false)

            // 2. Profil (nom obligatoire + email discret)
            VStack(alignment: .leading, spacing: 1) {
                Text(profile.effectiveLabel)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                if isConnected, let email = profile.accountEmail, !email.isEmpty {
                    Text(email)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            .frame(minWidth: 60, maxWidth: .infinity, alignment: .leading)

            // 3. Dossier (dimensionné naturellement pour afficher le nom complet sans vide inutile)
            Button {
                folderPickerProfile = profile
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "folder.fill")
                        .font(.caption2)
                        .foregroundStyle(.blue)
                    Text(profile.folderDisplayLabel)
                        .font(.system(.caption, design: .monospaced))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(!isConnected || isBusyConnecting)
            .fixedSize(horizontal: true, vertical: false)

            // 4. Accès (icône compacte + popover natif explicatif au clic)
            Button {
                activePopoverProfileID = profile.id
            } label: {
                Image(systemName: profile.accessScope.iconName)
                    .foregroundStyle(profile.accessScope.badgeColor)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .fixedSize(horizontal: true, vertical: false)
            .popover(
                isPresented: Binding(
                    get: { activePopoverProfileID == profile.id },
                    set: { if !$0 && activePopoverProfileID == profile.id { activePopoverProfileID = nil } }
                ),
                arrowEdge: .bottom
            ) {
                accessPopoverContent(for: profile)
            }

            // 5. Connecté (interrupteur natif gris éteint / bleu allumé)
            Group {
                if isBusyConnecting {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Toggle(
                        "",
                        isOn: Binding(
                            get: { isConnected },
                            set: { wantConnect in
                                if wantConnect && !isConnected {
                                    Task { await connectProfileRow(profile, activateAfterConnect: false) }
                                } else if !wantConnect && isConnected {
                                    if isActive {
                                        pendingDisconnectProfile = profile
                                    } else {
                                        Task { await disconnectProfileRow(profile) }
                                    }
                                }
                            }
                        )
                    )
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .tint(.blue)
                    .controlSize(.small)
                }
            }
            .fixedSize(horizontal: true, vertical: false)

            // 6. Menu d'actions tout à droite (Charger / Configurer / Supprimer)
            Menu {
                if !isActive {
                    Button {
                        handleActivateButtonTap(for: profile)
                    } label: {
                        Label("Charger cet espace", systemImage: "arrow.triangle.2.circlepath")
                    }

                    Divider()
                }

                Button {
                    configSheetContext = CloudConfigSheetContext(
                        profile: profile,
                        isNewDraft: false,
                        autoActivate: false
                    )
                } label: {
                    Label("Configurer…", systemImage: "gearshape")
                }

                if !isActive {
                    Divider()

                    Button(role: .destructive) {
                        pendingDeleteProfile = profile
                    } label: {
                        Label("Supprimer", systemImage: "trash")
                    }
                }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .font(.system(size: 16))
                    .foregroundStyle(.secondary)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize(horizontal: true, vertical: false)
        }
    }

    private func accessPopoverContent(for profile: CloudAccountProfile) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: profile.accessScope.iconName)
                    .foregroundStyle(profile.accessScope.badgeColor)
                    .font(.headline)
                Text(profile.accessScope.popoverTitle(for: profile.providerType))
                    .font(.subheadline.weight(.bold))
            }

            Text(profile.accessScope.popoverDescription(for: profile.providerType))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(14)
        .frame(width: 300)
        .presentationCompactAdaptation(.popover)
    }

    // MARK: - Actions sur les lignes Cloud

    @MainActor
    private func handleActivateButtonTap(for profile: CloudAccountProfile) {
        if !store.isConfigured(profile) {
            configSheetContext = CloudConfigSheetContext(
                profile: profile,
                isNewDraft: false,
                autoActivate: true
            )
            return
        }

        if !store.isConnected(profile) {
            Task {
                await connectProfileRow(profile, activateAfterConnect: true)
            }
            return
        }

        pendingSwitchProfile = profile
    }

    @MainActor
    private func connectProfileRow(_ profile: CloudAccountProfile, activateAfterConnect: Bool) async {
        connectingProfileID = profile.id
        cloudActionError = nil
        defer { connectingProfileID = nil }

        do {
            let res = try await store.connectProfile(id: profile.id)
            if activateAfterConnect || res.shouldAutoActivate {
                await store.activateProfile(res.profile.id, using: appState, showTransitionOverlay: true)
            }
        } catch {
            if (error as? ASWebAuthenticationSessionError)?.code != .canceledLogin {
                cloudActionError = "Échec de connexion à \(profile.displayTitle) : \(error.localizedDescription)"
            }
        }
    }

    @MainActor
    private func disconnectProfileRow(_ profile: CloudAccountProfile) async {
        let wasActive = (store.activeProfileID == profile.id)
        await store.disconnectProfile(profile.id, using: appState)
        if wasActive {
            appState.lastScansCloudCheck = nil
            OfflineSyncEngine.shared.resetSyncState(storageManager: appState.storageManager)
            await appState.loadInitialData()
        }
    }

    // MARK: - 3. Carte Synchronisation & Diagnostic Local

    private var syncDiagnosticCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label(appState.t(.settingsSyncCache), systemImage: "arrow.triangle.2.circlepath")
                .font(.system(size: 15, weight: .bold))
                .foregroundColor(.primary)

            VStack(spacing: 10) {
                HStack {
                    Label("Connectivité Réseau", systemImage: appState.isOnline ? "wifi" : "bolt.slash.fill")
                        .font(.system(size: 13.5))
                    Spacer()
                    HStack(spacing: 6) {
                        Circle()
                            .fill(appState.isOnline ? Color.green : Color.orange)
                            .frame(width: 8, height: 8)
                        Text(appState.isOnline ? "Connecté au Cloud" : "Hors-ligne (Cache local)")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundColor(appState.isOnline ? .green : .orange)
                    }
                }
                Divider().opacity(0.4)

                HStack {
                    Label(appState.t(.settingsStudentsCount), systemImage: "person.2")
                        .font(.system(size: 13.5))
                    Spacer()
                    Text("\(appState.students.count)")
                        .font(.system(size: 13.5, weight: .bold))
                        .foregroundColor(.secondary)
                }
                Divider().opacity(0.4)

                HStack {
                    Label(appState.t(.settingsClassesCount), systemImage: "rectangle.3.group")
                        .font(.system(size: 13.5))
                    Spacer()
                    Text("\(appState.classes.count)")
                        .font(.system(size: 13.5, weight: .bold))
                        .foregroundColor(.secondary)
                }
                Divider().opacity(0.4)

                HStack {
                    Label("Évaluations en cours (À corriger)", systemImage: "doc.richtext")
                        .font(.system(size: 13.5))
                    Spacer()
                    Text("\(appState.availableScans.count)")
                        .font(.system(size: 13.5, weight: .bold))
                        .foregroundColor(.secondary)
                }
                Divider().opacity(0.4)

                HStack {
                    Label("Évaluations rendues (Backup)", systemImage: "archivebox")
                        .font(.system(size: 13.5))
                    Spacer()
                    if isLoadingBackupCount {
                        ProgressView()
                            .controlSize(.mini)
                    } else {
                        Text(backupEvaluationsCount.map { "\($0)" } ?? "—")
                            .font(.system(size: 13.5, weight: .bold))
                            .foregroundColor(.secondary)
                    }
                }
                Divider().opacity(0.4)

                HStack {
                    Label(appState.t(.settingsLastSync), systemImage: "clock.arrow.circlepath")
                        .font(.system(size: 13.5))
                    Spacer()
                    Text(appState.settings.studentsLastSyncedAt ?? appState.t(.settingsJustNow))
                        .font(.system(size: 13.5))
                        .foregroundColor(.secondary)
                }
            }
            .padding(14)
            .background(Color(white: 0.5, opacity: 0.05))
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .task(id: "\(store.activeProfileID?.uuidString ?? "none")::\(appState.currentRootFolderPath)::\(appState.isOnline)") {
                await loadBackupEvaluationsCount()
            }
        }
        .padding(18)
        .background(Color(white: 0.5, opacity: 0.04))
        .clipShape(RoundedRectangle(cornerRadius: 16))
        .overlay(
            RoundedRectangle(cornerRadius: 16)
                .stroke(Color.primary.opacity(0.08), lineWidth: 1)
        )
    }

    @MainActor
    private func loadBackupEvaluationsCount() async {
        guard appState.isOnline && appState.storageManager.activeProvider.isConnected else {
            backupEvaluationsCount = nil
            return
        }
        isLoadingBackupCount = true
        defer { isLoadingBackupCount = false }

        let items = (try? await appState.storageManager.activeProvider.listContents(at: "Evaluations/Backup")) ?? []
        backupEvaluationsCount = items.filter { !$0.isDirectory && $0.name.lowercased().hasSuffix(".pdf") }.count
    }

    // MARK: - 4. Carte À Propos & Confidentialité

    private var aboutPrivacyCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label(appState.t(.settingsAbout), systemImage: "info.circle")
                .font(.system(size: 15, weight: .bold))
                .foregroundColor(.primary)

            HStack(spacing: 16) {
                DroopiesMascotView(size: 48, hasShadow: true)

                VStack(alignment: .leading, spacing: 3) {
                    Text("Droopies")
                        .font(.headline.weight(.bold))
                    Text(appState.t(.navStudioTeacher))
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Text("v1.0.0 (Swift 6 Native • Universal)")
                        .font(.caption2.monospaced())
                        .foregroundColor(.secondary)
                }
            }
            .padding(.vertical, 4)

            Divider().opacity(0.4)

            VStack(alignment: .leading, spacing: 6) {
                Text(appState.t(.settingsPrivacy))
                    .font(.subheadline.bold())

                Text(appState.t(.settingsPrivacyDesc))
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .lineSpacing(2)
            }
        }
        .padding(18)
        .background(Color(white: 0.5, opacity: 0.04))
        .clipShape(RoundedRectangle(cornerRadius: 16))
        .overlay(
            RoundedRectangle(cornerRadius: 16)
                .stroke(Color.primary.opacity(0.08), lineWidth: 1)
        )
    }
}
