import CryptoKit
import Foundation

/// The model is not bundled, so that updates stay small.
enum ModelFile {
    struct Failure: LocalizedError { let errorDescription: String? }

    private static let source = URL(string: "https://huggingface.co/Miwa-Keita/zenz-v3.2-small-gguf/resolve/ef3e66e3665fe6a19598e6578e9b88a994b647fd/ggml-model-Q5_K_M.gguf")!
    private static let checksum = "29c223d4c23327b80fd13ebb5ab2555057a46317997d5da391584ffbef0db673"

    static let location = URL.applicationSupportDirectory
        .appending(path: Bundle.main.bundleIdentifier!, directoryHint: .isDirectory)
        .appending(path: "zenz-v3.2-small-Q5_K_M.gguf")

    static func download(onStart: @escaping @MainActor @Sendable (Progress) -> Void) async throws {
        let (file, response) = try await URLSession.shared.download(from: source, delegate: ProgressReporter(onStart))
        defer { try? FileManager.default.removeItem(at: file) }
        guard let status = (response as? HTTPURLResponse)?.statusCode, status == 200 else {
            throw Failure(errorDescription: "サーバーの応答が正しくありません（\((response as? HTTPURLResponse)?.statusCode ?? 0)）")
        }
        let digest = try await Task.detached {
            SHA256.hash(data: try Data(contentsOf: file, options: .mappedIfSafe)).map { String(format: "%02x", $0) }.joined()
        }.value
        guard digest == checksum else { throw Failure(errorDescription: "取得したファイルの内容が想定と違います") }
        try FileManager.default.createDirectory(at: location.deletingLastPathComponent(), withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: location.path) {
            _ = try FileManager.default.replaceItemAt(location, withItemAt: file)
        } else {
            try FileManager.default.moveItem(at: file, to: location)
        }
    }

    private final class ProgressReporter: NSObject, URLSessionTaskDelegate {
        private let onStart: @MainActor @Sendable (Progress) -> Void
        init(_ onStart: @escaping @MainActor @Sendable (Progress) -> Void) { self.onStart = onStart }

        func urlSession(_: URLSession, didCreateTask task: URLSessionTask) {
            let progress = task.progress
            Task { @MainActor [onStart] in onStart(progress) }
        }
    }
}
