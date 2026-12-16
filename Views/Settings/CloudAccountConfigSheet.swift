//
//  CloudAccountConfigSheet.swift
//  Droopies
//
//  Fenêtre modale compacte et ergonomique d'ajout ou de configuration d'un compte Cloud
//  (nom de profil en 1er, connexion OAuth, choix du dossier source et options avancées).
//

import SwiftUI
import AuthenticationServices

public struct CloudAccountConfigSheet: View {
    @Environment(AppState.self) private var appState
    @Environment(\.dismiss) private var dismiss

    public let profile: CloudAccountProfile
    public let isNewDraft: Bool
    public let autoActivateAfterConnect: Bool
    public let onCompleted: ((CloudAccountProfile, Bool) -> Void)?
    public let onCancelUnconnectedDraft: (() -> Void)?

    @State private var label: String
    @State private var selectedRootFolder: String
    @State private var customKeyOverride: String
    @State private var showAdvancedOptions: Bool
    @State private var showAccessPopover: Bool = false
    @State private var showFolderPicker: Bool = false
    @State private var isConnecting: Bool = false
    @State private var isSaving: Bool = false
    @State private var errorMessage: String? = nil
    @State private var didValidateAction: Bool = false
    @State private var shouldActivateOnSave: Bool = false
    @State private var manualLoginName: String = ""
    @State private var manualAppPassword: String = ""
    @FocusState private var isLabelFocused: Bool

    private var store: CloudAccountStore { CloudAccountStore.shared }

    private var currentProfile: CloudAccountProfile {
        store.profile(withID: profile.id) ?? profile
    }

    private var isConnected: Bool {
        store.isConnected(currentProfile)
    }

    private var cleanLabel: String {
        label.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var canTriggerSave: Bool {
        guard !isConnecting, !isSaving else { return false }
        return isNewDraft ? isConnected : true
    }

    public init(
        profile: CloudAccountProfile,
        isNewDraft: Bool = false,
        autoActivateAfterConnect: Bool = false,
        onCompleted: ((CloudAccountProfile, Bool) -> Void)? = nil,
        onCancelUnconnectedDraft: (() -> Void)? = nil
    ) {
        self.profile = profile
        self.isNewDraft = isNewDraft
        self.autoActivateAfterConnect = autoActivateAfterConnect
        self.onCompleted = onCompleted
        self.onCancelUnconnectedDraft = onCancelUnconnectedDraft
        let initialLabel = isNewDraft
            ? profile.label.trimmingCharacters(in: .whitespacesAndNewlines)
            : (profile.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? profile.effectiveLabel : profile.label)
        self._label = State(initialValue: initialLabel)
        self._selectedRootFolder = State(initialValue: profile.rootFolderPath)
        let savedNextcloudServer = profile.providerType == .nextcloud
            ? (UserDefaults.standard.string(forKey: "droopies_cloud_profile_\(profile.id.uuidString)_server_url") ?? "")
            : ""
        let initialKey = profile.customKeyOverride.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? savedNextcloudServer
            : profile.customKeyOverride
        self._customKeyOverride = State(initialValue: initialKey)
        self._showAdvancedOptions = State(initialValue: profile.providerType != .nextcloud && !initialKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    public var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 14) {
                // En-tête compact sur 1 ligne (icône officielle + service + popover sécurité)
                HStack(spacing: 12) {
                    CloudBrandIconView(type: profile.providerType, size: 32, isSelected: false)

                    VStack(alignment: .leading, spacing: 1) {
                        Text(profile.providerType.displayName)
                            .font(.headline.weight(.bold))
                        Text(isNewDraft ? "Nouveau profil Cloud" : "Paramètres du profil")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    Spacer()

                    Button {
                        showAccessPopover = true
                    } label: {
                        Label(profile.accessScope.shortLabel, systemImage: profile.accessScope.iconName)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(profile.accessScope.badgeColor)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .popover(isPresented: $showAccessPopover, arrowEdge: .bottom) {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(profile.accessScope.popoverTitle(for: profile.providerType))
                                .font(.subheadline.weight(.bold))
                            Text(profile.accessScope.popoverDescription(for: profile.providerType))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(12)
                        .frame(width: 280)
                        .presentationCompactAdaptation(.popover)
                    }
                }
                .padding(.bottom, 2)

                Divider()

                // 1. Nom du profil (obligatoire, toujours en premier)
                VStack(alignment: .leading, spacing: 6) {
                    Text("Nom du profil")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)

                    TextField("Ex. : Personnel, Collège Claudel, Lycée Monnet, Bac…", text: $label)
                        .textFieldStyle(.roundedBorder)
                        .focused($isLabelFocused)
                        #if os(iOS)
                        .textInputAutocapitalization(.words)
                        #endif
                        .onChange(of: label) { _, _ in
                            if !cleanLabel.isEmpty && errorMessage != nil {
                                errorMessage = nil
                            }
                        }
                }

                // 2. Serveur Nextcloud / Nuage (si applicable) & Compte
                if profile.providerType == .nextcloud {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Serveur Nextcloud ou Nuage Éducation")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)

                        TextField("Ex. : https://nuage03.apps.education.fr", text: $customKeyOverride)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(.subheadline, design: .monospaced))
                            #if os(iOS)
                            .keyboardType(.URL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled(true)
                            #endif
                            .onChange(of: customKeyOverride) { _, _ in
                                if !customKeyOverride.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && errorMessage != nil {
                                    errorMessage = nil
                                }
                            }

                        Text("Saisissez l'adresse de votre serveur Nextcloud ou de votre instance Nuage (apps.education.fr).")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text("Compte \(profile.providerType.displayName)")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)

                    HStack(spacing: 10) {
                        if isConnected {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(.green)

                            VStack(alignment: .leading, spacing: 1) {
                                Text(currentProfile.accountDisplayName ?? "Compte connecté")
                                    .font(.subheadline.weight(.medium))
                                    .lineLimit(1)
                                if let email = currentProfile.accountEmail, !email.isEmpty {
                                    Text(email)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }
                            }

                            Spacer()

                            Button {
                                Task { await performConnect() }
                            } label: {
                                if isConnecting {
                                    ProgressView().controlSize(.small)
                                } else {
                                    Text("Changer de compte")
                                        .font(.caption.weight(.medium))
                                }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(isConnecting)
                        } else {
                            Image(systemName: "person.crop.circle.badge.exclamationmark")
                                .foregroundStyle(.orange)

                            Text("Non connecté")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)

                            Spacer()

                            Button {
                                Task { await performConnect() }
                            } label: {
                                if isConnecting {
                                    HStack(spacing: 6) {
                                        ProgressView().controlSize(.small)
                                        Text("Connexion…")
                                    }
                                } else {
                                    Label("Se connecter", systemImage: "person.badge.key.fill")
                                        .font(.caption.weight(.semibold))
                                }
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .disabled(isConnecting)
                        }
                    }
                    .padding(10)
                    .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }

                // 3. Dossier source
                VStack(alignment: .leading, spacing: 6) {
                    Text(folderSectionTitle)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)

                    HStack(spacing: 10) {
                        Image(systemName: "folder.fill")
                            .foregroundStyle(.blue)

                        let cleanFolder = selectedRootFolder.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                        Text(cleanFolder.isEmpty ? "À choisir…" : "/\(cleanFolder)")
                            .font(.system(.subheadline, design: .monospaced))
                            .foregroundStyle(cleanFolder.isEmpty ? .secondary : .primary)
                            .lineLimit(1)
                            .truncationMode(.middle)

                        Spacer()

                        Button {
                            showFolderPicker = true
                        } label: {
                            Label("Choisir…", systemImage: "folder.badge.gearshape")
                                .font(.caption.weight(.medium))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(!isConnected || isConnecting)
                    }
                    .padding(10)
                    .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }

                // 4. Options avancées (repliées par défaut)
                DisclosureGroup(
                    profile.providerType == .nextcloud
                        ? "Connexion manuelle (Mot de passe d'application)"
                        : "Options avancées (clé développeur personnalisée)",
                    isExpanded: $showAdvancedOptions
                ) {
                    VStack(alignment: .leading, spacing: 8) {
                        if profile.providerType == .dropbox {
                            TextField("App Key Dropbox (laisser vide par défaut)", text: $customKeyOverride)
                                .textFieldStyle(.roundedBorder)
                                .font(.system(.caption, design: .monospaced))
                                #if os(iOS)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled(true)
                                #endif
                            Text("Laissez vide pour utiliser la clé intégrée par défaut.")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        } else if profile.providerType == .googleDrive {
                            TextField("Client ID OAuth iOS Google (laisser vide par défaut)", text: $customKeyOverride)
                                .textFieldStyle(.roundedBorder)
                                .font(.system(.caption, design: .monospaced))
                                #if os(iOS)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled(true)
                                #endif
                            Text("Laissez vide pour utiliser la clé intégrée par défaut.")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        } else if profile.providerType == .nextcloud {
                            TextField("Identifiant Nextcloud", text: $manualLoginName)
                                .textFieldStyle(.roundedBorder)
                                .font(.system(.caption, design: .monospaced))
                                #if os(iOS)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled(true)
                                #endif

                            SecureField("Mot de passe d'application", text: $manualAppPassword)
                                .textFieldStyle(.roundedBorder)
                                .font(.system(.caption, design: .monospaced))

                            HStack {
                                Text("Générable dans Nuage › Paramètres › Sécurité.")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Button {
                                    Task { await performManualNextcloudConnect() }
                                } label: {
                                    Text("Connecter")
                                        .font(.caption.weight(.semibold))
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .disabled(isConnecting || manualLoginName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || manualAppPassword.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                            }
                        }
                    }
                    .padding(.top, 6)
                }
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)

                if let errorMessage {
                    Label {
                        Text(errorMessage)
                            .font(.caption)
                            .foregroundStyle(.red)
                    } icon: {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                    }
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.red.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
                }

                Spacer(minLength: 0)
            }
            .padding(20)
            .navigationTitle(isNewDraft ? "Ajouter \(profile.providerType.displayName)" : "Configurer \(currentProfile.effectiveLabel)")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Annuler") {
                        cancelAndDismiss()
                    }
                    .disabled(isConnecting || isSaving)
                }

                ToolbarItem(placement: .confirmationAction) {
                    Button(isNewDraft ? "Terminer" : "Enregistrer") {
                        Task { await saveAndDismiss() }
                    }
                    .disabled(!canTriggerSave)
                }
            }
        }
        #if os(macOS)
        .frame(
            minWidth: 480,
            idealWidth: 520,
            minHeight: profile.providerType == .nextcloud ? 450 : 400,
            idealHeight: profile.providerType == .nextcloud ? 490 : 430
        )
        #endif
        .onAppear {
            if isNewDraft && cleanLabel.isEmpty {
                isLabelFocused = true
            }
        }
        .sheet(isPresented: $showFolderPicker) {
            CloudFolderPickerSheet(
                provider: store.makeProvider(for: currentProfile),
                initialPath: selectedRootFolder
            ) { chosenPath in
                self.selectedRootFolder = chosenPath
            }
        }
        .onDisappear {
            if isNewDraft && !didValidateAction && !store.isConnected(currentProfile) {
                onCancelUnconnectedDraft?()
            }
        }
    }

    // MARK: - Actions

    @MainActor
    private func cancelAndDismiss() {
        if isNewDraft && !didValidateAction && !store.isConnected(currentProfile) {
            onCancelUnconnectedDraft?()
            didValidateAction = true
        }
        dismiss()
    }

    private var folderSectionTitle: String {
        switch profile.providerType {
        case .googleDrive:
            return "Dossier source (Mon Drive › Droopies)"
        case .nextcloud:
            return "Dossier source (Nextcloud › Droopies)"
        default:
            return "Dossier source (Applications › Droopies)"
        }
    }

    @MainActor
    private func performConnect() async {
        guard !cleanLabel.isEmpty else {
            errorMessage = "Veuillez d'abord renseigner un nom de profil (ex. Personnel, Lycée Monnet…)."
            isLabelFocused = true
            return
        }
        if profile.providerType == .nextcloud,
           NextcloudAuthManager.normalizeServerURL(customKeyOverride) == nil {
            errorMessage = "Veuillez d'abord renseigner l'URL de votre serveur Nextcloud ou Nuage (ex. https://nuage03.apps.education.fr)."
            return
        }
        isConnecting = true
        errorMessage = nil
        defer { isConnecting = false }

        do {
            let result = try await store.connectProfile(
                id: profile.id,
                label: cleanLabel,
                customKeyOverride: customKeyOverride
            )
            if !result.profile.customKeyOverride.isEmpty {
                customKeyOverride = result.profile.customKeyOverride
            }
            if selectedRootFolder.isEmpty && !result.profile.rootFolderPath.isEmpty {
                selectedRootFolder = result.profile.rootFolderPath
            }
            if result.shouldAutoActivate || autoActivateAfterConnect {
                shouldActivateOnSave = true
            }
        } catch {
            if (error as? ASWebAuthenticationSessionError)?.code != .canceledLogin {
                errorMessage = "Échec de connexion : \(error.localizedDescription)"
            }
        }
    }

    @MainActor
    private func performManualNextcloudConnect() async {
        guard !cleanLabel.isEmpty else {
            errorMessage = "Veuillez d'abord renseigner un nom de profil (ex. Personnel, Lycée Monnet…)."
            isLabelFocused = true
            return
        }
        guard NextcloudAuthManager.normalizeServerURL(customKeyOverride) != nil else {
            errorMessage = "Veuillez renseigner l'URL de votre serveur Nextcloud ou Nuage."
            return
        }
        isConnecting = true
        errorMessage = nil
        defer { isConnecting = false }

        do {
            let result = try await store.connectNextcloudManually(
                id: profile.id,
                label: cleanLabel,
                serverURL: customKeyOverride,
                loginName: manualLoginName,
                appPassword: manualAppPassword
            )
            customKeyOverride = result.profile.customKeyOverride
            if selectedRootFolder.isEmpty && !result.profile.rootFolderPath.isEmpty {
                selectedRootFolder = result.profile.rootFolderPath
            }
            if result.shouldAutoActivate || autoActivateAfterConnect {
                shouldActivateOnSave = true
            }
        } catch {
            errorMessage = "Échec de connexion manuelle : \(error.localizedDescription)"
        }
    }

    @MainActor
    private func saveAndDismiss() async {
        guard !cleanLabel.isEmpty else {
            errorMessage = "Veuillez renseigner un nom de profil avant de valider."
            isLabelFocused = true
            return
        }
        isSaving = true
        defer { isSaving = false }

        store.updateConfiguration(
            id: profile.id,
            label: cleanLabel,
            customKeyOverride: customKeyOverride
        )

        let cleanFolder = selectedRootFolder.trimmingCharacters(in: .whitespacesAndNewlines)
        if shouldActivateOnSave {
            await store.activateProfile(
                profile.id,
                using: appState,
                rootFolderPathOverride: cleanFolder.isEmpty ? nil : cleanFolder,
                showTransitionOverlay: true
            )
        } else if cleanFolder != currentProfile.rootFolderPath {
            await store.updateRootFolderPath(cleanFolder, for: profile.id, using: appState)
        }

        didValidateAction = true
        if let updated = store.profile(withID: profile.id) {
            onCompleted?(updated, store.activeProfileID == updated.id)
        }
        dismiss()
    }
}
