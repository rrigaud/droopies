//
//  Step3IdentificationView.swift
//  Dropies
//
//  Étape 2 du flux de Distribution : Découpage intelligent et identification des copies.
//  - Barre de progression pleine largeur + bouton Envoyer dans la toolbar native (HIG)
//  - Split 50 / 50 paysage :
//      * Gauche : Aperçu PDF fixe (haut de copie / page entière) + grille des copies (doublons en rouge)
//      * Droite (iPad tactile / souris) : 3 colonnes alphabétiques (↓) puis clavier de notes adaptatif + chips barème + pavé > 40
//      * Droite (Mac clavier) : ligne Nom | Note | Lier + liste filtrée permanente navigable au clavier (↑ ↓ Entrée)
//

import SwiftUI
import PDFKit

#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

public struct Step3IdentificationView: View {
    @Bindable public var appState: AppState
    @Binding public var currentStep: Int

    @State private var selectedCopyIndex: Int = 0
    @State private var eligibleStudents: [Student] = []
    @State private var isLoadingEligibleStudents: Bool = false

    // MARK: - Cache PDF Source
    @State private var cachedSourceURL: URL? = nil
    @State private var cachedSourcePDF: PDFDocument? = nil
    @State private var displayedCopyDocument: PDFDocument? = nil
    @State private var showFullPagePreview: Bool = false

    // MARK: - États Communs Élève & Note
    @State private var selectedStudentId: Int? = nil

    // MARK: - Mode iPad Tactile (Cascade Élève -> Note)
    private enum TouchPhase {
        case student
        case grade
    }
    @State private var touchPhase: TouchPhase = .student
    @State private var allowHalfPoints: Bool = true
    @State private var customScales: [Int] = []
    @State private var showAddScalePopover: Bool = false
    @State private var newScaleInput: String = ""
    @State private var keypadBuffer: String = ""

    // MARK: - Mode Mac Clavier (Ligne Nom | Note | Lier + Liste Filtrée Permanente)
    @State private var studentSearchText: String = ""
    @State private var gradeText: String = ""
    @State private var highlightedStudentIndex: Int = 0

    private enum InputField: Hashable {
        case student
        case grade
    }
    @FocusState private var focusedField: InputField?

    // MARK: - Mode de saisie (Clavier vs Souris / Tactile)
    #if os(macOS)
    @State private var isKeyboardMode: Bool = true
    #else
    @State private var isKeyboardMode: Bool = false
    #endif

    public init(appState: AppState, currentStep: Binding<Int>) {
        self.appState = appState
        self._currentStep = currentStep
    }

    // MARK: - Données Calculées de l'Évaluation

    private var evaluation: Evaluation? {
        appState.currentEvaluation
    }

    private var copies: [StudentCopy] {
        evaluation?.copies ?? []
    }

    private var activeMaxScoreInt: Int {
        max(1, Int((evaluation?.maxScore ?? 20.0).rounded()))
    }

    private var activeClassStudents: [Student] {
        appState.studentsInSelectedClass
    }

    /// Élèves disponibles triés alphabétiquement (A → Z)
    private var selectableStudents: [Student] {
        let base: [Student]
        if evaluation?.isCatchUp == true, !eligibleStudents.isEmpty {
            base = eligibleStudents
        } else {
            base = activeClassStudents
        }
        return base.sorted {
            $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }

    private var selectedCopy: StudentCopy? {
        guard selectedCopyIndex >= 0, selectedCopyIndex < copies.count else { return nil }
        return copies[selectedCopyIndex]
    }

    /// Copie groupées par élève pour détection directe des doublons
    private var copiesByStudentId: [Int: [StudentCopy]] {
        var dict: [Int: [StudentCopy]] = [:]
        for copy in copies where copy.isIdentified {
            if let sid = copy.studentId {
                dict[sid, default: []].append(copy)
            }
        }
        return dict
    }

    private var duplicateStudentIds: Set<Int> {
        Set(copiesByStudentId.compactMap { $0.value.count > 1 ? $0.key : nil })
    }

    private var duplicateCopiesCount: Int {
        copies.filter { copy in
            guard copy.isIdentified, let sid = copy.studentId else { return false }
            return duplicateStudentIds.contains(sid)
        }.count
    }

    private var identifiedCount: Int {
        copies.filter { $0.isIdentified || $0.isAbsent }.count
    }

    private var isReadyToDistribute: Bool {
        !copies.isEmpty
            && copies.allSatisfy { $0.isIdentified || $0.isAbsent }
            && duplicateStudentIds.isEmpty
    }

    private var progressFraction: Double {
        guard !copies.isEmpty else { return 0.0 }
        return Double(identifiedCount) / Double(copies.count)
    }

    /// Liste des barèmes disponibles (chips)
    private var availableScales: [Int] {
        var set = Set([5, 10, 20, 30, 40])
        set.insert(activeMaxScoreInt)
        for custom in customScales where custom >= 1 {
            set.insert(custom)
        }
        return set.sorted()
    }

    /// Filtrage temps réel Mac : si un élève est déjà sélectionné ou le champ est vide, on montre toute la classe A→Z
    private var isFilteringMac: Bool {
        if selectedStudentId != nil {
            return false
        }
        return !studentSearchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var filteredStudentsMac: [Student] {
        guard isFilteringMac else { return selectableStudents }
        let query = studentSearchText
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)

        return selectableStudents.filter { student in
            let normalized = student.name.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
            return normalized.contains(query)
        }
    }

    // MARK: - Corps Principal

    public var body: some View {
        VStack(spacing: 10) {
            // 1. Grande ProgressBar pleine largeur (avec statut doublons)
            fullWidthProgressBar
                .padding(.horizontal, 14)

            // 2. Poste 50 / 50
            GeometryReader { geo in
                let horizontalPad: CGFloat = 14
                let spacing: CGFloat = 14
                let usableWidth = max(0, geo.size.width - horizontalPad * 2 - spacing)
                let colWidth = usableWidth * 0.50

                HStack(alignment: .top, spacing: spacing) {
                    // COLONNE GAUCHE (50 %) : Aperçu PDF fixe + Grille des copies
                    VStack(spacing: 12) {
                        pdfPreviewCard(availableHeight: geo.size.height)
                        copiesGridCard
                            .frame(maxHeight: .infinity)
                    }
                    .frame(width: colWidth, height: geo.size.height)

                    // COLONNE DROITE (50 %) : Interface adaptée Mac (clavier) vs iPad (tactile)
                    rightIdentificationCard
                        .frame(width: colWidth, height: geo.size.height)
                }
                .padding(.horizontal, horizontalPad)
            }
            .padding(.bottom, 12)
        }
        .padding(.top, 4)
        .task {
            syncToolbarProceedState()
            if let firstPending = copies.firstIndex(where: { !$0.isIdentified && !$0.isAbsent }) {
                selectedCopyIndex = firstPending
            }
            refreshDisplayedCopyDocument()
            await loadSourcePDFIfNeeded()
            await computeEligibleStudents()
            loadCurrentCopyIntoInputs()
            if isKeyboardMode {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                    focusedField = .student
                }
            }
        }
        .onChange(of: evaluation?.sourcePDFURL) { _, _ in
            Task { await loadSourcePDFIfNeeded() }
        }
        .onChange(of: selectedCopyIndex) { _, _ in
            refreshDisplayedCopyDocument()
            loadCurrentCopyIntoInputs()
        }
        .onChange(of: isReadyToDistribute) { _, _ in
            syncToolbarProceedState()
        }
        .onChange(of: copies.count) { _, _ in
            syncToolbarProceedState()
            refreshDisplayedCopyDocument()
        }
        .onChange(of: appState.proceedDistributionStep2Trigger) { _, _ in
            guard isReadyToDistribute else { return }
            withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                currentStep = 3
            }
        }
        .onAppear {
            syncToolbarProceedState()
        }
        .onDisappear {
            appState.canProceedDistributionStep2 = false
        }
    }

    private func syncToolbarProceedState() {
        appState.canProceedDistributionStep2 = isReadyToDistribute
    }

    // MARK: - 1. Grande ProgressBar Pleine Largeur

    private var fullWidthProgressBar: some View {
        let hasDup = !duplicateStudentIds.isEmpty
        let fillColors: [Color] = hasDup
            ? [Color.red.opacity(0.45), Color.red.opacity(0.60)]
            : isReadyToDistribute
                ? [Color(hex: "10B981").opacity(0.82), Color(hex: "059669")]
                : [Color(hex: "0284C7").opacity(0.45), Color(hex: "0EA5E9").opacity(0.60)]

        let statusText: String = {
            if copies.isEmpty {
                return "Aucune copie"
            }
            if hasDup {
                return "\(identifiedCount) / \(copies.count) identifiées • \(duplicateStudentIds.count) élève\(duplicateStudentIds.count > 1 ? "s" : "") en doublon rouge"
            }
            return "\(identifiedCount) / \(copies.count) identifiée\(identifiedCount > 1 ? "s" : "")"
        }()

        return GeometryReader { barGeo in
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.primary.opacity(0.06))
                    .overlay(
                        Capsule()
                            .strokeBorder(Color.primary.opacity(0.10), lineWidth: 1)
                    )

                Capsule()
                    .fill(LinearGradient(colors: fillColors, startPoint: .leading, endPoint: .trailing))
                    .frame(width: max(0, barGeo.size.width * CGFloat(progressFraction)))
                    .animation(.spring(response: 0.35, dampingFraction: 0.82), value: progressFraction)

                Text(statusText)
                    .font(.system(size: 13, weight: .bold, design: .rounded))
                    .foregroundColor(isReadyToDistribute && !hasDup ? .white : .primary)
                    .frame(maxWidth: .infinity, alignment: .center)
            }
        }
        .frame(height: 30)
    }

    // MARK: - 2A. Colonne Gauche : Aperçu PDF de la Copie

    private func pdfPreviewCard(availableHeight: CGFloat) -> some View {
        let previewHeight: CGFloat = showFullPagePreview
            ? max(280, min(430, availableHeight * 0.56))
            : max(185, min(250, availableHeight * 0.37))

        let copy = selectedCopy
        let isDup: Bool = {
            guard let copy, copy.isIdentified, let sid = copy.studentId else { return false }
            return duplicateStudentIds.contains(sid)
        }()

        return VStack(spacing: 0) {
            // En-tête de l'aperçu PDF
            HStack(spacing: 6) {
                Button {
                    if selectedCopyIndex > 0 { selectedCopyIndex -= 1 }
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 12, weight: .bold))
                        .frame(width: 24, height: 24)
                        .background(Color.primary.opacity(0.06))
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(selectedCopyIndex <= 0)

                if let copy {
                    Text(String(format: appState.t(.copyIndexTotalFmt), copy.index, copies.count))
                        .font(.system(size: 12.5, weight: .bold, design: .rounded))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)

                    Text("p.\(copy.pageStart)–\(copy.pageEnd)")
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }

                Button {
                    if selectedCopyIndex < copies.count - 1 { selectedCopyIndex += 1 }
                } label: {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 12, weight: .bold))
                        .frame(width: 24, height: 24)
                        .background(Color.primary.opacity(0.06))
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(selectedCopyIndex >= copies.count - 1)

                Spacer(minLength: 4)

                // Badge statut copie courante
                if let copy {
                    if isDup {
                        Text(String(format: appState.t(.duplicateAlertFmt), "\(copy.studentName)\(copy.grade.map { " (\($0.formattedGrade))" } ?? "")"))
                            .font(.system(size: 11, weight: .bold, design: .rounded))
                            .foregroundColor(.white)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Color.red)
                            .clipShape(Capsule())
                            .lineLimit(1)
                            .truncationMode(.tail)
                    } else if copy.isIdentified {
                        Text("\(copy.studentName)\(copy.grade.map { " • \($0.formattedGrade)" } ?? "")")
                            .font(.system(size: 11, weight: .bold, design: .rounded))
                            .foregroundColor(Color(hex: "059669"))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Color(hex: "10B981").opacity(0.15))
                            .clipShape(Capsule())
                            .lineLimit(1)
                            .truncationMode(.tail)
                    } else if copy.isAbsent {
                        Text(appState.t(.statusAbsent))
                            .font(.system(size: 11, weight: .bold))
                            .foregroundColor(.red)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Color.red.opacity(0.12))
                            .clipShape(Capsule())
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    } else {
                        Text(appState.t(.statusTodo))
                            .font(.system(size: 11, weight: .bold))
                            .foregroundColor(.orange)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Color.orange.opacity(0.14))
                            .clipShape(Capsule())
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }

                    if copy.isIdentified || copy.isAbsent {
                        Button {
                            clearCurrentCopyAssignment()
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 14))
                                .foregroundColor(.secondary)
                        }
                        .buttonStyle(.plain)
                        .help(appState.t(.clearCopyIdHelp))
                    }
                }

                Button {
                    withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) {
                        showFullPagePreview.toggle()
                    }
                } label: {
                    Text(showFullPagePreview ? "Haut" : "Page")
                        .font(.system(size: 11, weight: .semibold))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.primary.opacity(0.06))
                        .clipShape(Capsule())
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
                .buttonStyle(.plain)
                .help(appState.t(.enlargePagePreviewHelp))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Color.primary.opacity(0.035))

            Divider()

            if let doc = displayedCopyDocument {
                PDFContinuousPreviewView(document: doc)
                    .frame(maxWidth: .infinity)
                    .frame(height: previewHeight)
                    .background(Color.primary.opacity(0.015))
            } else {
                VStack(spacing: 8) {
                    Image(systemName: "doc.viewfinder")
                        .font(.system(size: 34))
                        .foregroundColor(.secondary)
                    Text(appState.t(.copyPreviewUnavailable))
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                .frame(maxWidth: .infinity)
                .frame(height: previewHeight)
            }
        }
        .background(Color.primary.opacity(0.03))
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(isDup ? Color.red.opacity(0.65) : Color.primary.opacity(0.09), lineWidth: isDup ? 1.5 : 1)
        )
    }

    // MARK: - 2B. Colonne Gauche : Grille des Copies (#1..#N)

    private var copiesGridCard: some View {
        let gridColumns = Array(repeating: GridItem(.flexible(), spacing: 7), count: 4)

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "doc.on.doc.fill")
                    .foregroundColor(.blue)
                    .font(.system(size: 13))

                Text(appState.t(.packetCopiesTitle))
                    .font(.system(size: 13, weight: .semibold))

                Spacer()

                if duplicateCopiesCount > 0 {
                    Text("\(duplicateCopiesCount) doublon\(duplicateCopiesCount > 1 ? "s" : "") en rouge")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 2)
                        .background(Color.red)
                        .clipShape(Capsule())
                }

                Text("\(identifiedCount) / \(copies.count)")
                    .font(.system(size: 11.5, weight: .semibold, design: .rounded))
                    .foregroundColor(.secondary)
            }
            .padding(.horizontal, 12)
            .padding(.top, 10)

            Divider()

            ScrollView {
                LazyVGrid(columns: gridColumns, spacing: 7) {
                    ForEach(Array(copies.enumerated()), id: \.element.id) { idx, copy in
                        copyTile(copy, index: idx)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 10)
            }
        }
        .background(Color.primary.opacity(0.03))
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.09), lineWidth: 1)
        )
    }

    private func copyTile(_ copy: StudentCopy, index: Int) -> some View {
        let isCurrent = (index == selectedCopyIndex)
        let isDup: Bool = {
            guard copy.isIdentified, let sid = copy.studentId else { return false }
            return duplicateStudentIds.contains(sid)
        }()
        let isDone = copy.isIdentified && !isDup
        let shortName: String = {
            if copy.isAbsent { return appState.t(.statusAbsent) }
            if copy.isIdentified {
                return copy.studentName.components(separatedBy: " ").first ?? copy.studentName
            }
            return appState.t(.statusTodo)
        }()

        let bgColor: Color = isDup
            ? Color.red.opacity(0.14)
            : isDone
                ? Color(hex: "10B981").opacity(0.10)
                : Color.primary.opacity(0.035)

        let borderColor: Color = isCurrent
            ? .blue
            : isDup
                ? Color.red.opacity(0.75)
                : isDone
                    ? Color(hex: "10B981").opacity(0.45)
                    : Color.primary.opacity(0.10)

        return Button {
            selectCopy(at: index)
        } label: {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 4) {
                    Text("#\(copy.index)")
                        .font(.system(size: 12, weight: .bold, design: .rounded))
                        .foregroundColor(isDup ? .red : .primary)

                    Spacer(minLength: 2)

                    if let grade = copy.grade {
                        Text(grade.formattedGrade)
                            .font(.system(size: 11.5, weight: .bold, design: .rounded))
                            .foregroundColor(isDup ? .red : Color(hex: "059669"))
                    } else if copy.isIdentified {
                        Text("—")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundColor(isDup ? .red : Color(hex: "059669"))
                    } else {
                        Circle()
                            .fill(Color.orange)
                            .frame(width: 6, height: 6)
                    }
                }

                Text(shortName)
                    .font(.system(size: 11.5, weight: (isDone || isDup) ? .semibold : .regular))
                    .foregroundColor(isDup ? .red : (isDone ? .primary : .secondary))
                    .lineLimit(1)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(bgColor)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(borderColor, lineWidth: isCurrent ? 2 : 1)
            )
        }
        .buttonStyle(.plain)
    }

    // MARK: - 3. Colonne Droite (50 %) : Clavier vs Souris / Tactile

    private var rightIdentificationCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            if isKeyboardMode {
                macKeyboardPanel
            } else {
                ipadTouchPanel
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color.primary.opacity(0.03))
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.09), lineWidth: 1)
        )
    }

    private var inputModeTogglePill: some View {
        #if os(macOS)
        let pointerLabel = "Souris"
        let pointerIcon = "computermouse.fill"
        #else
        let pointerLabel = "Doigt"
        let pointerIcon = "hand.tap.fill"
        #endif

        return Button {
            isKeyboardMode.toggle()
            highlightedStudentIndex = 0
            if isKeyboardMode {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                    focusedField = .student
                }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: isKeyboardMode ? "keyboard" : pointerIcon)
                    .font(.system(size: 10.5))
                Text(isKeyboardMode ? "Clavier" : pointerLabel)
                    .font(.system(size: 10.5, weight: .bold))
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(Color.primary.opacity(0.06))
            .clipShape(Capsule())
        }
        .buttonStyle(.plain)
        .help(isKeyboardMode ? "Passer en mode \(pointerLabel)" : "Passer en mode Clavier")
    }

    // MARK: - 3A. Mode Clavier : Ligne Nom | Note | Lier + Liste Permanente Filtrée (↑ ↓ Entrée)

    private var macKeyboardPanel: some View {
        let filtered = filteredStudentsMac
        let clampedHighlight = filtered.isEmpty ? 0 : min(max(0, highlightedStudentIndex), filtered.count - 1)

        return VStack(alignment: .leading, spacing: 10) {
            // En-tête compact + rappel raccourcis + bascule mode de saisie
            HStack(spacing: 8) {
                Image(systemName: "keyboard")
                    .foregroundColor(.blue)
                    .font(.system(size: 13))

                Text(String(format: appState.t(.copyNumberFmt), selectedCopy?.index ?? 1))
                    .font(.system(size: 13, weight: .bold))
                    .lineLimit(1)

                Text(appState.t(.keyboardNavHint))
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                    .lineLimit(1)

                Spacer()

                inputModeTogglePill
            }

            // Ligne unique : Nom | Note | Bouton Lier
            HStack(spacing: 8) {
                TextField(appState.t(.studentSearchPlaceholder), text: $studentSearchText)
                    .focused($focusedField, equals: .student)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 13.5))
                    #if os(iOS)
                    .autocorrectionDisabled(true)
                    #endif
                    .onChange(of: studentSearchText) { _, newValue in
                        if let copy = selectedCopy, copy.studentId == selectedStudentId, copy.studentName == newValue {
                            return
                        }
                        if let sid = selectedStudentId,
                           let chosen = selectableStudents.first(where: { $0.id == sid }),
                           chosen.name == newValue {
                            return
                        }
                        selectedStudentId = nil
                        highlightedStudentIndex = 0
                    }
                    .onKeyPress(.downArrow) {
                        guard !filtered.isEmpty else { return .ignored }
                        highlightedStudentIndex = min(filtered.count - 1, clampedHighlight + 1)
                        return .handled
                    }
                    .onKeyPress(.upArrow) {
                        guard !filtered.isEmpty else { return .ignored }
                        highlightedStudentIndex = max(0, clampedHighlight - 1)
                        return .handled
                    }
                    .onSubmit {
                        handleMacStudentSubmit(filtered: filtered, highlightedIndex: clampedHighlight)
                    }

                TextField(appState.t(.gradeLabel), text: $gradeText)
                    .focused($focusedField, equals: .grade)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 13.5, weight: .semibold, design: .rounded))
                    .frame(width: 78)
                    #if os(iOS)
                    .keyboardType(.decimalPad)
                    #endif
                    .onSubmit {
                        validateAndLinkCurrentCopyMac(filtered: filtered, highlightedIndex: clampedHighlight)
                    }

                Button {
                    validateAndLinkCurrentCopyMac(filtered: filtered, highlightedIndex: clampedHighlight)
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "link")
                        Text(appState.t(.actionLink))
                    }
                    .font(.system(size: 13, weight: .semibold))
                }
                .buttonStyle(.borderedProminent)
                #if os(iOS)
                .buttonBorderShape(.capsule)
                #endif
                .tint(Color(hex: "10B981"))
                .disabled(!canValidateMacLink(filtered: filtered))
            }

            Divider()

            // En-tête de la liste permanente
            HStack {
                Text(String(format: appState.t(.filteredStudentsCountFmt), filtered.count))
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundColor(.secondary)

                Spacer()

                HStack(spacing: 10) {
                    Label(appState.t(.statusGraded), systemImage: "circle.fill")
                        .font(.system(size: 10.5))
                        .foregroundColor(Color(hex: "059669"))
                    Label(appState.t(.statusDuplicate), systemImage: "circle.fill")
                        .font(.system(size: 10.5))
                        .foregroundColor(.red)
                }
            }

            // Liste filtrée permanente pleine hauteur navigable par flèches + clic
            if filtered.isEmpty {
                VStack(spacing: 8) {
                    Spacer()
                    Image(systemName: "person.slash")
                        .font(.system(size: 26))
                        .foregroundColor(.secondary)
                    Text(String(format: appState.t(.noStudentMatchingFmt), studentSearchText))
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 4) {
                            ForEach(Array(filtered.enumerated()), id: \.element.id) { idx, student in
                                macStudentListRow(
                                    student: student,
                                    isHighlighted: idx == clampedHighlight,
                                    isExplicitlySelected: selectedStudentId == student.id
                                )
                                .id(student.id)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                    .onChange(of: clampedHighlight) { _, newIdx in
                        if newIdx >= 0 && newIdx < filtered.count {
                            withAnimation(.easeOut(duration: 0.12)) {
                                proxy.scrollTo(filtered[newIdx].id, anchor: .center)
                            }
                        }
                    }
                }
                .frame(maxHeight: .infinity)
            }
        }
    }

    private func macStudentListRow(student: Student, isHighlighted: Bool, isExplicitlySelected: Bool) -> some View {
        let assignedCopies = copiesByStudentId[student.id] ?? []
        let isDup = assignedCopies.count > 1
        let isDone = assignedCopies.count == 1

        let bgColor: Color = isHighlighted
            ? Color.accentColor.opacity(0.16)
            : isDup
                ? Color.red.opacity(0.10)
                : isDone
                    ? Color(hex: "10B981").opacity(0.07)
                    : Color.primary.opacity(0.025)

        let borderColor: Color = isHighlighted
            ? Color.accentColor
            : isExplicitlySelected
                ? Color.blue.opacity(0.75)
                : isDup
                    ? Color.red.opacity(0.55)
                    : isDone
                        ? Color(hex: "10B981").opacity(0.30)
                        : Color.primary.opacity(0.07)

        return Button {
            commitMacStudentSelection(student)
        } label: {
            HStack(spacing: 10) {
                Text(student.name)
                    .font(.system(size: 13, weight: (isHighlighted || isExplicitlySelected) ? .bold : .medium))
                    .foregroundColor(isDup ? .red : .primary)
                    .lineLimit(1)

                Spacer()

                if isDup {
                    let gradesSummary = assignedCopies.map { $0.grade?.formattedGrade ?? "—" }.joined(separator: " / ")
                    Text(gradesSummary)
                        .font(.system(size: 11, weight: .bold, design: .rounded))
                        .foregroundColor(.white)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Color.red)
                        .clipShape(Capsule())
                } else if let first = assignedCopies.first {
                    Text(first.grade?.formattedGrade ?? "—")
                        .font(.system(size: 11, weight: .bold, design: .rounded))
                        .foregroundColor(.white)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Color(hex: "10B981"))
                        .clipShape(Capsule())
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(bgColor)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(borderColor, lineWidth: isHighlighted ? 1.5 : 1)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: - 3B. Mode iPad Tactile : Cascade Élèves (3 colonnes ↓) -> Notes (colonnes / pavé > 40)

    @ViewBuilder
    private var ipadTouchPanel: some View {
        if touchPhase == .student {
            ipadStudentColumnsPhase
        } else {
            ipadGradePhase
        }
    }

    /// Phase 1 (iPad) : 3 colonnes alphabétiques triées verticalement (A → Z de haut en bas par colonne)
    private var ipadStudentColumnsPhase: some View {
        let students = selectableStudents
        let colCount = 3
        let perCol = max(1, Int(ceil(Double(students.count) / Double(colCount))))
        let columns: [[Student]] = (0..<colCount).map { colIdx in
            let start = colIdx * perCol
            let end = min(students.count, start + perCol)
            guard start < end else { return [] }
            return Array(students[start..<end])
        }

        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text(String(format: appState.t(.copyChooseStudentFmt), selectedCopy?.index ?? 1))
                    .font(.system(size: 14, weight: .bold))

                Spacer()

                inputModeTogglePill
            }

            Divider()

            GeometryReader { geo in
                let colContent = HStack(alignment: .top, spacing: 8) {
                    ForEach(0..<colCount, id: \.self) { colIdx in
                        VStack(spacing: 6) {
                            ForEach(columns[colIdx]) { student in
                                ipadStudentTile(student)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .top)
                    }
                }

                // Si la classe dépasse ~33 élèves ou écran très court, permettre le défilement défensif
                if perCol * 42 > Int(geo.size.height) {
                    ScrollView {
                        colContent
                    }
                } else {
                    colContent
                        .frame(maxHeight: .infinity, alignment: .top)
                }
            }
            .frame(maxHeight: .infinity)
        }
    }

    private func ipadStudentTile(_ student: Student) -> some View {
        let assignedCopies = copiesByStudentId[student.id] ?? []
        let isDup = assignedCopies.count > 1
        let isDone = assignedCopies.count == 1
        let isCurrentCopyStudent = selectedCopy?.studentId == student.id

        let bgColor: Color = isDup
            ? Color.red.opacity(0.13)
            : isDone
                ? Color(hex: "10B981").opacity(0.10)
                : Color.primary.opacity(0.03)

        let borderColor: Color = isCurrentCopyStudent
            ? .blue
            : isDup
                ? Color.red.opacity(0.70)
                : isDone
                    ? Color(hex: "10B981").opacity(0.45)
                    : Color.primary.opacity(0.10)

        return Button {
            selectedStudentId = student.id
            keypadBuffer = ""
            withAnimation(.easeInOut(duration: 0.16)) {
                touchPhase = .grade
            }
        } label: {
            HStack(spacing: 5) {
                Text(student.name)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(isDup ? .red : .primary)
                    .lineLimit(1)

                Spacer(minLength: 2)

                if isDup {
                    let gradesSummary = assignedCopies.map { $0.grade?.formattedGrade ?? "—" }.joined(separator: "/")
                    Text(gradesSummary)
                        .font(.system(size: 10.5, weight: .bold, design: .rounded))
                        .foregroundColor(.white)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.red)
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                } else if let first = assignedCopies.first {
                    Text(first.grade?.formattedGrade ?? "—")
                        .font(.system(size: 10.5, weight: .bold, design: .rounded))
                        .foregroundColor(.white)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color(hex: "10B981"))
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(bgColor)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(borderColor, lineWidth: isCurrentCopyStudent ? 2 : 1)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    /// Phase 2 (iPad) : Chips barème (modèle StudentEditSheet) + Demi-points + Colonnes alignées (≤ 40) ou Pavé rapide (> 40)
    private var ipadGradePhase: some View {
        let chosenStudentName = selectableStudents.first(where: { $0.id == selectedStudentId })?.name ?? appState.t(.studentLabel)

        return VStack(alignment: .leading, spacing: 10) {
            // En-tête : ‹ Élèves • Copie #X • Nom Élève + Sans note
            HStack(spacing: 8) {
                Button {
                    withAnimation(.easeInOut(duration: 0.16)) {
                        touchPhase = .student
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 11, weight: .bold))
                        Text(appState.t(.navStudents))
                            .font(.system(size: 12, weight: .bold))
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Color.primary.opacity(0.06))
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
                .buttonStyle(.plain)

                Text(String(format: appState.t(.copyHeaderFmt), selectedCopy?.index ?? 1, chosenStudentName))
                    .font(.system(size: 13.5, weight: .bold))
                    .lineLimit(1)

                Spacer()

                Button {
                    assignGradeAndAdvance(nil)
                } label: {
                    Text(appState.t(.noGradeLabel))
                        .font(.system(size: 11.5, weight: .semibold))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(Color.primary.opacity(0.06))
                        .clipShape(Capsule())
                }
                .buttonStyle(.plain)

                inputModeTogglePill
            }

            // Chips barème (sans slash, comme StudentEditSheet) + bouton "+" + case Demi-points (,5)
            HStack(spacing: 10) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(availableScales, id: \.self) { scaleVal in
                            let isSelected = (scaleVal == activeMaxScoreInt)
                            Button {
                                withAnimation(.spring(response: 0.25, dampingFraction: 0.78)) {
                                    setEvaluationMaxScore(scaleVal)
                                }
                            } label: {
                                Text("\(scaleVal)")
                                    .font(.system(size: 12.5, weight: isSelected ? .bold : .semibold, design: .rounded))
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 6)
                                    .background(isSelected ? Color.blue : Color.primary.opacity(0.06))
                                    .foregroundColor(isSelected ? .white : .primary)
                                    .clipShape(Capsule())
                                    .overlay(
                                        Capsule()
                                            .strokeBorder(isSelected ? Color.blue.opacity(0.4) : Color.primary.opacity(0.12), lineWidth: 1)
                                    )
                            }
                            .buttonStyle(.plain)
                        }

                        // Bouton "+" pour ajouter un barème personnalisé (ex: 50, 100...)
                        Button {
                            newScaleInput = ""
                            showAddScalePopover = true
                        } label: {
                            Image(systemName: "plus")
                                .font(.system(size: 12, weight: .bold))
                                .padding(.horizontal, 11)
                                .padding(.vertical, 6)
                                .background(Color.blue.opacity(0.10))
                                .foregroundColor(.blue)
                                .clipShape(Capsule())
                                .overlay(
                                    Capsule()
                                        .strokeBorder(Color.blue.opacity(0.30), lineWidth: 1)
                                )
                        }
                        .buttonStyle(.plain)
                        .popover(isPresented: $showAddScalePopover, arrowEdge: .top) {
                            customScalePopoverContent
                        }
                    }
                    .padding(.vertical, 2)
                }

                // Toggle Demi-points (,5) — masqué inutilement si > 40 ? Non, utile aussi pour raccourci ",5" sur le pavé !
                Button {
                    withAnimation(.easeInOut(duration: 0.15)) {
                        allowHalfPoints.toggle()
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: allowHalfPoints ? "checkmark.square.fill" : "square")
                            .font(.system(size: 13))
                            .foregroundColor(allowHalfPoints ? .blue : .secondary)
                        Text(",5")
                            .font(.system(size: 12, weight: .bold, design: .rounded))
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(allowHalfPoints ? Color.blue.opacity(0.10) : Color.primary.opacity(0.05))
                    .foregroundColor(allowHalfPoints ? .blue : .secondary)
                    .clipShape(Capsule())
                    .overlay(
                        Capsule()
                            .strokeBorder(allowHalfPoints ? Color.blue.opacity(0.40) : Color.primary.opacity(0.12), lineWidth: 1)
                    )
                }
                .buttonStyle(.plain)
            }

            Divider()

            // Zone de notes : Colonnes (≤ 40) ou Pavé Numérique Rapide (> 40)
            if activeMaxScoreInt <= 40 {
                alignedGradeColumnsBoard(maxVal: activeMaxScoreInt)
                    .frame(maxHeight: .infinity)
            } else {
                fastNumericKeypadBoard(maxVal: activeMaxScoreInt)
                    .frame(maxHeight: .infinity)
            }
        }
    }

    /// Popover d'ajout de barème personnalisé (inspiré directement de StudentEditSheet)
    private var customScalePopoverContent: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Image(systemName: "plus.circle.fill")
                    .foregroundColor(.blue)
                    .font(.subheadline)
                Text(appState.t(.customScaleTitle))
                    .font(.subheadline.bold())
                Spacer()
                Button {
                    showAddScalePopover = false
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundColor(.secondary.opacity(0.7))
                }
                .buttonStyle(.plain)
            }

            Text(appState.t(.maxGradePrompt))
                .font(.caption)
                .foregroundColor(.secondary)

            HStack(spacing: 8) {
                TextField(appState.t(.maxGradeExample), text: $newScaleInput)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.body, design: .rounded, weight: .semibold))
                    #if os(iOS)
                    .keyboardType(.numberPad)
                    #endif
                    .onSubmit {
                        confirmAddCustomScale()
                    }

                Button("OK") {
                    confirmAddCustomScale()
                }
                .buttonStyle(.borderedProminent)
                .tint(.blue)
                .disabled((Int(newScaleInput.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0) < 1)
            }
        }
        .padding(16)
        .frame(width: 260)
        .presentationCompactAdaptation(.popover)
    }

    /// Colonnes alignées v5 : note max en large en haut, puis paquets de 5 (< 20) ou de 10 (≥ 20) jusqu'à 0
    private func alignedGradeColumnsBoard(maxVal: Int) -> some View {
        let chunkSize = maxVal < 20 ? 5 : 10
        let columns: [[Int]] = {
            var res: [[Int]] = []
            var top = maxVal - 1
            while top >= 0 {
                let bottom = max(0, top - chunkSize + 1)
                res.append(Array(stride(from: top, through: bottom, by: -1)))
                top -= chunkSize
            }
            return res
        }()

        return GeometryReader { geo in
            let spacing: CGFloat = 8
            let rowSpacing: CGFloat = 5
            let maxButtonHeight: CGFloat = 40
            let colCount = max(1, columns.count)
            let colWidth = max(40, (geo.size.width - spacing * CGFloat(colCount - 1)) / CGFloat(colCount))
            let rowsPerCol = columns.map(\.count).max() ?? 1
            let remainingHeight = max(120, geo.size.height - maxButtonHeight - spacing)
            let rowHeight = max(26, (remainingHeight - rowSpacing * CGFloat(max(0, rowsPerCol - 1))) / CGFloat(rowsPerCol))
            let dense4Cols = colCount >= 4 && allowHalfPoints

            VStack(spacing: spacing) {
                // Gros bouton pleine largeur pour la note maximale (ex: 20, 10, 30, 40, 5)
                Button {
                    assignGradeAndAdvance(Double(maxVal))
                } label: {
                    Text("\(maxVal)")
                        .font(.system(size: 16, weight: .heavy, design: .rounded))
                        .frame(maxWidth: .infinity)
                        .frame(height: maxButtonHeight)
                        .background(Color.primary.opacity(0.05))
                        .foregroundColor(.primary)
                        .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 11, style: .continuous)
                                .strokeBorder(Color.primary.opacity(0.16), lineWidth: 1.5)
                        )
                }
                .buttonStyle(.plain)

                // Colonnes alignées (chaque ligne a un entier + optionnellement son ,5 en ratio 2:1 à droite)
                HStack(alignment: .top, spacing: spacing) {
                    ForEach(0..<columns.count, id: \.self) { colIdx in
                        let colValues = columns[colIdx]
                        VStack(spacing: rowSpacing) {
                            ForEach(colValues, id: \.self) { val in
                                gradeRowButton(
                                    val: val,
                                    colWidth: colWidth,
                                    rowHeight: rowHeight,
                                    compactFont: dense4Cols
                                )
                            }
                        }
                        .frame(width: colWidth, alignment: .top)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func gradeRowButton(val: Int, colWidth: CGFloat, rowHeight: CGFloat, compactFont: Bool) -> some View {
        if !allowHalfPoints {
            Button {
                assignGradeAndAdvance(Double(val))
            } label: {
                Text("\(val)")
                    .font(.system(size: 14.5, weight: .bold, design: .rounded))
                    .frame(width: colWidth, height: rowHeight)
                    .background(Color.primary.opacity(0.04))
                    .foregroundColor(.primary)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.11), lineWidth: 1)
                    )
            }
            .buttonStyle(.plain)
        } else {
            let pairGap: CGFloat = 4
            let halfWidth = max(32, (colWidth - pairGap) / 3.0) // Ratio exact 2:1 (2× moins large)
            let intWidth = max(48, colWidth - pairGap - halfWidth)

            HStack(spacing: pairGap) {
                Button {
                    assignGradeAndAdvance(Double(val))
                } label: {
                    Text("\(val)")
                        .font(.system(size: compactFont ? 13 : 14.5, weight: .bold, design: .rounded))
                        .frame(width: intWidth, height: rowHeight)
                        .background(Color.primary.opacity(0.04))
                        .foregroundColor(.primary)
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .strokeBorder(Color.primary.opacity(0.11), lineWidth: 1)
                        )
                }
                .buttonStyle(.plain)

                Button {
                    assignGradeAndAdvance(Double(val) + 0.5)
                } label: {
                    Text("\(val),5")
                        .font(.system(size: compactFont ? 10.5 : 12, weight: .bold, design: .rounded))
                        .frame(width: halfWidth, height: rowHeight)
                        .background(Color.blue.opacity(0.09))
                        .foregroundColor(.blue)
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .strokeBorder(Color.blue.opacity(0.28), lineWidth: 1)
                        )
                }
                .buttonStyle(.plain)
            }
        }
    }

    /// Pavé numérique rapide pour les grands barèmes (> 40, ex: 50, 100...)
    private func fastNumericKeypadBoard(maxVal: Int) -> some View {
        let parsed = Double(keypadBuffer.replacingOccurrences(of: ",", with: "."))
        let isOverMax = (parsed ?? 0) > Double(maxVal)
        let canConfirm = parsed != nil && !isOverMax && !keypadBuffer.isEmpty

        return VStack(spacing: 12) {
            // Afficheur de la note saisie
            HStack {
                Text(keypadBuffer.isEmpty ? "—" : keypadBuffer)
                    .font(.system(size: 30, weight: .bold, design: .rounded))
                    .foregroundColor(isOverMax ? .red : .primary)

                Text("/ \(maxVal)")
                    .font(.system(size: 18, weight: .semibold, design: .rounded))
                    .foregroundColor(.secondary)

                Spacer()

                if isOverMax {
                    Text(String(format: appState.t(.maxGradeShortFmt), maxVal))
                        .font(.caption.bold())
                        .foregroundColor(.white)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.red)
                        .clipShape(Capsule())
                }

                if !keypadBuffer.isEmpty {
                    Button {
                        keypadBuffer = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 20))
                            .foregroundColor(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .background(Color.primary.opacity(0.04))
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(isOverMax ? Color.red : Color.primary.opacity(0.12), lineWidth: 1.5)
            )

            // Grille 3×4 pavé numérique
            let rows: [[String]] = [
                ["7", "8", "9"],
                ["4", "5", "6"],
                ["1", "2", "3"],
                [",", "0", "⌫"]
            ]

            VStack(spacing: 8) {
                ForEach(rows, id: \.self) { row in
                    HStack(spacing: 8) {
                        ForEach(row, id: \.self) { key in
                            Button {
                                handleKeypadTap(key)
                            } label: {
                                Group {
                                    if key == "⌫" {
                                        Image(systemName: "delete.left")
                                            .font(.system(size: 18, weight: .semibold))
                                    } else {
                                        Text(key)
                                            .font(.system(size: 20, weight: .bold, design: .rounded))
                                    }
                                }
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                                .background(key == "⌫" ? Color.primary.opacity(0.06) : Color.primary.opacity(0.035))
                                .foregroundColor(.primary)
                                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                                        .strokeBorder(Color.primary.opacity(0.10), lineWidth: 1)
                                )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
            .frame(maxHeight: .infinity)

            // Raccourci ",5" (si demi-points cochés) + Gros bouton Valider
            HStack(spacing: 10) {
                if allowHalfPoints {
                    Button {
                        applyHalfShortcutToKeypad()
                    } label: {
                        Text(",5")
                            .font(.system(size: 16, weight: .bold, design: .rounded))
                            .frame(width: 76, height: 46)
                            .background(Color.blue.opacity(0.10))
                            .foregroundColor(.blue)
                            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .strokeBorder(Color.blue.opacity(0.30), lineWidth: 1)
                            )
                    }
                    .buttonStyle(.plain)
                }

                Button {
                    if let val = parsed, canConfirm {
                        assignGradeAndAdvance(val)
                    }
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "checkmark.circle.fill")
                        Text(canConfirm ? "Valider \(keypadBuffer) / \(maxVal)" : "Valider la note")
                            .font(.system(size: 15, weight: .bold, design: .rounded))
                    }
                    .frame(maxWidth: .infinity)
                    .frame(height: 46)
                }
                .buttonStyle(VibrantGradientButtonStyle(gradient: .emeraldGreen, isCompact: false))
                .disabled(!canConfirm)
            }
        }
    }

    // MARK: - Actions & Logique Métier

    private func selectCopy(at index: Int) {
        guard index >= 0, index < copies.count else { return }
        selectedCopyIndex = index
    }

    private func loadCurrentCopyIntoInputs() {
        guard let copy = selectedCopy else { return }

        if let sid = copy.studentId {
            selectedStudentId = sid
            studentSearchText = copy.studentName
        } else {
            selectedStudentId = nil
            studentSearchText = ""
        }

        if let g = copy.grade {
            gradeText = g.formattedGrade
            keypadBuffer = g.formattedGrade
        } else {
            gradeText = ""
            keypadBuffer = ""
        }

        highlightedStudentIndex = 0
        touchPhase = .student
    }

    private func clearCurrentCopyAssignment() {
        guard selectedCopyIndex >= 0, selectedCopyIndex < copies.count else { return }
        var updated = copies
        updated[selectedCopyIndex].studentId = nil
        updated[selectedCopyIndex].studentName = ""
        updated[selectedCopyIndex].grade = nil
        updated[selectedCopyIndex].isAbsent = false
        appState.currentEvaluation?.copies = updated
        loadCurrentCopyIntoInputs()
        if isKeyboardMode {
            focusedField = .student
        }
    }

    private func setEvaluationMaxScore(_ newMax: Int) {
        guard newMax >= 1 else { return }
        if !customScales.contains(newMax) && ![5, 10, 20, 30, 40].contains(newMax) {
            customScales.append(newMax)
        }
        appState.currentEvaluation?.maxScore = Double(newMax)
        keypadBuffer = ""
    }

    private func confirmAddCustomScale() {
        let clean = newScaleInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let val = Int(clean), val >= 1 else { return }
        setEvaluationMaxScore(val)
        newScaleInput = ""
        showAddScalePopover = false
    }

    private func handleKeypadTap(_ key: String) {
        if key == "⌫" {
            if !keypadBuffer.isEmpty { keypadBuffer.removeLast() }
            return
        }
        if key == "," {
            if keypadBuffer.isEmpty {
                keypadBuffer = "0,"
            } else if !keypadBuffer.contains(",") {
                keypadBuffer.append(",")
            }
            return
        }
        if keypadBuffer == "0" {
            keypadBuffer = key
        } else if keypadBuffer.count < 6 {
            keypadBuffer.append(key)
        }
    }

    private func applyHalfShortcutToKeypad() {
        if keypadBuffer.isEmpty {
            keypadBuffer = "0,5"
        } else if !keypadBuffer.contains(",") {
            keypadBuffer.append(",5")
        }
    }

    /// Validation iPad (tactile) : assigne élève + note à la copie active et passe à la suivante non identifiée
    private func assignGradeAndAdvance(_ grade: Double?) {
        guard selectedCopyIndex >= 0, selectedCopyIndex < copies.count,
              let sid = selectedStudentId,
              let student = selectableStudents.first(where: { $0.id == sid }) else { return }

        commitAssignment(student: student, grade: grade)
        touchPhase = .student
        keypadBuffer = ""
    }

    // MARK: - Actions Clavier Mac

    private func handleMacStudentSubmit(filtered: [Student], highlightedIndex: Int) {
        if let sid = selectedStudentId,
           let already = selectableStudents.first(where: { $0.id == sid }) {
            commitMacStudentSelection(already)
            return
        }
        if !filtered.isEmpty, highlightedIndex >= 0, highlightedIndex < filtered.count {
            commitMacStudentSelection(filtered[highlightedIndex])
            return
        }
        let trimmed = studentSearchText.trimmingCharacters(in: .whitespacesAndNewlines)
        if let exact = selectableStudents.first(where: { $0.name.localizedCaseInsensitiveCompare(trimmed) == .orderedSame }) {
            commitMacStudentSelection(exact)
        }
    }

    private func commitMacStudentSelection(_ student: Student) {
        selectedStudentId = student.id
        studentSearchText = student.name
        focusedField = .grade
    }

    private func resolvedMacStudent(filtered: [Student], highlightedIndex: Int) -> Student? {
        if let sid = selectedStudentId,
           let matched = selectableStudents.first(where: { $0.id == sid }) {
            return matched
        }
        let trimmed = studentSearchText.trimmingCharacters(in: .whitespacesAndNewlines)
        if let exact = selectableStudents.first(where: { $0.name.localizedCaseInsensitiveCompare(trimmed) == .orderedSame }) {
            return exact
        }
        if isFilteringMac, !filtered.isEmpty, highlightedIndex >= 0, highlightedIndex < filtered.count {
            return filtered[highlightedIndex]
        }
        if filtered.count == 1 {
            return filtered.first
        }
        return nil
    }

    private func canValidateMacLink(filtered: [Student]) -> Bool {
        let clamped = filtered.isEmpty ? 0 : min(max(0, highlightedStudentIndex), filtered.count - 1)
        return resolvedMacStudent(filtered: filtered, highlightedIndex: clamped) != nil
    }

    private func validateAndLinkCurrentCopyMac(filtered: [Student], highlightedIndex: Int) {
        guard let student = resolvedMacStudent(filtered: filtered, highlightedIndex: highlightedIndex) else { return }
        let cleanGrade = gradeText.replacingOccurrences(of: ",", with: ".").trimmingCharacters(in: .whitespacesAndNewlines)
        let parsedGrade = cleanGrade.isEmpty ? nil : Double(cleanGrade)
        commitAssignment(student: student, grade: parsedGrade)
        focusedField = .student
    }

    private func commitAssignment(student: Student, grade: Double?) {
        guard selectedCopyIndex >= 0, selectedCopyIndex < copies.count else { return }

        var updatedCopies = copies
        updatedCopies[selectedCopyIndex].studentId = student.id
        updatedCopies[selectedCopyIndex].studentName = student.name
        updatedCopies[selectedCopyIndex].grade = grade
        updatedCopies[selectedCopyIndex].isAbsent = false
        appState.currentEvaluation?.copies = updatedCopies

        // Sauter automatiquement à la prochaine copie non identifiée
        if let nextUnidentified = updatedCopies.indices.first(where: { $0 > selectedCopyIndex && !updatedCopies[$0].isIdentified && !updatedCopies[$0].isAbsent })
            ?? updatedCopies.indices.first(where: { !updatedCopies[$0].isIdentified && !updatedCopies[$0].isAbsent }) {
            selectedCopyIndex = nextUnidentified
        } else if selectedCopyIndex < updatedCopies.count - 1 {
            selectedCopyIndex += 1
        }

        loadCurrentCopyIntoInputs()
    }

    // MARK: - Chargement Asynchrone & Extraction PDF

    private func loadSourcePDFIfNeeded() async {
        guard let url = evaluation?.sourcePDFURL else {
            cachedSourceURL = nil
            cachedSourcePDF = nil
            refreshDisplayedCopyDocument()
            return
        }
        if cachedSourceURL == url, cachedSourcePDF != nil {
            refreshDisplayedCopyDocument()
            return
        }
        let doc = await Task.detached(priority: .userInitiated) {
            PDFDocument(url: url)
        }.value
        guard !Task.isCancelled else { return }
        cachedSourceURL = url
        cachedSourcePDF = doc
        refreshDisplayedCopyDocument()
    }

    private func refreshDisplayedCopyDocument() {
        displayedCopyDocument = documentForSelectedCopy()
    }

    private func documentForSelectedCopy() -> PDFDocument? {
        guard let copy = selectedCopy else { return nil }

        if let masterDoc = cachedSourcePDF {
            let copyDoc = PDFDocument()
            var destIdx = 0
            for pageNum in copy.pageStart...copy.pageEnd {
                let pIndex = pageNum - 1
                if pIndex >= 0 && pIndex < masterDoc.pageCount, let page = masterDoc.page(at: pIndex) {
                    copyDoc.insert(page, at: destIdx)
                    destIdx += 1
                }
            }
            if copyDoc.pageCount > 0 {
                return copyDoc
            }
        }

        return nil
    }

    private func computeEligibleStudents() async {
        guard let eval = evaluation, eval.isCatchUp else { return }
        isLoadingEligibleStudents = true
        defer { isLoadingEligibleStudents = false }

        var eligible: [Student] = []
        for student in activeClassStudents {
            let alreadyHas = await appState.storageManager.studentHasEvaluation(student: student, evaluationTitle: eval.title)
            if !alreadyHas {
                eligible.append(student)
            }
        }
        self.eligibleStudents = eligible
    }
}

// MARK: - Formatage Français des Notes

private extension Double {
    var formattedGrade: String {
        if truncatingRemainder(dividingBy: 1) == 0 {
            return "\(Int(self))"
        }
        var formatted = String(format: "%.2f", self)
        while formatted.hasSuffix("0") {
            formatted.removeLast()
        }
        if formatted.hasSuffix(".") {
            formatted.removeLast()
        }
        return formatted.replacingOccurrences(of: ".", with: ",")
    }
}
