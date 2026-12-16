//
//  PDFEngine.swift
//  Dropies
//
//  Moteur PDF natif basé sur PDFKit et CoreGraphics.
//  Gère le chargement, le découpage, le rendu de vignettes pour l'OCR
//  et la compression haute performance.
//

import Foundation
import PDFKit
import CoreGraphics
import CoreText
import PencilKit

#if canImport(UIKit)
import UIKit
public typealias PlatformImage = UIImage
#elseif canImport(AppKit)
import AppKit
public typealias PlatformImage = NSImage
#endif

public final class PDFEngine: @unchecked Sendable {
    public static let shared = PDFEngine()

    public init() {}

    // MARK: - Chargement & Validation

    /// Charge un document PDF depuis une URL locale
    public func loadDocument(from url: URL) throws -> PDFDocument {
        guard let document = PDFDocument(url: url) else {
            throw PDFEngineError.cannotOpenDocument(url: url)
        }
        guard document.pageCount > 0 else {
            throw PDFEngineError.emptyDocument
        }
        return document
    }

    // MARK: - Découpage de PDF

    /// Découpe un document PDF en paquets de `pagesPerCopy` pages
    public func sliceDocument(_ document: PDFDocument, pagesPerCopy: Int) -> [PDFDocument] {
        let pagesPerSlice = max(1, pagesPerCopy)
        let totalPages = document.pageCount
        var slices: [PDFDocument] = []

        var startIndex = 0
        while startIndex < totalPages {
            let slice = PDFDocument()
            let endIndex = min(startIndex + pagesPerSlice, totalPages)

            for pageIndex in startIndex..<endIndex {
                if let page = document.page(at: pageIndex) {
                    slice.insert(page, at: slice.pageCount)
                }
            }

            if slice.pageCount > 0 {
                slices.append(slice)
            }
            startIndex += pagesPerSlice
        }

        return slices
    }

    /// Extrait un sous-document PDF correspondant à une plage de pages [startPage, endPage] (indices 1-based)
    public func extractSlice(from document: PDFDocument, pageStart: Int, pageEnd: Int) -> PDFDocument? {
        guard pageStart >= 1, pageEnd >= pageStart, pageEnd <= document.pageCount else {
            return nil
        }

        let slice = PDFDocument()
        for pageIndex in (pageStart - 1)..<pageEnd {
            if let page = document.page(at: pageIndex) {
                slice.insert(page, at: slice.pageCount)
            }
        }
        return slice
    }

    // MARK: - Rendu d'images & Crop d'en-tête (pour l'UI et l'OCR Vision)

    /// Génère une image de la partie supérieure de la page (ex: 35 % supérieur)
    /// pour permettre à l'OCR de lire le nom manuscrit et afficher l'en-tête à l'enseignant.
    public func renderHeaderCrop(for page: PDFPage, cropHeightRatio: CGFloat = 0.35) -> CGImage? {
        let pageBounds = page.bounds(for: .mediaBox)
        let targetWidth: CGFloat = 1600 // Résolution optimale pour l'OCR Apple Vision
        let scale = targetWidth / pageBounds.width
        let cropHeight = pageBounds.height * cropHeightRatio

        let targetSize = CGSize(width: targetWidth, height: cropHeight * scale)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue

        guard let context = CGContext(
            data: nil,
            width: Int(targetSize.width),
            height: Int(targetSize.height),
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return nil
        }

        // Fond blanc propre
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.fill(CGRect(origin: .zero, size: targetSize))

        context.saveGState()
        context.scaleBy(x: scale, y: scale)
        context.translateBy(x: 0, y: -(pageBounds.height - cropHeight))

        page.draw(with: .mediaBox, to: context)
        context.restoreGState()

        return context.makeImage()
    }

    // MARK: - Sauvegarde & Compression

    /// Enregistre un document PDF sur disque avec optimisation de poids
    public func saveDocument(_ document: PDFDocument, to destinationURL: URL) throws {
        let parent = destinationURL.deletingLastPathComponent()
        if !FileManager.default.fileExists(atPath: parent.path) {
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        }

        guard document.write(to: destinationURL) else {
            throw PDFEngineError.writeFailed(url: destinationURL)
        }
    }

    // MARK: - Concaténation & Fusion (Rattrapages d'élèves absents)

    /// Ajoute toutes les pages de `source` à la fin de `destination`
    public func appendPages(from source: PDFDocument, to destination: PDFDocument) {
        let currentCount = destination.pageCount
        for i in 0..<source.pageCount {
            if let page = source.page(at: i) {
                destination.insert(page, at: currentCount + i)
            }
        }
    }

    /// Fusionne un document source à la fin du document de sauvegarde existant sur disque
    public func appendAndSave(from sourceURL: URL, to targetBackupURL: URL) throws {
        guard let targetDoc = PDFDocument(url: targetBackupURL) else {
            throw PDFEngineError.cannotOpenDocument(url: targetBackupURL)
        }
        guard let sourceDoc = PDFDocument(url: sourceURL) else {
            throw PDFEngineError.cannotOpenDocument(url: sourceURL)
        }
        appendPages(from: sourceDoc, to: targetDoc)
        try saveDocument(targetDoc, to: targetBackupURL)
    }

    // MARK: - Gravure / Aplatissement des Annotations Sidecar dans le PDF

    /// Aplatit les tracés PencilKit, tampons et textes d'un `ScanAnnotationSidecar` dans un nouveau PDF à `outputURL`.
    public func flattenAnnotations(
        onto document: PDFDocument,
        sidecar: ScanAnnotationSidecar,
        outputURL: URL
    ) throws -> PDFDocument {
        let parent = outputURL.deletingLastPathComponent()
        if !FileManager.default.fileExists(atPath: parent.path) {
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        }

        var defaultMediaBox = CGRect(x: 0, y: 0, width: 595.2, height: 841.8)
        guard let pdfContext = CGContext(outputURL as CFURL, mediaBox: &defaultMediaBox, nil) else {
            throw PDFEngineError.writeFailed(url: outputURL)
        }

        for pageIndex in 0..<document.pageCount {
            guard let page = document.page(at: pageIndex) else { continue }
            let pageBounds = page.bounds(for: .cropBox)
            guard pageBounds.width > 0, pageBounds.height > 0 else { continue }

            var pageBox = CGRect(origin: .zero, size: pageBounds.size)
            let pageInfo: [CFString: Any] = [
                kCGPDFContextMediaBox: Data(bytes: &pageBox, count: MemoryLayout<CGRect>.size)
            ]

            pdfContext.beginPDFPage(pageInfo as CFDictionary)
            pdfContext.saveGState()
            page.draw(with: .cropBox, to: pdfContext)
            pdfContext.restoreGState()

            if let payload = sidecar.pagePayload(for: pageIndex), !payload.isEmpty {
                drawSidecarAnnotations(
                    payload: payload,
                    in: pdfContext,
                    pageSize: pageBounds.size,
                    isAlreadyTopLeftFlipped: false
                )
            }

            pdfContext.endPDFPage()
        }

        pdfContext.closePDF()
        return try loadDocument(from: outputURL)
    }

    /// Génère une miniature de page (par défaut page 0 en 320x440) en incluant les éventuelles annotations sidecar.
    public func renderPageThumbnail(
        page: PDFPage,
        payload: PageAnnotationPayload?,
        targetSize: CGSize = CGSize(width: 320, height: 440)
    ) -> PlatformImage? {
        let pageBounds = page.bounds(for: .cropBox)
        guard pageBounds.width > 0, pageBounds.height > 0 else { return nil }

        let scaleX = targetSize.width / pageBounds.width
        let scaleY = targetSize.height / pageBounds.height
        let scale = min(scaleX, scaleY)
        let offsetX = (targetSize.width - pageBounds.width * scale) / 2.0
        let offsetY = (targetSize.height - pageBounds.height * scale) / 2.0

        #if canImport(UIKit)
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 2.0
        let renderer = UIGraphicsImageRenderer(size: targetSize, format: format)

        return renderer.image { ctx in
            UIColor.white.setFill()
            ctx.fill(CGRect(origin: .zero, size: targetSize))

            let cg = ctx.cgContext
            cg.saveGState()
            cg.translateBy(x: offsetX, y: targetSize.height - offsetY)
            cg.scaleBy(x: scale, y: -scale)
            page.draw(with: .cropBox, to: cg)
            cg.restoreGState()

            if let payload, !payload.isEmpty {
                cg.saveGState()
                cg.translateBy(x: offsetX, y: offsetY)
                cg.scaleBy(x: scale, y: scale)
                drawSidecarAnnotations(
                    payload: payload,
                    in: cg,
                    pageSize: pageBounds.size,
                    isAlreadyTopLeftFlipped: true
                )
                cg.restoreGState()
            }
        }
        #elseif canImport(AppKit)
        let newImage = NSImage(size: targetSize)
        newImage.lockFocus()
        NSColor.white.setFill()
        NSRect(origin: .zero, size: targetSize).fill()

        if let cg = NSGraphicsContext.current?.cgContext {
            cg.saveGState()
            cg.translateBy(x: offsetX, y: offsetY)
            cg.scaleBy(x: scale, y: scale)
            page.draw(with: .cropBox, to: cg)
            cg.restoreGState()

            if let payload, !payload.isEmpty {
                cg.saveGState()
                cg.translateBy(x: offsetX, y: offsetY)
                cg.scaleBy(x: scale, y: scale)
                drawSidecarAnnotations(
                    payload: payload,
                    in: cg,
                    pageSize: pageBounds.size,
                    isAlreadyTopLeftFlipped: false
                )
                cg.restoreGState()
            }
        }
        newImage.unlockFocus()
        return newImage
        #endif
    }

    // MARK: - Helpers de rendu vectoriel des annotations (PencilKit, Tampons, Textes)

    /// Dessine les annotations sur un contexte dont l'origine locale correspond à `(0, 0, pageSize.width, pageSize.height)`.
    private func drawSidecarAnnotations(
        payload: PageAnnotationPayload,
        in context: CGContext,
        pageSize: CGSize,
        isAlreadyTopLeftFlipped: Bool
    ) {
        let pageRect = CGRect(origin: .zero, size: pageSize)

        // 1. Tracés vectoriels PencilKit
        if let drawingData = payload.drawingData,
           let drawing = try? PKDrawing(data: drawingData),
           !drawing.strokes.isEmpty {
            #if canImport(UIKit)
            let inkImage = drawing.image(from: pageRect, scale: 3.0)
            if isAlreadyTopLeftFlipped {
                inkImage.draw(in: pageRect)
            } else if let cgImage = inkImage.cgImage {
                context.saveGState()
                context.draw(cgImage, in: pageRect)
                context.restoreGState()
            }
            #elseif canImport(AppKit)
            let inkImage = drawing.image(from: pageRect, scale: 3.0)
            if !isAlreadyTopLeftFlipped {
                if let cgImage = inkImage.cgImage(forProposedRect: nil, context: nil, hints: nil) {
                    context.saveGState()
                    context.draw(cgImage, in: pageRect)
                    context.restoreGState()
                }
            } else {
                inkImage.draw(in: NSRect(origin: .zero, size: pageSize))
            }
            #endif
        }

        guard !payload.stamps.isEmpty || !payload.texts.isEmpty else { return }

        // 2. Tampons et Textes dans un repère haut-gauche identique à l'écran (0...width, 0...height)
        context.saveGState()
        if !isAlreadyTopLeftFlipped {
            context.translateBy(x: 0, y: pageSize.height)
            context.scaleBy(x: 1, y: -1)
        }

        let uiScale = max(0.75, pageSize.width / 595.0)

        for item in payload.stamps {
            drawStampPill(item: item, pageSize: pageSize, uiScale: uiScale, in: context)
        }

        for item in payload.texts {
            drawTextBadge(item: item, pageSize: pageSize, uiScale: uiScale, in: context)
        }

        context.restoreGState()
    }

    private func drawStampPill(
        item: PlacedStampItem,
        pageSize: CGSize,
        uiScale: CGFloat,
        in context: CGContext
    ) {
        let fontSize: CGFloat = 12.5 * uiScale
        let font = CTFontCreateWithName("Helvetica-Bold" as CFString, fontSize, nil)
        let fgColor = cgColor(fromHex: item.stamp.fgHex, fallbackAlpha: 1.0)
        let bgColor = cgColor(fromHex: item.stamp.bgHex, fallbackAlpha: 1.0)

        let attr = NSAttributedString(
            string: item.stamp.title,
            attributes: [
                kCTFontAttributeName as NSAttributedString.Key: font,
                kCTForegroundColorAttributeName as NSAttributedString.Key: fgColor
            ]
        )
        let line = CTLineCreateWithAttributedString(attr)
        var ascent: CGFloat = 0
        var descent: CGFloat = 0
        var leading: CGFloat = 0
        let textWidth = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, &leading))

        let padH: CGFloat = 11.0 * uiScale
        let padV: CGFloat = 6.0 * uiScale
        let textHeight = ascent + descent
        let pillWidth = textWidth + padH * 2
        let pillHeight = textHeight + padV * 2

        let centerX = item.xRatio * pageSize.width
        let centerY = item.yRatio * pageSize.height
        let rect = CGRect(
            x: centerX - pillWidth / 2.0,
            y: centerY - pillHeight / 2.0,
            width: pillWidth,
            height: pillHeight
        )

        let path = CGPath(roundedRect: rect, cornerWidth: 14 * uiScale, cornerHeight: 14 * uiScale, transform: nil)
        context.saveGState()
        context.addPath(path)
        context.setFillColor(bgColor)
        context.fillPath()

        context.textMatrix = CGAffineTransform(scaleX: 1.0, y: -1.0)
        context.textPosition = CGPoint(x: rect.minX + padH, y: rect.minY + padV + ascent)
        CTLineDraw(line, context)
        context.restoreGState()
    }

    private func drawTextBadge(
        item: PlacedTextItem,
        pageSize: CGSize,
        uiScale: CGFloat,
        in context: CGContext
    ) {
        guard !item.text.isEmpty else { return }
        let fontSize = CGFloat(item.fontSize) * uiScale
        let font = CTFontCreateWithName("Helvetica-Bold" as CFString, fontSize, nil)
        let inkColor = cgColor(fromHex: item.colorHex, fallbackAlpha: 1.0)
        let borderColor = cgColor(fromHex: item.colorHex, fallbackAlpha: 0.45)
        let bgColor = CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.90)

        let attr = NSAttributedString(
            string: item.text,
            attributes: [
                kCTFontAttributeName as NSAttributedString.Key: font,
                kCTForegroundColorAttributeName as NSAttributedString.Key: inkColor
            ]
        )
        let line = CTLineCreateWithAttributedString(attr)
        var ascent: CGFloat = 0
        var descent: CGFloat = 0
        var leading: CGFloat = 0
        let textWidth = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, &leading))

        let padH: CGFloat = 9.0 * uiScale
        let padV: CGFloat = 5.0 * uiScale
        let textHeight = ascent + descent
        let boxWidth = textWidth + padH * 2
        let boxHeight = textHeight + padV * 2

        let centerX = item.xRatio * pageSize.width
        let centerY = item.yRatio * pageSize.height
        let rect = CGRect(
            x: centerX - boxWidth / 2.0,
            y: centerY - boxHeight / 2.0,
            width: boxWidth,
            height: boxHeight
        )

        let path = CGPath(roundedRect: rect, cornerWidth: 8 * uiScale, cornerHeight: 8 * uiScale, transform: nil)
        context.saveGState()
        context.addPath(path)
        context.setFillColor(bgColor)
        context.fillPath()

        context.addPath(path)
        context.setStrokeColor(borderColor)
        context.setLineWidth(1.0 * uiScale)
        context.strokePath()

        context.textMatrix = CGAffineTransform(scaleX: 1.0, y: -1.0)
        context.textPosition = CGPoint(x: rect.minX + padH, y: rect.minY + padV + ascent)
        CTLineDraw(line, context)
        context.restoreGState()
    }

    private func cgColor(fromHex hexString: String, fallbackAlpha: CGFloat) -> CGColor {
        let hex = hexString.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        var int: UInt64 = 0
        Scanner(string: hex).scanHexInt64(&int)
        let r, g, b: CGFloat
        if hex.count == 6 {
            r = CGFloat((int >> 16) & 0xFF) / 255.0
            g = CGFloat((int >> 8) & 0xFF) / 255.0
            b = CGFloat(int & 0xFF) / 255.0
        } else {
            r = 0.94; g = 0.27; b = 0.27
        }
        return CGColor(srgbRed: r, green: g, blue: b, alpha: fallbackAlpha)
    }
}

public enum PDFEngineError: LocalizedError {
    case cannotOpenDocument(url: URL)
    case emptyDocument
    case writeFailed(url: URL)

    public var errorDescription: String? {
        switch self {
        case .cannotOpenDocument(let url):
            return "Impossible d'ouvrir le document PDF : \(url.lastPathComponent)"
        case .emptyDocument:
            return "Le document PDF ne contient aucune page."
        case .writeFailed(let url):
            return "Impossible d'enregistrer le fichier PDF à l'emplacement : \(url.path)"
        }
    }
}
