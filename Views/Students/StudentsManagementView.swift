//
//  StudentsManagementView.swift
//  Droopies
//
//  Section Administrative : Gestion complète des élèves et des classes.
//  - Tableau unifié adaptatif : Classe, Nom & Prénom, Sexe (masqué si fenêtre étroite), Identifiant, Mot de passe, Cloud, Actions (•••)
//  - Mode sélection multiple native avec Barre d'actions groupées (Batch Actions) flottante
//  - Synchronisation continue avec le Cloud et génération instantanée des mots de passe.
//

import SwiftUI
import UniformTypeIdentifiers

#if canImport(AppKit)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

public struct StudentsManagementView: View {
    @Bindable public var appState: AppState

    public enum ActiveSheet: Identifiable {
        case editStudent(Student)
        case passwordGen(Set<Int>)
        case teacherMemo(Set<Int>)
        case labels(Set<Int>)
        case shareFile(URL)

        public var id: String {
            switch self {
            case .editStudent(let s): return "edit-\(s.id)"
            case .passwordGen(let ids): return "pwd-\(ids.count)"
            case .teacherMemo(let ids): return "memo-\(ids.count)"
            case .labels(let ids): return "labels-\(ids.count)"
            case .shareFile(let url): return "share-\(url.lastPathComponent)"
            }
        }
    }

    // Filtres et recherche
    @State private var selectedClassFilter: String = "Toutes"
    @State private var searchQuery: String = ""

    // Sélection multiple
    @State private var isSelectionMode: Bool = false
    @State private var selectedStudentIds: Set<Int> = []

    // Modales & Confirmations
    @State private var activeSheet: ActiveSheet? = nil
    @State private var showDeleteConfirmation: Bool = false
    @State private var studentToDelete: Student? = nil
    @State private var showBatchDeleteConfirmation: Bool = false
    @State private var toastMessage: String? = nil
    @State private var isExportingCSV: Bool = false

    // État réel de l'existence des dossiers Cloud et du nombre de copies
    public enum StudentFolderStatus: Equatable {
        case checking
        case exists(copies: Int)
        case missing
    }
    @State private var folderStatuses: [Int: StudentFolderStatus] = [:]

    public init(appState: AppState) {
        self.appState = appState
    }

    private var filteredStudents: [Student] {
        var list = appState.students
        if selectedClassFilter != "Toutes" {
            list = list.filter { $0.classe == selectedClassFilter }
        }
        if !searchQuery.trimmingCharacters(in: .whitespaces).isEmpty {
            let q = searchQuery.lowercased()
            list = list.filter {
                $0.name.lowercased().contains(q) ||
                $0.login.lowercased().contains(q) ||
                $0.classe.lowercased().contains(q)
            }
        }
        return list.sorted {
            if $0.classe == $1.classe {
                return $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
            }
            return $0.classe < $1.classe
        }
    }

    private var allFilteredAreSelected: Bool {
        let ids = Set(filteredStudents.map { $0.id })
        return !ids.isEmpty && ids.isSubset(of: selectedStudentIds)
    }

    public var body: some View {
        GeometryReader { geometry in
            let isCompact = geometry.size.width < 960
            let showGenderColumn = geometry.size.width >= 660
            let isTightWidth = geometry.size.width < 760

            ZStack(alignment: .bottom) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        // MARK: - Barre de Filtre par Classe, Recherche & Sélection
                        classesFilterBar(isCompact: isCompact)

                        // MARK: - Tableau unifié des élèves (iPad Portrait/Paysage & macOS)
                        studentsTableView(showGender: showGenderColumn, isTightWidth: isTightWidth)
                    }
                    .padding(.horizontal, isTightWidth ? 16 : 24)
                    #if os(iOS)
                    .padding(.top, 8)
                    #else
                    .padding(.top, 12)
                    #endif
                    .padding(.bottom, 80)
                }
                .background(Color.clear)

                // MARK: - Barre d'Actions Groupées Flottante (Liquid Glass Batch Bar)
                if isSelectionMode && !selectedStudentIds.isEmpty && appState.isOnline {
                    floatingBatchActionBar(isCompact: isCompact)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                        .padding(.bottom, 20)
                }

                // MARK: - Toast de Confirmation Flottant
                if let toast = toastMessage {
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
                    .shadow(color: .black.opacity(0.15), radius: 10, y: 5)
                    .padding(.bottom, (isSelectionMode && !selectedStudentIds.isEmpty) ? 80 : 24)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                    .zIndex(50)
                }
            }
        }
        .sheet(item: $activeSheet) { sheet in
            switch sheet {
            case .editStudent(let student):
                StudentEditSheet(appState: appState, studentToEdit: student)
            case .passwordGen(let ids):
                PasswordGenerationSheet(appState: appState, targetStudentIds: ids)
            case .teacherMemo(let ids):
                TeacherMemoSheet(appState: appState, targetStudentIds: ids) { url in
                    handleGeneratedPDF(url: url, title: appState.t(.memoShortTitle))
                }
            case .labels(let ids):
                StudentLabelsView(appState: appState, targetStudentIds: ids) { url in
                    handleGeneratedPDF(url: url, title: appState.t(.labelsShortTitle))
                }
            case .shareFile(let url):
                #if os(iOS)
                ActivityView(activityItems: [url])
                #else
                EmptyView()
                #endif
            }
        }
        .confirmationDialog(
            appState.t(.deleteStudentTitle),
            isPresented: $showDeleteConfirmation,
            titleVisibility: .visible
        ) {
            Button(appState.t(.actionDelete), role: .destructive) {
                if let s = studentToDelete {
                    Task { try? await appState.deleteStudent(s) }
                }
            }
            Button(appState.t(.actionCancel), role: .cancel) {}
        } message: {
            if let s = studentToDelete {
                Text(String(format: appState.t(.studentDeleteSingleConfirmFmt), s.name))
            }
        }
        .confirmationDialog(
            appState.t(.deleteSelectedStudentsTitle),
            isPresented: $showBatchDeleteConfirmation,
            titleVisibility: .visible
        ) {
            Button(String(format: appState.t(.deleteCountFmt), selectedStudentIds.count), role: .destructive) {
                let toDelete = selectedStudentIds
                selectedStudentIds.removeAll()
                isSelectionMode = false
                Task { try? await appState.deleteStudents(ids: toDelete) }
            }
            Button(appState.t(.actionCancel), role: .cancel) {}
        } message: {
            Text(String(format: appState.t(.studentDeleteMultiConfirmFmt), selectedStudentIds.count))
        }
        .task(id: appState.students) {
            await appState.autoSyncMissingFoldersAndShares()
            refreshAllFolderStatuses()
        }
        .onChange(of: appState.isOnline) { _, isOnline in
            if !isOnline && isSelectionMode {
                withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
                    isSelectionMode = false
                    selectedStudentIds.removeAll()
                }
            }
        }
    }

    // MARK: - 0. En-tête de page Liquid Glass

    private var studentsPageHeader: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(appState.t(.studentsTitle))
                .font(.system(size: 28, weight: .bold, design: .rounded))
                .foregroundColor(.primary)

            Text(appState.t(.studentsSubtitle))
                .font(.system(size: 13.5))
                .foregroundColor(.secondary)
        }
        .padding(.bottom, 2)
    }

    // MARK: - Barre Unifiée : Recherche, Filtres de Classes & Sélection

    private func classesFilterBar(isCompact: Bool) -> some View {
        HStack(spacing: 10) {
            // MARK: - 1. Champ de Recherche à gauche
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .foregroundColor(.secondary)
                    .font(.system(size: 13))
                TextField(isCompact ? appState.t(.searchPlaceholderShort) : appState.t(.searchStudentsPlaceholder), text: $searchQuery)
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
            .frame(width: isCompact ? 160 : 230)

            Divider()
                .frame(height: 18)
                .opacity(0.4)

            // MARK: - 2. Sélecteur de classes (Puces horizontales ou Menulist si Portrait & >4 classes)
            if isCompact && appState.classes.count > 4 {
                Menu {
                    Button {
                        selectedClassFilter = "Toutes"
                    } label: {
                        HStack {
                            Text(String(format: appState.t(.allClassesStudentsFmt), appState.students.count))
                            if selectedClassFilter == "Toutes" {
                                Image(systemName: "checkmark")
                            }
                        }
                    }

                    Divider()

                    ForEach(appState.classes) { group in
                        Button {
                            selectedClassFilter = group.name
                        } label: {
                            HStack {
                                Text(String(format: appState.t(.classStudentsCountFmt), group.name, group.students.count))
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

                        let currentCount = selectedClassFilter == "Toutes" ? appState.students.count : (appState.classes.first(where: { $0.name == selectedClassFilter })?.students.count ?? 0)
                        Text(selectedClassFilter == "Toutes" ? appState.t(.filterAllClasses) : String(format: appState.t(.classFilterFmt), selectedClassFilter))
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
                        classFilterChip(title: appState.t(.filterAll), filterValue: "Toutes", count: appState.students.count)

                        ForEach(appState.classes) { group in
                            classFilterChip(title: group.name, count: group.students.count)
                        }
                    }
                    .padding(.vertical, 4)
                }
            }

            Spacer(minLength: 4)

            // MARK: - 3. Boutons d'Action / Mode Sélection ou Badge Hors-Ligne à droite
            HStack(spacing: 8) {
                if !appState.isOnline {
                    HStack(spacing: 5) {
                        Image(systemName: "bolt.slash.fill")
                            .font(.system(size: 11, weight: .bold))
                        Text(appState.t(.readOnlyBadge))
                            .font(.system(size: 11, weight: .bold))
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Color.orange.opacity(0.15))
                    .foregroundColor(.orange)
                    .clipShape(Capsule())
                } else if isSelectionMode {
                    // "Tout sélectionner" placé immédiatement à gauche de "Terminé"
                    Button {
                        withAnimation {
                            if allFilteredAreSelected {
                                selectedStudentIds.removeAll()
                            } else {
                                selectedStudentIds = Set(filteredStudents.map { $0.id })
                            }
                        }
                    } label: {
                        Text(allFilteredAreSelected ? appState.t(.deselectAllAction) : appState.t(.selectAllAction))
                            .font(.system(size: 12, weight: .bold))
                            .foregroundColor(.blue)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 6)
                    }
                    .buttonStyle(.plain)

                    // "Terminé" toujours ancré à l'extrême droite
                    Button {
                        withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
                            isSelectionMode = false
                            selectedStudentIds.removeAll()
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.system(size: 12, weight: .bold))
                            Text(appState.t(.actionDone))
                                .font(.system(size: 12, weight: .semibold))
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.blue)
                } else {
                    Button {
                        withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
                            isSelectionMode = true
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "checklist")
                                .font(.system(size: 12, weight: .semibold))
                            Text(appState.t(.actionSelect))
                                .font(.system(size: 12, weight: .semibold))
                        }
                        .padding(.horizontal, 11)
                        .padding(.vertical, 6)
                    }
                    .buttonStyle(.bordered)
                    .clipShape(Capsule())
                }
            }
        }
    }

    @ViewBuilder
    private func classFilterChip(title: String, filterValue: String? = nil, count: Int) -> some View {
        let targetValue = filterValue ?? title
        let isSelected = selectedClassFilter == targetValue
        Button {
            selectedClassFilter = targetValue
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

    // MARK: - Tableau Unifié des Élèves (Grid natif adaptatif)

    private func studentsTableView(showGender: Bool, isTightWidth: Bool) -> some View {
        Group {
            if filteredStudents.isEmpty {
                emptyStudentsPlaceholder
            } else {
                Grid(
                    alignment: .leading,
                    horizontalSpacing: isTightWidth ? 8 : 12,
                    verticalSpacing: 9
                ) {
                    GridRow {
                        if isSelectionMode {
                            Color.clear
                                .frame(width: 24, height: 1)
                                .fixedSize()
                                .gridColumnAlignment(.center)
                        }

                        Text(appState.t(.colClass))
                            .fixedSize(horizontal: true, vertical: false)
                            .gridColumnAlignment(.center)

                        Text(appState.t(.colFullName))
                            .lineLimit(1)
                            .frame(minWidth: 95, maxWidth: .infinity, alignment: .leading)

                        if showGender {
                            Text(appState.t(.colGender))
                                .fixedSize(horizontal: true, vertical: false)
                                .gridColumnAlignment(.center)
                        }

                        Text(appState.t(.colLogin))
                            .fixedSize(horizontal: true, vertical: false)

                        Text(appState.t(.colPassword))
                            .fixedSize(horizontal: true, vertical: false)

                        Text(appState.t(.colCloud))
                            .fixedSize(horizontal: true, vertical: false)
                            .gridColumnAlignment(.center)

                        Color.clear
                            .frame(width: 24, height: 1)
                            .fixedSize()
                            .gridColumnAlignment(.trailing)
                    }
                    .font(.caption.bold())
                    .foregroundColor(.secondary)

                    ForEach(filteredStudents) { student in
                        Divider()
                            .gridCellUnsizedAxes(.horizontal)
                            .opacity(0.5)

                        studentGridRow(
                            student: student,
                            showGender: showGender,
                            isTightWidth: isTightWidth
                        )
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, isTightWidth ? 12 : 14)
                .padding(.vertical, 10)
                .background(Color.primary.opacity(0.025), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(Color.primary.opacity(0.07), lineWidth: 1)
                )
            }
        }
    }

    // MARK: - Placeholder si aucun élève

    private var emptyStudentsPlaceholder: some View {
        VStack(spacing: 12) {
            Image(systemName: "person.2.slash")
                .font(.system(size: 40))
                .foregroundColor(.secondary.opacity(0.5))

            Text(appState.t(.noStudentFound))
                .font(.headline)
                .foregroundColor(.secondary)

            Text(appState.t(.noStudentFoundHint))
                .font(.caption)
                .foregroundColor(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.top, 60)
    }

    // MARK: - Ligne Élève (GridRow)

    private func studentGridRow(student: Student, showGender: Bool, isTightWidth: Bool) -> some View {
        let isSelected = selectedStudentIds.contains(student.id)

        return GridRow(alignment: .center) {
            if isSelectionMode {
                Button {
                    toggleStudentSelection(student.id)
                } label: {
                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 17))
                        .foregroundColor(isSelected ? .blue : .secondary.opacity(0.5))
                }
                .buttonStyle(.plain)
            }

            // 1. Classe
            BadgeView(student.classe, style: .info)
                .fixedSize(horizontal: true, vertical: false)

            // 2. Nom & Prénom (élastique)
            Text(student.name)
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(isSelected ? .blue : .primary)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(minWidth: 95, maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .onTapGesture {
                    if isSelectionMode {
                        toggleStudentSelection(student.id)
                    }
                }

            // 3. Sexe (masqué automatiquement sur fenêtres vraiment étroites)
            if showGender {
                Text(student.gender == .female ? "F" : "M")
                    .font(.caption2.bold())
                    .foregroundColor(student.gender == .female ? .pink : .blue)
                    .fixedSize()
            }

            // 4. Identifiant
            Text(student.login)
                .font(.system(.caption, design: .monospaced))
                .foregroundColor(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(minWidth: isTightWidth ? 72 : 85, maxWidth: 145, alignment: .leading)

            // 5. Mot de passe
            Text(student.password)
                .font(.system(.caption, design: .monospaced, weight: .medium))
                .foregroundColor(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(minWidth: isTightWidth ? 68 : 80, maxWidth: 125, alignment: .leading)

            // 6. Cloud (Dossier + Partage combinés)
            compactCloudStatusBadge(for: student)
                .fixedSize(horizontal: true, vertical: false)

            // 7. Actions (Copier URL, Modifier, Supprimer)
            Menu {
                Button {
                    if !student.urlDropbox.isEmpty {
                        copyToClipboard(student.urlDropbox)
                    }
                } label: {
                    Label(appState.t(.copyUrl), systemImage: "doc.on.doc")
                }
                .disabled(student.urlDropbox.isEmpty)

                Button {
                    if appState.isOnline {
                        activeSheet = .editStudent(student)
                    }
                } label: {
                    Label(appState.t(.actionEdit), systemImage: "pencil")
                }
                .disabled(!appState.isOnline)

                Divider()

                Button(role: .destructive) {
                    if appState.isOnline {
                        studentToDelete = student
                        showDeleteConfirmation = true
                    }
                } label: {
                    Label(appState.t(.actionDelete), systemImage: "trash")
                }
                .disabled(!appState.isOnline)
            } label: {
                Image(systemName: "ellipsis.circle")
                    .font(.system(size: 16))
                    .foregroundStyle(.secondary)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize(horizontal: true, vertical: false)
        }
        .padding(.vertical, 2)
    }

    private func toggleStudentSelection(_ id: Int) {
        withAnimation(.spring(response: 0.25, dampingFraction: 0.7)) {
            if selectedStudentIds.contains(id) {
                selectedStudentIds.remove(id)
            } else {
                selectedStudentIds.insert(id)
            }
        }
    }

    // MARK: - Barre d'Actions Groupées Flottante (Floating Batch Bar)

    private func floatingBatchActionBar(isCompact: Bool) -> some View {
        HStack(spacing: isCompact ? 8 : 12) {
            HStack(spacing: 6) {
                Text("\(selectedStudentIds.count)")
                    .font(.system(size: 12, weight: .bold))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Color.white)
                    .foregroundColor(Color.blue)
                    .clipShape(Capsule())

                if !isCompact {
                    Text(appState.t(.selectedCountSuffix))
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(.white)
                }
            }
            .padding(.trailing, 2)

            Divider()
                .frame(height: 20)
                .background(Color.white.opacity(0.3))

            // 1. Mots de passe
            Button {
                if appState.isOnline {
                    activeSheet = .passwordGen(selectedStudentIds)
                }
            } label: {
                Label(isCompact ? "MDP" : "Mots de passe", systemImage: "key.fill")
                    .font(.system(size: 12, weight: .semibold))
            }
            .buttonStyle(.bordered)
            .tint(.white)
            .disabled(!appState.isOnline)
            .opacity(appState.isOnline ? 1.0 : 0.45)

            // 2. Étiquettes de connexion QR
            Button {
                activeSheet = .labels(selectedStudentIds)
            } label: {
                Label(isCompact ? "QR Codes" : appState.t(.labelsBatchTitle), systemImage: "qrcode")
                    .font(.system(size: 12, weight: .semibold))
            }
            .buttonStyle(.bordered)
            .tint(.white)

            // 3. Mémo enseignant
            Button {
                activeSheet = .teacherMemo(selectedStudentIds)
            } label: {
                Label(isCompact ? appState.t(.memoShortTitle) : appState.t(.teacherMemoTitle), systemImage: "doc.text.fill")
                    .font(.system(size: 12, weight: .semibold))
            }
            .buttonStyle(.bordered)
            .tint(.white)

            // 4. Exporter CSV
            Button {
                guard !isExportingCSV else { return }
                let targets = appState.students.filter { selectedStudentIds.contains($0.id) }
                exportCSV(for: targets)
            } label: {
                HStack(spacing: 6) {
                    if isExportingCSV {
                        ProgressView()
                            .controlSize(.small)
                            .tint(.white)
                        Text(isCompact ? "Export..." : "Export en cours...")
                            .font(.system(size: 12, weight: .semibold))
                    } else {
                        Image(systemName: "arrow.up.doc.fill")
                            .font(.system(size: 12, weight: .semibold))
                        Text(isCompact ? "CSV" : "Exporter CSV")
                            .font(.system(size: 12, weight: .semibold))
                    }
                }
            }
            .buttonStyle(.bordered)
            .tint(.white)
            .disabled(isExportingCSV)

            Spacer()

            // 5. Supprimer la sélection
            Button(role: .destructive) {
                if appState.isOnline {
                    showBatchDeleteConfirmation = true
                }
            } label: {
                Image(systemName: "trash.fill")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundColor(.white)
                    .padding(8)
                    .background(Color.red.opacity(appState.isOnline ? 0.8 : 0.3))
                    .clipShape(Circle())
            }
            .buttonStyle(.plain)
            .disabled(!appState.isOnline)
            .opacity(appState.isOnline ? 1.0 : 0.45)
        }
        .padding(.horizontal, isCompact ? 12 : 16)
        .padding(.vertical, 10)
        .background(
            Capsule()
                .fill(LinearGradient.electricBlue)
                .shadow(color: Color.blue.opacity(0.4), radius: 16, y: 6)
        )
        .overlay(
            Capsule().stroke(Color.white.opacity(0.35), lineWidth: 1)
        )
        .padding(.horizontal, isCompact ? 12 : 24)
    }

    // MARK: - Badges & Indicateurs Cloud

    @ViewBuilder
    private func compactCloudStatusBadge(for student: Student) -> some View {
        let status = folderStatuses[student.id] ?? (student.urlDropbox.isEmpty ? .missing : .checking)
        let hasShare = !student.urlDropbox.isEmpty

        switch status {
        case .exists(let copies):
            if hasShare {
                HStack(spacing: 4) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundColor(.green)
                        .font(.system(size: 10))
                    Text(String(format: appState.t(.readyCopiesFmt), copies))
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(.green)
                }
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(Color.green.opacity(0.12))
                .clipShape(Capsule())
            } else {
                HStack(spacing: 4) {
                    ProgressView()
                        .controlSize(.mini)
                    Text(appState.t(.linkShortDots))
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(.blue)
                }
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(Color.blue.opacity(0.1))
                .clipShape(Capsule())
            }
        case .checking:
            HStack(spacing: 4) {
                ProgressView()
                    .controlSize(.mini)
                Text(appState.t(.verifShort))
                    .font(.system(size: 10))
                    .foregroundColor(.secondary)
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(Color.primary.opacity(0.05))
            .clipShape(Capsule())
        case .missing:
            HStack(spacing: 4) {
                ProgressView()
                    .controlSize(.mini)
                Text(appState.t(.creatingDots))
                    .font(.system(size: 10, weight: .medium))
                    .foregroundColor(.blue)
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(Color.blue.opacity(0.1))
            .clipShape(Capsule())
        }
    }

    // MARK: - Actions Utilitaires

    private func copyToClipboard(_ text: String) {
        #if canImport(AppKit)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #elseif canImport(UIKit)
        UIPasteboard.general.string = text
        #endif

        showToast(appState.t(.shareUrlCopiedToast))
    }

    private func showToast(_ msg: String) {
        withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
            toastMessage = msg
        }
        Task {
            try? await Task.sleep(nanoseconds: 3_500_000_000)
            await MainActor.run {
                withAnimation(.easeOut(duration: 0.25)) {
                    if toastMessage == msg {
                        toastMessage = nil
                    }
                }
            }
        }
    }

    private func escapeCSVField(_ value: String) -> String {
        if value.contains(";") || value.contains("\"") || value.contains("\n") || value.contains("\r") {
            return "\"\(value.replacingOccurrences(of: "\"", with: "\"\""))\""
        }
        return value
    }

    private func exportCSV(for students: [Student]) {
        let targets = students.isEmpty ? filteredStudents : students
        guard !targets.isEmpty else { return }

        isExportingCSV = true

        Task {
            do {
                // 1. Construction du contenu CSV standard compatible Microsoft Office Excel, LibreOffice Calc, Apple Numbers
                var lines: [String] = []
                // En-tête : Classe;Nom;Prénom;Sexe;Identifiant;Mot de passe;URL (sans l'ID Droopies)
                lines.append("Classe;Nom;Prénom;Sexe;Identifiant;Mot de passe;URL")

                for s in targets {
                    let row = [
                        escapeCSVField(s.classe),
                        escapeCSVField(s.lastName),
                        escapeCSVField(s.firstName),
                        escapeCSVField(s.gender.rawValue),
                        escapeCSVField(s.login),
                        escapeCSVField(s.password),
                        escapeCSVField(s.urlDropbox)
                    ].joined(separator: ";")
                    lines.append(row)
                }

                // Préfixe universel UTF-8 BOM (\u{FEFF}) + retours CRLF (\r\n) pour détection automatique immédiate par Excel
                let csvText = "\u{FEFF}" + lines.joined(separator: "\r\n") + "\r\n"
                let filename = "Droopies - Eleves.csv"
                let cloudPath = "Exports/\(filename)"

                guard let csvData = csvText.data(using: .utf8) else {
                    await MainActor.run { isExportingCSV = false }
                    return
                }

                // 2. S'assurer que le sous-dossier Exports existe dans le Cloud
                try await appState.storageManager.ensureSourceFolderStructure()

                // 3. Écriture directe et exclusive dans le Cloud actif (100% Cloud, sans pollution de fichiers locaux)
                try await appState.storageManager.activeProvider.writeData(csvData, to: cloudPath)

                await MainActor.run {
                    self.isExportingCSV = false
                    showToast(String(format: appState.t(.exportSavedCloudFmt), filename))
                }
            } catch {
                await MainActor.run {
                    self.isExportingCSV = false
                    showToast(String(format: appState.t(.exportCloudErrorFmt), error.localizedDescription))
                }
            }
        }
    }

    // MARK: - Synchronisation & Diagnostic de l'existence des Dossiers Cloud

    private func checkFolderStatus(for student: Student) async {
        let exists = await appState.storageManager.studentFolderExists(student)
        if exists {
            let copies = await appState.storageManager.countStudentCopies(for: student)
            await MainActor.run {
                folderStatuses[student.id] = .exists(copies: copies)
            }
        } else {
            await MainActor.run {
                folderStatuses[student.id] = .missing
            }
        }
    }

    private func refreshAllFolderStatuses() {
        for student in appState.students {
            Task {
                await checkFolderStatus(for: student)
            }
        }
    }

    // MARK: - Gestion de l'Ouverture Système des PDF après Fermeture de la Modale

    private func handleGeneratedPDF(url: URL, title: String) {
        #if os(macOS)
        NSWorkspace.shared.open(url)
        showToast(String(format: appState.t(.pdfSavedAndOpenedFmt), title))
        #elseif os(iOS)
        // Laisser 0.35s à la modale de génération pour se fermer complètement avant d'ouvrir la feuille de partage/impression
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
            self.activeSheet = .shareFile(url)
            showToast(String(format: appState.t(.pdfSavedInExportsFmt), title))
        }
        #endif
    }
}

// MARK: - Helper UIActivityViewController pour iPadOS / iOS

#if os(iOS)
private struct ActivityView: UIViewControllerRepresentable {
    let activityItems: [Any]
    let applicationActivities: [UIActivity]? = nil

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(
            activityItems: activityItems,
            applicationActivities: applicationActivities
        )
        if let popover = controller.popoverPresentationController {
            popover.permittedArrowDirections = []
            if let window = UIApplication.shared.connectedScenes
                .compactMap({ $0 as? UIWindowScene })
                .flatMap({ $0.windows })
                .first(where: { $0.isKeyWindow }) {
                popover.sourceView = window
                popover.sourceRect = CGRect(x: window.bounds.midX, y: window.bounds.midY, width: 0, height: 0)
            }
        }
        return controller
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
#endif
