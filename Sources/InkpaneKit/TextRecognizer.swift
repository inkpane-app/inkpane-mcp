import CoreGraphics
import Foundation
import Vision

/// One line of text found by OCR.
public struct RecognizedText: Codable, Sendable, Hashable {
    public var text: String
    /// Vision confidence, 0...1.
    public var confidence: Double
    /// Bounding box normalized to the image, origin top-left, 0...1.
    public var normalizedBox: Rect
    /// Bounding box in image pixels, origin top-left.
    public var pixelBox: Rect
    /// Bounding box in global screen points. `nil` when the image did not come
    /// from a screen capture.
    public var screenBox: Rect?

    public init(text: String, confidence: Double, normalizedBox: Rect, pixelBox: Rect, screenBox: Rect?) {
        self.text = text
        self.confidence = confidence
        self.normalizedBox = normalizedBox
        self.pixelBox = pixelBox
        self.screenBox = screenBox
    }
}

public struct OCRResult: Codable, Sendable, Hashable {
    public var imageWidth: Int
    public var imageHeight: Int
    public var languages: [String]
    public var lines: [RecognizedText]

    public init(imageWidth: Int, imageHeight: Int, languages: [String], lines: [RecognizedText]) {
        self.imageWidth = imageWidth
        self.imageHeight = imageHeight
        self.languages = languages
        self.lines = lines
    }

    /// All recognized lines joined with newlines, in reading order.
    public var text: String {
        lines.map(\.text).joined(separator: "\n")
    }
}

/// Local OCR with Vision's `VNRecognizeTextRequest`.
public struct TextRecognizer: Sendable {
    public enum Level: String, Codable, Sendable, CaseIterable {
        case accurate, fast
    }

    /// Chinese first so Chinese and mixed Chinese/English lines are read; `recognize` re-reads
    /// the lines with no CJK in them with the Latin model (see `rereadsLatinLines`).
    public static let defaultLanguages = ["zh-Hans", "en-US"]

    public var languages: [String]
    public var level: Level
    public var usesLanguageCorrection: Bool
    /// Lines below this confidence are dropped.
    public var minimumConfidence: Double
    /// When `languages` starts with a CJK language and also has non-CJK ones, read the image a
    /// second time with just the non-CJK languages and use that reading for every line that has
    /// no CJK characters.
    ///
    /// With a CJK language first Vision uses its CJK model for everything, and that model
    /// misspells some Latin words ("echo" → "ecno", "Screen Recording" → "Screen Recoraing" on
    /// macOS 27.2). With a Latin language first it reads no Chinese at all, not even in mixed
    /// lines, and automatic language detection picks one model per image, so neither order on
    /// its own reads both. The second pass costs about as much as the first and only runs when
    /// some line has no CJK in it.
    public var rereadsLatinLines = true

    public init(
        languages: [String] = TextRecognizer.defaultLanguages, level: Level = .accurate,
        usesLanguageCorrection: Bool = true, minimumConfidence: Double = 0
    ) {
        self.languages = languages
        self.level = level
        self.usesLanguageCorrection = usesLanguageCorrection
        self.minimumConfidence = minimumConfidence
    }

    /// Recognition languages Vision supports for `level` on this system.
    public static func supportedLanguages(level: Level = .accurate) -> [String] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = level == .accurate ? .accurate : .fast
        return (try? request.supportedRecognitionLanguages()) ?? []
    }

    /// Recognizes text in `image`. Pass `captureFrame` (the global frame the
    /// image covers) to also get screen-space boxes.
    ///
    /// Blocks until Vision is done. From `async` code use the `async` overload, which runs on
    /// `OCRQueue`: Vision deadlocks when it blocks every cooperative thread.
    @available(*, noasync, message: "Use the async overload: blocking Vision calls on Swift's cooperative pool can deadlock (see OCRQueue)")
    public func recognize(_ image: CGImage, captureFrame: Rect? = nil) throws -> OCRResult {
        try recognize(image, captureFrame: captureFrame, locating: nil).result
    }

    /// Like `recognize(_:captureFrame:)`, and also finds where parts of each line are:
    /// `locating` returns ranges within a line's text, and `located[i]` holds their boxes in
    /// image pixels (top-left origin) for line `i`. Auto-redaction uses it to black out just
    /// an email address or a phone number rather than its whole line.
    @available(*, noasync, message: "Use the async overload: blocking Vision calls on Swift's cooperative pool can deadlock (see OCRQueue)")
    public func recognize(
        _ image: CGImage, captureFrame: Rect?, locating: ((String) -> [Range<String.Index>])?
    ) throws -> (result: OCRResult, located: [[Rect]]) {
        let supported = Self.supportedLanguages(level: level)
        let unsupported = languages.filter { !supported.contains($0) }
        if !unsupported.isEmpty {
            throw InkpaneError.unsupportedLanguages(unsupported, supported: supported)
        }
        var readings = try read(image, languages: languages)
        let latin = languages.filter { !Self.isCJKLanguage($0) }
        if rereadsLatinLines, let first = languages.first, Self.isCJKLanguage(first), !latin.isEmpty,
            readings.contains(where: { !Self.containsCJK($0.candidate.string) }) {
            readings = Self.merge(readings, latin: try read(image, languages: latin))
        }

        let imageSize = CGSize(width: image.width, height: image.height)
        var located: [[Rect]] = []
        let lines: [RecognizedText] = readings.compactMap { reading in
            let (box, candidate) = (reading.box, reading.candidate)
            guard Double(candidate.confidence) >= minimumConfidence else { return nil }
            if let locating {
                located.append(locating(candidate.string).compactMap { range in
                    guard let box = (try? candidate.boundingBox(for: range))??.boundingBox else { return nil }
                    let flipped = CoordinateConversion.flipNormalized(box)
                    return Rect(CoordinateConversion.normalizedToPixels(flipped, imageSize: imageSize))
                })
            } else {
                located.append([])
            }
            let normalized = CoordinateConversion.flipNormalized(box)
            let pixels = CoordinateConversion.normalizedToPixels(normalized, imageSize: imageSize)
            let screen = captureFrame.map {
                Rect(CoordinateConversion.pixelsToScreen(pixels, imageSize: imageSize, captureFrame: $0.cgRect))
            }
            return RecognizedText(
                text: candidate.string, confidence: Double(candidate.confidence),
                normalizedBox: Rect(normalized), pixelBox: Rect(pixels), screenBox: screen)
        }
        return (OCRResult(imageWidth: image.width, imageHeight: image.height, languages: languages, lines: lines), located)
    }

    /// One recognised line: its box (Vision's normalized, bottom-left origin) and best candidate.
    struct Reading {
        var box: CGRect
        var candidate: VNRecognizedText
    }

    private func read(_ image: CGImage, languages: [String]) throws -> [Reading] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = level == .accurate ? .accurate : .fast
        request.usesLanguageCorrection = usesLanguageCorrection
        request.recognitionLanguages = languages
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        do {
            try handler.perform([request])
        } catch {
            throw InkpaneError.ocrFailed(error.localizedDescription)
        }
        return (request.results ?? []).compactMap { observation in
            observation.topCandidates(1).first.map { Reading(box: observation.boundingBox, candidate: $0) }
        }
    }

    /// `readings` with each line that has no CJK in it replaced by the Latin reading of the same
    /// line (the one whose box overlaps it most, by at least half). Lines with CJK, and lines the
    /// Latin pass didn't find, are kept as they were.
    static func merge(_ readings: [Reading], latin: [Reading]) -> [Reading] {
        readings.map { reading in
            guard !containsCJK(reading.candidate.string) else { return reading }
            let best = latin.max { overlap($0.box, reading.box) < overlap($1.box, reading.box) }
            guard let best, overlap(best.box, reading.box) >= 0.5 else { return reading }
            return best
        }
    }

    /// Intersection over union.
    static func overlap(_ a: CGRect, _ b: CGRect) -> Double {
        let intersection = a.intersection(b)
        guard !intersection.isNull else { return 0 }
        let shared = intersection.width * intersection.height
        let union = a.width * a.height + b.width * b.height - shared
        return union > 0 ? Double(shared / union) : 0
    }

    /// Chinese, Japanese or Korean (Vision's CJK models).
    static func isCJKLanguage(_ identifier: String) -> Bool {
        ["zh", "ja", "ko"].contains(Locale.Language(identifier: identifier).languageCode?.identifier ?? "")
    }

    /// Han, kana or Hangul.
    static func containsCJK(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            switch scalar.value {
            case 0x3040...0x30FF, 0x31F0...0x31FF, // kana
                0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF, 0x20000...0x3134F, // Han
                0x1100...0x11FF, 0x3130...0x318F, 0xAC00...0xD7AF: // Hangul
                return true
            default:
                return false
            }
        }
    }
}
