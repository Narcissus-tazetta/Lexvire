import CryptoKit
import Foundation

/// Downloads lists of names and titles and turns them into the file that `NameList` searches.
enum WordFiles {
    private struct Source {
        let name, commit, checksum: String

        static let people = Source(name: "personal-names", commit: "c2e80bb45d14fb546dc46c8b414662c1eeb73bf5",
                                   checksum: "fde7081b6ba021d6b3dffcd3f81f82a9cc6811fe62fa18738e9de02f21ee69cc")
        static let places = Source(name: "place-names", commit: "e2383cdb232f5624db02be8f445f4f63f95ecc43",
                                   checksum: "229e21c29c9ce5ccffd61183f97700f2625ffc65685d1fc6cdc3bb86b313728e")
        static let sudachi = Source(name: "sudachidict", commit: "13129ddebe1cb8eabb63feccbe157adec4e1de01",
                                    checksum: "1b9555338cc36606a5f497a2f57a0f9b948fa02d8c13d18ee9cfb5c99fb9d86e")
        static let wikipedia = Source(name: "jawiki", commit: "365cfde5ccc60a9fd980a15d83d30572f4839e4b",
                                      checksum: "5095969ed038d497347739f023dd16d93a25dfa0950ec9261a6284636c980396")

        static let all = [people, places, sudachi, wikipedia]

        var url: URL { URL(string: "https://raw.githubusercontent.com/utuhiro78/mozcdic-ut-\(name)/\(commit)/mozcdic-ut-\(name).txt.bz2")! }
    }

    struct Failure: LocalizedError { let errorDescription: String? }

    static let location = ModelFile.location.deletingLastPathComponent().appending(path: "names.dictionary")

    static let workerFlag = "--make-dictionary"

    /// A separate process does the work, because sorting two million words would leave this one, which stays running, several times larger.
    static func make() async throws {
        let process = Process()
        process.executableURL = Bundle.main.executableURL!
        process.arguments = [workerFlag]
        let errors = Pipe()
        process.standardError = errors
        let status = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Int32, Error>) in
            process.terminationHandler = { continuation.resume(returning: $0.terminationStatus) }
            do { try process.run() } catch { continuation.resume(throwing: error) }
        }
        guard status == 0 else {
            let text = String(decoding: try errors.fileHandleForReading.readToEnd() ?? Data(), as: UTF8.self)
            throw Failure(errorDescription: text.isEmpty ? "作成中に止まりました（\(status)）" : text)
        }
    }

    static func runWorker() async -> Never {
        do {
            try await create()
            exit(0)
        } catch {
            FileHandle.standardError.write(Data(error.localizedDescription.utf8))
            exit(1)
        }
    }

    static func remove() throws { try FileManager.default.trashItem(at: location, resultingItemURL: nil) }

    private static func create() async throws {
        let work = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        var words = Words()
        for source in Source.all {
            // SudachiDict is a general dictionary. A word only it has is usually an ordinary one, so it is not suggested as a name.
            words.add(try Data(contentsOf: try await fetch(source, into: work)), isSuggested: source.name != Source.sudachi.name)
        }
        let sorted = words.sorted()
        guard !sorted.isEmpty else { throw Failure(errorDescription: "辞書に使える語がありません") }
        try FileManager.default.createDirectory(at: location.deletingLastPathComponent(), withIntermediateDirectories: true)
        try NameList.pack(sorted).write(to: location, options: .atomic)
    }

    private static func fetch(_ source: Source, into work: URL) async throws -> URL {
        let (download, response) = try await URLSession.shared.download(from: source.url)
        let packed = work.appending(path: "\(source.name).txt.bz2")
        try FileManager.default.moveItem(at: download, to: packed)
        guard let status = (response as? HTTPURLResponse)?.statusCode, status == 200 else {
            throw Failure(errorDescription: "サーバーの応答が正しくありません（\((response as? HTTPURLResponse)?.statusCode ?? 0)）")
        }
        return try await Task.detached(priority: .userInitiated) {
            let digest = SHA256.hash(data: try Data(contentsOf: packed, options: .mappedIfSafe)).map { String(format: "%02x", $0) }.joined()
            guard digest == source.checksum else { throw Failure(errorDescription: "取得したファイルの内容が想定と違います（\(source.name)）") }
            let unpack = Process()
            unpack.executableURL = URL(filePath: "/usr/bin/bunzip2")
            unpack.arguments = [packed.path]
            try unpack.run()
            unpack.waitUntilExit()
            guard unpack.terminationStatus == 0 else { throw Failure(errorDescription: "取得したファイルを展開できません（\(source.name)）") }
            return packed.deletingPathExtension()
        }.value
    }

    /// Works on bytes: making a string of each of three million lines takes many times longer.
    private struct Words {
        private var bytes = [UInt8]()
        private var lines = [Range<Int>]()

        /// Each line is the reading, two word classes, a cost and the word, separated by tabs.
        mutating func add(_ list: Data, isSuggested: Bool) {
            for line in list.split(separator: 10) {
                let fields = line.split(separator: 9, omittingEmptySubsequences: false)
                guard fields.count == 5, Self.isReading(fields[0]), Self.isWord(fields[4]), fields[0] != fields[4] else { continue }
                let start = bytes.count
                bytes += fields[0]
                bytes.append(9)
                bytes += fields[4]
                if !isSuggested { bytes.append(9) }
                bytes.append(10)
                lines.append(start..<bytes.count)
            }
        }

        func sorted() -> Data {
            bytes.withUnsafeBytes { bytes in
                func order(_ first: Range<Int>, _ second: Range<Int>) -> Int32 {
                    // Every line ends with a newline, so no line is the beginning of another.
                    memcmp(bytes.baseAddress! + first.lowerBound, bytes.baseAddress! + second.lowerBound, min(first.count, second.count))
                }
                var result = Data(capacity: bytes.count)
                var last: Range<Int>?
                func write(_ line: Range<Int>) { result.append(contentsOf: bytes[line]) }
                for line in lines.sorted(by: { order($0, $1) < 0 }) {
                    if let last {
                        if order(last, line) == 0 { continue }
                        // The tab puts a word that is not suggested right before the same word from another list, which replaces it.
                        let isReplaced = last.count == line.count + 1 && bytes[last.upperBound - 2] == 9
                            && memcmp(bytes.baseAddress! + last.lowerBound, bytes.baseAddress! + line.lowerBound, line.count - 1) == 0
                        if !isReplaced { write(last) }
                    }
                    last = line
                }
                if let last { write(last) }
                return result
            }
        }

        /// 4 to 32 hiragana. Shorter readings belong to too many ordinary words.
        private static func isReading(_ text: Data) -> Bool {
            let text = Array(text)
            guard text.count % 3 == 0, (4...32).contains(text.count / 3) else { return false }
            return stride(from: 0, to: text.count, by: 3).allSatisfy {
                switch (text[$0], text[$0 + 1], text[$0 + 2]) {
                case (0xE3, 0x81, 0x81...0xBF), (0xE3, 0x82, 0x80...0x96), (0xE3, 0x83, 0xBC): true
                default: false
                }
            }
        }

        /// Without spaces and digits: 百 and 100 share a reading, and which to write is a matter of taste.
        private static func isWord(_ text: Data) -> Bool {
            let length = text.count { $0 & 0xC0 != 0x80 }
            return (2...40).contains(length) && !text.contains { $0 <= 0x20 || (0x30...0x39).contains($0) }
        }
    }
}
