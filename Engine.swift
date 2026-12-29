import Foundation

/// Runs the model in a second copy of this program, which quits when nothing has been converted for a while.
/// Metal keeps tens of megabytes until its process ends, so freeing the model in this one would not be enough.
final class Engine: @unchecked Sendable {
    struct Failure: LocalizedError { let errorDescription: String? }

    static let workerFlag = "--convert"
    private static let idleSeconds: Int32 = 120

    private struct Request: Codable {
        let text: String
        let location, length: Int
        let clauseLocation, clauseLength: Int?
        let clauseReading: String?
        var wholeLocation, wholeLength: Int?
        var wholeReading: String?
        var convertsWhole = false
        let blocked: Set<Refusals.Pair>
    }

    private struct Response: Codable {
        var proposal: ZenzRanker.Proposal?
        var failure: String?
    }

    private struct Worker {
        let process: Process
        let input, output: FileHandle
    }

    /// Requests and answers alternate on one pipe, so calls must not overlap.
    private let lock = NSLock()
    private var worker: Worker?
    private var blockedPairs = Set<Refusals.Pair>()

    var blocked: Set<Refusals.Pair> {
        get { lock.withLock { blockedPairs } }
        set { lock.withLock { blockedPairs = newValue } }
    }

    /// Starts loading the model without waiting for it.
    func prepare() throws { try lock.withLock { _ = try running() } }

    /// The next request starts a new process, which reads the files again.
    func reset() { lock.withLock { worker = nil } }

    /// `typed` only rules out proposals that cannot be read that way.
    func proposal(for text: String, range: NSRange, clause: (range: NSRange, reading: String)?, typed: TypedText?) throws -> ZenzRanker.Proposal? {
        try answer { Request(text: text, location: range.location, length: range.length, clauseLocation: clause?.range.location,
                             clauseLength: clause?.range.length, clauseReading: clause?.reading,
                             wholeLocation: typed?.range.location, wholeLength: typed?.range.length, wholeReading: typed?.reading, blocked: $0) }
    }

    /// Converts the whole typed text again and proposes the most useful difference inside `range`.
    func proposal(for text: String, range: NSRange, typed: TypedText) throws -> ZenzRanker.Proposal? {
        try answer { Request(text: text, location: range.location, length: range.length, clauseLocation: nil, clauseLength: nil, clauseReading: nil,
                             wholeLocation: typed.range.location, wholeLength: typed.range.length, wholeReading: typed.reading, convertsWhole: true, blocked: $0) }
    }

    private func answer(_ make: (Set<Refusals.Pair>) -> Request) throws -> ZenzRanker.Proposal? {
        try lock.withLock {
            var request = try JSONEncoder().encode(make(blockedPairs))
            request.append(10)
            // The process may quit for being idle at any moment, even between the check and the request.
            for _ in 0..<2 {
                let worker = try running()
                if (try? worker.input.write(contentsOf: request)) != nil, let line = Self.readLine(from: worker.output) {
                    let response = try JSONDecoder().decode(Response.self, from: line)
                    if let failure = response.failure { throw Failure(errorDescription: failure) }
                    return response.proposal
                }
                self.worker = nil
            }
            throw Failure(errorDescription: "変換モデルの処理が途中で止まりました")
        }
    }

    private func running() throws -> Worker {
        if let worker, worker.process.isRunning { return worker }
        let input = Pipe(), output = Pipe()
        // Writing to a process that has quit must fail instead of ending this one.
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        let process = Process()
        process.executableURL = Bundle.main.executableURL!
        process.arguments = [Self.workerFlag]
        process.standardInput = input
        process.standardOutput = output
        process.qualityOfService = .userInitiated
        try process.run()
        let worker = Worker(process: process, input: input.fileHandleForWriting, output: output.fileHandleForReading)
        self.worker = worker
        return worker
    }

    private static func readLine(from file: FileHandle) -> Data? {
        var line = Data()
        var part = [UInt8](repeating: 0, count: 4096)
        while line.last != 10 {
            // FileHandle.read(upToCount:) would wait until that much has arrived.
            let count = read(file.fileDescriptor, &part, part.count)
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { return nil }
            line += part[..<count]
        }
        return line
    }

    // MARK: - Worker

    static func runWorker() -> Never {
        func answer(_ response: Response) {
            var line = try! JSONEncoder().encode(response)
            line.append(10)
            // Fails only when the app has quit, which also ends the loop below.
            try? FileHandle.standardOutput.write(contentsOf: line)
        }
        // ggml asserts in its global destructors while a Metal context is alive, so skip them.
        func quit() -> Never { _exit(0) }
        do {
            let ranker = try ZenzRanker(modelPath: ModelFile.location.path)
            if FileManager.default.fileExists(atPath: WordFiles.location.path) { ranker.names = try NameList(WordFiles.location) }
            var input = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
            while poll(&input, 1, idleSeconds * 1000) > 0, let line = Swift.readLine() {
                let request = try JSONDecoder().decode(Request.self, from: Data(line.utf8))
                ranker.block { request.blocked.contains(.init(word: $0, replacement: $1)) }
                let typed = request.wholeReading.map { (range: NSRange(location: request.wholeLocation!, length: request.wholeLength!), reading: $0) }
                if request.convertsWhole, let typed {
                    answer(Response(proposal: try ranker.proposal(
                        for: request.text, whole: typed.range, reading: typed.reading,
                        within: NSRange(location: request.location, length: request.length))))
                    continue
                }
                let clause = request.clauseReading.map { (NSRange(location: request.clauseLocation!, length: request.clauseLength!), $0) }
                answer(Response(proposal: try ranker.proposal(for: [request.text, "\(request.location):\(request.length)"], clause: clause, typed: typed)))
            }
        } catch {
            answer(Response(failure: error.localizedDescription))
        }
        quit()
    }
}
