//
//  StudentEditSheet.swift
//  Droopies
//
//  Feuille modale d'ajout ou d'édition d'un élève.
//  - Classe en premier, puis Nom & Prénom
//  - Désactivation de l'autocapitalisation et de l'autocorrection sur identifiant et mot de passe
//  - Génération de mot de passe à la volée
//

import SwiftUI

public struct StudentEditSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Bindable public var appState: AppState

    public var studentToEdit: Student? = nil

    @State private var classe: String = ""
    @State private var name: String = ""
    @State private var gender: Student.Gender = .male
    @State private var login: String = ""
    @State private var password: String = ""
    @State private var urlDropbox: String = ""
    @State private var isSubmitting: Bool = false

    // Gestion du sélecteur dynamique de classes
    @State private var customClasses: [String] = []
    @State private var showNewClassPopover: Bool = false
    @State private var newClassName: String = ""

    public init(appState: AppState, studentToEdit: Student? = nil) {
        self.appState = appState
        self.studentToEdit = studentToEdit
    }

    private var isNewStudent: Bool {
        studentToEdit == nil
    }

    /// Liste de toutes les classes disponibles (issues de la BDD élèves, des groupes et des ajouts à la volée)
    private var availableClasses: [String] {
        var set = Set<String>()
        for c in appState.classes {
            let t = c.name.trimmingCharacters(in: .whitespacesAndNewlines)
            if !t.isEmpty { set.insert(t) }
        }
        for s in appState.students {
            let t = s.classe.trimmingCharacters(in: .whitespacesAndNewlines)
            if !t.isEmpty { set.insert(t) }
        }
        for c in customClasses {
            let t = c.trimmingCharacters(in: .whitespacesAndNewlines)
            if !t.isEmpty { set.insert(t) }
        }
        let cur = classe.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cur.isEmpty { set.insert(cur) }

        return Array(set).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    private var cloudName: String {
        appState.storageManager.activeProvider.providerType.displayName
    }

    public var body: some View {
        NavigationStack {
            Form {
                // Section 1 : Identité scolaire (Formulaire groupé uniforme Mac + iPad)
                Section(appState.t(.studentIdentitySection)) {
                    LabeledContent("Classe") {
                        classSelectorRow
                    }

                    LabeledContent(appState.t(.colFullName)) {
                        TextField(appState.t(.colFullName), text: $name, prompt: Text(appState.t(.studentNameExample)))
                            .labelsHidden()
                            .multilineTextAlignment(.trailing)
                            .font(.body)
                    }

                    LabeledContent(appState.t(.colGender)) {
                        Picker(appState.t(.colGender), selection: $gender) {
                            Text(appState.t(.genderBoy)).tag(Student.Gender.male)
                            Text(appState.t(.genderGirl)).tag(Student.Gender.female)
                        }
                        .labelsHidden()
                        .pickerStyle(.segmented)
                        .fixedSize()
                    }
                }

                // Section 2 : Accès Portail Élèves
                Section {
                    LabeledContent(appState.t(.colLogin)) {
                        TextField(appState.t(.colLogin), text: $login, prompt: Text(appState.t(.loginExample)))
                            .labelsHidden()
                            .multilineTextAlignment(.trailing)
                            .font(.system(.body, design: .monospaced))
                            .disableAutocapitalization()
                            .autocorrectionDisabled(true)
                    }

                    LabeledContent(appState.t(.colPassword)) {
                        HStack(spacing: 10) {
                            TextField(appState.t(.colPassword), text: $password, prompt: Text(appState.t(.passwordExample)))
                                .labelsHidden()
                                .multilineTextAlignment(.trailing)
                                .font(.system(.body, design: .monospaced))
                                .disableAutocapitalization()
                                .autocorrectionDisabled(true)

                            Button {
                                password = PasswordGenerator.generatePassphrase(wordCount: 2, language: appState.settings.language)
                            } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: "sparkles")
                                    Text(appState.t(.actionGenerate))
                                }
                                .font(.caption.weight(.semibold))
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(Color.blue.opacity(0.12))
                                .foregroundStyle(.blue)
                                .clipShape(Capsule())
                            }
                            .buttonStyle(.borderless)
                            .fixedSize()
                            .layoutPriority(1)
                            .help(appState.t(.generatePassphraseHelp))
                        }
                    }
                } header: {
                    Text(appState.t(.studentPortalAccessSection))
                } footer: {
                    Text(appState.t(.studentPortalAccessFooter))
                }

                // Section 3 : Lien de partage Cloud
                Section(appState.t(.sharedCloudFolderSection)) {
                    LabeledContent("Lien \(cloudName)") {
                        TextField(appState.t(.cloudLinkLabel), text: $urlDropbox, prompt: Text(appState.t(.autoGeneratedLinkPlaceholder)))
                            .labelsHidden()
                            .multilineTextAlignment(.trailing)
                            .font(.system(.callout, design: .monospaced))
                            .disableAutocapitalization()
                            .autocorrectionDisabled(true)
                            #if os(iOS)
                            .keyboardType(.URL)
                            .textContentType(.URL)
                            #endif
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle(isNewStudent ? appState.t(.studentNewTitle) : appState.t(.studentEditTitle))
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(appState.t(.actionCancel)) {
                        dismiss()
                    }
                }

                ToolbarItem(placement: .confirmationAction) {
                    Button(appState.t(.actionSave)) {
                        saveStudent()
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(Color(hex: "10B981"))
                    .disabled(isSubmitting || name.trimmingCharacters(in: .whitespaces).isEmpty || classe.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            .onAppear {
                if let student = studentToEdit {
                    classe = student.classe
                    name = student.name
                    gender = student.gender
                    login = student.login
                    password = student.password
                    urlDropbox = student.urlDropbox
                } else {
                    // Pour un nouvel élève : ne pas forcer de classe par défaut, l'utilisateur sélectionne librement
                    classe = ""
                    password = PasswordGenerator.generatePassphrase(wordCount: 2, language: appState.settings.language)
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 500, idealWidth: 540, minHeight: 460, idealHeight: 500)
        #endif
    }

    private var classSelectorRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(availableClasses, id: \.self) { cl in
                    let isSelected = (cl == classe)
                    Button {
                        withAnimation(.spring(response: 0.28, dampingFraction: 0.75)) {
                            classe = isSelected ? "" : cl
                        }
                    } label: {
                        HStack(spacing: 4) {
                            if isSelected {
                                Image(systemName: "checkmark")
                                    .font(.system(size: 10, weight: .bold))
                            }
                            Text(cl)
                                .font(.system(size: 12.5, weight: isSelected ? .bold : .medium))
                        }
                        .padding(.horizontal, 11)
                        .padding(.vertical, 5)
                        .background(isSelected ? Color.blue : Color.primary.opacity(0.06))
                        .foregroundStyle(isSelected ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
                        .clipShape(Capsule())
                    }
                    .buttonStyle(.borderless)
                    .fixedSize()
                }

                // Bouton "+" pour créer et ajouter une nouvelle classe
                Button {
                    newClassName = ""
                    showNewClassPopover = true
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "plus")
                            .font(.system(size: 11, weight: .bold))
                        Text(appState.t(.newClassShort))
                            .font(.system(size: 12.5, weight: .semibold))
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Color.blue.opacity(0.12))
                    .foregroundStyle(.blue)
                    .clipShape(Capsule())
                }
                .buttonStyle(.borderless)
                .fixedSize()
                .popover(isPresented: $showNewClassPopover, arrowEdge: .top) {
                    newClassPopoverContent
                }
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
            .padding(.vertical, 2)
        }
    }

    // MARK: - Popover d'Ajout Rapide de Classe

    private var newClassPopoverContent: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Image(systemName: "folder.badge.plus")
                    .foregroundColor(.blue)
                    .font(.subheadline)
                Text(appState.t(.addClassTitle))
                    .font(.subheadline.bold())
                Spacer()
                Button {
                    showNewClassPopover = false
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundColor(.secondary.opacity(0.7))
                }
                .buttonStyle(.plain)
            }

            Text(appState.t(.enterNewClassName))
                .font(.caption)
                .foregroundColor(.secondary)

            HStack(spacing: 8) {
                TextField(appState.t(.classExample), text: $newClassName)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.body, design: .rounded, weight: .semibold))
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    #endif
                    .autocorrectionDisabled(true)
                    .onSubmit {
                        confirmAddNewClass()
                    }

                Button(appState.t(.actionAdd)) {
                    confirmAddNewClass()
                }
                .buttonStyle(.borderedProminent)
                .tint(.blue)
                .disabled(newClassName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(16)
        .frame(width: 290)
        .presentationCompactAdaptation(.popover)
    }

    private func confirmAddNewClass() {
        let clean = newClassName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        if !customClasses.contains(clean) {
            customClasses.append(clean)
        }
        withAnimation(.spring(response: 0.3, dampingFraction: 0.7)) {
            classe = clean
        }
        newClassName = ""
        showNewClassPopover = false
    }

    private func saveStudent() {
        guard !isSubmitting else { return }
        isSubmitting = true

        let cleanName = Student.sanitizeName(name)
        let cleanClasse = classe.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanLogin = login.isEmpty ? Student.generateLogin(from: cleanName) : login.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let cleanPassword = password.isEmpty ? PasswordGenerator.generatePassphrase(wordCount: 2, language: appState.settings.language) : password.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanUrl = urlDropbox.trimmingCharacters(in: .whitespacesAndNewlines)

        // Fermeture immédiate de la feuille modale pour une UX fluide et sans blocage
        dismiss()

        Task {
            if let existing = studentToEdit {
                let updated = Student(
                    id: existing.id,
                    name: cleanName,
                    classe: cleanClasse,
                    gender: gender,
                    login: cleanLogin,
                    password: cleanPassword,
                    urlDropbox: cleanUrl
                )
                try? await appState.updateStudent(updated, oldStudent: existing)
            } else {
                let nextId = (appState.students.map { $0.id }.max() ?? 0) + 1
                let newStudent = Student(
                    id: nextId,
                    name: cleanName,
                    classe: cleanClasse,
                    gender: gender,
                    login: cleanLogin,
                    password: cleanPassword,
                    urlDropbox: cleanUrl
                )
                try? await appState.addStudent(newStudent)
            }
        }
    }
}
