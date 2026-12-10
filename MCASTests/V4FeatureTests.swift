// V4FeatureTests.swift — paste transforms, clean links, text in images, per-app rules.

import AppKit
import XCTest
@testable import MCAS

final class TextTransformTests: XCTestCase {
    func testCaseChanges() {
        XCTAssertEqual(TextTransform.uppercase.apply("Hello mcas"), "HELLO MCAS")
        XCTAssertEqual(TextTransform.lowercase.apply("Hello MCAS"), "hello mcas")
        XCTAssertEqual(TextTransform.titleCase.apply("open developers summit"), "Open Developers Summit")
    }

    func testTrimRemovesEndsAndTrailingSpaces() {
        XCTAssertEqual(TextTransform.trimmed.apply("\n\n  line one   \nline two  \n\n"), "line one\nline two")
    }

    func testJSONPrettyAndMinify() {
        let json = #"{"b":2,"a":[1,2]}"#
        XCTAssertEqual(TextTransform.jsonPretty.apply(json), "{\n  \"a\" : [\n    1,\n    2\n  ],\n  \"b\" : 2\n}")
        XCTAssertEqual(TextTransform.jsonMinified.apply("{\n  \"a\" : 1\n}"), #"{"a":1}"#)
        XCTAssertNil(TextTransform.jsonPretty.apply("{not json"))
        XCTAssertNil(TextTransform.jsonPretty.apply("42"), "only objects and arrays")
    }

    func testJSONString() {
        XCTAssertEqual(TextTransform.jsonString.apply("say \"hi\"\nnow"), #""say \"hi\"\nnow""#)
    }

    func testBase64RoundTrip() {
        let encoded = TextTransform.base64Encode.apply("MCAS ✓")
        XCTAssertEqual(encoded, "TUNBUyDinJM=")
        XCTAssertEqual(TextTransform.base64Decode.apply("TUNBUyDinJM="), "MCAS ✓")
        XCTAssertEqual(TextTransform.base64Decode.apply("TUNBUyDinJM"), "MCAS ✓", "padding optional")
        XCTAssertNil(TextTransform.base64Decode.apply("not base64!"))
    }

    func testURLEncodeDecode() {
        XCTAssertEqual(TextTransform.urlEncode.apply("a b&c=d"), "a%20b%26c%3Dd")
        XCTAssertEqual(TextTransform.urlDecode.apply("a%20b%26c%3Dd"), "a b&c=d")
        XCTAssertEqual(TextTransform.urlDecode.apply("q=hello+world"), "q=hello world")
    }

    func testMarkdownLink() {
        XCTAssertEqual(TextTransform.markdownLink.apply("https://www.opensuse.org/"), "[opensuse.org](https://www.opensuse.org/)")
        XCTAssertNil(TextTransform.markdownLink.apply("not a link"))
    }

    func testSuggestionsFitTheText() {
        let forJSON = TextTransform.suggestions(for: #"{"a":1}"#)
        XCTAssertTrue(forJSON.contains(.jsonPretty))
        XCTAssertFalse(TextTransform.suggestions(for: "hello world").contains(.jsonPretty))
        XCTAssertTrue(TextTransform.suggestions(for: "https://github.com").contains(.markdownLink))
        XCTAssertFalse(TextTransform.suggestions(for: "no percent").contains(.urlDecode))
        XCTAssertTrue(TextTransform.suggestions(for: "   ").isEmpty)
    }
}

final class LinkCleanerTests: XCTestCase {
    func testRemovesTrackingKeepsRealParameters() {
        let dirty = "https://example.com/post?id=7&utm_source=twitter&utm_medium=social&fbclid=IwAR0abc#comments"
        XCTAssertEqual(LinkCleaner.cleanText(dirty), "https://example.com/post?id=7#comments")
    }

    func testRemovesAllQueryWhenOnlyTracking() {
        XCTAssertEqual(LinkCleaner.cleanText("https://shop.example/item?gclid=abc"), "https://shop.example/item")
    }

    func testSiteSpecificParameters() {
        XCTAssertEqual(LinkCleaner.cleanText("https://youtu.be/dQw4w9WgXcQ?si=XYZ123"), "https://youtu.be/dQw4w9WgXcQ")
        XCTAssertEqual(LinkCleaner.cleanText("https://www.youtube.com/watch?v=abc&si=XYZ"), "https://www.youtube.com/watch?v=abc")
        XCTAssertNil(LinkCleaner.cleanText("https://example.com/?si=keep"), "si only removed on known sites")
    }

    func testLeavesCleanLinksAndNonLinksAlone() {
        XCTAssertNil(LinkCleaner.cleanText("https://github.com/SkIzazAhmed/MCAS"))
        XCTAssertNil(LinkCleaner.cleanText("visit https://example.com?utm_source=x today"), "only text that is one link")
    }

    @MainActor
    func testWatcherSavesAndCopiesTheCleanLink() {
        let pb = TestSupport.makePasteboard(); defer { pb.releaseGlobally() }
        let watcher = PasteboardWatcher(pasteboard: pb, sourceAppProvider: { nil })

        pb.clearContents()
        pb.setString("https://example.com/a?utm_campaign=x&page=2", forType: .string)
        let clip = watcher.checkForChanges()

        XCTAssertEqual(clip?.previewText, "https://example.com/a?page=2")
        XCTAssertEqual(pb.string(forType: .string), "https://example.com/a?page=2", "your next ⌘V is clean too")
        XCTAssertNil(watcher.checkForChanges(), "our own rewrite isn't saved as a second copy")
    }

    @MainActor
    func testWatcherLeavesLinksAloneWhenOff() {
        let pb = TestSupport.makePasteboard(); defer { pb.releaseGlobally() }
        let watcher = PasteboardWatcher(pasteboard: pb, sourceAppProvider: { nil })
        watcher.cleansLinks = false

        pb.clearContents()
        pb.setString("https://example.com/a?utm_campaign=x", forType: .string)
        XCTAssertEqual(watcher.checkForChanges()?.previewText, "https://example.com/a?utm_campaign=x")
    }
}

final class TextInImagesTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    /// Draws big black words on white, like a simple screenshot.
    private func imageWithText(_ text: String) -> Data {
        let size = NSSize(width: 900, height: 220)
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width), pixelsHigh: Int(size.height),
                                   bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                   colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSColor.white.setFill()
        NSRect(origin: .zero, size: size).fill()
        (text as NSString).draw(at: NSPoint(x: 40, y: 60), withAttributes: [
            .font: NSFont.systemFont(ofSize: 72, weight: .bold),
            .foregroundColor: NSColor.black,
        ])
        NSGraphicsContext.restoreGraphicsState()
        return rep.representation(using: .png, properties: [:])!
    }

    func testRecognizesWordsInAnImage() throws {
        let text = try XCTUnwrap(TextRecognizer.recognizeText(in: imageWithText("INVOICE 2026")))
        XCTAssertTrue(text.uppercased().contains("INVOICE"), "found: \(text)")
    }

    func testNotAnImage() {
        XCTAssertNil(TextRecognizer.recognizeText(in: Data("hello".utf8)))
    }

    func testSearchFindsWordsInsideImages() throws {
        let store = try HistoryStore.inMemory()
        let rep = CapturedClip.Representation(itemIndex: 0, type: NSPasteboard.PasteboardType.png.rawValue, data: TestSupport.pngData())
        let image = try store.save(CapturedClip(
            kind: .image, previewText: "Screenshot 40×20", representations: [rep], sourceAppBundleID: nil,
            sourceAppName: "Screenshot", thumbnail: nil, createdAt: start, contentHash: "shot"
        ))
        let imageID = try XCTUnwrap(image.id)
        XCTAssertEqual(try store.imagesNeedingOCR().map { $0.id }, [imageID])

        try store.setOCRText(id: imageID, "Flight booking reference BLR-BCN")

        XCTAssertEqual(try store.search("bcn").map(\.previewText), ["Screenshot 40×20"])
        XCTAssertTrue(try store.imagesNeedingOCR().isEmpty, "scanned images aren't scanned again")
    }
}

final class PerAppRuleTests: XCTestCase {
    @MainActor
    func testPlainTextOnlyForListedAppsAndTextItems() throws {
        let suite = "MCASTests.rules.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults)

        settings.addPlainTextApp("com.apple.Terminal")

        XCTAssertTrue(settings.shouldPastePlainText(kind: .richText, targetBundleID: "com.apple.Terminal"))
        XCTAssertFalse(settings.shouldPastePlainText(kind: .image, targetBundleID: "com.apple.Terminal"), "images paste as images")
        XCTAssertFalse(settings.shouldPastePlainText(kind: .richText, targetBundleID: "com.apple.Notes"))
        XCTAssertFalse(settings.shouldPastePlainText(kind: .text, targetBundleID: nil))
        XCTAssertTrue(settings.cleansLinks, "on by default")
        XCTAssertTrue(settings.readsTextInImages, "on by default")

        XCTAssertEqual(AppSettings(defaults: defaults).plainTextApps, ["com.apple.Terminal"], "remembered")
    }
}
