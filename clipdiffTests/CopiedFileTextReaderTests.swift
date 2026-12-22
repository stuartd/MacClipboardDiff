import XCTest
@testable import ClipDiffCore

final class CopiedFileTextReaderTests: XCTestCase {
    private var testDirectory: URL!

    override func setUpWithError() throws {
        testDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ClipDiff.CopiedFileTests")
            .appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(
            at: testDirectory,
            withIntermediateDirectories: true
        )
    }

    override func tearDownWithError() throws {
        if let testDirectory {
            try? FileManager.default.removeItem(at: testDirectory)
        }
    }

    func testUTF8TextFileReturnsContentsAndMetadata() throws {
        let url = try write("source file.txt", text: "first\nsecond")

        let result = CopiedFileTextReader().readFile(at: url)

        XCTAssertEqual(result?.text, "first\nsecond")
        XCTAssertEqual(result?.fileName, "source file.txt")
        XCTAssertEqual(result?.filePath, url.standardizedFileURL.path)
    }

    func testUTF16TextIsDecodedWithoutByteOrderMark() throws {
        let contents = "echo snowman ☃"
        var data = Data([0xFF, 0xFE])
        data.append(contents.data(using: .utf16LittleEndian)!)
        let url = try write("unicode.command", data: data)

        let result = CopiedFileTextReader().readFile(at: url)

        XCTAssertEqual(result?.text, contents)
    }

    func testByteOrderMarklessUTF16IsDetected() throws {
        let contents = "alpha bravo charlie"
        let data = contents.data(using: .utf16LittleEndian)!
        let url = try write("unicode.txt", data: data)

        let result = CopiedFileTextReader().readFile(at: url)

        XCTAssertEqual(result?.text, contents)
    }

    func testWindows1252TextIsDecoded() throws {
        let data = Data([0x63, 0x61, 0x66, 0xE9])
        let url = try write("legacy.txt", data: data)

        let result = CopiedFileTextReader().readFile(at: url)

        XCTAssertEqual(result?.text, "café")
    }

    func testBinaryContentIsIgnoredEvenWithTextExtension() throws {
        let url = try write("misleading.txt", data: Data([0x01, 0x00, 0x02, 0x7F]))

        let result = CopiedFileTextReader().readFile(at: url)

        XCTAssertNil(result)
    }

    func testKnownBinaryExtensionIsNeverDecodedAsText() throws {
        for name in ["library.dylib", "library.so", "archive.ZIP", "program.EXE", "library.dll", "installer.msi"] {
            let url = try write(name, text: "looks harmless")
            let result = CopiedFileTextReader().readFile(at: url)
            XCTAssertNil(result, name)
        }
    }

    func testCopiedArchiveIsIgnored() async throws {
        let archive = try write("ClipDiff.Stress-source.ZIP", text: "looks harmless")

        let values = await CopiedFileTextReader().readValues(from: [archive])

        XCTAssertTrue(values.isEmpty)
    }

    func testCopyContainingAnyBinaryFileIsIgnoredAsAWhole() async throws {
        let text = try write("source.txt", text: "source contents")
        let archive = try write("source.zip", data: Data([0x50, 0x4B, 0x03, 0x04]))
        let binary = try write("misleading.txt", data: Data([0x01, 0x00, 0x02, 0x7F]))
        let reader = CopiedFileTextReader()

        for fileURLs in [[text, archive], [archive, text], [text, binary], [binary, text], [archive, binary]] {
            let values = await reader.readValues(from: fileURLs)

            XCTAssertTrue(values.isEmpty)
        }
    }

    func testByteOrderMarkOnlyFileUsesEmptyFallback() throws {
        let url = try write("empty-utf8.txt", data: Data([0xEF, 0xBB, 0xBF]))

        let result = CopiedFileTextReader().readFile(at: url)

        XCTAssertEqual(result?.text, "empty-utf8.txt (empty file)")
    }

    func testEmptyMissingDirectoryAndOversizedFallbackReasons() throws {
        let empty = try write("empty.txt", data: Data())
        let missing = testDirectory.appendingPathComponent("missing.txt")
        let folder = testDirectory.appendingPathComponent("folder")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let oversized = try write("large.txt", text: "five!")
        let reader = CopiedFileTextReader(maximumTextFileBytes: 4)

        XCTAssertEqual(reader.readFile(at: empty)?.text, "empty.txt (empty file)")
        XCTAssertEqual(reader.readFile(at: missing)?.text, "missing.txt (file not found)")
        XCTAssertEqual(reader.readFile(at: folder)?.text, "folder (directory)")
        XCTAssertEqual(reader.readFile(at: oversized)?.text, "large.txt (file too large)")
    }

    func testTwoFilesReturnComparisonValuesInClipboardOrder() async throws {
        let first = try write("first.txt", text: "first contents")
        let second = try write("second.txt", text: "second contents")

        let values = await CopiedFileTextReader().readValues(from: [first, second])

        XCTAssertEqual(values.map(\.text), ["first contents", "second contents"])
        XCTAssertEqual(values.map(\.fileName), ["first.txt", "second.txt"])
    }

    func testMoreThanTwoFilesAreIgnoredWithoutReading() async throws {
        let first = try write("first.txt", text: "first")
        let second = try write("second.txt", text: "second")
        let third = try write("third.txt", text: "third")

        let values = await CopiedFileTextReader().readValues(from: [first, second, third])

        XCTAssertTrue(values.isEmpty)
    }

    func testFullyQualifiedClipboardPathLoadsValidTextFile() async throws {
        let url = try write("clipboard.html", text: "<h1>Not found</h1>")

        let content = await CopiedFileTextReader().readClipboardText(url.path)
        XCTAssertEqual(content, .value(CapturedClipboardValue(
            text: "<h1>Not found</h1>",
            sourceFileName: "clipboard.html",
            sourceFilePath: url.standardizedFileURL.path
        )))
    }

    func testPathnameCaptureCanCompareWithAnotherFileAndFiltersOnlyItself() async throws {
        let copied = try write("previous file.txt", text: "old contents")
        let selected = try write("current file.txt", text: "new contents")
        let reader = CopiedFileTextReader()
        let content = await reader.readClipboardText(copied.path)
        guard case .value(let capture) = content else {
            return XCTFail("Expected one pathname capture")
        }
        let selectedValue = try XCTUnwrap(reader.readFile(at: selected))
        let history = ClipboardHistory()
        history.apply(ClipboardObservation(
            changeCount: 1,
            observedAt: Date(),
            content: .value(capture)
        ))

        let identity = FinderCaptureIdentity(
            sourceFilePath: history.currentEntry?.sourceFilePath,
            processIdentifier: 123,
            sessionID: UUID(),
            revision: 1,
            pasteboardChangeCount: 1
        )
        XCTAssertTrue(identity.matches(copied, pasteboardChangeCount: 1))
        XCTAssertFalse(identity.matches(selected, pasteboardChangeCount: 1))
        XCTAssertTrue(history.compareCurrentEntry(
            expectedID: try XCTUnwrap(history.currentEntry?.id),
            with: selectedValue.capturedValue,
            capturedAt: Date()
        ))
        XCTAssertEqual(history.previousEntry?.text, "old contents")
        XCTAssertEqual(history.currentEntry?.text, "new contents")
    }

    func testBinarySignaturesAreRecognizedEvenWithTextFilenames() throws {
        let signatures: [[UInt8]] = [
            Array("%PDF-1.7\nplain-looking header".utf8),
            Array("GIF87aPrintables".utf8), Array("GIF89aPrintables".utf8),
            [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A],
            [0xFF, 0xD8, 0xFF], [0x50, 0x4B, 0x03, 0x04],
            [0x50, 0x4B, 0x05, 0x06], [0x50, 0x4B, 0x07, 0x08],
            [0x1F, 0x8B], [0x42, 0x5A, 0x68],
            [0x37, 0x7A, 0xBC, 0xAF, 0x27, 0x1C], [0x52, 0x61, 0x72, 0x21, 0x1A, 0x07],
            [0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1], [0x7F, 0x45, 0x4C, 0x46],
            [0xCA, 0xFE, 0xBA, 0xBE], [0xBE, 0xBA, 0xFE, 0xCA],
            [0xFE, 0xED, 0xFA, 0xCE], [0xCE, 0xFA, 0xED, 0xFE],
            [0xFE, 0xED, 0xFA, 0xCF], [0xCF, 0xFA, 0xED, 0xFE]
        ]
        for (index, signature) in signatures.enumerated() {
            let url = try write("renamed\(index).txt", data: Data(signature))
            let result = CopiedFileTextReader().readFile(at: url)
            XCTAssertNil(result, "Signature index \(index)")
        }
    }

    func testFinderAndReaderAllowTextAndUnknownTypes() throws {
        for (name, text) in [
            ("README", "no extension"),
            ("source.clipdiffunknown", "unknown extension"),
            ("source.js", "let value = 1"),
            ("source.ts", "let value: number = 1"),
            ("script.sh", "#!/bin/sh\nprintf 'hello'\n"),
            ("vector.svg", "<svg><text>Hello</text></svg>"),
            ("source.txt", "ordinary GIF and PDF discussion"),
            ("terminal.txt", "\u{1b}[31mred\u{1b}[0m\u{8}\u{8}")
        ] {
            let url = try write(name, text: text)
            XCTAssertTrue(FileComparisonPolicy.allowsFinderSelection([url]), name)
            XCTAssertEqual(CopiedFileTextReader().readFile(at: url)?.text, text, name)
        }
    }

    func testBomEncodedTextStillTakesPrecedenceOverContentHeuristics() throws {
        let text = "%PDF-this is actual UTF-16 text"
        var data = Data([0xFF, 0xFE])
        data.append(try XCTUnwrap(text.data(using: .utf16LittleEndian)))
        let url = try write("encoded.txt", data: data)
        XCTAssertEqual(CopiedFileTextReader().readFile(at: url)?.text, text)
    }

    func testOversizedUnknownBinaryIsNotReadAndRetainsSizeFallback() throws {
        let url = try write("large.txt", data: Data([0, 1, 2, 3, 4]))
        XCTAssertEqual(CopiedFileTextReader(maximumTextFileBytes: 4).readFile(at: url)?.text, "large.txt (file too large)")
    }

    func testFinderRejectsKnownBinariesAloneAndInEitherPosition() throws {
        let source = try write("source.txt", text: "text")
        let other = try write("other.swift", text: "let x = 0")
        XCTAssertTrue(FileComparisonPolicy.allowsFinderSelection([source, other]))
        XCTAssertFalse(FileComparisonPolicy.allowsFinderSelection([]))
        XCTAssertFalse(FileComparisonPolicy.allowsFinderSelection([source, other, source]))
        XCTAssertFalse(FileComparisonPolicy.allowsFinderSelection([source, testDirectory]))

        for name in ["photo.PNG", "archive.zip", "manual.pdf", "music.mp3", "font.ttf", "photo.heic"] {
            let binary = try write(name, text: "printable bytes")
            for selection in [[binary], [binary, source], [source, binary]] {
                XCTAssertFalse(FileComparisonPolicy.allowsFinderSelection(selection), name)
            }
            XCTAssertNil(CopiedFileTextReader().readFile(at: binary), name)
        }
    }

    func testPNGIsIgnoredBeforeSizeFallbackAndAfterRenaming() async throws {
        let signature = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        let png = try write("photo.png", data: signature)
        XCTAssertNil(CopiedFileTextReader(maximumTextFileBytes: 4).readFile(at: png))
        let renamed = try write("photo.txt", data: signature)
        XCTAssertTrue(FileComparisonPolicy.allowsFinderSelection([renamed]))
        for url in [png, renamed] {
            let values = await CopiedFileTextReader().readValues(from: [url])
            XCTAssertTrue(values.isEmpty)
        }
    }

    private func write(_ name: String, text: String) throws -> URL {
        try write(name, data: Data(text.utf8))
    }

    private func write(_ name: String, data: Data) throws -> URL {
        let url = testDirectory.appendingPathComponent(name)
        try data.write(to: url)
        return url
    }
}
