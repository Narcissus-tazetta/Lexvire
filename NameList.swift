import Compression
import Foundation

/// Words sorted by reading, one "reading<tab>word" per line. A tab at the end marks words that are correct but not suggested.
/// The lines are compressed in blocks and stay on disk; only the blocks a search needs are read.
///
/// The file is little-endian: "LXNAMES1", the number of blocks, the size of the largest block, for each block and once more for
/// their ends the positions of its first reading and of its data, then the readings, then the data.
struct NameList: @unchecked Sendable {
    struct Failure: LocalizedError { let errorDescription: String? = "辞書の形式が違います。辞書を消して、取得し直してください" }

    private static let signature = Data("LXNAMES1".utf8)
    private static let headerSize = 16
    private static let blockSize = 16384
    private static let algorithm = COMPRESSION_LZFSE

    private let data: NSData
    private let count, capacity: Int

    init(_ url: URL) throws {
        data = try NSData(contentsOf: url, options: .alwaysMapped)
        guard data.length > Self.headerSize, data.subdata(with: NSRange(location: 0, length: 8)) == Self.signature else { throw Failure() }
        count = Int(data.bytes.loadUnaligned(fromByteOffset: 8, as: UInt32.self))
        capacity = Int(data.bytes.loadUnaligned(fromByteOffset: 12, as: UInt32.self))
        guard Self.headerSize + (count + 1) * 8 <= data.length, position(count, 1) == data.length else { throw Failure() }
    }

    /// Where the first reading (`part` 0) or the data (1) of a block starts.
    private func position(_ block: Int, _ part: Int) -> Int {
        Int(data.bytes.loadUnaligned(fromByteOffset: Self.headerSize + (block * 2 + part) * 4, as: UInt32.self))
    }

    /// `reading` is in hiragana.
    func words(for reading: String) -> [(word: String, isSuggested: Bool)] {
        let key = Array(reading.utf8)
        // Lines with the same reading are always in one block: the last one whose first reading is not after it.
        var low = 0, high = count
        while low < high {
            let middle = (low + high) / 2
            let start = position(middle, 0), length = position(middle + 1, 0) - start
            let order = memcmp(data.bytes + start, key, min(length, key.count))
            if order < 0 || order == 0 && length <= key.count { low = middle + 1 } else { high = middle }
        }
        guard low > 0 else { return [] }
        let start = position(low - 1, 1)
        return withUnsafeTemporaryAllocation(of: UInt8.self, capacity: capacity) { buffer in
            let size = compression_decode_buffer(buffer.baseAddress!, capacity, (data.bytes + start).assumingMemoryBound(to: UInt8.self),
                                                 position(low, 1) - start, nil, Self.algorithm)
            var result = [(word: String, isSuggested: Bool)]()
            var line = 0
            while line < size {
                let end = line + (UnsafeRawPointer(memchr(buffer.baseAddress! + line, 10, size - line)!) - UnsafeRawPointer(buffer.baseAddress! + line))
                if end - line > key.count, buffer[line + key.count] == 9, memcmp(buffer.baseAddress! + line, key, key.count) == 0 {
                    let isSuggested = buffer[end - 1] != 9
                    result.append((String(decoding: buffer[(line + key.count + 1)..<(isSuggested ? end : end - 1)], as: UTF8.self), isSuggested))
                } else if !result.isEmpty {
                    break
                }
                line = end + 1
            }
            return result
        }
    }

    /// Makes the file from sorted lines.
    static func pack(_ lines: Data) -> Data {
        lines.withUnsafeBytes { lines in
            func end(of line: Int) -> Int { lines[line...].firstIndex(of: 10)! + 1 }
            func reading(_ line: Int) -> Slice<UnsafeRawBufferPointer> { lines[line..<lines[line...].firstIndex(of: 9)!] }
            var starts = [0]
            var line = 0
            while line < lines.count {
                let next = end(of: line)
                if next < lines.count, next - starts.last! >= blockSize, !reading(next).elementsEqual(reading(line)) { starts.append(next) }
                line = next
            }
            starts.append(lines.count)
            let capacity = zip(starts, starts.dropFirst()).map { $1 - $0 }.max()!
            var positions = [UInt32](), readings = Data(), blocks = Data()
            let readingsStart = headerSize + starts.count * 8
            let readingsEnd = readingsStart + starts.dropLast().reduce(0) { $0 + reading($1).count }
            var packed = [UInt8](repeating: 0, count: capacity * 2)
            for (start, end) in zip(starts, starts.dropFirst()) {
                positions += [UInt32(readingsStart + readings.count), UInt32(readingsEnd + blocks.count)]
                readings.append(contentsOf: reading(start))
                let size = compression_encode_buffer(&packed, packed.count, lines.baseAddress!.assumingMemoryBound(to: UInt8.self) + start,
                                                     end - start, nil, algorithm)
                precondition(size > 0)
                blocks.append(contentsOf: packed[..<size])
            }
            positions += [UInt32(readingsEnd), UInt32(readingsEnd + blocks.count)]
            var file = signature
            for number in [UInt32(starts.count - 1), UInt32(capacity)] + positions { withUnsafeBytes(of: number.littleEndian) { file.append(contentsOf: $0) } }
            return file + readings + blocks
        }
    }
}
