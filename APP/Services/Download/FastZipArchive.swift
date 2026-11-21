import Foundation
import Compression

extension Data {
    func loadLEUInt16(at offset: Int) -> UInt16 {
        guard offset + 2 <= count else { return 0 }
        return UInt16(self[offset]) |
               (UInt16(self[offset + 1]) << 8)
    }

    func loadLEUInt32(at offset: Int) -> UInt32 {
        guard offset + 4 <= count else { return 0 }
        return UInt32(self[offset]) |
               (UInt32(self[offset + 1]) << 8) |
               (UInt32(self[offset + 2]) << 16) |
               (UInt32(self[offset + 3]) << 24)
    }

    func loadLEUInt64(at offset: Int) -> UInt64 {
        guard offset + 8 <= count else { return 0 }
        return UInt64(loadLEUInt32(at: offset)) | (UInt64(loadLEUInt32(at: offset + 4)) << 32)
    }
}

@objcMembers
final class FastZipArchive: NSObject, @unchecked Sendable {

    static let shared = FastZipArchive()

    private override init() {}

    func createZipFile(atPath path: String, withContentsOfDirectory directory: String) -> Bool {
        let fileManager = FileManager.default
        let sourceURL = URL(fileURLWithPath: directory)

        guard let enumerator = fileManager.enumerator(
            at: sourceURL,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey]
        ) else {

            return false
        }

        var entries: [(path: String, url: URL)] = []
        for case let fileURL as URL in enumerator {
            let relativePath = fileURL.path.replacingOccurrences(of: sourceURL.path + "/", with: "")
            entries.append((relativePath, fileURL))
        }

        return createZipFile(atPath: path, withFiles: entries)
    }

    func createZipFile(atPath path: String, withFiles files: [(path: String, url: URL)]) -> Bool {
        var outputData = Data()
        var centralDirectory = Data()
        var offset: UInt64 = 0

        for (relativePath, fileURL) in files {
            let isDirectory = relativePath.hasSuffix("/")

            do {
                if isDirectory {
                    let (header, central) = try createLocalFileHeader(
                        filename: relativePath,
                        compressedSize: 0,
                        uncompressedSize: 0,
                        crc32: 0,
                        compressionMethod: 0,
                        offset: offset
                    )
                    outputData.append(header)
                    offset += UInt64(header.count)
                    centralDirectory.append(central)
                } else {
                    let fileData = try Data(contentsOf: fileURL)
                    let (compressedData, crc32, compressionMethod) = compressData(data: fileData)

                    let (header, central) = try createLocalFileHeader(
                        filename: relativePath,
                        compressedSize: UInt64(compressedData.count),
                        uncompressedSize: UInt64(fileData.count),
                        crc32: crc32,
                        compressionMethod: compressionMethod,
                        offset: offset
                    )

                    outputData.append(header)
                    outputData.append(compressedData)
                    offset += UInt64(header.count + compressedData.count)
                    centralDirectory.append(central)
                }
            } catch {

                return false
            }
        }

        let centralDirOffset = offset
        let centralDirSize = UInt64(centralDirectory.count)
        outputData.append(centralDirectory)

        let eocd = createEndOfCentralDirectoryRecord(
            entryCount: UInt16(files.count),
            centralDirSize: centralDirSize,
            centralDirOffset: centralDirOffset
        )
        outputData.append(eocd)

        return FileManager.default.createFile(atPath: path, contents: outputData)
    }

    func addFiles(toZipAtPath zipPath: String, files: [(path: String, data: Data)]) -> Bool {
        let fileManager = FileManager.default

        guard fileManager.fileExists(atPath: zipPath) else {
            return false
        }

        var centralDirOffset = 0
        var originalTail = Data()
        var handle: FileHandle?

        do {
            let source = try FileHandle(forUpdating: URL(fileURLWithPath: zipPath))
            handle = source

            let totalSize = try source.seekToEnd()
            guard totalSize >= 22 else {
                try? source.close()
                return false
            }

            let tailLength = Int(min(totalSize, 65_557))
            try source.seek(toOffset: totalSize - UInt64(tailLength))
            guard let tail = try source.read(upToCount: tailLength),
                  let tailEOCD = Self.findEndOfCentralDirectoryImpl(in: tail) else {
                try? source.close()
                return false
            }

            centralDirOffset = Int(tailEOCD.centralDirOffset)
            let centralDirSize = Int(tailEOCD.centralDirSize)
            guard centralDirOffset >= 0, centralDirSize >= 0,
                  centralDirOffset + centralDirSize <= Int(totalSize) else {
                try? source.close()
                return false
            }

            try source.seek(toOffset: UInt64(centralDirOffset))
            guard let centralDirData = try source.read(upToCount: centralDirSize),
                  centralDirData.count == centralDirSize else {
                try? source.close()
                return false
            }

            originalTail = centralDirData + (try source.read(upToCount: Int(totalSize) - centralDirOffset - centralDirSize) ?? Data())

            let centralDirEOCD = Self.EndOfCentralDirectory(
                signature: tailEOCD.signature,
                diskNumber: tailEOCD.diskNumber,
                centralDirDisk: tailEOCD.centralDirDisk,
                entriesOnDisk: tailEOCD.entriesOnDisk,
                totalEntries: tailEOCD.totalEntries,
                centralDirSize: UInt64(centralDirSize),
                centralDirOffset: 0,
                commentLength: tailEOCD.commentLength,
                fileOffset: 0,
                isZip64: false
            )
            let existingEntries = try Self.readCentralDirectoryImpl(from: centralDirData, eocd: centralDirEOCD)

            try source.truncate(atOffset: UInt64(centralDirOffset))
            try source.seek(toOffset: UInt64(centralDirOffset))

            var currentOffset = UInt64(centralDirOffset)
            var newCentralDir = Data()

            for (filePath, fileData) in files {
                let (compressedData, crc32, compressionMethod) = compressData(data: fileData)

                let (localHeader, centralHeader) = try createLocalFileHeader(
                    filename: filePath,
                    compressedSize: UInt64(compressedData.count),
                    uncompressedSize: UInt64(fileData.count),
                    crc32: crc32,
                    compressionMethod: compressionMethod,
                    offset: currentOffset
                )

                try source.write(contentsOf: localHeader)
                try source.write(contentsOf: compressedData)
                currentOffset += UInt64(localHeader.count + compressedData.count)

                newCentralDir.append(centralHeader)
            }

            try source.write(contentsOf: centralDirData)
            try source.write(contentsOf: newCentralDir)

            let eocdRecord = createEndOfCentralDirectoryRecord(
                entryCount: UInt16(existingEntries.count + files.count),
                centralDirSize: UInt64(centralDirData.count + newCentralDir.count),
                centralDirOffset: currentOffset
            )
            try source.write(contentsOf: eocdRecord)

            try source.synchronize()
            try source.close()
            handle = nil

            return true

        } catch {

            if let handle, !originalTail.isEmpty {
                try? handle.truncate(atOffset: UInt64(centralDirOffset))
                try? handle.seek(toOffset: UInt64(centralDirOffset))
                try? handle.write(contentsOf: originalTail)
                try? handle.synchronize()
            }
            try? handle?.close()
            return false
        }
    }

    private func compressData(data: Data) -> (data: Data, crc32: UInt32, method: UInt16) {
        let crc = crc32(data: data)

        guard data.count > 1024 else {
            return (data, crc, 0)
        }

        let sourceBuffer = [UInt8](data)
        let destinationBuffer = UnsafeMutablePointer<UInt8>.allocate(
            capacity: data.count
        )
        defer { destinationBuffer.deallocate() }

        let compressedSize = compression_encode_buffer(
            destinationBuffer,
            data.count,
            sourceBuffer,
            data.count,
            nil,
            COMPRESSION_ZLIB
        )

        guard compressedSize > 0 && compressedSize < data.count else {
            return (data, crc, 0)
        }

        let compressedData = Data(bytes: destinationBuffer, count: compressedSize)
        return (compressedData, crc, 8)
    }

    private func decompressData(data: Data, expectedSize: Int) -> Data? {
        guard data.count > 0 && expectedSize > 0 else { return Data() }

        let sourceBuffer = [UInt8](data)
        let destinationBuffer = UnsafeMutablePointer<UInt8>.allocate(capacity: expectedSize)
        defer { destinationBuffer.deallocate() }

        let decompressedSize = compression_decode_buffer(
            destinationBuffer,
            expectedSize,
            sourceBuffer,
            data.count,
            nil,
            COMPRESSION_ZLIB
        )

        guard decompressedSize == expectedSize else {
            return nil
        }

        return Data(bytes: destinationBuffer, count: decompressedSize)
    }

    private func crc32(data: Data) -> UInt32 {
        return data.withUnsafeBytes { buffer in
            let bytes = buffer.bindMemory(to: UInt8.self)
            var crc: UInt32 = 0xFFFFFFFF
            for byte in bytes {
                crc ^= UInt32(byte)
                for _ in 0..<8 {
                    if crc & 1 != 0 {
                        crc = (crc >> 1) ^ 0xEDB88320
                    } else {
                        crc >>= 1
                    }
                }
            }
            return ~crc
        }
    }

    struct CentralDirectoryEntry {
        let signature: UInt32
        let versionMadeBy: UInt16
        let versionNeeded: UInt16
        let flags: UInt16
        let compressionMethod: UInt16
        let lastModTime: UInt16
        let lastModDate: UInt16
        let crc32: UInt32
        let compressedSize: UInt64
        let uncompressedSize: UInt64
        let filenameLength: UInt16
        let extraFieldLength: UInt16
        let commentLength: UInt16
        let diskNumberStart: UInt16
        let internalAttrs: UInt16
        let externalAttrs: UInt32
        let localHeaderOffset: UInt64
        let filename: String
        let extraField: Data
        let comment: String
    }

    struct EndOfCentralDirectory {
        let signature: UInt32
        let diskNumber: UInt16
        let centralDirDisk: UInt16
        let entriesOnDisk: Int
        let totalEntries: Int
        let centralDirSize: UInt64
        let centralDirOffset: UInt64
        let commentLength: UInt16
        let fileOffset: Int
        let isZip64: Bool
    }

    static func findEndOfCentralDirectory(in data: Data) -> EndOfCentralDirectory? {
        return findEndOfCentralDirectoryImpl(in: data)
    }

    static func readCentralDirectory(from data: Data, eocd: EndOfCentralDirectory) throws -> [CentralDirectoryEntry] {
        return try readCentralDirectoryImpl(from: data, eocd: eocd)
    }

    static func extractSingleEntry(
        from data: Data,
        entry: CentralDirectoryEntry
    ) throws -> Data {
        return try extractSingleEntryImpl(from: data, entry: entry)
    }

    private static func findEndOfCentralDirectoryImpl(in data: Data) -> EndOfCentralDirectory? {
        guard data.count >= 22 else { return nil }

        let searchLength = min(65535 + 22, data.count)
        let lowest = data.count - 22
        let startSearch = data.count - searchLength

        // 从文件尾部往前找，取最后一个签名合法且注释长度自洽的记录。
        var fallback: Int?
        var i = lowest
        while i >= startSearch {
            if data[i] == 0x50 && data[i + 1] == 0x4B &&
               data[i + 2] == 0x05 && data[i + 3] == 0x06 {
                let commentLength = Int(data.loadLEUInt16(at: i + 20))
                if i + 22 + commentLength == data.count {
                    return makeEndRecord(data: data, offset: i)
                }
                if i + 22 + commentLength <= data.count, fallback == nil {
                    fallback = i
                }
            }
            i -= 1
        }
        guard let offset = fallback else { return nil }
        return makeEndRecord(data: data, offset: offset)
    }

    private static func makeEndRecord(data: Data, offset: Int) -> EndOfCentralDirectory {
        let commentLength = data.loadLEUInt16(at: offset + 20)

        // ZIP64：EOCD 前一条 20 字节的 locator 指向 64 位记录，32 位字段全是 0xFFFF/0xFFFFFFFF。
        let locatorOffset = offset - 20
        if locatorOffset >= 0,
           data.loadLEUInt32(at: locatorOffset) == 0x07064b50,
           let record = readZip64Record(data: data, locatorOffset: locatorOffset) {
            return EndOfCentralDirectory(
                signature: 0x06054b50,
                diskNumber: data.loadLEUInt16(at: offset + 4),
                centralDirDisk: data.loadLEUInt16(at: offset + 6),
                entriesOnDisk: Int(record.totalEntries),
                totalEntries: Int(record.totalEntries),
                centralDirSize: record.centralDirSize,
                centralDirOffset: record.centralDirOffset,
                commentLength: commentLength,
                fileOffset: offset,
                isZip64: true
            )
        }

        return EndOfCentralDirectory(
            signature: 0x06054b50,
            diskNumber: data.loadLEUInt16(at: offset + 4),
            centralDirDisk: data.loadLEUInt16(at: offset + 6),
            entriesOnDisk: Int(data.loadLEUInt16(at: offset + 8)),
            totalEntries: Int(data.loadLEUInt16(at: offset + 10)),
            centralDirSize: UInt64(data.loadLEUInt32(at: offset + 12)),
            centralDirOffset: UInt64(data.loadLEUInt32(at: offset + 16)),
            commentLength: commentLength,
            fileOffset: offset,
            isZip64: false
        )
    }

    private static func readZip64Record(
        data: Data,
        locatorOffset: Int
    ) -> (totalEntries: UInt64, centralDirSize: UInt64, centralDirOffset: UInt64)? {
        guard locatorOffset + 20 <= data.count else { return nil }
        let rawOffset = data.loadLEUInt64(at: locatorOffset + 8)
        guard rawOffset <= UInt64(Int.max) else { return nil }
        let recordOffset = Int(rawOffset)
        guard recordOffset >= 0, recordOffset + 56 <= data.count,
              data.loadLEUInt32(at: recordOffset) == 0x06064b50 else { return nil }

        let totalEntries = data.loadLEUInt64(at: recordOffset + 32)
        let centralDirSize = data.loadLEUInt64(at: recordOffset + 40)
        let centralDirOffset = data.loadLEUInt64(at: recordOffset + 48)
        return (totalEntries, centralDirSize, centralDirOffset)
    }

    private static func readCentralDirectoryImpl(from data: Data, eocd: EndOfCentralDirectory) throws -> [CentralDirectoryEntry] {
        var entries: [CentralDirectoryEntry] = []

        guard eocd.centralDirOffset <= UInt64(Int.max),
              eocd.centralDirSize <= UInt64(Int.max) else {
            throw NSError(domain: "FastZip", code: -30, userInfo: [NSLocalizedDescriptionKey: "zip_err_central_dir_oob".localized])
        }
        let offset = Int(eocd.centralDirOffset)
        let size = Int(eocd.centralDirSize)
        guard offset >= 0, offset <= data.count, size <= data.count - offset else {
            throw NSError(domain: "FastZip", code: -30, userInfo: [NSLocalizedDescriptionKey: "zip_err_central_dir_oob".localized])
        }
        let endOffset = offset + size

        var cursor = offset
        while cursor < endOffset {
            guard cursor + 46 <= data.count else { break }

            let signature = data.loadLEUInt32(at: cursor)
            guard signature == 0x02014b50 else {
                cursor += 1
                continue
            }

            let filenameLength = data.loadLEUInt16(at: cursor + 28)
            let extraFieldLength = data.loadLEUInt16(at: cursor + 30)
            let commentLength = data.loadLEUInt16(at: cursor + 32)

            let entrySize = 46 + Int(filenameLength) + Int(extraFieldLength) + Int(commentLength)
            guard cursor + entrySize <= data.count else { break }

            let compressionMethod = data.loadLEUInt16(at: cursor + 10)
            let crc32 = data.loadLEUInt32(at: cursor + 16)
            var compressedSize = UInt64(data.loadLEUInt32(at: cursor + 20))
            var uncompressedSize = UInt64(data.loadLEUInt32(at: cursor + 24))
            var localHeaderOffset = UInt64(data.loadLEUInt32(at: cursor + 42))

            let filenameStart = cursor + 46
            let filenameData = data[filenameStart..<filenameStart+Int(filenameLength)]
            let filename = String(data: filenameData, encoding: .utf8) ?? ""

            let extraStart = filenameStart + Int(filenameLength)
            let extraField = Data(data[extraStart..<extraStart+Int(extraFieldLength)])

            let commentStart = extraStart + Int(extraFieldLength)
            let commentData = data[commentStart..<commentStart+Int(commentLength)]
            let comment = String(data: commentData, encoding: .utf8) ?? ""

            // ZIP64 扩展字段 0x0001 按 uncompressed / compressed / offset 的顺序补齐 64 位值。
            if compressedSize == 0xFFFF_FFFF || uncompressedSize == 0xFFFF_FFFF || localHeaderOffset == 0xFFFF_FFFF {
                if let zip64 = parseZip64Extra(extraField,
                                               needsUncompressed: uncompressedSize == 0xFFFF_FFFF,
                                               needsCompressed: compressedSize == 0xFFFF_FFFF,
                                               needsOffset: localHeaderOffset == 0xFFFF_FFFF) {
                    if let value = zip64.uncompressed { uncompressedSize = value }
                    if let value = zip64.compressed { compressedSize = value }
                    if let value = zip64.offset { localHeaderOffset = value }
                }
            }

            entries.append(CentralDirectoryEntry(
                signature: signature,
                versionMadeBy: data.loadLEUInt16(at: cursor + 4),
                versionNeeded: data.loadLEUInt16(at: cursor + 6),
                flags: data.loadLEUInt16(at: cursor + 8),
                compressionMethod: compressionMethod,
                lastModTime: data.loadLEUInt16(at: cursor + 12),
                lastModDate: data.loadLEUInt16(at: cursor + 14),
                crc32: crc32,
                compressedSize: compressedSize,
                uncompressedSize: uncompressedSize,
                filenameLength: filenameLength,
                extraFieldLength: extraFieldLength,
                commentLength: commentLength,
                diskNumberStart: data.loadLEUInt16(at: cursor + 34),
                internalAttrs: data.loadLEUInt16(at: cursor + 36),
                externalAttrs: data.loadLEUInt32(at: cursor + 38),
                localHeaderOffset: localHeaderOffset,
                filename: filename,
                extraField: extraField,
                comment: comment
            ))

            cursor += entrySize
        }

        return entries
    }

    private static func parseZip64Extra(
        _ extra: Data,
        needsUncompressed: Bool,
        needsCompressed: Bool,
        needsOffset: Bool
    ) -> (uncompressed: UInt64?, compressed: UInt64?, offset: UInt64?)? {
        var cursor = 0
        while cursor + 4 <= extra.count {
            let headerID = extra.loadLEUInt16(at: cursor)
            let dataSize = Int(extra.loadLEUInt16(at: cursor + 2))
            let dataStart = cursor + 4
            guard dataStart + dataSize <= extra.count else { return nil }

            if headerID == 0x0001 {
                var field = dataStart
                var result: (uncompressed: UInt64?, compressed: UInt64?, offset: UInt64?) = (nil, nil, nil)
                if needsUncompressed, field + 8 <= dataStart + dataSize {
                    result.uncompressed = extra.loadLEUInt64(at: field)
                    field += 8
                }
                if needsCompressed, field + 8 <= dataStart + dataSize {
                    result.compressed = extra.loadLEUInt64(at: field)
                    field += 8
                }
                if needsOffset, field + 8 <= dataStart + dataSize {
                    result.offset = extra.loadLEUInt64(at: field)
                }
                return result
            }
            cursor = dataStart + dataSize
        }
        return nil
    }

    private static func extractSingleEntryImpl(
        from data: Data,
        entry: CentralDirectoryEntry
    ) throws -> Data {
        guard entry.localHeaderOffset <= UInt64(Int.max),
              entry.compressedSize <= UInt64(Int.max) else {
            throw NSError(domain: "FastZip", code: -10, userInfo: [NSLocalizedDescriptionKey: "zip_err_local_header_oob".localized])
        }
        let localHeaderOffset = Int(entry.localHeaderOffset)
        guard localHeaderOffset >= 0, localHeaderOffset <= data.count - 30 else {
            throw NSError(domain: "FastZip", code: -10, userInfo: [NSLocalizedDescriptionKey: "zip_err_local_header_oob".localized])
        }

        let filenameLen = data.loadLEUInt16(at: localHeaderOffset + 26)
        let extraFieldLen = data.loadLEUInt16(at: localHeaderOffset + 28)

        let dataOffset = localHeaderOffset + 30 + Int(filenameLen) + Int(extraFieldLen)
        let compressedSize = Int(entry.compressedSize)

        guard dataOffset + compressedSize <= data.count else {
            throw NSError(domain: "FastZip", code: -11, userInfo: [NSLocalizedDescriptionKey: "zip_err_data_oob".localized])
        }

        let compressedData = data[dataOffset..<dataOffset+compressedSize]

        if entry.compressionMethod == 0 {
            return compressedData
        } else if entry.compressionMethod == 8 {
            let sourceBuffer = [UInt8](compressedData)
            let expectedSize = Int(entry.uncompressedSize)
            let destinationBuffer = UnsafeMutablePointer<UInt8>.allocate(capacity: expectedSize)
            defer { destinationBuffer.deallocate() }

            let decompressedSize = compression_decode_buffer(
                destinationBuffer,
                expectedSize,
                sourceBuffer,
                compressedData.count,
                nil,
                COMPRESSION_ZLIB
            )

            guard decompressedSize == expectedSize else {
                throw NSError(domain: "FastZip", code: -12, userInfo: [NSLocalizedDescriptionKey: "zip_err_inflate_failed".localized])
            }

            return Data(bytes: destinationBuffer, count: decompressedSize)
        } else {
            throw NSError(domain: "FastZip", code: -13, userInfo: [NSLocalizedDescriptionKey: "zip_err_unsupported_method".localized])
        }
    }

    private func extractEntry(
        _ entry: CentralDirectoryEntry,
        from data: Data,
        to destURL: URL
    ) throws {
        let fileManager = FileManager.default
        let destPath = destURL.appendingPathComponent(entry.filename)

        let baseStd = destURL.standardizedFileURL
        let destStd = destPath.standardizedFileURL
        guard destStd.path == baseStd.path || destStd.path.hasPrefix(baseStd.path + "/") else {
            throw NSError(domain: "FastZip", code: -20, userInfo: [NSLocalizedDescriptionKey: "zip_err_path_traversal".localized(entry.filename)])
        }

        if entry.filename.hasSuffix("/") {
            try fileManager.createDirectory(at: destPath, withIntermediateDirectories: true)
            return
        }

        let dirPath = destPath.deletingLastPathComponent()
        try fileManager.createDirectory(at: dirPath, withIntermediateDirectories: true)

        guard entry.localHeaderOffset <= UInt64(Int.max),
              entry.compressedSize <= UInt64(Int.max) else {
            throw NSError(domain: "FastZip", code: -10, userInfo: [NSLocalizedDescriptionKey: "zip_err_local_header_oob".localized])
        }
        let localHeaderOffset = Int(entry.localHeaderOffset)
        guard localHeaderOffset >= 0, localHeaderOffset <= data.count - 30 else {
            throw NSError(domain: "FastZip", code: -1, userInfo: [NSLocalizedDescriptionKey: "zip_err_local_header_oob".localized])
        }

        let filenameLen = data.loadLEUInt16(at: localHeaderOffset + 26)
        let extraFieldLen = data.loadLEUInt16(at: localHeaderOffset + 28)

        let dataOffset = localHeaderOffset + 30 + Int(filenameLen) + Int(extraFieldLen)
        let compressedSize = Int(entry.compressedSize)

        guard dataOffset + compressedSize <= data.count else {
            throw NSError(domain: "FastZip", code: -2, userInfo: [NSLocalizedDescriptionKey: "zip_err_data_oob".localized])
        }

        let compressedData = data[dataOffset..<dataOffset+compressedSize]

        let decompressedData: Data

        if entry.compressionMethod == 0 {
            decompressedData = compressedData
        } else if entry.compressionMethod == 8 {
            guard let decompressed = decompressData(
                data: compressedData,
                expectedSize: Int(entry.uncompressedSize)
            ) else {
                throw NSError(domain: "FastZip", code: -3, userInfo: [NSLocalizedDescriptionKey: "zip_err_inflate_failed_detail".localized(entry.filename)])
            }
            decompressedData = decompressed
        } else {
            throw NSError(domain: "FastZip", code: -4, userInfo: [NSLocalizedDescriptionKey: "zip_err_unsupported_method_detail".localized(String(entry.compressionMethod))])
        }

        try decompressedData.write(to: destPath)
    }

    private func createLocalFileHeader(
        filename: String,
        compressedSize: UInt64,
        uncompressedSize: UInt64,
        crc32: UInt32,
        compressionMethod: UInt16,
        offset: UInt64
    ) throws -> (localHeader: Data, centralHeader: Data) {
        guard let filenameData = filename.data(using: .utf8) else {
            throw NSError(domain: "FastZip", code: -7, userInfo: [NSLocalizedDescriptionKey: "zip_err_filename_encoding".localized])
        }
        // 这里只写传统 ZIP 头，超过 4GB 的条目或超长文件名会写坏包，直接报错而不是截断。
        guard filenameData.count <= Int(UInt16.max),
              compressedSize < 0xFFFF_FFFF,
              uncompressedSize < 0xFFFF_FFFF,
              offset < 0xFFFF_FFFF else {
            throw NSError(domain: "FastZip", code: -8, userInfo: [NSLocalizedDescriptionKey: "zip_err_files_too_large".localized])
        }

        var filenameLen = UInt16(filenameData.count)
        var extraFieldLen: UInt16 = 0

        var localHeader = Data()
        localHeader.append(contentsOf: [0x50, 0x4B, 0x03, 0x04])

        var version: UInt16 = 20
        withUnsafeBytes(of: &version) { localHeader.append(contentsOf: $0) }

        var flags: UInt16 = 0
        withUnsafeBytes(of: &flags) { localHeader.append(contentsOf: $0) }

        var method = compressionMethod
        withUnsafeBytes(of: &method) { localHeader.append(contentsOf: $0) }

        var modTime: UInt16 = 0
        withUnsafeBytes(of: &modTime) { localHeader.append(contentsOf: $0) }

        var modDate: UInt16 = 0
        withUnsafeBytes(of: &modDate) { localHeader.append(contentsOf: $0) }

        withUnsafeBytes(of: crc32) { localHeader.append(contentsOf: $0) }

        var compSize = UInt32(truncatingIfNeeded: compressedSize)
        withUnsafeBytes(of: &compSize) { localHeader.append(contentsOf: $0) }

        var uncompSize = UInt32(truncatingIfNeeded: uncompressedSize)
        withUnsafeBytes(of: &uncompSize) { localHeader.append(contentsOf: $0) }

        withUnsafeBytes(of: &filenameLen) { localHeader.append(contentsOf: $0) }

        withUnsafeBytes(of: &extraFieldLen) { localHeader.append(contentsOf: $0) }

        localHeader.append(filenameData)

        var centralHeader = Data()
        centralHeader.append(contentsOf: [0x50, 0x4B, 0x01, 0x02])

        var versionMade: UInt16 = 20
        withUnsafeBytes(of: &versionMade) { centralHeader.append(contentsOf: $0) }

        var versionNeed: UInt16 = 20
        withUnsafeBytes(of: &versionNeed) { centralHeader.append(contentsOf: $0) }

        withUnsafeBytes(of: &flags) { centralHeader.append(contentsOf: $0) }
        withUnsafeBytes(of: &method) { centralHeader.append(contentsOf: $0) }
        withUnsafeBytes(of: &modTime) { centralHeader.append(contentsOf: $0) }
        withUnsafeBytes(of: &modDate) { centralHeader.append(contentsOf: $0) }
        withUnsafeBytes(of: crc32) { centralHeader.append(contentsOf: $0) }
        withUnsafeBytes(of: &compSize) { centralHeader.append(contentsOf: $0) }
        withUnsafeBytes(of: &uncompSize) { centralHeader.append(contentsOf: $0) }
        withUnsafeBytes(of: &filenameLen) { centralHeader.append(contentsOf: $0) }
        withUnsafeBytes(of: &extraFieldLen) { centralHeader.append(contentsOf: $0) }

        var commentLen: UInt16 = 0
        withUnsafeBytes(of: &commentLen) { centralHeader.append(contentsOf: $0) }

        var diskStart: UInt16 = 0
        withUnsafeBytes(of: &diskStart) { centralHeader.append(contentsOf: $0) }

        var internalAttr: UInt16 = 0
        withUnsafeBytes(of: &internalAttr) { centralHeader.append(contentsOf: $0) }

        var externalAttr: UInt32 = 0
        withUnsafeBytes(of: &externalAttr) { centralHeader.append(contentsOf: $0) }

        var localOffset = UInt32(truncatingIfNeeded: offset)
        withUnsafeBytes(of: &localOffset) { centralHeader.append(contentsOf: $0) }

        centralHeader.append(filenameData)

        return (localHeader, centralHeader)
    }

    private func createEndOfCentralDirectoryRecord(
        entryCount: UInt16,
        centralDirSize: UInt64,
        centralDirOffset: UInt64
    ) -> Data {
        var data = Data()
        data.append(contentsOf: [0x50, 0x4B, 0x05, 0x06])

        var diskNum: UInt16 = 0
        withUnsafeBytes(of: &diskNum) { data.append(contentsOf: $0) }

        var cdDisk: UInt16 = 0
        withUnsafeBytes(of: &cdDisk) { data.append(contentsOf: $0) }

        withUnsafeBytes(of: entryCount) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: entryCount) { data.append(contentsOf: $0) }

        var cdSize = UInt32(truncatingIfNeeded: centralDirSize)
        withUnsafeBytes(of: &cdSize) { data.append(contentsOf: $0) }

        var cdOffset = UInt32(truncatingIfNeeded: centralDirOffset)
        withUnsafeBytes(of: &cdOffset) { data.append(contentsOf: $0) }

        var commentLen: UInt16 = 0
        withUnsafeBytes(of: &commentLen) { data.append(contentsOf: $0) }

        return data
    }
}
