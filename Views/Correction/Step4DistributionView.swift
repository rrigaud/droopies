import SwiftUI
import PDFKit
import UniformTypeIdentifiers
#if os(macOS)
import AppKit
#else
import UIKit
#endif

// MARK: - Modèles d'affichage & État Cloud (Étape 3 : Envoi)

private enum CloudReadinessState: Equatable {
    case idle
    case checking
    case ready
    case missingFolder
    case missingShare
    case offline
}

private enum BackupUploadStatus: Equatable {
    case idle
    case preparing
    case downloadingExisting
    case merging
    case uploading(progress: Double)
    case cleaningSource
    case completed
    case failed(String)
}

private struct DistributionStudentRow: Identifiable {
    let id: String
    let student: Student?
    let studentName: String
    let copy: StudentCopy?
    let isAbsent: Bool
    let maxScore: Double

    var formattedGrade: String {
        guard !isAbsent, let grade = copy?.grade else { return "ABS" }
        return Step4DistributionView.formatFrenchNumber(grade)
    }
}

private struct GradesCSVDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.commaSeparatedText] }
    var text: String

    init(text: String = "") {
        self.text = text
    }

    init(configuration: ReadConfiguration) throws {
        if let data = configuration.file.regularFileContents,
           let content = String(data: data, encoding: .utf8) {
            self.text = content
        } else {
            self.text = ""
        }
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: Data(text.utf8))
    }
}

// MARK: - Vue Étape 3 : Envoi & Distribution

struct Step4DistributionView: View {
    @Bindable var appState: AppState
    @Binding var currentStep: Int

    private static var surfaceBackground: Color {
        #if os(macOS)
        Color(NSColor.windowBackgroundColor)
        #else
        Color(UIColor.systemGroupedBackground)
        #endif
    }

    private static var cardBackground: Color {
        #if os(macOS)
        Color(NSColor.controlBackgroundColor)
        #else
        Color(UIColor.secondarySystemGroupedBackground)
        #endif
    }

    // Vérification Cloud par élève (clé = nom normalisé)
    @State private var isCheckingCloud: Bool = false
    @State private var cloudStatesByStudentKey: [String: CloudReadinessState] = [:]
    @State private var cloudCheckSummaryError: String? = nil

    // Statut de distribution par copie & archive Backup
    @State private var distributionDone: Bool = false
    @State private var backupStatus: BackupUploadStatus = .idle
    @State private var distributionError: String? = nil
    @State private var feedbackDismissTask: Task<Void, Never>?

    // Export CSV natif
    @State private var showCSVExporter: Bool = false
    @State private var csvDocument: GradesCSVDocument = GradesCSVDocument()
    @State private var csvDefaultFilename: String = "notes.csv"

    // MARK: - Données actives

    private var activeEvaluation: Evaluation? {
        appState.currentEvaluation
    }

    private var activeMaxScore: Double {
        activeEvaluation?.maxScore ?? 20.0
    }

    private var activeClassName: String {
        if let id = appState.selectedClassId,
           let schoolClass = appState.classes.first(where: { $0.id == id }) {
            return schoolClass.name
        }
        return activeEvaluation?.className ?? ""
    }

    private var activeClassStudents: [Student] {
        appState.studentsInSelectedClass
    }

    /// Liste complète de la classe triée alphabétiquement (A → Z), avec ABS pour les élèves sans copie
    private var alphabeticalRows: [DistributionStudentRow] {
        let copies = activeEvaluation?.copies ?? []
        let sortedStudents = activeClassStudents.sorted {
            $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }

        var matchedCopyIndices = Set<Int>()
        var rows: [DistributionStudentRow] = []

        for student in sortedStudents {
            let matchingCopy = copies.first(where: { copy in
                if let sid = copy.studentId, sid == student.id { return true }
                if !copy.studentName.isEmpty,
                   copy.studentName.localizedCaseInsensitiveCompare(student.name) == .orderedSame {
                    return true
                }
                return false
            })

            if let matchingCopy {
                matchedCopyIndices.insert(matchingCopy.index)
            }

            rows.append(DistributionStudentRow(
                id: "student-\(student.id)-\(student.name)",
                student: student,
                studentName: student.name,
                copy: matchingCopy,
                isAbsent: matchingCopy == nil,
                maxScore: activeMaxScore
            ))
        }

        // Sécurité si une copie identifiée n'appartient pas à la liste chargée de la classe
        let orphanCopies = copies
            .filter { !matchedCopyIndices.contains($0.index) && $0.isIdentified }
            .sorted {
                $0.studentName.localizedCaseInsensitiveCompare($1.studentName) == .orderedAscending
            }

        for copy in orphanCopies {
            rows.append(DistributionStudentRow(
                id: "copy-\(copy.index)",
                student: nil,
                studentName: copy.studentName.isEmpty ? "Copie #\(copy.index)" : copy.studentName,
                copy: copy,
                isAbsent: false,
                maxScore: activeMaxScore
            ))
        }

        return rows.sorted {
            $0.studentName.localizedCaseInsensitiveCompare($1.studentName) == .orderedAscending
        }
    }

    // MARK: - Statistiques KPI

    private var gradedValues: [Double] {
        alphabeticalRows.compactMap { row in
            guard !row.isAbsent else { return nil }
            return row.copy?.grade
        }
    }

    private var presentCount: Int {
        alphabeticalRows.filter { !$0.isAbsent }.count
    }

    private var absentCount: Int {
        alphabeticalRows.filter { $0.isAbsent }.count
    }

    private var computedAverage: Double? {
        guard !gradedValues.isEmpty else { return nil }
        return gradedValues.reduce(0, +) / Double(gradedValues.count)
    }

    private var highestGrade: Double? {
        gradedValues.max()
    }

    private var lowestGrade: Double? {
        gradedValues.min()
    }

    private var readyCloudCount: Int {
        alphabeticalRows.filter { !$0.isAbsent && readiness(for: $0) == .ready }.count
    }

    // MARK: - Body

    var body: some View {
        ScrollView {
            VStack(spacing: 20) {
                contextHeaderStrip

                if let feedback = appState.step3CopyFeedback {
                    feedbackBanner(message: feedback)
                        .transition(.move(edge: .top).combined(with: .opacity))
                }

                if let errorMsg = distributionError {
                    errorBanner(message: errorMsg)
                        .transition(.move(edge: .top).combined(with: .opacity))
                }

                if distributionDone {
                    distributionCompletedBanner
                        .transition(.scale(scale: 0.98).combined(with: .opacity))
                }

                kpiCardsRow

                notesAndCloudTableCard
            }
            .padding(24)
            .frame(maxWidth: 1120)
            .frame(maxWidth: .infinity)
        }
        .background(Self.surfaceBackground)
        .task {
            syncToolbarEligibility()
            await performCloudPreCheck()
        }
        .onChange(of: appState.selectedClassId) { _, _ in
            Task {
                syncToolbarEligibility()
                await performCloudPreCheck()
            }
        }
        .onChange(of: appState.currentEvaluation?.copies.count ?? 0) { _, _ in
            syncToolbarEligibility()
        }
        .onChange(of: appState.triggerStep3CopyGrades) { _, _ in
            copyGradesOnlyToClipboard()
        }
        .onChange(of: appState.triggerStep3CopyStudentsAndGrades) { _, _ in
            copyStudentsAndGradesToClipboard()
        }
        .onChange(of: appState.triggerStep3ExportCSV) { _, _ in
            prepareAndOpenCSVExport()
        }
        .onChange(of: appState.triggerDistributeStep3) { _, _ in
            Task {
                await startDistribution()
            }
        }
        .fileExporter(
            isPresented: $showCSVExporter,
            document: csvDocument,
            contentType: .commaSeparatedText,
            defaultFilename: csvDefaultFilename
        ) { result in
            switch result {
            case .success:
                showTransientFeedback(appState.t(.csvExportSaved))
            case .failure(let error):
                showTransientFeedback("Erreur export : \(error.localizedDescription)")
            }
        }
    }

    // MARK: - En-tête contextuel (Titre d'évaluation + Statut global Cloud)

    private var contextHeaderStrip: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text(activeEvaluation?.title ?? appState.t(.evaluationLabel))
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundColor(.primary)

                    Text(activeClassName)
                        .font(.system(size: 11, weight: .bold))
                        .foregroundColor(Color(hex: "3B82F6"))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color(hex: "3B82F6").opacity(0.12))
                        .clipShape(Capsule())
                }

                Text(String(format: appState.t(.distSummaryFmt), alphabeticalRows.count, presentCount, absentCount))
                    .font(.system(size: 12))
                    .foregroundColor(.secondary)
            }

            Spacer()

            cloudGlobalSummaryPill
        }
    }

    private var missingFolderCount: Int {
        alphabeticalRows.filter { !$0.isAbsent && readiness(for: $0) == .missingFolder }.count
    }

    private var cloudGlobalSummaryPill: some View {
        HStack(spacing: 8) {
            if backupStatus != .idle {
                backupStatusPillContent
            } else if isCheckingCloud {
                ProgressView()
                    .controlSize(.mini)
                Text(appState.t(.verifyingDots))
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(.secondary)
            } else if !appState.isOnline {
                Image(systemName: "icloud.slash.fill")
                    .foregroundColor(.orange)
                Text(appState.t(.statusOffline))
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(.orange)
            } else if missingFolderCount > 0 {
                Image(systemName: "folder.badge.plus")
                    .foregroundColor(Color(hex: "F59E0B"))
                Text(String(format: appState.t(.missingFoldersFmt), missingFolderCount))
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(Color(hex: "D97706"))
            } else {
                Image(systemName: "archivebox")
                    .foregroundColor(.secondary)
                Text(appState.t(.backupReady))
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(.secondary)
            }

            if backupStatus == .idle || matchesRetryableBackupFailure {
                Button {
                    Task { await performCloudPreCheck() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 11, weight: .semibold))
                }
                .buttonStyle(.plain)
                .foregroundColor(.secondary)
                .disabled(isCheckingCloud || appState.isDistributingStep3)
                .help(appState.t(.recheckCloudFoldersHelp))
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(Self.cardBackground)
        .cornerRadius(10)
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(Color.primary.opacity(0.08), lineWidth: 1)
        )
    }

    private var matchesRetryableBackupFailure: Bool {
        if case .failed = backupStatus { return true }
        return false
    }

    @ViewBuilder
    private var backupStatusPillContent: some View {
        switch backupStatus {
        case .idle:
            EmptyView()
        case .preparing:
            ProgressView()
                .controlSize(.mini)
            Text(appState.t(.preparingBackupDots))
                .font(.system(size: 12, weight: .medium))
                .foregroundColor(.secondary)
        case .downloadingExisting:
            ProgressView()
                .controlSize(.mini)
            Text(appState.t(.fetchingBackupDots))
                .font(.system(size: 12, weight: .medium))
                .foregroundColor(.secondary)
        case .merging:
            ProgressView()
                .controlSize(.mini)
            Text(appState.t(.mergingBackupDots))
                .font(.system(size: 12, weight: .medium))
                .foregroundColor(.secondary)
        case .uploading(let progress):
            ProgressView(value: min(max(progress, 0.0), 1.0))
                .progressViewStyle(.linear)
                .tint(Color(hex: "3B82F6"))
                .frame(width: 72)
            Text("Backup \(Int((progress * 100).rounded()))%")
                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                .foregroundColor(Color(hex: "3B82F6"))
        case .cleaningSource:
            ProgressView()
                .controlSize(.mini)
            Text(appState.t(.cleaningDots))
                .font(.system(size: 12, weight: .medium))
                .foregroundColor(.secondary)
        case .completed:
            Image(systemName: "checkmark.icloud.fill")
                .foregroundColor(Color(hex: "10B981"))
            Text(appState.t(.backupArchived))
                .font(.system(size: 12, weight: .semibold))
                .foregroundColor(Color(hex: "10B981"))
        case .failed(let message):
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundColor(.red)
            Text(appState.t(.backupFailed))
                .font(.system(size: 12, weight: .semibold))
                .foregroundColor(.red)
                .help(message)
        }
    }

    // MARK: - Bannières de retour utilisateur

    private func feedbackBanner(message: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "checkmark.circle.fill")
                .foregroundColor(Color(hex: "10B981"))
            Text(message)
                .font(.system(size: 13, weight: .medium))
                .foregroundColor(.primary)
            Spacer()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Color(hex: "10B981").opacity(0.10))
        .cornerRadius(10)
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(Color(hex: "10B981").opacity(0.28), lineWidth: 1)
        )
    }

    private func errorBanner(message: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundColor(.red)
            Text(message)
                .font(.system(size: 13, weight: .medium))
                .foregroundColor(.primary)
            Spacer()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Color.red.opacity(0.10))
        .cornerRadius(10)
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(Color.red.opacity(0.28), lineWidth: 1)
        )
    }

    private var distributionCompletedBanner: some View {
        HStack(spacing: 12) {
            Image(systemName: "checkmark.seal.fill")
                .font(.system(size: 20))
                .foregroundColor(Color(hex: "10B981"))

            VStack(alignment: .leading, spacing: 2) {
                Text(appState.t(.distributionComplete))
                    .font(.system(size: 14, weight: .bold))
                    .foregroundColor(.primary)
                Text(String(format: appState.t(.distCompleteDetailFmt), presentCount, absentCount))
                    .font(.system(size: 12))
                    .foregroundColor(.secondary)
            }

            Spacer()
        }
        .padding(14)
        .background(Color(hex: "10B981").opacity(0.10))
        .cornerRadius(12)
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(Color(hex: "10B981").opacity(0.30), lineWidth: 1)
        )
    }

    // MARK: - Cartes KPI

    private var kpiCardsRow: some View {
        HStack(spacing: 16) {
            kpiCard(
                title: appState.t(.copiesProcessedLabel),
                value: "\(presentCount) / \(alphabeticalRows.count)",
                subtitle: absentCount > 0 ? "\(absentCount) \(appState.t(.statusAbsent).lowercased()) (ABS)" : appState.t(.fullClassLabel),
                icon: "doc.on.doc.fill",
                color: Color(hex: "3B82F6")
            )

            kpiCard(
                title: appState.t(.calculatedAverageLabel),
                value: computedAverage.map { "\(Self.formatFrenchNumber($0)) / \(Self.formatFrenchNumber(activeMaxScore))" } ?? "—",
                subtitle: "Sur \(gradedValues.count) note(s)",
                icon: "chart.bar.fill",
                color: Color(hex: "10B981")
            )

            kpiCard(
                title: "Note la plus haute",
                value: highestGrade.map { "\(Self.formatFrenchNumber($0)) / \(Self.formatFrenchNumber(activeMaxScore))" } ?? "—",
                subtitle: lowestGrade.map { "Plus basse : \(Self.formatFrenchNumber($0))" } ?? "",
                icon: "star.fill",
                color: Color(hex: "F59E0B")
            )
        }
    }

    private func kpiCard(title: String, value: String, subtitle: String, icon: String, color: Color) -> some View {
        HStack(spacing: 14) {
            ZStack {
                RoundedRectangle(cornerRadius: 12)
                    .fill(color.opacity(0.12))
                    .frame(width: 44, height: 44)
                Image(systemName: icon)
                    .font(.system(size: 18))
                    .foregroundColor(color)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 12))
                    .foregroundColor(.secondary)
                Text(value)
                    .font(.system(size: 20, weight: .bold, design: .rounded))
                    .foregroundColor(.primary)
                if !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                }
            }

            Spacer()
        }
        .padding(16)
        .frame(maxWidth: .infinity)
        .background(Self.cardBackground)
        .cornerRadius(14)
        .overlay(
            RoundedRectangle(cornerRadius: 14)
                .stroke(Color.primary.opacity(0.06), lineWidth: 1)
        )
    }

    // MARK: - Tableau récapitulatif complet (A → Z, sans Pages)

    private var notesAndCloudTableCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(appState.t(.classSummaryAZ))
                    .font(.system(size: 15, weight: .semibold))
                Spacer()
                if let errorText = cloudCheckSummaryError {
                    Text(errorText)
                        .font(.system(size: 11))
                        .foregroundColor(.orange)
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 14)

            Divider()

            // En-tête de colonnes : Élève | Note | Statut Cloud
            HStack(spacing: 12) {
                Text(appState.t(.studentColHeader))
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text(appState.t(.gradeLabel))
                    .frame(width: 110, alignment: .center)
                Text(appState.t(.cloudStatusHeader))
                    .frame(width: 210, alignment: .trailing)
            }
            .font(.system(size: 11, weight: .semibold))
            .foregroundColor(.secondary)
            .textCase(.uppercase)
            .padding(.horizontal, 18)
            .padding(.vertical, 10)
            .background(Color.primary.opacity(0.03))

            Divider()

            if alphabeticalRows.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "person.3")
                        .font(.system(size: 28))
                        .foregroundColor(.secondary.opacity(0.5))
                    Text(appState.t(.noStudentInClass))
                        .font(.system(size: 14, weight: .medium))
                        .foregroundColor(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 40)
            } else {
                LazyVStack(spacing: 0) {
                    ForEach(Array(alphabeticalRows.enumerated()), id: \.element.id) { idx, row in
                        distributionRowView(row: row, isEven: idx.isMultiple(of: 2))
                        if idx < alphabeticalRows.count - 1 {
                            Divider()
                                .padding(.leading, 18)
                        }
                    }
                }
            }
        }
        .background(Self.cardBackground)
        .cornerRadius(14)
        .overlay(
            RoundedRectangle(cornerRadius: 14)
                .stroke(Color.primary.opacity(0.06), lineWidth: 1)
        )
    }

    private func distributionRowView(row: DistributionStudentRow, isEven: Bool) -> some View {
        HStack(spacing: 12) {
            // Colonne 1 : Élève
            HStack(spacing: 10) {
                if let copy = row.copy {
                    Text(String(format: "#%02d", copy.index))
                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                        .foregroundColor(.secondary)
                        .frame(width: 34, height: 24)
                        .background(Color.primary.opacity(0.05))
                        .cornerRadius(6)
                } else {
                    Text("—")
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundColor(.secondary.opacity(0.6))
                        .frame(width: 34, height: 24)
                        .background(Color.primary.opacity(0.03))
                        .cornerRadius(6)
                }

                Text(row.studentName)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundColor(row.isAbsent ? .secondary : .primary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            // Colonne 2 : Note ou ABS
            gradeCellView(for: row)
                .frame(width: 110, alignment: .center)

            // Colonne 3 : Statut Cloud / Progression d'upload
            cloudStatusCellView(for: row)
                .frame(width: 210, alignment: .trailing)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
        .background(isEven ? Color.clear : Color.primary.opacity(0.015))
    }

    @ViewBuilder
    private func gradeCellView(for row: DistributionStudentRow) -> some View {
        if row.isAbsent {
            Text(appState.t(.absShort))
                .font(.system(size: 12, weight: .bold, design: .rounded))
                .foregroundColor(Color(hex: "EF4444"))
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(Color(hex: "EF4444").opacity(0.10))
                .clipShape(Capsule())
        } else if let grade = row.copy?.grade {
            HStack(alignment: .firstTextBaseline, spacing: 2) {
                Text(Self.formatFrenchNumber(grade))
                    .font(.system(size: 14, weight: .bold, design: .rounded))
                    .foregroundColor(.primary)
                Text("/\(Self.formatFrenchNumber(row.maxScore))")
                    .font(.system(size: 11, weight: .medium, design: .rounded))
                    .foregroundColor(.secondary)
            }
        } else {
            Text(appState.t(.notGraded))
                .font(.system(size: 12))
                .foregroundColor(.orange)
        }
    }

    @ViewBuilder
    private func cloudStatusCellView(for row: DistributionStudentRow) -> some View {
        if row.isAbsent {
            HStack(spacing: 5) {
                Image(systemName: "minus.circle")
                    .font(.system(size: 12))
                Text(appState.t(.noCopy))
                    .font(.system(size: 12))
            }
            .foregroundColor(.secondary.opacity(0.75))
        } else if let copy = row.copy {
            switch copy.cloudSyncStatus {
            case .uploading(let progress):
                HStack(spacing: 8) {
                    ProgressView(value: min(max(progress, 0.0), 1.0))
                        .progressViewStyle(.linear)
                        .tint(Color(hex: "3B82F6"))
                        .frame(width: 96)
                    Text("\(Int((progress * 100).rounded()))%")
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundColor(Color(hex: "3B82F6"))
                        .frame(width: 34, alignment: .trailing)
                }

            case .synced:
                HStack(spacing: 5) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 14))
                    Text(appState.t(.statusSent))
                        .font(.system(size: 12, weight: .semibold))
                }
                .foregroundColor(Color(hex: "10B981"))

            case .failed(let error):
                HStack(spacing: 5) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 13))
                    Text(appState.t(.statusFailed))
                        .font(.system(size: 12, weight: .semibold))
                }
                .foregroundColor(.red)
                .help(error)

            case .idle:
                readinessBadge(readiness(for: row))
            }
        }
    }

    @ViewBuilder
    private func readinessBadge(_ state: CloudReadinessState) -> some View {
        switch state {
        case .idle, .checking:
            HStack(spacing: 6) {
                ProgressView()
                    .controlSize(.mini)
                Text(appState.t(.verifShort))
                    .font(.system(size: 12))
                    .foregroundColor(.secondary)
            }
        case .ready:
            HStack(spacing: 5) {
                Image(systemName: "checkmark.icloud.fill")
                    .font(.system(size: 15))
                Text(appState.t(.statusReady))
                    .font(.system(size: 12, weight: .semibold))
            }
            .foregroundColor(Color(hex: "10B981"))
            .help(appState.t(.cloudReadyHelp))
        case .missingFolder:
            HStack(spacing: 5) {
                Image(systemName: "exclamationmark.icloud.fill")
                    .font(.system(size: 15))
                Text(appState.t(.folderToCreate))
                    .font(.system(size: 12, weight: .medium))
            }
            .foregroundColor(Color(hex: "F59E0B"))
            .help(appState.t(.studentFolderNotFoundHelp))
        case .missingShare:
            HStack(spacing: 5) {
                Image(systemName: "exclamationmark.icloud.fill")
                    .font(.system(size: 15))
                Text(appState.t(.shareInactive))
                    .font(.system(size: 12, weight: .medium))
            }
            .foregroundColor(Color(hex: "F59E0B"))
            .help(appState.t(.shareLinkMissingHelp))
        case .offline:
            HStack(spacing: 5) {
                Image(systemName: "icloud.slash.fill")
                    .font(.system(size: 14))
                Text(appState.t(.statusOffline))
                    .font(.system(size: 12, weight: .medium))
            }
            .foregroundColor(.secondary)
            .help(appState.t(.internetOrCloudRequiredHelp))
        }
    }

    // MARK: - État Toolbar

    private func syncToolbarEligibility() {
        let copies = activeEvaluation?.copies ?? []
        let allSynced = !copies.isEmpty && copies.allSatisfy {
            if case .synced = $0.cloudSyncStatus { return true }
            return false
        }
        let isFullyCompleted = allSynced && backupStatus == .completed
        distributionDone = isFullyCompleted
        appState.isDistributionCompletedStep3 = isFullyCompleted
        appState.canDistributeStep3 = !copies.isEmpty && !isFullyCompleted
    }

    // MARK: - Pré-vérification Cloud (En ligne + Dossier élève + Partage actif)

    private func normalizedKey(for studentName: String) -> String {
        Student.sanitizeFolderName(studentName).lowercased()
    }

    private func readiness(for row: DistributionStudentRow) -> CloudReadinessState {
        let key = normalizedKey(for: row.studentName)
        return cloudStatesByStudentKey[key] ?? (isCheckingCloud ? .checking : .idle)
    }

    private func performCloudPreCheck() async {
        let rows = alphabeticalRows.filter { !$0.isAbsent }
        guard !rows.isEmpty else { return }

        await MainActor.run {
            isCheckingCloud = true
            cloudCheckSummaryError = nil
            for row in rows {
                cloudStatesByStudentKey[normalizedKey(for: row.studentName)] = .checking
            }
        }

        let provider = appState.storageManager.activeProvider
        let hasCloudProvider = !(provider is LocalStorageProvider)

        guard appState.isOnline, hasCloudProvider else {
            await MainActor.run {
                for row in rows {
                    cloudStatesByStudentKey[normalizedKey(for: row.studentName)] = .offline
                }
                isCheckingCloud = false
            }
            return
        }

        // 1 seul appel batch sur Evaluations/Eleves/<Classe> au lieu de N requêtes
        let classFolderPath = "Evaluations/Eleves/\(Student.sanitizeFolderName(activeClassName))"
        var existingFolderNames = Set<String>()
        var listingError: String? = nil

        do {
            let items = try await provider.listContents(at: classFolderPath)
            existingFolderNames = Set(
                items.filter { $0.isDirectory }.map { $0.name.lowercased() }
            )
        } catch {
            listingError = "Impossible de lister le dossier \(activeClassName)"
        }

        await MainActor.run {
            cloudCheckSummaryError = listingError
            for row in rows {
                let key = normalizedKey(for: row.studentName)
                if listingError != nil {
                    cloudStatesByStudentKey[key] = .missingFolder
                    continue
                }
                let expectedFolder = (row.student?.folderName ?? Student.sanitizeFolderName(row.studentName)).lowercased()
                let folderExists = existingFolderNames.contains(expectedFolder)
                let shareActive = !(row.student?.urlDropbox.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)

                if !folderExists {
                    cloudStatesByStudentKey[key] = .missingFolder
                } else if !shareActive {
                    cloudStatesByStudentKey[key] = .missingShare
                } else {
                    cloudStatesByStudentKey[key] = .ready
                }
            }
            isCheckingCloud = false
        }
    }

    // MARK: - Distribution des copies (Découpage, Upload réel, Backup & Nettoyage)

    private func resolveStudent(for copy: StudentCopy) -> Student? {
        if let sid = copy.studentId,
           let matchedById = appState.students.first(where: { $0.id == sid }) {
            return matchedById
        }
        let trimmedName = copy.studentName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else { return nil }
        if let inClass = activeClassStudents.first(where: {
            $0.name.localizedCaseInsensitiveCompare(trimmedName) == .orderedSame
        }) {
            return inClass
        }
        return appState.students.first(where: {
            $0.name.localizedCaseInsensitiveCompare(trimmedName) == .orderedSame
        })
    }

    private func resolveSourcePDFURL(for evaluation: Evaluation) -> URL? {
        if let directURL = evaluation.sourcePDFURL,
           FileManager.default.fileExists(atPath: directURL.path) {
            return directURL
        }
        if let scanPath = evaluation.sourceScanPath {
            let localURL = appState.storageManager.localURL(for: scanPath)
            if FileManager.default.fileExists(atPath: localURL.path) {
                return localURL
            }
        }
        return evaluation.sourcePDFURL
    }

    private func startDistribution() async {
        guard !appState.isDistributingStep3,
              let evaluation = appState.currentEvaluation,
              !evaluation.copies.isEmpty else {
            return
        }

        let provider = appState.storageManager.activeProvider
        if !(provider is LocalStorageProvider), !appState.isOnline {
            await MainActor.run {
                distributionError = "Connexion Internet requise pour distribuer les copies."
            }
            return
        }

        guard let sourceURL = resolveSourcePDFURL(for: evaluation) else {
            await MainActor.run {
                distributionError = appState.t(.sourcePdfNotFoundError)
            }
            return
        }

        await MainActor.run {
            appState.isDistributingStep3 = true
            appState.isDistributionCompletedStep3 = false
            distributionDone = false
            distributionError = nil
        }

        defer {
            Task { @MainActor in
                appState.isDistributingStep3 = false
                syncToolbarEligibility()
            }
        }

        let isAccessing = sourceURL.startAccessingSecurityScopedResource()
        defer {
            if isAccessing { sourceURL.stopAccessingSecurityScopedResource() }
        }

        let rawSourceDoc: PDFDocument
        do {
            rawSourceDoc = try PDFEngine.shared.loadDocument(from: sourceURL)
        } catch {
            await MainActor.run {
                distributionError = "Impossible d'ouvrir le PDF source : \(error.localizedDescription)"
            }
            return
        }

        let scanRelativePath = resolveScanRelativePath(for: evaluation, sourceURL: sourceURL)
        let scanRawFileName = scanRelativePath.map { URL(fileURLWithPath: $0).lastPathComponent }
        let sidecar: ScanAnnotationSidecar? = if let scanRawFileName, !scanRawFileName.isEmpty {
            await appState.storageManager.loadAnnotationSidecar(for: scanRawFileName)
        } else {
            nil
        }

        let sourceDoc: PDFDocument
        let effectiveSourceURL: URL
        var tempFlattenedURL: URL?
        defer {
            if let tempFlattenedURL {
                try? FileManager.default.removeItem(at: tempFlattenedURL)
            }
        }

        if let sidecar, !sidecar.isEmpty {
            let flattenedURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("droopies_flattened_\(UUID().uuidString).pdf")
            do {
                let sm = appState.storageManager
                let flattenedDoc = try await Task.detached(priority: .userInitiated) {
                    try PDFEngine.shared.flattenAnnotations(
                        onto: rawSourceDoc,
                        sidecar: sidecar,
                        outputURL: flattenedURL,
                        stickerDataLoader: { stamp in sm.stickerImageData(for: stamp) }
                    )
                }.value
                sourceDoc = flattenedDoc
                effectiveSourceURL = flattenedURL
                tempFlattenedURL = flattenedURL
            } catch {
                await MainActor.run {
                    distributionError = "Impossible d'aplatir les annotations sur le PDF : \(error.localizedDescription)"
                }
                return
            }
        } else {
            sourceDoc = rawSourceDoc
            effectiveSourceURL = sourceURL
        }

        try? await appState.storageManager.ensureSourceFolderStructure()

        let evalDateString = evaluation.formattedDate
        let evalTitle = evaluation.title.isEmpty ? appState.t(.evaluationLabel) : evaluation.title
        let fallbackClass = activeClassName.isEmpty ? evaluation.className : activeClassName
        var failedCount = 0

        // 1. Découpage et upload élève par élève (en ignorant les copies déjà .synced lors d'une reprise)
        for idx in evaluation.copies.indices {
            let currentCopy = await MainActor.run { appState.currentEvaluation?.copies[idx] } ?? evaluation.copies[idx]
            if case .synced = currentCopy.cloudSyncStatus {
                continue
            }

            let matchedStudent = resolveStudent(for: currentCopy)
            let targetClass = (matchedStudent?.classe.isEmpty == false ? matchedStudent!.classe : fallbackClass)
            let classFolderName = Student.sanitizeFolderName(targetClass)
            let studentFolderName = matchedStudent?.folderName ?? Student.sanitizeFolderName(currentCopy.studentName)
            let remoteFileName = currentCopy.formattedFileName(
                dateString: evalDateString,
                className: targetClass,
                evaluationTitle: evalTitle
            )
            let studentFolderPath = "Evaluations/Eleves/\(classFolderName)/\(studentFolderName)"
            let remoteFilePath = "\(studentFolderPath)/\(remoteFileName)"

            await MainActor.run {
                appState.currentEvaluation?.copies[idx].cloudSyncStatus = .uploading(progress: 0.05)
            }

            let tempSliceURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("droopies_slice_\(UUID().uuidString).pdf")
            defer {
                try? FileManager.default.removeItem(at: tempSliceURL)
            }

            do {
                let pageStart = currentCopy.pageStart
                let pageEnd = currentCopy.pageEnd
                try await Task.detached(priority: .userInitiated) {
                    guard let sliceDoc = PDFEngine.shared.extractSlice(from: sourceDoc, pageStart: pageStart, pageEnd: pageEnd) else {
                        throw PDFEngineError.emptyDocument
                    }
                    try PDFEngine.shared.saveDocument(sliceDoc, to: tempSliceURL)
                }.value

                await MainActor.run {
                    appState.currentEvaluation?.copies[idx].cloudSyncStatus = .uploading(progress: 0.15)
                }

                let studentKey = normalizedKey(for: currentCopy.studentName)
                if cloudStatesByStudentKey[studentKey] != .ready {
                    try await provider.createDirectory(at: studentFolderPath)
                }

                _ = try await provider.uploadFile(localURL: tempSliceURL, remotePath: remoteFilePath) { fraction in
                    let scaled = min(0.99, 0.15 + (fraction * 0.85))
                    Task { @MainActor in
                        appState.currentEvaluation?.copies[idx].cloudSyncStatus = .uploading(progress: scaled)
                    }
                }

                await MainActor.run {
                    appState.currentEvaluation?.copies[idx].cloudSyncStatus = .synced
                    if cloudStatesByStudentKey[studentKey] == .missingFolder {
                        cloudStatesByStudentKey[studentKey] = (matchedStudent?.urlDropbox.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
                            ? .missingShare
                            : .ready
                    }
                }
            } catch {
                failedCount += 1
                await MainActor.run {
                    appState.currentEvaluation?.copies[idx].cloudSyncStatus = .failed(error: error.localizedDescription)
                }
            }
        }

        if failedCount > 0 {
            await MainActor.run {
                distributionError = String(format: appState.t(.failedCopiesRetryFmt), failedCount)
            }
            return
        }

        // 2. Archivage complet dans Evaluations/Backup (avec progression compacte dans la pilule en haut à droite)
        do {
            try await archiveBackupPDF(
                evaluation: evaluation,
                sourceURL: effectiveSourceURL,
                sourceDoc: sourceDoc,
                provider: provider
            )
        } catch {
            await MainActor.run {
                backupStatus = .failed(error.localizedDescription)
                distributionError = String(format: appState.t(.backupArchiveFailedFmt), error.localizedDescription)
            }
            return
        }

        // 3. Suppression du PDF source dans Evaluations/A corriger, de ses métadonnées JSON et de sa miniature
        if let scanRelativePath = resolveScanRelativePath(for: evaluation, sourceURL: sourceURL) {
            await MainActor.run {
                backupStatus = .cleaningSource
            }
            await appState.removeDistributedScan(relativePath: scanRelativePath)
        }

        await MainActor.run {
            backupStatus = .completed
            distributionDone = true
            appState.isDistributionCompletedStep3 = true
            appState.canDistributeStep3 = false
        }
    }

    private func archiveBackupPDF(
        evaluation: Evaluation,
        sourceURL: URL,
        sourceDoc: PDFDocument,
        provider: StorageProvider
    ) async throws {
        await MainActor.run {
            backupStatus = .preparing
        }

        try await provider.createDirectory(at: "Evaluations/Backup")

        let backupName = evaluation.backupFileName
        let remoteBackupPath = "Evaluations/Backup/\(backupName)"
        let tempBackupURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("droopies_backup_\(UUID().uuidString).pdf")
        defer {
            try? FileManager.default.removeItem(at: tempBackupURL)
        }

        if evaluation.isCatchUp,
           let existingName = evaluation.existingBackupFileName,
           !existingName.isEmpty {
            let remoteExistingPath = "Evaluations/Backup/\(existingName)"
            let existsRemote = (try? await provider.itemExists(at: remoteExistingPath)) ?? false

            if existsRemote {
                await MainActor.run {
                    backupStatus = .downloadingExisting
                }
                try await provider.downloadFile(remotePath: remoteExistingPath, to: tempBackupURL)

                await MainActor.run {
                    backupStatus = .merging
                }
                let tempSourceCopyURL = FileManager.default.temporaryDirectory
                    .appendingPathComponent("droopies_backup_src_\(UUID().uuidString).pdf")
                defer {
                    try? FileManager.default.removeItem(at: tempSourceCopyURL)
                }

                try await Task.detached(priority: .userInitiated) {
                    if (try? FileManager.default.copyItem(at: sourceURL, to: tempSourceCopyURL)) == nil {
                        try PDFEngine.shared.saveDocument(sourceDoc, to: tempSourceCopyURL)
                    }
                    try PDFEngine.shared.appendAndSave(from: tempSourceCopyURL, to: tempBackupURL)
                }.value
            } else {
                try await prepareBackupUploadFile(sourceURL: sourceURL, sourceDoc: sourceDoc, destinationURL: tempBackupURL)
            }
        } else {
            try await prepareBackupUploadFile(sourceURL: sourceURL, sourceDoc: sourceDoc, destinationURL: tempBackupURL)
        }

        await MainActor.run {
            backupStatus = .uploading(progress: 0.0)
        }

        _ = try await provider.uploadFile(localURL: tempBackupURL, remotePath: remoteBackupPath) { fraction in
            let capped = min(0.99, max(0.0, fraction))
            Task { @MainActor in
                backupStatus = .uploading(progress: capped)
            }
        }
    }

    private func prepareBackupUploadFile(
        sourceURL: URL,
        sourceDoc: PDFDocument,
        destinationURL: URL
    ) async throws {
        try await Task.detached(priority: .userInitiated) {
            if FileManager.default.fileExists(atPath: destinationURL.path) {
                try? FileManager.default.removeItem(at: destinationURL)
            }
            if (try? FileManager.default.copyItem(at: sourceURL, to: destinationURL)) == nil {
                try PDFEngine.shared.saveDocument(sourceDoc, to: destinationURL)
            }
        }.value
    }

    private func resolveScanRelativePath(for evaluation: Evaluation, sourceURL: URL) -> String? {
        if let explicitPath = evaluation.sourceScanPath, !explicitPath.isEmpty {
            return explicitPath
        }
        let scansFolderMarker = "/Evaluations/A corriger/"
        if let range = sourceURL.path.range(of: scansFolderMarker) {
            let fileName = String(sourceURL.path[range.upperBound...])
            if !fileName.isEmpty {
                return "Evaluations/A corriger/\(fileName)"
            }
        }
        return nil
    }

    // MARK: - Presse-papier Riche (HTML + Texte tabulé) & Export CSV

    private func copyGradesOnlyToClipboard() {
        let rows = alphabeticalRows
        guard !rows.isEmpty else { return }

        let plainText = rows.map(\.formattedGrade).joined(separator: "\n")
        let htmlRows = rows.map { row in
            "<tr><td>\(escapeHTML(row.formattedGrade))</td></tr>"
        }.joined()
        let html = "<table><tbody>\(htmlRows)</tbody></table>"

        writeRichClipboard(html: html, plainText: plainText)
        showTransientFeedback(String(format: appState.t(.gradesCopiedToastFmt), rows.count))
    }

    private func copyStudentsAndGradesToClipboard() {
        let rows = alphabeticalRows
        guard !rows.isEmpty else { return }

        let plainLines = ["\(appState.t(.studentLabel))\t\(appState.t(.gradeColumnHeader))"] + rows.map { "\($0.studentName)\t\($0.formattedGrade)" }
        let plainText = plainLines.joined(separator: "\n")

        let htmlBody = rows.map { row in
            "<tr><td>\(escapeHTML(row.studentName))</td><td>\(escapeHTML(row.formattedGrade))</td></tr>"
        }.joined()
        let html = "<table><thead><tr><th>\(escapeHTML(appState.t(.studentLabel)))</th><th>\(escapeHTML(appState.t(.gradeColumnHeader)))</th></tr></thead><tbody>\(htmlBody)</tbody></table>"

        writeRichClipboard(html: html, plainText: plainText)
        showTransientFeedback(appState.t(.richTableCopiedToast))
    }

    private func prepareAndOpenCSVExport() {
        let rows = alphabeticalRows
        let csvLines = ["\(appState.t(.studentLabel));\(appState.t(.gradeColumnHeader))"] + rows.map { row in
            "\(escapeCSV(row.studentName));\(escapeCSV(row.formattedGrade))"
        }
        // BOM UTF-8 pour ouverture directe avec accents corrects dans Excel / Numbers
        csvDocument = GradesCSVDocument(text: "\u{FEFF}" + csvLines.joined(separator: "\r\n"))

        let cleanTitle = (activeEvaluation?.title ?? "evaluation")
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: " ", with: "_")
        let cleanClass = activeClassName.replacingOccurrences(of: " ", with: "_")
        csvDefaultFilename = "Notes_\(cleanClass)_\(cleanTitle).csv"
        showCSVExporter = true
    }

    private func writeRichClipboard(html: String, plainText: String) {
        #if os(macOS)
        let pb = NSPasteboard.general
        pb.clearContents()
        let item = NSPasteboardItem()
        if let htmlData = html.data(using: .utf8) {
            item.setData(htmlData, forType: .html)
        }
        item.setString(plainText, forType: .string)
        pb.writeObjects([item])
        #else
        var pbItem: [String: Any] = [
            UTType.utf8PlainText.identifier: plainText
        ]
        if let htmlData = html.data(using: .utf8) {
            pbItem[UTType.html.identifier] = htmlData
        }
        UIPasteboard.general.items = [pbItem]
        #endif
    }

    private func showTransientFeedback(_ message: String) {
        feedbackDismissTask?.cancel()
        withAnimation(.easeInOut(duration: 0.2)) {
            appState.step3CopyFeedback = message
        }
        feedbackDismissTask = Task {
            try? await Task.sleep(nanoseconds: 2_400_000_000)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                withAnimation(.easeInOut(duration: 0.2)) {
                    appState.step3CopyFeedback = nil
                }
            }
        }
    }

    // MARK: - Helpers de formatage

    static func formatFrenchNumber(_ value: Double) -> String {
        let rounded = (value * 100).rounded() / 100
        if rounded.truncatingRemainder(dividingBy: 1) == 0 {
            return String(Int(rounded))
        }
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.locale = Locale(identifier: "fr_FR")
        formatter.minimumFractionDigits = 1
        formatter.maximumFractionDigits = 2
        return formatter.string(from: NSNumber(value: rounded)) ?? String(format: "%.1f", rounded).replacingOccurrences(of: ".", with: ",")
    }

    private func escapeHTML(_ text: String) -> String {
        text
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }

    private func escapeCSV(_ value: String) -> String {
        if value.contains(";") || value.contains("\"") || value.contains("\n") {
            return "\"\(value.replacingOccurrences(of: "\"", with: "\"\""))\""
        }
        return value
    }
}
