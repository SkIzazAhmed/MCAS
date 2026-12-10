// TextRecognizer.swift
//
// What: reads the words inside an image (OCR) with Apple's Vision framework,
//       so searching "invoice" also finds a screenshot of an invoice.
// Why:  PRD "text in images". It runs entirely on your Mac: no internet.
// Note: takes from a fraction of a second to about a second per image, so
//       MCAS calls it in the background after saving, never while you copy.

import CoreGraphics
import Foundation
import ImageIO
import Vision

enum TextRecognizer {
    /// The text found in the image, one line per line of text, or "" if none.
    /// Returns nil if the data isn't an image Vision can read.
    static func recognizeText(in imageData: Data) -> String? {
        guard let source = CGImageSourceCreateWithData(imageData as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
        else { return nil }

        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true

        do {
            try VNImageRequestHandler(cgImage: image).perform([request])
        } catch {
            Log.capture.error("Text recognition failed: \(error.localizedDescription, privacy: .public)")
            return nil
        }
        let lines = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }
        return lines.joined(separator: "\n")
    }

    /// Picks the image data out of a clip's representations (PNG/TIFF/JPEG/HEIC…).
    static func imageData(in representations: [(type: String, data: Data)]) -> Data? {
        let preferred = ["public.png", "public.tiff", "public.jpeg", "public.heic"]
        for type in preferred {
            if let match = representations.first(where: { $0.type == type }) { return match.data }
        }
        return nil
    }
}
