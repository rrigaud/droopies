//
//  StampEditorSheet.swift
//  Droopies
//
//  Créateur / éditeur de tampons personnalisés et composant de rendu unifié
//  (partagé entre la modale, le menu pop-up et la superposition sur la copie).
//

import SwiftUI
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

// MARK: - Rendu Unifié d'un Tampon ou Sticker

public struct StampRenderedView: View {
    public let stamp: StampDefinition
    public var scale: CGFloat = 1.0
    public var stickerData: Data? = nil

    public init(stamp: StampDefinition, scale: CGFloat = 1.0, stickerData: Data? = nil) {
        self.stamp = stamp
        self.scale = scale
        self.stickerData = stickerData
    }

    private var inkColor: Color {
        Color(hex: stamp.fgHex)
    }

    private var textAlignment: TextAlignment {
        switch stamp.resolvedAlignment {
        case .leading: return .leading
        case .center: return .center
        case .trailing: return .trailing
        }
    }

    private var horizontalAlignment: HorizontalAlignment {
        switch stamp.resolvedAlignment {
        case .leading: return .leading
        case .center: return .center
        case .trailing: return .trailing
        }
    }

    public var body: some View {
        Group {
            if stamp.isSticker {
                stickerBody
            } else {
                textStampBody
            }
        }
        .rotationEffect(.degrees(stamp.resolvedRotation))
    }

    @ViewBuilder
    private var stickerBody: some View {
        let side = 62.0 * scale
        if let data = stickerData {
            #if canImport(UIKit)
            if let uiImg = UIImage(data: data) {
                Image(uiImage: uiImg)
                    .resizable()
                    .scaledToFit()
                    .frame(width: side, height: side)
            } else {
                fallbackSticker(side: side)
            }
            #elseif canImport(AppKit)
            if let nsImg = NSImage(data: data) {
                Image(nsImage: nsImg)
                    .resizable()
                    .scaledToFit()
                    .frame(width: side, height: side)
            } else {
                fallbackSticker(side: side)
            }
            #endif
        } else {
            fallbackSticker(side: side)
        }
    }

    private func fallbackSticker(side: CGFloat) -> some View {
        Image(systemName: "photo")
            .font(.system(size: 22 * scale))
            .foregroundColor(.secondary)
            .frame(width: side, height: side)
    }

    @ViewBuilder
    private var textStampBody: some View {
        let fontSize = CGFloat(stamp.resolvedFontSize) * scale
        let resolvedFont = stamp.resolvedFontName
        let font: Font = (resolvedFont == "system")
            ? .system(size: fontSize, weight: .bold)
            : .custom(resolvedFont, size: fontSize)

        let textContent = HStack(spacing: 5 * scale) {
            if !stamp.icon.isEmpty {
                Image(systemName: stamp.icon)
                    .font(.system(size: max(11, fontSize * 0.85), weight: .bold))
            }
            Text(stamp.title)
                .font(font)
                .multilineTextAlignment(textAlignment)
        }
        .foregroundColor(inkColor)

        switch stamp.resolvedBorderStyle {
        case .none:
            textContent
                .padding(.horizontal, 6 * scale)
                .padding(.vertical, 3 * scale)

        case .cleanFrame:
            textContent
                .padding(.horizontal, 10 * scale)
                .padding(.vertical, 5 * scale)
                .background(
                    RoundedRectangle(cornerRadius: 6 * scale, style: .continuous)
                        .fill(inkColor.opacity(0.06))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6 * scale, style: .continuous)
                        .stroke(inkColor, lineWidth: 1.8 * scale)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 4 * scale, style: .continuous)
                        .stroke(inkColor.opacity(0.45), lineWidth: 0.8 * scale)
                        .padding(2.5 * scale)
                )

        case .handFrame:
            textContent
                .padding(.horizontal, 14 * scale)
                .padding(.vertical, 8 * scale)
                .overlay(
                    ZStack {
                        HandDrawnRectPrimaryShape()
                            .stroke(inkColor.opacity(0.88), style: StrokeStyle(lineWidth: 2.0 * scale, lineCap: .round, lineJoin: .round))
                        HandDrawnRectSecondaryShape()
                            .stroke(inkColor.opacity(0.45), style: StrokeStyle(lineWidth: 1.4 * scale, lineCap: .round, lineJoin: .round))
                    }
                )

        case .handCircle:
            textContent
                .padding(.horizontal, 20 * scale)
                .padding(.vertical, 12 * scale)
                .overlay(
                    ZStack {
                        Ellipse()
                            .stroke(inkColor.opacity(0.88), lineWidth: 2.0 * scale)
                            .rotationEffect(.degrees(-2.8))
                        Ellipse()
                            .stroke(inkColor.opacity(0.55), lineWidth: 1.5 * scale)
                            .padding(.horizontal, 2 * scale)
                            .padding(.vertical, 1 * scale)
                            .offset(x: 2.5 * scale, y: 1.5 * scale)
                            .rotationEffect(.degrees(2.3))
                    }
                )

        case .seal:
            VStack(alignment: horizontalAlignment, spacing: 2 * scale) {
                textContent
            }
            .padding(14 * scale)
            .background(Circle().fill(inkColor.opacity(0.06)))
            .overlay(Circle().stroke(inkColor, lineWidth: 2.0 * scale))
            .overlay(Circle().stroke(inkColor.opacity(0.5), lineWidth: 0.9 * scale).padding(3.5 * scale))

        case .underline:
            textContent
                .padding(.bottom, 9 * scale)
                .overlay(alignment: .bottom) {
                    HandDrawnUnderlineShape()
                        .stroke(inkColor.opacity(0.92), style: StrokeStyle(lineWidth: 2.0 * scale, lineCap: .round, lineJoin: .round))
                        .frame(height: 10 * scale)
                }
                .padding(.horizontal, 6 * scale)
                .padding(.vertical, 3 * scale)

        case .highlight:
            textContent
                .padding(.horizontal, 12 * scale)
                .padding(.vertical, 5 * scale)
                .background(
                    ZStack {
                        HandDrawnHighlightShape()
                            .fill(inkColor.opacity(0.24))
                        HandDrawnHighlightSecondaryShape()
                            .fill(inkColor.opacity(0.18))
                    }
                )
        }
    }
}

// MARK: - Formes "Main Levée Rapide" (Cadre D, Entouré E, Souligné, Surligné)

private struct HandDrawnRectPrimaryShape: Shape {
    func path(in rect: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: rect.minX + 6, y: rect.minY + 1))
        p.addCurve(
            to: CGPoint(x: rect.maxX - 4, y: rect.minY - 1),
            control1: CGPoint(x: rect.minX + rect.width * 0.3, y: rect.minY - 3.5),
            control2: CGPoint(x: rect.maxX - rect.width * 0.3, y: rect.minY + 3)
        )
        p.addCurve(
            to: CGPoint(x: rect.maxX + 1, y: rect.maxY - 4),
            control1: CGPoint(x: rect.maxX + 4, y: rect.minY + 10),
            control2: CGPoint(x: rect.maxX + 3, y: rect.maxY - 18)
        )
        p.addCurve(
            to: CGPoint(x: rect.minX - 2, y: rect.maxY - 2),
            control1: CGPoint(x: rect.maxX - rect.width * 0.25, y: rect.maxY + 4),
            control2: CGPoint(x: rect.minX + rect.width * 0.28, y: rect.maxY - 3)
        )
        p.addCurve(
            to: CGPoint(x: rect.minX + 1, y: rect.minY + 10),
            control1: CGPoint(x: rect.minX - 5, y: rect.maxY - 18),
            control2: CGPoint(x: rect.minX - 3, y: rect.minY + 18)
        )
        return p
    }
}

private struct HandDrawnRectSecondaryShape: Shape {
    func path(in rect: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: rect.minX + 16, y: rect.minY - 2.5))
        p.addQuadCurve(
            to: CGPoint(x: rect.maxX + 3, y: rect.minY + 3),
            control: CGPoint(x: rect.midX, y: rect.minY - 2)
        )
        p.addQuadCurve(
            to: CGPoint(x: rect.maxX - 3, y: rect.maxY + 2),
            control: CGPoint(x: rect.maxX + 4, y: rect.midY)
        )
        p.move(to: CGPoint(x: rect.maxX - 16, y: rect.maxY + 2.5))
        p.addQuadCurve(
            to: CGPoint(x: rect.minX - 3.5, y: rect.maxY - 5),
            control: CGPoint(x: rect.midX, y: rect.maxY + 2)
        )
        return p
    }
}

private struct HandDrawnUnderlineShape: Shape {
    func path(in rect: CGRect) -> Path {
        var p = Path()
        // Premier coup de stylo rapide (légèrement montant)
        p.move(to: CGPoint(x: rect.minX - 2, y: rect.minY + 3))
        p.addQuadCurve(
            to: CGPoint(x: rect.maxX + 2, y: rect.minY + 0.8),
            control: CGPoint(x: rect.midX, y: rect.minY + 2.4)
        )
        // Aller-retour continu en Z rapide (D1)
        p.addQuadCurve(
            to: CGPoint(x: rect.minX + rect.width * 0.14, y: rect.minY + rect.height * 0.55),
            control: CGPoint(x: rect.minX + rect.width * 0.62, y: rect.minY + rect.height * 0.36)
        )
        p.addQuadCurve(
            to: CGPoint(x: rect.minX + rect.width * 0.88, y: rect.maxY - 0.5),
            control: CGPoint(x: rect.minX + rect.width * 0.48, y: rect.maxY - 1.2)
        )
        return p
    }
}

private struct HandDrawnHighlightShape: Shape {
    func path(in rect: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: rect.minX - 4, y: rect.minY + 3))
        p.addQuadCurve(
            to: CGPoint(x: rect.maxX + 6, y: rect.minY + 6),
            control: CGPoint(x: rect.midX, y: rect.minY - 2)
        )
        p.addLine(to: CGPoint(x: rect.maxX + 1, y: rect.maxY - 2))
        p.addQuadCurve(
            to: CGPoint(x: rect.minX - 7, y: rect.maxY - 5),
            control: CGPoint(x: rect.midX - 8, y: rect.maxY + 2)
        )
        p.closeSubpath()
        return p
    }
}

private struct HandDrawnHighlightSecondaryShape: Shape {
    func path(in rect: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: rect.minX + 6, y: rect.minY - 1))
        p.addQuadCurve(
            to: CGPoint(x: rect.maxX - 3, y: rect.minY + 2),
            control: CGPoint(x: rect.midX + 10, y: rect.minY + 4)
        )
        p.addLine(to: CGPoint(x: rect.maxX + 4, y: rect.maxY + 2))
        p.addQuadCurve(
            to: CGPoint(x: rect.minX + 2, y: rect.maxY - 1),
            control: CGPoint(x: rect.midX, y: rect.maxY - 3)
        )
        p.closeSubpath()
        return p
    }
}

// MARK: - Modale Pleine Largeur de Création / Édition de Tampon

public struct StampEditorSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(AppState.self) private var appState

    public let existingStamp: StampDefinition?
    public let onSave: (StampDefinition) -> Void

    @State private var text: String
    @State private var alignment: StampTextAlignment
    @State private var fontName: String
    @State private var colorHex: String
    @State private var fontSize: Double
    @State private var rotationDegrees: Double
    @State private var borderStyle: StampBorderStyle
    @State private var isFavorite: Bool

    private let inkPalette: [(name: String, hex: String)] = [
        ("Rouge prof", "EF4444"),
        ("Bleu", "2563EB"),
        ("Vert émeraude", "10B981"),
        ("Violet", "8B5CF6"),
        ("Orange", "F59E0B"),
        ("Noir / Ardoise", "1F2937")
    ]

    public init(existingStamp: StampDefinition? = nil, onSave: @escaping (StampDefinition) -> Void) {
        self.existingStamp = existingStamp
        self.onSave = onSave
        _text = State(initialValue: existingStamp?.title ?? "Bon travail !")
        _alignment = State(initialValue: existingStamp?.resolvedAlignment ?? .center)
        _fontName = State(initialValue: existingStamp?.resolvedFontName ?? AnnotationFontOption.defaultFontID)
        _colorHex = State(initialValue: existingStamp?.fgHex ?? "EF4444")
        _fontSize = State(initialValue: existingStamp?.resolvedFontSize ?? 16.0)
        _rotationDegrees = State(initialValue: existingStamp?.resolvedRotation ?? -4.0)
        _borderStyle = State(initialValue: existingStamp?.resolvedBorderStyle ?? .handFrame)
        _isFavorite = State(initialValue: existingStamp?.isFavorite ?? true)
    }

    private var previewStamp: StampDefinition {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return StampDefinition(
            id: existingStamp?.id ?? "custom_\(UUID().uuidString)",
            title: trimmed.isEmpty ? appState.t(.stampPreviewLabel) : trimmed,
            icon: existingStamp?.icon ?? "",
            bgHex: "FFFFFF",
            fgHex: colorHex,
            fontName: fontName,
            fontSize: fontSize,
            textAlignment: alignment,
            rotationDegrees: rotationDegrees,
            borderStyle: borderStyle,
            isFavorite: isFavorite,
            isCustom: true
        )
    }

    public var body: some View {
        NavigationStack {
            GeometryReader { geo in
                let isWide = geo.size.width >= 680
                ScrollView {
                    if isWide {
                        HStack(alignment: .top, spacing: 24) {
                            controlsColumn
                                .frame(maxWidth: .infinity)
                            previewColumn
                                .frame(width: min(360, geo.size.width * 0.42))
                        }
                        .padding(24)
                    } else {
                        VStack(spacing: 20) {
                            previewColumn
                            controlsColumn
                        }
                        .padding(20)
                    }
                }
            }
            .background(Color.primary.opacity(0.03))
            .navigationTitle(existingStamp == nil ? appState.t(.stampCreateTitle) : appState.t(.stampEditTitle))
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
                    Button(appState.t(.stampSaveButton)) {
                        onSave(previewStamp)
                        dismiss()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 780, idealWidth: 880, minHeight: 580, idealHeight: 640)
        #endif
    }

    private var controlsColumn: some View {
        VStack(alignment: .leading, spacing: 18) {
            // 1. Texte multi-lignes (TextEditor pour que Entrée aille vraiment à la ligne)
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text(appState.t(.stampTextSection))
                        .font(.headline)
                    Spacer()
                    Text(appState.t(.stampEnterNewlineHint))
                        .font(.caption)
                        .foregroundColor(.secondary)
                }

                ZStack(alignment: .topLeading) {
                    TextEditor(text: $text)
                        .font(.body)
                        .scrollContentBackground(.hidden)
                        .padding(8)
                        .frame(height: 96)
                        .background(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(Color.primary.opacity(0.04))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .stroke(Color.primary.opacity(0.14), lineWidth: 1)
                        )

                    if text.isEmpty {
                        Text(appState.t(.stampTextPlaceholder))
                            .foregroundColor(.secondary.opacity(0.6))
                            .padding(.horizontal, 13)
                            .padding(.vertical, 16)
                            .allowsHitTesting(false)
                    }
                }
                .frame(height: 96)
                .clipped()

                Picker(appState.t(.stampAlignmentLabel), selection: $alignment) {
                    Image(systemName: "text.alignleft").tag(StampTextAlignment.leading)
                    Image(systemName: "text.aligncenter").tag(StampTextAlignment.center)
                    Image(systemName: "text.alignright").tag(StampTextAlignment.trailing)
                }
                .pickerStyle(.segmented)
                .zIndex(1)
            }

            Divider()

            // 2. Style & Typographie
            VStack(alignment: .leading, spacing: 14) {
                Text(appState.t(.stampStyleSection))
                    .font(.headline)

                HStack {
                    Text(appState.t(.textFontLabel))
                    Spacer()
                    Picker(appState.t(.textFontLabel), selection: $fontName) {
                        ForEach(AnnotationFontOption.allFonts) { opt in
                            Text(opt.displayName).tag(opt.id)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                }

                HStack(spacing: 12) {
                    Text(appState.t(.stampColorLabel))
                    Spacer()
                    ForEach(inkPalette, id: \.hex) { item in
                        Button {
                            colorHex = item.hex
                        } label: {
                            ZStack {
                                Circle()
                                    .fill(Color(hex: item.hex))
                                    .frame(width: 28, height: 28)
                                if colorHex.caseInsensitiveCompare(item.hex) == .orderedSame {
                                    Circle()
                                        .strokeBorder(Color.white, lineWidth: 2)
                                        .frame(width: 28, height: 28)
                                    Image(systemName: "checkmark")
                                        .font(.system(size: 11, weight: .bold))
                                        .foregroundColor(.white)
                                }
                            }
                        }
                        .buttonStyle(.plain)
                        .help(item.name)
                    }
                }

                HStack {
                    Text(appState.t(.stampContourLabel))
                    Spacer()
                    Picker(appState.t(.stampContourLabel), selection: $borderStyle) {
                        ForEach(StampBorderStyle.allCases) { style in
                            Text(style.localizedName(lang: appState.settings.language)).tag(style)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                }

                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(appState.t(.textSizeLabel))
                        Spacer()
                        Text("\(Int(fontSize.rounded())) pt")
                            .foregroundColor(.secondary)
                    }
                    Slider(value: $fontSize, in: 11...26, step: 1)
                }

                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(appState.t(.stampRotationLabel))
                        Spacer()
                        Text("\(Int(rotationDegrees.rounded()))°")
                            .foregroundColor(.secondary)
                        if abs(rotationDegrees) > 0.5 {
                            Button("0°") {
                                rotationDegrees = 0
                            }
                            .font(.caption.bold())
                            .buttonStyle(.borderless)
                        }
                    }
                    Slider(value: $rotationDegrees, in: -18...18, step: 1)
                }
            }
        }
        .padding(18)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Color.primary.opacity(0.03))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(Color.primary.opacity(0.08), lineWidth: 1)
        )
    }

    private var previewColumn: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(appState.t(.stampPreviewOnCopy))
                .font(.headline)

            ZStack {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(Color.white)
                    .shadow(color: .black.opacity(0.08), radius: 8, y: 3)

                // Lignes de cahier très subtiles pour situer le tampon sur une copie
                VStack(spacing: 24) {
                    ForEach(0..<6, id: \.self) { _ in
                        Rectangle()
                            .fill(Color.blue.opacity(0.08))
                            .frame(height: 1)
                    }
                }
                .padding(.horizontal, 20)

                StampRenderedView(stamp: previewStamp, scale: 1.25)
                    .padding(24)
            }
            .frame(minHeight: 220)

            Toggle(appState.t(.stampShowInFavorites), isOn: $isFavorite)
                .font(.subheadline.weight(.medium))
                .padding(14)
                .background(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(Color.primary.opacity(0.04))
                )
        }
    }
}
