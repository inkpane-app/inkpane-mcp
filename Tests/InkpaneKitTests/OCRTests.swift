import CoreGraphics
import CoreText
import Foundation
import Testing

@testable import InkpaneKit

enum Fixtures {
    static let ocrSample = Bundle.module.url(forResource: "ocr-sample", withExtension: "png", subdirectory: "Fixtures")!
}

/// Uses `Fixtures/ocr-sample.png` (800×300 px, see Scripts/make-ocr-fixture.swift):
/// three lines whose tops sit at 30, 120 and 210 px.
@Suite struct OCRTests {
    @Test func recognizesEnglishAndChinese() async throws {
        let image = try ImageUtilities.loadImage(at: Fixtures.ocrSample)
        let result = try await TextRecognizer().recognize(image)
        #expect(result.imageWidth == 800)
        #expect(result.imageHeight == 300)
        let text = result.text.replacingOccurrences(of: " ", with: "")
        #expect(text.contains("InkpaneOCRFixture"))
        #expect(text.contains("你好"))
        #expect(text.contains("世界"))
        #expect(text.contains("Version2026"))
        #expect(result.lines.allSatisfy { $0.screenBox == nil })
    }

    @Test func boxesAreTopLeftOriginAndOrdered() async throws {
        let image = try ImageUtilities.loadImage(at: Fixtures.ocrSample)
        let result = try await TextRecognizer().recognize(image)
        let first = try #require(result.lines.first { $0.text.contains("Fixture") })
        let last = try #require(result.lines.first { $0.text.contains("2026") })
        // Top-left origin: the first line is near the top of the image.
        #expect(first.pixelBox.y < 80)
        #expect(last.pixelBox.y > 180)
        #expect(first.pixelBox.x > 20 && first.pixelBox.x < 60)
        #expect(abs(first.normalizedBox.y - first.pixelBox.y / 300) < 0.001)
        #expect(abs(first.normalizedBox.x - first.pixelBox.x / 800) < 0.001)
    }

    @Test func screenBoxesMapThroughCaptureFrame() async throws {
        let image = try ImageUtilities.loadImage(at: Fixtures.ocrSample)
        // Pretend the image is a 2x capture of a 400×150 pt window at (1000, 200).
        let frame = Rect(x: 1000, y: 200, width: 400, height: 150)
        let result = try await TextRecognizer().recognize(image, captureFrame: frame)
        let line = try #require(result.lines.first { $0.text.contains("2026") })
        let screen = try #require(line.screenBox)
        #expect(abs(screen.x - (1000 + line.pixelBox.x / 2)) < 0.001)
        #expect(abs(screen.y - (200 + line.pixelBox.y / 2)) < 0.001)
        #expect(abs(screen.width - line.pixelBox.width / 2) < 0.001)
    }

    @Test func minimumConfidenceFilters() async throws {
        let image = try ImageUtilities.loadImage(at: Fixtures.ocrSample)
        let result = try await TextRecognizer(minimumConfidence: 1.01).recognize(image)
        #expect(result.lines.isEmpty)
    }

    @Test func rejectsUnknownLanguage() async throws {
        let image = try ImageUtilities.loadImage(at: Fixtures.ocrSample)
        await #expect(throws: InkpaneError.self) {
            try await TextRecognizer(languages: ["xx-NOPE"]).recognize(image)
        }
    }

    @Test func defaultLanguagesAreSupported() {
        let supported = TextRecognizer.supportedLanguages()
        for language in TextRecognizer.defaultLanguages {
            #expect(supported.contains(language))
        }
    }

    @Test func cjkHelpers() {
        #expect(TextRecognizer.isCJKLanguage("zh-Hans") && TextRecognizer.isCJKLanguage("zh-Hant"))
        #expect(TextRecognizer.isCJKLanguage("ja-JP") && TextRecognizer.isCJKLanguage("ko-KR"))
        #expect(!TextRecognizer.isCJKLanguage("en-US") && !TextRecognizer.isCJKLanguage("fr-FR"))
        #expect(TextRecognizer.containsCJK("打开 Settings") && TextRecognizer.containsCJK("ひらがな") && TextRecognizer.containsCJK("한국어"))
        #expect(!TextRecognizer.containsCJK("func recognize(_ image: CGImage) -> OCRResult"))
        // Full-width punctuation alone isn't CJK text: the Latin model reads such lines better.
        #expect(!TextRecognizer.containsCJK("recognize（_ image）"))
        #expect(TextRecognizer.overlap(CGRect(x: 0, y: 0, width: 2, height: 1), CGRect(x: 1, y: 0, width: 2, height: 1)) == 1.0 / 3)
        #expect(TextRecognizer.overlap(CGRect(x: 0, y: 0, width: 1, height: 1), CGRect(x: 2, y: 0, width: 1, height: 1)) == 0)
    }
}

/// The default languages read English, Chinese and mixed screenshots. Chinese comes first so
/// Chinese is read at all; English lines are then re-read with the Latin model, because on
/// macOS 27.2 the Chinese model misspells some English words. Which ones depends on the font and
/// size: "echo" → "ecno", "alpha" → "apna", "juliet" → "Jullet", "sierra" → "Slerra",
/// "Recording" → "Recoraing" and "CGImage" → "CGlmage" have all been seen. With this renderer
/// "CGImage" is the one that fails without the second pass; InkpaneLibrary's
/// `readsEveryLineOfATallImageOnce` (default languages) catches the others.
@Suite struct OCRLanguageTests {
    static let english = [
        "Line 4 echo scrolling capture", "Line 10 alpha scrolling capture", "Line 19 juliet scrolling capture",
        "Line 18 sierra scrolling capture with git commit and README", "Settings > Privacy & Security > Screen Recording",
        "func recognize(_ image: CGImage) throws -> OCRResult", "The quick brown fox jumps over the lazy dog.",
    ]
    static let chinese = ["今天天气很好，我们去公园散步吧。", "屏幕截图、标注和录屏工具", "设置 隐私与安全性 屏幕录制", "北京上海广州深圳杭州成都"]
    static let mixed = ["打开 Settings 然后点击 Privacy 选项", "用 git commit 提交代码到 main 分支", "会议 Meeting 下午 3:00 PM 在 Zoom"]

    @Test func readsEnglishExactly() async throws {
        try await expectRead(Self.english)
    }

    @Test func readsChinese() async throws {
        try await expectRead(Self.chinese)
    }

    @Test func readsMixedLines() async throws {
        try await expectRead(Self.mixed)
    }

    /// An English page with a few Chinese and mixed lines: each line gets the model that suits it.
    @Test func readsAPageOfBoth() async throws {
        try await expectRead(Array(Self.english.prefix(4)) + Self.chinese.prefix(2) + Self.mixed.prefix(2) + Self.english.suffix(3))
    }

    @Test func englishLinesKeepTheirBoxesAndOrder() async throws {
        let image = Self.render(Self.english)
        let lines = try await TextRecognizer().recognize(image).lines
        #expect(lines.count == Self.english.count)
        let ys = lines.map(\.pixelBox.y)
        #expect(ys == ys.sorted())
        #expect(lines.allSatisfy { $0.pixelBox.x > 10 && $0.pixelBox.x < 40 })
    }

    /// Redaction boxes come from the reading that was kept.
    @Test func locatesRangesInRereadLines() async throws {
        let image = Self.render(["Contact: echo.alpha@example.com today"])
        let (result, located) = try await TextRecognizer().recognize(image, captureFrame: nil) { text in
            text.range(of: "echo.alpha@example.com").map { [$0] } ?? []
        }
        #expect(result.lines.map(\.text) == ["Contact: echo.alpha@example.com today"])
        let box = try #require(located.first?.first)
        #expect(box.x > 100 && box.width > 200 && box.width < 500)
    }

    private func expectRead(_ lines: [String], sourceLocation: SourceLocation = #_sourceLocation) async throws {
        let read = try await TextRecognizer().recognize(Self.render(lines)).lines.map { Self.normalize($0.text) }
        for line in lines {
            #expect(read.contains(Self.normalize(line)), "\(line) not in \(read)", sourceLocation: sourceLocation)
        }
    }

    /// Spaces between CJK and Latin text, full/half-width colons and case vary between readings
    /// of the same pixels and don't matter for search.
    static func normalize(_ text: String) -> String {
        text.replacingOccurrences(of: " ", with: "").replacingOccurrences(of: "：", with: ":")
    }

    /// Black text on white, 22 pt system font, one line every 48 px, 20 px from the left.
    static func render(_ lines: [String]) -> CGImage {
        let width = 1_400, lineHeight = 48, height = lineHeight * lines.count + 40
        let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let font = CTFontCreateUIFontForLanguage(.system, 22, nil)!
        for (index, text) in lines.enumerated() {
            let attributed = NSAttributedString(string: text, attributes: [
                kCTFontAttributeName as NSAttributedString.Key: font,
                kCTForegroundColorAttributeName as NSAttributedString.Key: CGColor(gray: 0, alpha: 1),
            ])
            context.textPosition = CGPoint(x: 20, y: height - 20 - (index + 1) * lineHeight + 12)
            CTLineDraw(CTLineCreateWithAttributedString(attributed), context)
        }
        return context.makeImage()!
    }
}
