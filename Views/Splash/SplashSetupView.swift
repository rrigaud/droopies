//
//  SplashSetupView.swift
//  Droopies
//
//  Écran de démarrage et assistant de vérification Cloud (Splash & Cloud Stepper).
//  Fonctionne 100 % en Cloud (Dropbox, Nextcloud, OneDrive, Google Drive).
//  - Au quotidien : splashscreen épuré plein écran (Logo + Titre + Progression 1-2s).
//  - Hors-ligne sans compte : écran informatif clair expliquant le besoin d'Internet.
//  - Premier démarrage en ligne : Assistant Stepper 3 étapes séquentiel fluide.
//

import SwiftUI
import AuthenticationServices

public struct SplashSetupView: View {
    @Environment(\.dismiss) private var dismiss
    @Bindable public var appState: AppState
    public var isSwitcherMode: Bool
    public var onFinish: () -> Void

    // MARK: - Étape active du Stepper (1: Service, 2: Connexion, 3: Dossier)
    @State private var currentStep: Int = 1

    @State private var selectedProviderType: AppSettings.StorageProviderType? = nil
    @State private var rootFolder: String = ""

    private var effectiveProviderType: AppSettings.StorageProviderType {
        selectedProviderType ?? .dropbox
    }

    // Boîte de dialogue de sélection du dossier dans le Cloud
    @State private var showFolderPicker: Bool = false

    // États de connexion Cloud
    @State private var isConnectingCloud: Bool = false
    @State private var isCheckingCloud: Bool = false
    @State private var isLaunchingDemo: Bool = false
    @State private var cloudStatusMessage: String? = nil
    @State private var isCloudConnected: Bool = false
    @State private var connectedUserDisplayName: String? = nil
    @State private var connectedUserEmail: String? = nil

    // Réglages avancés (App Key Dropbox / Client ID Google / Serveur Nextcloud)
    @State private var showAdvancedAppKey: Bool = false
    @State private var customAppKey: String = ""
    @State private var customGoogleClientID: String = UserDefaults.standard.string(forKey: "droopies_gdrive_client_id") ?? ""
    @State private var nextcloudServerURL: String = UserDefaults.standard.string(forKey: "droopies_nextcloud_server_url") ?? ""
    @State private var nextcloudManualLogin: String = ""
    @State private var nextcloudManualPassword: String = ""

    @State private var isCheckingFolder: Bool = false
    @State private var folderStatusMessage: String? = nil
    @State private var isFolderValidated: Bool = false

    /// Indique si l'appareil est au premier démarrage SANS Internet et SANS cache local
    @State private var isFirstLaunchOfflineBlocked: Bool = false

    /// Indique si l'écran d'assistant de configuration manuel (Mode Stepper) est affiché
    @State private var isShowingManualSetup: Bool = false

    @State private var isLoadingData: Bool = false
    @State private var isDataLoaded: Bool = false
    @State private var errorMessage: String? = nil

    // Progression fluide et dynamique échelonnée étape par étape (0.05 -> 1.0)
    @State private var progressValue: Double = 0.05
    @State private var progressLabel: String = "Connexion sécurisée à votre compte Cloud..."
    @State private var showContinueLocalFallback: Bool = false
    @State private var didContinueInBackground: Bool = false

    public init(appState: AppState, isSwitcherMode: Bool = false, onFinish: @escaping () -> Void) {
        self.appState = appState
        self.isSwitcherMode = isSwitcherMode
        self.onFinish = onFinish
        self._isCheckingCloud = State(initialValue: false)
        self._isShowingManualSetup = State(initialValue: isSwitcherMode)
        self._selectedProviderType = State(initialValue: isSwitcherMode ? appState.storageManager.activeProvider.providerType : nil)
    }

    @MainActor
    private func updateProgress(value: Double, label: String) {
        withAnimation(.easeOut(duration: 0.25)) {
            self.progressValue = max(self.progressValue, min(1.0, value))
            self.progressLabel = label
        }
    }

    // MARK: - Vue Principale

    public var body: some View {
        ZStack {
            LiquidGlassBackground()

            if isFirstLaunchOfflineBlocked {
                // MARK: - CAS A2 : Premier Lancement Hors-Ligne (Informatif & Épuré)
                firstLaunchOfflineBlockedView
                    .transition(.opacity)
            } else if !isShowingManualSetup {
                // MARK: - CAS B1 & A1 : Splashscreen Épuré Plein Écran (Lancement Quotidien)
                splashMinimalView
                    .transition(.opacity)
            } else {
                // MARK: - CAS B2 : Assistant Stepper Séquentiel (3 étapes)
                stepperContainerView
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .sheet(isPresented: $showFolderPicker) {
            let providerToUse: StorageProvider = {
                if let current = appState.storageManager.activeProvider as? any CloudAccountConfigurableProvider,
                   current.providerType == effectiveProviderType {
                    return current
                }
                switch effectiveProviderType {
                case .googleDrive:
                    return GoogleDriveStorageProvider()
                case .nextcloud:
                    return NextcloudStorageProvider()
                default:
                    return DropboxStorageProvider()
                }
            }()
            CloudFolderPickerSheet(
                provider: providerToUse,
                initialPath: rootFolder
            ) { chosenPath in
                self.rootFolder = chosenPath
                self.isFolderValidated = true
                UserDefaults.standard.set(chosenPath, forKey: "droopies_selected_folder")
                if let configurable = providerToUse as? any CloudAccountConfigurableProvider {
                    configurable.setRootFolderPath(chosenPath)
                    self.appState.storageManager.setProvider(configurable)
                }

                // Dès que le dossier est choisi : on masque le bloc de paramétrage
                // et on revient au splashscreen en mode "tout est prêt, on charge !"
                withAnimation(.spring(response: 0.4, dampingFraction: 0.8)) {
                    self.isShowingManualSetup = false
                }
                Task {
                    await applyAndValidateSourceFolder(chosenPath)
                }
            }
        }
        .task {
            await autoDetectExistingConnection()
        }
        .onChange(of: NetworkMonitor.shared.isOnline) { _, isOnline in
            if isOnline && isFirstLaunchOfflineBlocked {
                print("[SplashSetupView] 🟢 Connexion Internet rétablie : tentative d'initialisation automatique.")
                withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                    isFirstLaunchOfflineBlocked = false
                    isCheckingCloud = true
                }
                Task {
                    await autoDetectExistingConnection()
                }
            }
        }
        .toolbar {
            if isSwitcherMode {
                ToolbarItem(placement: .cancellationAction) {
                    Button(appState.t(.actionClose)) {
                        dismiss()
                    }
                }
            }
        }
    }

    // MARK: - 1. Splashscreen Épuré Plein Écran (Normal)

    private var splashMinimalView: some View {
        VStack(spacing: 24) {
            Spacer()

            // Mascotte Droopies géante (Taille 160, flottante et respirante)
            DroopiesMascotView(size: 160, hasShadow: true, isAnimated: true)

            // Titre et sous-titre
            VStack(spacing: 6) {
                Text("Droopies")
                    .font(.system(size: 36, weight: .bold, design: .rounded))

                Text(appState.t(.splashSubtitle))
                    .font(.system(size: 14, weight: .medium))
                    .foregroundColor(.secondary)
            }

            // Barre de progression sous l'icône
            splashProgressBar
                .padding(.top, 8)

            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.horizontal, 24)
    }

    // MARK: - 2. Premier Lancement Hors-Ligne (Informatif, sans formulaire)

    private var firstLaunchOfflineBlockedView: some View {
        VStack(spacing: 24) {
            Spacer()

            DroopiesMascotView(size: 150, hasShadow: true, isAnimated: true)

            VStack(spacing: 6) {
                Text("Droopies")
                    .font(.system(size: 34, weight: .bold, design: .rounded))

                Text(appState.t(.splashSubtitle))
                    .font(.system(size: 14, weight: .medium))
                    .foregroundColor(.secondary)
            }

            VStack(spacing: 16) {
                ZStack {
                    Circle()
                        .fill(Color.orange.opacity(0.15))
                        .frame(width: 60, height: 60)

                    Image(systemName: "wifi.slash")
                        .font(.system(size: 26, weight: .semibold))
                        .foregroundColor(.orange)
                }

                VStack(spacing: 8) {
                    Text(appState.t(.internetRequiredTitle))
                        .font(.system(size: 17, weight: .bold, design: .rounded))
                        .foregroundColor(.primary)

                    Text(appState.t(.internetRequiredBody))
                        .font(.system(size: 13))
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                        .lineSpacing(3)
                }

                Divider()

                HStack(spacing: 8) {
                    ProgressView().scaleEffect(0.8)
                    Text(appState.t(.autoDetectConnection))
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                .padding(.top, 2)

                Divider()

                demoEntryButton
            }
            .padding(24)
            .glassCard(cornerRadius: 20, strokeOpacity: 0.35)
            .frame(maxWidth: 460)

            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.horizontal, 24)
    }

    // MARK: - 3. Assistant Stepper 3 Étapes

    private var stepperContainerView: some View {
        ScrollView {
            VStack(spacing: 20) {
                // En-tête : Mascotte Droopies + Titre
                if !isSwitcherMode {
                    VStack(spacing: 12) {
                        DroopiesMascotView(size: 110, hasShadow: true, isAnimated: true)
                            .padding(.top, 16)

                        VStack(spacing: 4) {
                            Text(appState.t(.welcomeTitle))
                                .font(.system(size: 26, weight: .bold, design: .rounded))

                            Text(appState.t(.initialSetupSubtitle))
                                .font(.subheadline)
                                .foregroundColor(.secondary)
                        }
                    }
                } else {
                    HStack(spacing: 14) {
                        DroopiesMascotView(size: 44, hasShadow: true)

                        VStack(alignment: .leading, spacing: 2) {
                            Text(appState.t(.changeCloudServiceTitle))
                                .font(.system(size: 20, weight: .bold, design: .rounded))

                            Text(appState.t(.associateNewStorage))
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }

                        Spacer()
                    }
                    .frame(maxWidth: 580)
                    .padding(.top, 16)
                    .padding(.horizontal, 6)
                }

                // Carte Principale du Stepper
                VStack(alignment: .leading, spacing: 18) {
                    // Indicateur des 3 étapes (Breadcrumb)
                    stepperBreadcrumb

                    Divider()

                    // Contenu de l'étape active
                    Group {
                        switch currentStep {
                        case 1:
                            step1ProviderSection
                        case 2:
                            step2ConnectionSection
                        case 3:
                            step3FolderSection
                        default:
                            step1ProviderSection
                        }
                    }

                    if let error = errorMessage {
                        HStack(spacing: 8) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundColor(.red)
                            Text(error)
                                .font(.caption)
                                .foregroundColor(.red)
                        }
                        .padding(10)
                        .background(Color.red.opacity(0.1))
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                    }

                    Divider()

                    // Barre de navigation (Précédent / Suivant)
                    stepperNavigationBar
                }
                .padding(22)
                .glassCard(cornerRadius: 22, strokeOpacity: 0.45)
                .frame(maxWidth: 580)

                if !isSwitcherMode {
                    demoEntryCard
                        .frame(maxWidth: 580)
                }

                Spacer(minLength: 24)
            }
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 20)
        }
    }

    // MARK: - Fil d'Ariane des 3 Étapes

    private var stepperBreadcrumb: some View {
        HStack(spacing: 8) {
            stepIndicatorItem(
                step: 1,
                title: "1. Service Cloud",
                isCompleted: currentStep > 1,
                isActive: currentStep == 1
            )

            stepSeparator(isCompleted: currentStep > 1)

            stepIndicatorItem(
                step: 2,
                title: "2. Compte",
                isCompleted: currentStep > 2 || (currentStep == 1 && isCloudConnected),
                isActive: currentStep == 2
            )

            stepSeparator(isCompleted: currentStep > 2)

            stepIndicatorItem(
                step: 3,
                title: "3. Dossier Source",
                isCompleted: isFolderValidated && !rootFolder.isEmpty,
                isActive: currentStep == 3
            )
        }
        .padding(.horizontal, 4)
        .padding(.bottom, 4)
    }

    @ViewBuilder
    private func stepIndicatorItem(step: Int, title: String, isCompleted: Bool, isActive: Bool) -> some View {
        Button {
            // Permettre la navigation directe vers les étapes franchies
            if step < currentStep || (step == 2 && isCloudConnected) || (step == 3 && isCloudConnected) {
                withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                    currentStep = step
                }
            }
        } label: {
            HStack(spacing: 6) {
                ZStack {
                    Circle()
                        .fill(
                            isActive
                                ? Color(hex: "0284C7")
                                : (isCompleted ? Color.green : Color.primary.opacity(0.08))
                        )
                        .frame(width: 22, height: 22)

                    if isCompleted && !isActive {
                        Image(systemName: "checkmark")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundColor(.white)
                    } else {
                        Text("\(step)")
                            .font(.system(size: 11, weight: .bold, design: .rounded))
                            .foregroundColor(isActive ? .white : (isCompleted ? .white : .secondary))
                    }
                }

                Text(title)
                    .font(.system(size: 12, weight: isActive ? .bold : .medium, design: .rounded))
                    .foregroundColor(isActive ? .primary : (isCompleted ? .primary : .secondary.opacity(0.8)))
            }
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func stepSeparator(isCompleted: Bool) -> some View {
        Rectangle()
            .fill(isCompleted ? Color.green.opacity(0.5) : Color.primary.opacity(0.12))
            .frame(height: 2)
            .frame(maxWidth: .infinity)
    }

    // MARK: - Étape 1 : Choix du Service Cloud

    private var step1ProviderSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text(appState.t(.chooseCloudService))
                    .font(.headline.bold())
                    .foregroundColor(.primary)

                Text(appState.t(.chooseCloudPlatformSubtitle))
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            HStack(spacing: 10) {
                cloudOptionChip(type: .dropbox, label: "Dropbox", color: Color(red: 0.0, green: 0.38, blue: 1.0))
                cloudOptionChip(type: .nextcloud, label: "Nextcloud", color: Color(red: 0.0, green: 0.51, blue: 0.79))
                cloudOptionChip(type: .googleDrive, label: "Google Drive", color: Color(red: 0.0, green: 0.67, blue: 0.28))
            }
            .padding(.top, 4)

            HStack(spacing: 6) {
                Image(systemName: "checkmark.shield.fill")
                    .foregroundColor(.green)
                    .font(.caption)
                Text(appState.t(.gdprDirectStorageNote))
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }
            .padding(.top, 2)
        }
    }

    @ViewBuilder
    private func cloudOptionChip(type: AppSettings.StorageProviderType, label: String, color: Color) -> some View {
        let isSelected = selectedProviderType == type
        Button {
            withAnimation(.spring(response: 0.3, dampingFraction: 0.7)) {
                selectedProviderType = type
                errorMessage = nil
                UserDefaults.standard.set(type.rawValue, forKey: "droopies_selected_provider")
                switch type {
                case .dropbox:
                    let db = DropboxStorageProvider()
                    isCloudConnected = db.isConnected
                    connectedUserDisplayName = db.accountDisplayName
                    connectedUserEmail = db.accountEmail
                    cloudStatusMessage = nil
                    rootFolder = db.rootFolderPath
                    isFolderValidated = !db.rootFolderPath.isEmpty
                case .googleDrive:
                    let gd = GoogleDriveStorageProvider()
                    isCloudConnected = gd.isConnected
                    connectedUserDisplayName = gd.accountDisplayName
                    connectedUserEmail = gd.accountEmail
                    cloudStatusMessage = nil
                    rootFolder = gd.rootFolderPath
                    isFolderValidated = !gd.rootFolderPath.isEmpty
                case .nextcloud:
                    let nc = NextcloudStorageProvider()
                    isCloudConnected = nc.isConnected
                    connectedUserDisplayName = nc.accountDisplayName
                    connectedUserEmail = nc.accountEmail
                    if !nc.serverURL.isEmpty {
                        nextcloudServerURL = nc.serverURL
                    }
                    cloudStatusMessage = nil
                    rootFolder = nc.rootFolderPath
                    isFolderValidated = !nc.rootFolderPath.isEmpty
                case .oneDrive, .local:
                    isCloudConnected = false
                    cloudStatusMessage = String(format: appState.t(.splashComingSoonFmt), label)
                }
            }
        } label: {
            VStack(spacing: 8) {
                CloudBrandIconView(type: type, size: 28, isSelected: isSelected)
                    .frame(height: 28)

                Text(label)
                    .font(.system(size: 11, weight: isSelected ? .bold : .medium))
                    .foregroundColor(isSelected ? .white : .primary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 14)
            .background(
                Group {
                    if isSelected {
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .fill(LinearGradient(colors: [color, color.opacity(0.85)], startPoint: .topLeading, endPoint: .bottomTrailing))
                            .shadow(color: color.opacity(0.35), radius: 8, y: 3)
                    } else {
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .fill(Color.primary.opacity(0.04))
                    }
                }
            )
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .stroke(isSelected ? Color.white.opacity(0.4) : Color.primary.opacity(0.08), lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
    }

    // MARK: - Étape 2 : Connexion au Compte

    private var step2ConnectionSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text(String(format: appState.t(.connectToAccountFmt), effectiveProviderType.displayName))
                    .font(.headline.bold())
                    .foregroundColor(.primary)

                Text(appState.t(.authorizeDroopiesAccess))
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            if effectiveProviderType == .oneDrive {
                VStack(alignment: .leading, spacing: 10) {
                    Text(appState.t(.connectMicrosoftEdu))
                        .font(.caption.bold())
                        .foregroundColor(.primary)

                    Button {} label: {
                        HStack(spacing: 8) {
                            Image(systemName: "server.rack")
                            Text(appState.t(.signInWithMicrosoft))
                                .font(.subheadline.bold())
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(VibrantGradientButtonStyle(gradient: .electricBlue, isCompact: true))
                    .disabled(true)
                    .opacity(0.6)

                    Text(appState.t(.oneDriveComingSoon))
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
                .padding(14)
                .background(Color.blue.opacity(0.06))
                .clipShape(RoundedRectangle(cornerRadius: 12))
            } else if isCloudConnected {
                // Compte connecté avec succès
                HStack(spacing: 12) {
                    Image(systemName: "person.crop.circle.badge.checkmark")
                        .font(.title2)
                        .foregroundColor(.green)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(connectedUserDisplayName ?? "Enseignant \(effectiveProviderType.displayName)")
                            .font(.subheadline.bold())
                            .foregroundColor(.primary)

                        Text(connectedUserEmail ?? appState.t(.splashAccountActiveSynced))
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }

                    Spacer()

                    Button(appState.t(.actionDisconnect)) {
                        disconnectCloud()
                    }
                    .font(.caption.bold())
                    .foregroundColor(.red)
                    .buttonStyle(.plain)
                }
                .padding(14)
                .background(Color.green.opacity(0.08))
                .clipShape(RoundedRectangle(cornerRadius: 14))
                .overlay(
                    RoundedRectangle(cornerRadius: 14)
                        .stroke(Color.green.opacity(0.25), lineWidth: 1)
                )
            } else if effectiveProviderType == .nextcloud {
                // Non connecté Nextcloud / Nuage : URL serveur + Login Flow v2 + option manuelle
                VStack(alignment: .leading, spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(appState.t(.nextcloudAddressTitle))
                            .font(.caption2.bold())
                            .foregroundColor(.secondary)

                        TextField(appState.t(.nextcloudServerExample), text: $nextcloudServerURL)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(.caption, design: .monospaced))
                            #if os(iOS)
                            .keyboardType(.URL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled(true)
                            #endif
                    }

                    Button {
                        connectWithNextcloud1Click()
                    } label: {
                        HStack(spacing: 8) {
                            if isConnectingCloud {
                                ProgressView()
                                    .controlSize(.small)
                                    .tint(.white)
                                Text(appState.t(.connectingDots))
                                    .font(.headline.bold())
                            } else {
                                CloudBrandIconView(type: .nextcloud, size: 16, isSelected: true)
                                Text(appState.t(.signInWithNextcloud))
                                    .font(.headline.bold())
                            }
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(VibrantGradientButtonStyle(gradient: .electricBlue))
                    .disabled(isConnectingCloud || isCheckingCloud || NextcloudAuthManager.normalizeServerURL(nextcloudServerURL) == nil)

                    HStack(spacing: 6) {
                        Image(systemName: "lock.shield.fill")
                            .foregroundColor(.blue)
                            .font(.caption)
                        Text(appState.t(.nextcloudSsoCompatible))
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }

                    DisclosureGroup(isExpanded: $showAdvancedAppKey) {
                        VStack(alignment: .leading, spacing: 8) {
                            TextField(appState.t(.nextcloudLoginLabel), text: $nextcloudManualLogin)
                                .textFieldStyle(.roundedBorder)
                                .font(.system(.caption, design: .monospaced))
                                #if os(iOS)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled(true)
                                #endif

                            SecureField(appState.t(.appPasswordLabel), text: $nextcloudManualPassword)
                                .textFieldStyle(.roundedBorder)
                                .font(.system(.caption, design: .monospaced))

                            HStack {
                                Text(appState.t(.appPasswordHint))
                                    .font(.caption2)
                                    .foregroundColor(.secondary)
                                Spacer()
                                Button(appState.t(.connectManually)) {
                                    connectWithNextcloudManual()
                                }
                                .font(.caption2.bold())
                                .disabled(
                                    isConnectingCloud
                                    || NextcloudAuthManager.normalizeServerURL(nextcloudServerURL) == nil
                                    || nextcloudManualLogin.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                    || nextcloudManualPassword.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                )
                            }
                        }
                        .padding(.top, 4)
                    } label: {
                        Text(appState.t(.manualConnectionTitle))
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
                }
            } else if effectiveProviderType == .googleDrive {
                // Non connecté Google Drive : Bouton 1-clic + Scope drive.file
                VStack(alignment: .leading, spacing: 12) {
                    Button {
                        connectWithGoogleDrive1Click()
                    } label: {
                        HStack(spacing: 8) {
                            if isConnectingCloud {
                                ProgressView()
                                    .controlSize(.small)
                                    .tint(.white)
                                Text(appState.t(.connectingDots))
                                    .font(.headline.bold())
                            } else {
                                CloudBrandIconView(type: .googleDrive, size: 16, isSelected: true)
                                Text(appState.t(.signInWithGoogle))
                                    .font(.headline.bold())
                            }
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(VibrantGradientButtonStyle(gradient: .emeraldGreen))
                    .disabled(isConnectingCloud || isCheckingCloud)

                    HStack(spacing: 6) {
                        Image(systemName: "lock.shield.fill")
                            .foregroundColor(.green)
                            .font(.caption)
                        Text(appState.t(.googleDriveFileAccess))
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }

                    DisclosureGroup(isExpanded: $showAdvancedAppKey) {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(appState.t(.googleClientIdPrompt))
                                .font(.caption2)
                                .foregroundColor(.secondary)

                            HStack {
                                TextField(appState.t(.googleClientIdExample), text: $customGoogleClientID)
                                    .textFieldStyle(.roundedBorder)
                                    .font(.system(.caption, design: .monospaced))

                                if !customGoogleClientID.isEmpty {
                                    Button(appState.t(.actionClear)) {
                                        customGoogleClientID = ""
                                        GoogleDriveOAuthManager.shared.effectiveClientID = ""
                                    }
                                    .font(.caption2)
                                }
                            }
                        }
                        .padding(.top, 4)
                    } label: {
                        Text(appState.t(.advancedOptionsGoogle))
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
                }
            } else {
                // Non connecté Dropbox : Bouton 1-clic de connexion
                VStack(alignment: .leading, spacing: 12) {
                    Button {
                        connectWithDropbox1Click()
                    } label: {
                        HStack(spacing: 8) {
                            if isConnectingCloud {
                                ProgressView()
                                    .controlSize(.small)
                                    .tint(.white)
                                Text(appState.t(.connectingDots))
                                    .font(.headline.bold())
                            } else {
                                Image(systemName: "link")
                                    .font(.system(size: 15, weight: .bold))
                                Text(appState.t(.signInWithDropbox))
                                    .font(.headline.bold())
                            }
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(VibrantGradientButtonStyle(gradient: .electricBlue))
                    .disabled(isConnectingCloud || isCheckingCloud)

                    // Option avancée dépliable : App Key personnalisée si souhaité
                    DisclosureGroup(isExpanded: $showAdvancedAppKey) {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(appState.t(.dropboxAppKeyDesc))
                                .font(.caption2)
                                .foregroundColor(.secondary)

                            HStack {
                                TextField(appState.t(.dropboxAppKeyExample), text: $customAppKey)
                                    .textFieldStyle(.roundedBorder)
                                    .font(.system(.caption, design: .monospaced))

                                if !customAppKey.isEmpty {
                                    Button(appState.t(.actionClear)) {
                                        customAppKey = ""
                                        DropboxOAuthManager.shared.effectiveAppKey = ""
                                    }
                                    .font(.caption2)
                                }
                            }
                        }
                        .padding(.top, 4)
                    } label: {
                        Text(appState.t(.advancedOptionsAppKey))
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
                }
            }
        }
    }

    // MARK: - Étape 3 : Choix du Dossier Source

    private var step3FolderSection: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text(String(format: appState.t(.sourceFolderInFmt), effectiveProviderType.displayName))
                    .font(.headline.bold())
                    .foregroundColor(.primary)

                Text((effectiveProviderType == .googleDrive || effectiveProviderType == .nextcloud)
                     ? "Droopies range automatiquement vos dossiers dans un dossier « Droopies » sur votre \(effectiveProviderType.displayName) pour garder votre espace organisé."
                     : "Droopies a besoin d'un dossier dans votre espace pour y ranger vos devoirs scannés, annotations et corrections.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            if rootFolder.isEmpty {
                VStack(spacing: 12) {
                    // Action 1 : Année scolaire courante (1-clic direct)
                    Button {
                        let targetYear = "/\(AppSettings.currentSchoolYear)"
                        self.rootFolder = targetYear
                        self.isFolderValidated = true

                        // Dès le dossier choisi : masquer le stepper et basculer sur le splashscreen épuré
                        withAnimation(.spring(response: 0.4, dampingFraction: 0.8)) {
                            self.isShowingManualSetup = false
                        }
                        Task {
                            await applyAndValidateSourceFolder(targetYear)
                        }
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "sparkles")
                                .font(.system(size: 16, weight: .bold))
                            VStack(alignment: .leading, spacing: 2) {
                                Text(String(format: appState.t(.createSchoolYearFolderFmt), AppSettings.currentSchoolYear))
                                    .font(.subheadline.bold())
                                Text(appState.t(.recommendedAutoInit))
                                    .font(.caption2)
                                    .opacity(0.85)
                            }
                            Spacer()
                            Image(systemName: "arrow.right")
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 12)
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(VibrantGradientButtonStyle(gradient: .electricBlue))

                    // Action 2 : Parcourir l'arborescence Cloud
                    Button {
                        showFolderPicker = true
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "folder.badge.gearshape")
                                .font(.system(size: 15))
                            Text(appState.t(.browseSelectOtherFolder))
                                .font(.subheadline.weight(.medium))
                        }
                        .foregroundColor(.primary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                        .background(Color.primary.opacity(0.05))
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .stroke(Color.primary.opacity(0.1), lineWidth: 1)
                        )
                    }
                    .buttonStyle(.plain)
                }
            } else {
                // Dossier déjà sélectionné
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 12) {
                        ZStack {
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(Color.blue.opacity(0.12))
                                .frame(width: 44, height: 44)
                            Image(systemName: "folder.fill")
                                .font(.title3)
                                .foregroundColor(.blue)
                        }

                        VStack(alignment: .leading, spacing: 2) {
                            Text(URL(fileURLWithPath: rootFolder).lastPathComponent.isEmpty ? "Racine \(effectiveProviderType.displayName)" : URL(fileURLWithPath: rootFolder).lastPathComponent)
                                .font(.system(.subheadline, design: .rounded, weight: .bold))

                            Text(String(format: appState.t(.cloudPathFmt), rootFolder))
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundColor(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }

                        Spacer()

                        Button {
                            showFolderPicker = true
                        } label: {
                            Text(appState.t(.actionEditDots))
                                .font(.caption.bold())
                        }
                        .buttonStyle(.bordered)
                    }
                    .padding(14)
                    .background(Color.blue.opacity(0.06))
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .stroke(Color.blue.opacity(0.2), lineWidth: 1)
                    )

                    if let msg = folderStatusMessage {
                        Text(msg)
                            .font(.caption)
                            .foregroundColor(isFolderValidated ? .green : .secondary)
                    }
                }
            }
        }
    }

    // MARK: - Barre de Navigation du Stepper (Précédent / Suivant / Terminer)

    private var stepperNavigationBar: some View {
        HStack {
            if currentStep > 1 {
                Button {
                    withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                        currentStep -= 1
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "chevron.left")
                        Text(appState.t(.actionBack))
                    }
                    .font(.subheadline.bold())
                    .foregroundColor(.secondary)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(Color.primary.opacity(0.06))
                    .clipShape(Capsule())
                }
                .buttonStyle(.plain)
            } else if isSwitcherMode {
                Button(appState.t(.actionClose)) {
                    dismiss()
                }
                .font(.subheadline)
                .foregroundColor(.secondary)
            }

            Spacer()

            if currentStep == 1 {
                if selectedProviderType != nil {
                    Button {
                        withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                            currentStep = 2
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Text(appState.t(.actionNext))
                            Image(systemName: "chevron.right")
                        }
                    }
                    .buttonStyle(VibrantGradientButtonStyle(gradient: .electricBlue, isCompact: true))
                    .transition(.scale.combined(with: .opacity))
                }
            } else if currentStep == 2 {
                if isCloudConnected {
                    Button {
                        withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                            currentStep = 3
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Text(appState.t(.actionNext))
                            Image(systemName: "chevron.right")
                        }
                    }
                    .buttonStyle(VibrantGradientButtonStyle(gradient: .electricBlue, isCompact: true))
                    .transition(.scale.combined(with: .opacity))
                }
            } else if currentStep == 3 {
                if !rootFolder.isEmpty && isFolderValidated {
                    Button {
                        withAnimation(.spring(response: 0.4, dampingFraction: 0.8)) {
                            isShowingManualSetup = false
                        }
                        Task {
                            await applyAndValidateSourceFolder(rootFolder)
                        }
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "checkmark.circle.fill")
                            Text(isSwitcherMode ? "Valider le nouveau Cloud" : "Terminer & Ouvrir Droopies")
                        }
                    }
                    .buttonStyle(VibrantGradientButtonStyle(gradient: .emeraldGreen, isCompact: true))
                    .transition(.scale.combined(with: .opacity))
                }
            }
        }
        .padding(.top, 4)
    }

    // MARK: - Barre de Progression Native

    private var splashProgressBar: some View {
        VStack(spacing: 10) {
            GeometryReader { pGeo in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.primary.opacity(0.08))

                    Capsule()
                        .fill(
                            LinearGradient(
                                colors: [Color(hex: "0284C7"), Color(hex: "38BDF8")],
                                startPoint: .leading,
                                endPoint: .trailing
                            )
                        )
                        .frame(width: max(0, pGeo.size.width * CGFloat(progressValue)))
                        .animation(.spring(response: 0.5, dampingFraction: 0.8), value: progressValue)
                }
            }
            .frame(maxWidth: 380)
            .frame(height: 8)

            HStack {
                Text(progressLabel)
                    .font(.system(size: 12, weight: .medium, design: .rounded))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)

                Spacer()

                Text("\(Int(progressValue * 100)) %")
                    .font(.system(size: 12, weight: .bold, design: .monospaced))
                    .foregroundColor(Color(hex: "0284C7"))
            }
            .frame(maxWidth: 380)
            .frame(height: 18)

            if showContinueLocalFallback {
                Button {
                    didContinueInBackground = true
                    self.onFinish()
                } label: {
                    Label(appState.t(.openWithLocalDataBg), systemImage: "bolt.horizontal.circle")
                        .font(.caption.weight(.medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .tint(.secondary)
                .padding(.top, 4)
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
    }

    // MARK: - Mode Démo Local (Sans Compte Cloud)

    private var demoEntryCard: some View {
        VStack(spacing: 10) {
            demoEntryButton
            Text(appState.t(.tryDemoSubtitle))
                .font(.caption)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
        .frame(maxWidth: .infinity)
        .glassCard(cornerRadius: 16, strokeOpacity: 0.28)
    }

    private var demoEntryButton: some View {
        Button {
            startDemoMode()
        } label: {
            HStack(spacing: 8) {
                if isLaunchingDemo {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Image(systemName: "play.circle.fill")
                        .font(.system(size: 16, weight: .semibold))
                }
                Text(appState.t(.tryDemoButton))
                    .font(.system(size: 14, weight: .semibold, design: .rounded))
            }
            .foregroundColor(.orange)
            .padding(.horizontal, 16)
            .padding(.vertical, 9)
            .background(Color.orange.opacity(0.12), in: Capsule())
            .overlay(Capsule().stroke(Color.orange.opacity(0.32), lineWidth: 1))
        }
        .buttonStyle(.plain)
        .disabled(isLaunchingDemo || isConnectingCloud)
    }

    private func startDemoMode() {
        guard !isLaunchingDemo else { return }
        isLaunchingDemo = true
        isShowingManualSetup = false
        isFirstLaunchOfflineBlocked = false
        errorMessage = nil
        updateProgress(value: 0.08, label: appState.t(.demoLoadingTitle))

        Task {
            do {
                try await appState.enterDemoMode(reset: !DemoDataGenerator.hasDemoData) { fraction, label in
                    Task { @MainActor in
                        self.updateProgress(value: max(0.08, fraction), label: label)
                    }
                }
                await MainActor.run {
                    self.isLaunchingDemo = false
                    self.onFinish()
                }
            } catch {
                await MainActor.run {
                    self.isLaunchingDemo = false
                    self.errorMessage = error.localizedDescription
                    self.isShowingManualSetup = true
                }
            }
        }
    }

    // MARK: - Logique d'initialisation & actions

    @MainActor
    private func autoDetectExistingConnection() async {
        isCheckingCloud = true
        defer { isCheckingCloud = false }

        let isOnline = NetworkMonitor.shared.isOnline

        // MARK: - Mode Démo Local persistant (rouvre directement la démo sans demander de Cloud)
        if !isSwitcherMode, DemoDataGenerator.isDemoModeSaved, DemoDataGenerator.hasDemoData {
            appState.isDemoMode = true
            isShowingManualSetup = false
            updateProgress(value: 0.25, label: appState.t(.demoLoadingTitle))
            do {
                try await appState.enterDemoMode(reset: false) { fraction, label in
                    Task { @MainActor in
                        self.updateProgress(value: 0.25 + (fraction * 0.72), label: label)
                    }
                }
                updateProgress(value: 1.0, label: appState.t(.splashEnvReady))
                try? await Task.sleep(nanoseconds: 150_000_000)
                self.onFinish()
                return
            } catch {
                DemoDataGenerator.isDemoModeSaved = false
                appState.isDemoMode = false
            }
        }

        let provider: any CloudAccountConfigurableProvider
        let targetProviderType: AppSettings.StorageProviderType
        if !isSwitcherMode,
           let activeProfile = CloudAccountStore.shared.activeProfile {
            provider = CloudAccountStore.shared.makeProvider(for: activeProfile)
            targetProviderType = activeProfile.providerType
        } else {
            let savedProviderRaw = UserDefaults.standard.string(forKey: "droopies_selected_provider")
            targetProviderType = isSwitcherMode
                ? effectiveProviderType
                : (AppSettings.StorageProviderType(rawValue: savedProviderRaw ?? "") ?? .dropbox)
            switch targetProviderType {
            case .googleDrive:
                provider = GoogleDriveStorageProvider()
            case .nextcloud:
                provider = NextcloudStorageProvider()
            default:
                provider = DropboxStorageProvider()
            }
        }

        let hasCache = appState.hasUsableLocalCache
        let hasSession = provider.isConnected

        // Résolution immédiate du dossier source mémorisé
        var savedFolder = provider.rootFolderPath
        if savedFolder.isEmpty && targetProviderType == .dropbox {
            savedFolder = UserDefaults.standard.string(forKey: "droopies_selected_folder") ?? ""
        }
        let cleanSaved = savedFolder.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if targetProviderType == .dropbox && (cleanSaved.isEmpty || savedFolder == "/Droopies" || savedFolder == "Droopies" || savedFolder == "/Droopy" || savedFolder == "Droopy") {
            savedFolder = ""
            provider.setRootFolderPath("")
            UserDefaults.standard.removeObject(forKey: "droopies_dropbox_root_path")
            UserDefaults.standard.removeObject(forKey: "droopies_selected_folder")
        }

        // MARK: - CAS 0 : Ouverture Rapide & Complète (Lancement Quotidien)
        // Pré-charge le cache local puis exécute la synchronisation complète (nouveaux PDF + miniatures)
        // directement dans le SplashScreen afin d'ouvrir une interface toujours à jour sans clignotement.
        if !isSwitcherMode, hasSession, !savedFolder.isEmpty, hasCache {
            let launchStart = Date()

            appState.storageManager.setProvider(provider)
            appState.currentRootFolderPath = savedFolder
            self.rootFolder = savedFolder
            self.isCloudConnected = true
            self.isFolderValidated = true
            self.showContinueLocalFallback = false
            self.didContinueInBackground = false

            updateProgress(value: 0.14, label: "Chargement de votre espace...")
            appState.loadLocalCacheSnapshot()

            if isOnline {
                updateProgress(value: 0.25, label: "Vérification des nouveautés Cloud...")

                let fallbackTimer = Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 6_000_000_000)
                    guard !Task.isCancelled, !didContinueInBackground else { return }
                    withAnimation(.easeInOut(duration: 0.3)) {
                        self.showContinueLocalFallback = true
                    }
                }

                await appState.performLaunchSplashSync { fraction, label in
                    Task { @MainActor in
                        guard !self.didContinueInBackground else { return }
                        self.updateProgress(value: 0.25 + (fraction * 0.72), label: label)
                    }
                }

                fallbackTimer.cancel()

                if didContinueInBackground {
                    return
                }
            } else {
                updateProgress(value: 0.90, label: "Mode Hors-Ligne • Cache local prêt")
            }

            withAnimation(.easeOut(duration: 0.2)) {
                self.showContinueLocalFallback = false
            }

            // Plancher minimal doux (~0,85 s) pour éviter un flash brutal et laisser la barre monter proprement à 100 %
            let elapsed = Date().timeIntervalSince(launchStart)
            if elapsed < 0.85 {
                try? await Task.sleep(nanoseconds: UInt64((0.85 - elapsed) * 1_000_000_000))
            }
            updateProgress(value: 1.0, label: isOnline ? appState.t(.splashEnvReady) : appState.t(.splashOfflineReadyShort))
            try? await Task.sleep(nanoseconds: 180_000_000)
            self.onFinish()
            return
        }

        // MARK: - CAS 1 : Hors-Ligne sans Cache-First prêt
        if !isOnline {
            print("[SplashSetupView] Démarrage hors-ligne détecté.")
            if hasCache || hasSession {
                updateProgress(value: 0.40, label: "Mode Hors-Ligne • Lecture du cache local...")
                appState.loadLocalCacheSnapshot()
                try? await Task.sleep(nanoseconds: 550_000_000)
                updateProgress(value: 1.0, label: appState.t(.splashOfflineReadyLong))
                try? await Task.sleep(nanoseconds: 180_000_000)
                self.onFinish()
                return
            } else {
                print("[SplashSetupView] Premier lancement hors-ligne sans données : attente de connexion Internet.")
                self.isFirstLaunchOfflineBlocked = true
                self.isCheckingCloud = false
                return
            }
        }

        // MARK: - CAS 2 : En Ligne (Premier démarrage, compte non lié ou cache inexistant)
        self.isFirstLaunchOfflineBlocked = false

        if !provider.isConnected {
            print("[SplashSetupView] Premier lancement en ligne : aucun compte Cloud lié, affichage du Stepper.")
            self.isCloudConnected = false
            self.isCheckingCloud = false
            self.currentStep = 1
            withAnimation(.spring(response: 0.4, dampingFraction: 0.8)) {
                self.isShowingManualSetup = true
            }
            return
        }

        if !isShowingManualSetup {
            updateProgress(value: 0.10, label: appState.t(.splashConnectingCloud))
        }

        do {
            let info = try await provider.testConnection()
            if !isShowingManualSetup {
                updateProgress(value: 0.20, label: String(format: appState.t(.splashCloudVerifiedFmt), info.name))
            }

            var folderExists = false
            if !savedFolder.isEmpty {
                if !isShowingManualSetup {
                    updateProgress(value: 0.30, label: String(format: appState.t(.splashAccessFolderFmt), cleanSaved))
                }
                folderExists = (try? await provider.folderExists(at: savedFolder)) ?? false
            }

            self.appState.storageManager.setProvider(provider)
            self.isCloudConnected = true
            self.connectedUserDisplayName = info.name
            self.connectedUserEmail = info.email
            self.cloudStatusMessage = "\(info.name) (\(info.email))"
            self.rootFolder = savedFolder
            self.isFolderValidated = folderExists

            if !folderExists {
                self.isDataLoaded = false
                self.currentStep = 3
                withAnimation(.spring(response: 0.4, dampingFraction: 0.8)) {
                    self.isShowingManualSetup = true
                }
            }

            if !isShowingManualSetup && !isSwitcherMode && folderExists && !savedFolder.isEmpty {
                await applyAndValidateSourceFolder(savedFolder)
            }
        } catch {
            print("[SplashSetupView] Test Cloud échoué (\(error.localizedDescription)). Vérification cache local...")
            if hasCache {
                appState.loadLocalCacheSnapshot()
                self.onFinish()
                return
            }

            self.isCloudConnected = false
            self.currentStep = 1
            withAnimation(.spring(response: 0.4, dampingFraction: 0.8)) {
                self.isShowingManualSetup = true
            }
        }
    }

    private func connectWithDropbox1Click() {
        isConnectingCloud = true
        errorMessage = nil

        Task {
            do {
                let keyToUse = customAppKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : customAppKey
                let session = try await DropboxOAuthManager.shared.signInWithDropbox(customAppKey: keyToUse)

                let provider = DropboxStorageProvider()
                provider.configure(session: session, rootFolderPath: rootFolder)

                await MainActor.run {
                    self.appState.storageManager.setProvider(provider)
                    self.isCloudConnected = true
                    self.connectedUserDisplayName = session.displayName
                    self.connectedUserEmail = session.email
                    self.cloudStatusMessage = "\(session.displayName) (\(session.email))"
                    self.isConnectingCloud = false
                }

                if !rootFolder.isEmpty {
                    await applyAndValidateSourceFolder(rootFolder)
                }
            } catch {
                await MainActor.run {
                    self.isConnectingCloud = false
                    if (error as? ASWebAuthenticationSessionError)?.code != .canceledLogin {
                        self.errorMessage = String(format: appState.t(.splashDropboxFailedFmt), error.localizedDescription)
                    }
                }
            }
        }
    }

    private func connectWithGoogleDrive1Click() {
        isConnectingCloud = true
        errorMessage = nil

        Task {
            do {
                let idToUse = customGoogleClientID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : customGoogleClientID
                let session = try await GoogleDriveOAuthManager.shared.signInWithGoogle(customClientID: idToUse)

                let provider = GoogleDriveStorageProvider()
                provider.configure(session: session, rootFolderPath: rootFolder)

                await MainActor.run {
                    UserDefaults.standard.set(AppSettings.StorageProviderType.googleDrive.rawValue, forKey: "droopies_selected_provider")
                    self.appState.storageManager.setProvider(provider)
                    self.isCloudConnected = true
                    self.connectedUserDisplayName = session.displayName
                    self.connectedUserEmail = session.email
                    self.cloudStatusMessage = "\(session.displayName) (\(session.email))"
                    self.isConnectingCloud = false
                }

                if !rootFolder.isEmpty {
                    await applyAndValidateSourceFolder(rootFolder)
                }
            } catch {
                await MainActor.run {
                    self.isConnectingCloud = false
                    if (error as? ASWebAuthenticationSessionError)?.code != .canceledLogin {
                        self.errorMessage = String(format: appState.t(.splashGdriveFailedFmt), error.localizedDescription)
                    }
                }
            }
        }
    }

    private func connectWithNextcloud1Click() {
        guard NextcloudAuthManager.normalizeServerURL(nextcloudServerURL) != nil else {
            errorMessage = "Veuillez renseigner une adresse de serveur Nextcloud valide."
            return
        }
        isConnectingCloud = true
        errorMessage = nil

        Task {
            do {
                let session = try await NextcloudAuthManager.shared.signInWithNextcloud(serverURL: nextcloudServerURL)
                let provider = NextcloudStorageProvider()
                provider.configure(session: session, rootFolderPath: rootFolder)

                await MainActor.run {
                    self.nextcloudServerURL = session.serverURL
                    UserDefaults.standard.set(AppSettings.StorageProviderType.nextcloud.rawValue, forKey: "droopies_selected_provider")
                    self.appState.storageManager.setProvider(provider)
                    self.isCloudConnected = true
                    self.connectedUserDisplayName = session.displayName
                    self.connectedUserEmail = session.email
                    self.cloudStatusMessage = "\(session.displayName) (\(session.email))"
                    self.isConnectingCloud = false
                }

                if !rootFolder.isEmpty {
                    await applyAndValidateSourceFolder(rootFolder)
                }
            } catch {
                await MainActor.run {
                    self.isConnectingCloud = false
                    if (error as? ASWebAuthenticationSessionError)?.code != .canceledLogin {
                        self.errorMessage = String(format: appState.t(.splashNextcloudFailedFmt), error.localizedDescription)
                    }
                }
            }
        }
    }

    private func connectWithNextcloudManual() {
        isConnectingCloud = true
        errorMessage = nil

        Task {
            do {
                let session = try await NextcloudAuthManager.shared.verifyManualCredentials(
                    serverURL: nextcloudServerURL,
                    loginName: nextcloudManualLogin,
                    appPassword: nextcloudManualPassword
                )
                let provider = NextcloudStorageProvider()
                provider.configure(session: session, rootFolderPath: rootFolder)

                await MainActor.run {
                    self.nextcloudServerURL = session.serverURL
                    UserDefaults.standard.set(AppSettings.StorageProviderType.nextcloud.rawValue, forKey: "droopies_selected_provider")
                    self.appState.storageManager.setProvider(provider)
                    self.isCloudConnected = true
                    self.connectedUserDisplayName = session.displayName
                    self.connectedUserEmail = session.email
                    self.cloudStatusMessage = "\(session.displayName) (\(session.email))"
                    self.isConnectingCloud = false
                }

                if !rootFolder.isEmpty {
                    await applyAndValidateSourceFolder(rootFolder)
                }
            } catch {
                await MainActor.run {
                    self.isConnectingCloud = false
                    self.errorMessage = String(format: appState.t(.splashNextcloudFailedFmt), error.localizedDescription)
                }
            }
        }
    }

    private func disconnectCloud() {
        Task {
            switch effectiveProviderType {
            case .googleDrive:
                let provider = GoogleDriveStorageProvider()
                try? await provider.disconnect()
            case .nextcloud:
                let provider = NextcloudStorageProvider()
                try? await provider.disconnect()
            default:
                let provider = DropboxStorageProvider()
                try? await provider.disconnect()
                UserDefaults.standard.removeObject(forKey: "droopies_dropbox_token_expires_at")
            }

            await MainActor.run {
                self.isCloudConnected = false
                self.connectedUserDisplayName = nil
                self.connectedUserEmail = nil
                self.cloudStatusMessage = nil
                self.isFolderValidated = false
                self.isDataLoaded = false
                self.rootFolder = ""
                UserDefaults.standard.removeObject(forKey: "droopies_selected_folder")
                OfflineSyncEngine.shared.resetSyncState(storageManager: appState.storageManager)
                withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                    self.currentStep = 2
                }
            }
        }
    }

    @MainActor
    private func applyAndValidateSourceFolder(_ folderPath: String) async {
        isCheckingFolder = true
        defer { isCheckingFolder = false }

        let cleanPath = folderPath.trimmingCharacters(in: .whitespacesAndNewlines)
        UserDefaults.standard.set(effectiveProviderType.rawValue, forKey: "droopies_selected_provider")
        UserDefaults.standard.set(cleanPath, forKey: "droopies_selected_folder")

        if effectiveProviderType == .dropbox {
            UserDefaults.standard.set(cleanPath, forKey: "droopies_dropbox_root_path")
        }

        let syncedProfile = CloudAccountStore.shared.syncProfileFromSplashLogin(
            providerType: effectiveProviderType,
            rootFolderPath: cleanPath
        )
        let syncedProvider = CloudAccountStore.shared.makeProvider(for: syncedProfile)
        syncedProvider.setRootFolderPath(cleanPath)
        if let currentConfigurable = appState.storageManager.activeProvider as? any CloudAccountConfigurableProvider,
           currentConfigurable.accountScopeIdentifier != syncedProvider.accountScopeIdentifier {
            OfflineSyncEngine.shared.resetSyncState(storageManager: appState.storageManager)
        }
        appState.isDemoMode = false
        DemoDataGenerator.isDemoModeSaved = false
        appState.storageManager.setProvider(syncedProvider)

        do {
            updateProgress(value: 0.40, label: appState.t(.splashCheckingTree))

            try await appState.storageManager.ensureSourceFolderStructure { subProgress, stepText in
                Task { @MainActor in
                    let mapped = 0.40 + (subProgress * 0.15) // 40% -> 55%
                    self.updateProgress(value: mapped, label: stepText)
                }
            }

            self.rootFolder = cleanPath
            self.isFolderValidated = true
            self.appState.currentRootFolderPath = cleanPath
            let displayName = URL(fileURLWithPath: cleanPath).lastPathComponent.isEmpty ? "Racine" : URL(fileURLWithPath: cleanPath).lastPathComponent
            self.folderStatusMessage = String(format: appState.t(.splashFolderInitializedFmt), displayName)

            // Chargement et vérification élève par élève
            await loadEnvironmentData()

            updateProgress(value: 1.0, label: appState.t(.splashEnvReady))

            // Transition immédiate en mode Splashscreen initial, ou fermeture de la modale en mode switcher
            if !isSwitcherMode {
                self.onFinish()
            } else {
                self.onFinish()
                self.dismiss()
            }
        } catch {
            self.errorMessage = "Erreur configuration dossier Cloud : \(error.localizedDescription)"
            withAnimation(.spring(response: 0.4, dampingFraction: 0.8)) {
                self.isShowingManualSetup = true
                self.currentStep = 3
            }
        }
    }

    @MainActor
    private func loadEnvironmentData() async {
        isLoadingData = true
        defer { isLoadingData = false }

        await appState.loadInitialData { progress, label in
            Task { @MainActor in
                let mapped = 0.55 + (progress * 0.35) // 55% -> 90%
                self.updateProgress(value: mapped, label: label)
            }
        }

        await appState.prewarmScanThumbnails { progress, label in
            Task { @MainActor in
                let mapped = 0.90 + (progress * 0.09) // 90% -> 99%
                self.updateProgress(value: mapped, label: label)
            }
        }

        self.isDataLoaded = true
    }
}
