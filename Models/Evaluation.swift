//
//  Evaluation.swift
//  Dropies
//
//  Modèle représentant une évaluation (un devoir complet),
//  ses métadonnées, son barème et sa collection de copies.
//

import Foundation

public struct Evaluation: Identifiable, Hashable, Sendable {
    public var id: UUID
    public var title: String
    public var date: Date
    public var className: String
    public var maxScore: Double
    public var pagesPerCopy: Int
    public var copies: [StudentCopy]
    public var isCatchUp: Bool
    public var existingBackupFileName: String?
    public var sourcePDFURL: URL?
    public var sourceScanPath: String?

    public init(
        id: UUID = UUID(),
        title: String = "",
        date: Date = Date(),
        className: String = "",
        maxScore: Double = 20.0,
        pagesPerCopy: Int = 2,
        copies: [StudentCopy] = [],
        isCatchUp: Bool = false,
        existingBackupFileName: String? = nil,
        sourcePDFURL: URL? = nil,
        sourceScanPath: String? = nil
    ) {
        self.id = id
        self.title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        self.date = date
        self.className = className.trimmingCharacters(in: .whitespacesAndNewlines)
        self.maxScore = maxScore
        self.pagesPerCopy = max(1, pagesPerCopy)
        self.copies = copies
        self.isCatchUp = isCatchUp
        self.existingBackupFileName = existingBackupFileName
        self.sourcePDFURL = sourcePDFURL
        self.sourceScanPath = sourceScanPath
    }

    // MARK: - Formatage & Parsing de date

    public static let dateFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd"
        return df
    }()

    public var formattedDate: String {
        Self.dateFormatter.string(from: date)
    }

    /// Nom officiel de l'archive de sauvegarde : "YYYY-MM-DD - Classe - Titre.pdf"
    public var backupFileName: String {
        if let existing = existingBackupFileName, !existing.isEmpty {
            return existing
        }
        let cleanClass = Student.sanitizeFolderName(className)
        let cleanTitle = Student.sanitizeFolderName(title)
        return "\(formattedDate) - \(cleanClass) - \(cleanTitle).pdf"
    }

    /// Analyse le nom d'un fichier de sauvegarde pour en extraire la date, la classe et le titre
    /// Formats supportés : "YYYY-MM-DD - Classe - Titre.pdf", "YYYY-MM-DD_Classe_Titre.pdf", etc.
    public static func parseBackupFileName(_ filename: String) -> (date: Date?, className: String, title: String)? {
        let clean = filename.replacingOccurrences(of: ".pdf", with: "", options: .caseInsensitive)
        
        // 1. Essai avec séparateur standard " - "
        let parts = clean.components(separatedBy: " - ")
        if parts.count >= 3 {
            let dateString = parts[0].trimmingCharacters(in: .whitespaces)
            let parsedDate = dateFormatter.date(from: dateString)
            let className = parts[1].trimmingCharacters(in: .whitespaces)
            let title = parts[2...].joined(separator: " - ").trimmingCharacters(in: .whitespaces)
            return (parsedDate, className, title)
        }
        
        // 2. Essai avec séparateur "_" (ex: 2026-11-08_3e1_Devoir)
        let underscoreParts = clean.components(separatedBy: "_")
        if underscoreParts.count >= 3 {
            let dateString = underscoreParts[0].trimmingCharacters(in: .whitespaces)
            let parsedDate = dateFormatter.date(from: dateString)
            let className = underscoreParts[1].trimmingCharacters(in: .whitespaces)
            let title = underscoreParts[2...].joined(separator: "_").trimmingCharacters(in: .whitespaces)
            return (parsedDate, className, title)
        }
        
        // 3. Extraction intelligente si préfixe de date ISO YYYY-MM-DD
        if clean.count >= 10 {
            let datePrefix = String(clean.prefix(10))
            if let parsedDate = dateFormatter.date(from: datePrefix) {
                let remainder = clean.dropFirst(10).trimmingCharacters(in: CharacterSet(charactersIn: " -_"))
                let remainderParts = remainder.components(separatedBy: " - ")
                if remainderParts.count >= 2 {
                    return (parsedDate, remainderParts[0].trimmingCharacters(in: .whitespaces), remainderParts[1...].joined(separator: " - "))
                } else {
                    return (parsedDate, "", remainder)
                }
            }
        }
        
        return nil
    }

    // MARK: - Statistiques calculées

    /// Nombre total de copies découpées
    public var totalCopies: Int {
        copies.count
    }

    /// Nombre de copies identifiées avec succès
    public var identifiedCount: Int {
        copies.filter { $0.isIdentified }.count
    }

    /// Nombre de copies marquées comme absentes
    public var absentCount: Int {
        copies.filter { $0.isAbsent }.count
    }

    /// Indique si toutes les copies ont été traitées
    public var isComplete: Bool {
        totalCopies > 0 && copies.allSatisfy { $0.isIdentified || $0.isAbsent }
    }

    /// Moyenne de la classe (calculée sur les copies notées non absentes)
    public var classAverage: Double? {
        let validGrades = copies.compactMap { copy -> Double? in
            guard !copy.isAbsent, let g = copy.grade else { return nil }
            return g
        }
        guard !validGrades.isEmpty else { return nil }
        let sum = validGrades.reduce(0.0, +)
        return sum / Double(validGrades.count)
    }

    /// Note la plus basse
    public var minGrade: Double? {
        copies.compactMap { !$0.isAbsent ? $0.grade : nil }.min()
    }

    /// Note la plus haute
    public var maxGrade: Double? {
        copies.compactMap { !$0.isAbsent ? $0.grade : nil }.max()
    }

    // MARK: - Algorithme d'estimation automatique du nombre de pages

    /// Déduit le nombre de pages le plus probable pour une copie (entre 1 et 6 pages)
    /// en se basant sur un effectif de classe standard (entre 20 et 36 élèves).
    public static func estimatePagesPerCopy(totalPages: Int, expectedClassSize: Int = 28) -> Int {
        guard totalPages > 0 else { return 2 }

        var bestPageCount = 2
        var minDiff = Int.max

        for candidate in 1...6 {
            let estimatedStudents = totalPages / candidate
            if (20...36).contains(estimatedStudents) {
                let diff = abs(estimatedStudents - expectedClassSize)
                if diff < minDiff {
                    minDiff = diff
                    bestPageCount = candidate
                }
            }
        }

        return bestPageCount
    }
}

// MARK: - Métadonnées de Progression et Reprise d'une Évaluation (Configuration/evaluations.json)

public struct EvaluationMetadata: Codable, Hashable, Sendable {
    public var totalPages: Int
    public var lastViewedPage: Int // 1-based (pour reprise exacte à la réouverture)
    public var maxAnnotatedPage: Int // 1-based (pour calcul de la jauge de progression)
    public var isCompleted: Bool? // Stocké directement dans les métadonnées (sans renommer le fichier sur le Cloud)
    public var lastModified: Date

    public init(
        totalPages: Int = 0,
        lastViewedPage: Int = 1,
        maxAnnotatedPage: Int = 0,
        isCompleted: Bool? = nil,
        lastModified: Date = Date()
    ) {
        self.totalPages = max(0, totalPages)
        self.lastViewedPage = max(1, lastViewedPage)
        self.maxAnnotatedPage = max(0, maxAnnotatedPage)
        self.isCompleted = isCompleted
        self.lastModified = lastModified
    }

    /// Indique si l'évaluation est considérée comme entièrement terminée / corrigée
    public var isEffectivelyCompleted: Bool {
        if totalPages > 0 {
            return maxAnnotatedPage >= totalPages
        }
        return isCompleted == true
    }

    /// Ratio de progression normalisé de 0.0 à 1.0
    public var progressRatio: Double {
        if isEffectivelyCompleted { return 1.0 }
        guard totalPages > 0 else { return 0.0 }
        return min(1.0, max(0.0, Double(maxAnnotatedPage) / Double(totalPages)))
    }

    /// Pourcentage arrondi de 0 à 100
    public var progressPercent: Int {
        if isEffectivelyCompleted { return 100 }
        return Int((progressRatio * 100).rounded())
    }
}

// MARK: - Modèles d'Annotations Atelier (Fichier Sidecar Configuration/Annotations/*.annotations.json)

public enum StampBorderStyle: String, Codable, CaseIterable, Identifiable, Sendable {
    case none = "none"
    case cleanFrame = "cleanFrame"
    case handFrame = "handFrame"
    case handCircle = "handCircle"
    case seal = "seal"
    case underline = "underline"
    case highlight = "highlight"

    public var id: String { rawValue }

    public var displayName: String {
        localizedName(lang: .automatic)
    }

    public func localizedName(lang: AppSettings.AppLanguage) -> String {
        switch self {
        case .none: return L10n.t(.stampBorderNone, lang: lang)
        case .cleanFrame: return L10n.t(.stampBorderCleanFrame, lang: lang)
        case .handFrame: return L10n.t(.stampBorderHandFrame, lang: lang)
        case .handCircle: return L10n.t(.stampBorderHandCircle, lang: lang)
        case .seal: return L10n.t(.stampBorderSeal, lang: lang)
        case .underline: return L10n.t(.stampBorderUnderline, lang: lang)
        case .highlight: return L10n.t(.stampBorderHighlight, lang: lang)
        }
    }
}

public enum StampTextAlignment: String, Codable, CaseIterable, Identifiable, Sendable {
    case leading = "leading"
    case center = "center"
    case trailing = "trailing"

    public var id: String { rawValue }
}

public struct StampDefinition: Identifiable, Codable, Hashable, Sendable {
    public let id: String
    public let title: String
    public let icon: String
    public let bgHex: String
    public let fgHex: String
    public var fontName: String?
    public var fontSize: Double?
    public var textAlignment: StampTextAlignment?
    public var rotationDegrees: Double?
    public var borderStyle: StampBorderStyle?
    public var isFavorite: Bool?
    public var isCustom: Bool?
    /// Nom du fichier PNG si c'est un Sticker (bundle ou `Configuration/Stickers/`)
    public var stickerFileName: String?
    public var isBuiltInSticker: Bool?

    public init(
        id: String,
        title: String,
        icon: String = "",
        bgHex: String = "FFFFFF",
        fgHex: String = "EF4444",
        fontName: String? = nil,
        fontSize: Double? = nil,
        textAlignment: StampTextAlignment? = nil,
        rotationDegrees: Double? = nil,
        borderStyle: StampBorderStyle? = nil,
        isFavorite: Bool? = nil,
        isCustom: Bool? = nil,
        stickerFileName: String? = nil,
        isBuiltInSticker: Bool? = nil
    ) {
        self.id = id
        self.title = title
        self.icon = icon
        self.bgHex = bgHex
        self.fgHex = fgHex
        self.fontName = fontName
        self.fontSize = fontSize
        self.textAlignment = textAlignment
        self.rotationDegrees = rotationDegrees
        self.borderStyle = borderStyle
        self.isFavorite = isFavorite
        self.isCustom = isCustom
        self.stickerFileName = stickerFileName
        self.isBuiltInSticker = isBuiltInSticker
    }

    public var isSticker: Bool {
        !(stickerFileName ?? "").isEmpty
    }

    public var resolvedFontName: String {
        fontName ?? AnnotationFontOption.defaultFontID
    }

    public var resolvedFontSize: Double {
        fontSize ?? 15.0
    }

    public var resolvedBorderStyle: StampBorderStyle {
        borderStyle ?? .cleanFrame
    }

    public var resolvedRotation: Double {
        rotationDegrees ?? 0.0
    }

    public var resolvedAlignment: StampTextAlignment {
        textAlignment ?? .center
    }
}

public struct CustomStampsConfig: Codable, Hashable, Sendable {
    public var customStamps: [StampDefinition]
    public var favoriteIds: [String]
    public var importedStickerFiles: [String]
    public var hiddenBuiltInIds: [String]

    public init(
        customStamps: [StampDefinition] = [],
        favoriteIds: [String] = [],
        importedStickerFiles: [String] = [],
        hiddenBuiltInIds: [String] = []
    ) {
        self.customStamps = customStamps
        self.favoriteIds = favoriteIds
        self.importedStickerFiles = importedStickerFiles
        self.hiddenBuiltInIds = hiddenBuiltInIds
    }

    private enum CodingKeys: String, CodingKey {
        case customStamps
        case favoriteIds
        case importedStickerFiles
        case hiddenBuiltInIds
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.customStamps = try container.decodeIfPresent([StampDefinition].self, forKey: .customStamps) ?? []
        self.favoriteIds = try container.decodeIfPresent([String].self, forKey: .favoriteIds) ?? []
        self.importedStickerFiles = try container.decodeIfPresent([String].self, forKey: .importedStickerFiles) ?? []
        self.hiddenBuiltInIds = try container.decodeIfPresent([String].self, forKey: .hiddenBuiltInIds) ?? []
    }
}

public struct PlacedStampItem: Identifiable, Codable, Hashable, Sendable {
    public let id: UUID
    public let stamp: StampDefinition
    public var xRatio: Double // 0.0 ... 1.0 coordonnée relative à la largeur
    public var yRatio: Double // 0.0 ... 1.0 coordonnée relative à la hauteur
    public var scale: Double?
    public var rotationDegrees: Double?

    public init(
        id: UUID = UUID(),
        stamp: StampDefinition,
        xRatio: Double = 0.5,
        yRatio: Double = 0.5,
        scale: Double? = nil,
        rotationDegrees: Double? = nil
    ) {
        self.id = id
        self.stamp = stamp
        self.xRatio = xRatio
        self.yRatio = yRatio
        self.scale = scale
        self.rotationDegrees = rotationDegrees
    }

    public var resolvedScale: Double {
        max(0.45, min(2.8, scale ?? 1.0))
    }

    public var resolvedRotation: Double {
        rotationDegrees ?? stamp.resolvedRotation
    }
}

public struct AnnotationFontOption: Identifiable, Hashable, Sendable {
    public let id: String // PostScript name (ex: "HomemadeApple-Regular"), ou "system"
    public let displayName: String
    public let category: String

    public static let defaultFontID = "HomemadeApple-Regular"

    public static let allFonts: [AnnotationFontOption] = [
        // Polices manuscrites / cursives embarquées (Google Fonts)
        AnnotationFontOption(id: "HomemadeApple-Regular", displayName: "Homemade Apple", category: "Cursive"),
        AnnotationFontOption(id: "Caveat-Regular", displayName: "Caveat", category: "Manuscrite"),
        AnnotationFontOption(id: "Kalam-Regular", displayName: "Kalam", category: "Stylo bille"),
        AnnotationFontOption(id: "DancingScript-Regular", displayName: "Dancing Script", category: "Cursive"),
        AnnotationFontOption(id: "PatrickHand-Regular", displayName: "Patrick Hand", category: "Manuscrite"),
        // Polices manuscrites natives Apple (macOS + iPadOS)
        AnnotationFontOption(id: "Noteworthy-Light", displayName: "Noteworthy Fin", category: "Stylo"),
        AnnotationFontOption(id: "Noteworthy-Bold", displayName: "Noteworthy Gras", category: "Feutre"),
        AnnotationFontOption(id: "BradleyHandITCTT-Bold", displayName: "Bradley Hand", category: "Feutre"),
        AnnotationFontOption(id: "MarkerFelt-Thin", displayName: "Marker Felt Fin", category: "Marqueur"),
        AnnotationFontOption(id: "MarkerFelt-Wide", displayName: "Marker Felt Large", category: "Marqueur"),
        AnnotationFontOption(id: "ChalkboardSE-Regular", displayName: "Chalkboard SE", category: "Arrondie"),
        AnnotationFontOption(id: "SnellRoundhand-Bold", displayName: "Snell Roundhand", category: "Plume"),
        // Police standard
        AnnotationFontOption(id: "system", displayName: "Système (SF Pro)", category: "Standard")
    ]
}

public struct PlacedTextItem: Identifiable, Codable, Hashable, Sendable {
    public let id: UUID
    public var text: String
    public var fontSize: Double
    public var colorHex: String
    public var fontName: String?
    public var xRatio: Double
    public var yRatio: Double
    public var rotationDegrees: Double?

    public init(
        id: UUID = UUID(),
        text: String,
        fontSize: Double = 16,
        colorHex: String = "EF4444",
        fontName: String? = AnnotationFontOption.defaultFontID,
        xRatio: Double = 0.5,
        yRatio: Double = 0.5,
        rotationDegrees: Double? = nil
    ) {
        self.id = id
        self.text = text
        self.fontSize = fontSize
        self.colorHex = colorHex
        self.fontName = fontName
        self.xRatio = xRatio
        self.yRatio = yRatio
        self.rotationDegrees = rotationDegrees
    }

    public var resolvedFontName: String {
        fontName ?? "system"
    }

    public var resolvedRotation: Double {
        rotationDegrees ?? 0
    }
}

public struct PageAnnotationPayload: Codable, Hashable, Sendable {
    public var drawingData: Data?
    public var stamps: [PlacedStampItem]
    public var texts: [PlacedTextItem]

    public init(drawingData: Data? = nil, stamps: [PlacedStampItem] = [], texts: [PlacedTextItem] = []) {
        self.drawingData = drawingData
        self.stamps = stamps
        self.texts = texts
    }

    public var isEmpty: Bool {
        (drawingData == nil || drawingData?.isEmpty == true) && stamps.isEmpty && texts.isEmpty
    }
}

public struct ScanAnnotationSidecar: Codable, Hashable, Sendable {
    public var version: Int
    public var lastModified: Date
    /// Clé = index de page (0-based) sérialisé en chaîne ("0", "1", ...)
    public var pages: [String: PageAnnotationPayload]

    public init(
        version: Int = 1,
        lastModified: Date = Date(),
        pages: [String: PageAnnotationPayload] = [:]
    ) {
        self.version = version
        self.lastModified = lastModified
        self.pages = pages
    }

    public func pagePayload(for pageIndex: Int) -> PageAnnotationPayload? {
        pages[String(pageIndex)]
    }

    public mutating func setPayload(_ payload: PageAnnotationPayload?, for pageIndex: Int) {
        let key = String(pageIndex)
        if let payload, !payload.isEmpty {
            pages[key] = payload
        } else {
            pages.removeValue(forKey: key)
        }
    }

    public var isEmpty: Bool {
        pages.values.allSatisfy { $0.isEmpty }
    }

    /// Page annotée la plus élevée en base 1 (utile pour synchroniser la jauge de progression)
    public var maxAnnotatedPage1Based: Int? {
        pages.compactMap { key, value -> Int? in
            guard !value.isEmpty, let idx = Int(key) else { return nil }
            return idx + 1
        }.max()
    }
}
