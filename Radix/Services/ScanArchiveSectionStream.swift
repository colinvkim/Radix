import Compression
import Foundation

private nonisolated enum ScanArchiveSectionStreamConstants {
    static let encodedReadByteCount = 64 * 1_024
    static let codecOutputByteCount = 64 * 1_024
}

nonisolated enum ScanArchiveSectionStreamError: LocalizedError {
    case initialization
    case corrupted
    case truncated
    case trailingData
    case noProgress

    var errorDescription: String? {
        switch self {
        case .initialization:
            return String(
                localized: "Archive section compression could not be initialized.",
                comment: "Archive error detail when the system compression stream cannot be initialized."
            )
        case .corrupted:
            return String(
                localized: "The compressed archive section is corrupt.",
                comment: "Archive error detail when a compressed archive section cannot be decoded."
            )
        case .truncated:
            return String(
                localized: "The compressed archive section is truncated.",
                comment: "Archive error detail when a compressed archive section ends before its end marker."
            )
        case .trailingData:
            return String(
                localized: "The compressed archive section contains trailing data.",
                comment: "Archive error detail when bytes follow a compressed archive section end marker."
            )
        case .noProgress:
            return String(
                localized: "Archive section compression made no progress.",
                comment: "Archive error detail when a compression stream stalls."
            )
        }
    }
}

/// Presents decoded section bytes from either identity or LZFSE transport.
nonisolated final class ScanArchiveSectionReader {
    private let identityHandle: FileHandle?
    private let decoder: ScanArchiveLZFSEDecoder?
    private var isClosed = false

    init(
        url: URL,
        encoding: ScanArchiveSectionEncoding
    ) throws {
        let fileHandle = try FileHandle(forReadingFrom: url)
        if encoding == .lzfse {
            do {
                self.decoder = try ScanArchiveLZFSEDecoder(fileHandle: fileHandle)
                self.identityHandle = nil
            } catch {
                try? fileHandle.close()
                throw error
            }
        } else {
            self.identityHandle = fileHandle
            self.decoder = nil
        }
    }

    deinit {
        close()
    }

    func read(upToCount byteCount: Int) throws -> Data {
        guard !isClosed, byteCount > 0 else { return Data() }
        try Task.checkCancellation()
        if let decoder {
            return try decoder.read(upToCount: byteCount)
        }
        return try identityHandle?.read(upToCount: byteCount) ?? Data()
    }

    func close() {
        guard !isClosed else { return }
        isClosed = true
        if let decoder {
            decoder.close()
        } else {
            try? identityHandle?.close()
        }
    }
}

private nonisolated final class ScanArchiveLZFSEDecoder {
    private let fileHandle: FileHandle
    private var stream: compression_stream
    private let outputBuffer: UnsafeMutablePointer<UInt8>
    private var encodedBuffer = Data()
    private var encodedOffset = 0
    private var reachedSourceEOF = false
    private var reachedStreamEnd = false
    private var isInitialized = false
    private var isClosed = false

    init(fileHandle: FileHandle) throws {
        self.fileHandle = fileHandle
        outputBuffer = .allocate(
            capacity: ScanArchiveSectionStreamConstants.codecOutputByteCount
        )
        stream = compression_stream(
            dst_ptr: outputBuffer,
            dst_size: 0,
            src_ptr: UnsafePointer(outputBuffer),
            src_size: 0,
            state: nil
        )
        guard compression_stream_init(
            &stream,
            COMPRESSION_STREAM_DECODE,
            COMPRESSION_LZFSE
        ) == COMPRESSION_STATUS_OK else {
            outputBuffer.deallocate()
            throw ScanArchiveSectionStreamError.initialization
        }
        isInitialized = true
    }

    deinit {
        close()
        outputBuffer.deallocate()
    }

    func close() {
        guard !isClosed else { return }
        isClosed = true
        if isInitialized {
            _ = compression_stream_destroy(&stream)
            isInitialized = false
        }
        try? fileHandle.close()
    }

    func read(upToCount requestedByteCount: Int) throws -> Data {
        guard !isClosed, !reachedStreamEnd, requestedByteCount > 0 else {
            return Data()
        }
        let outputByteCount = min(
            requestedByteCount,
            ScanArchiveSectionStreamConstants.codecOutputByteCount
        )
        var mayConsumeRetainedByte = false

        while true {
            try Task.checkCancellation()
            if encodedOffset == encodedBuffer.count, !reachedSourceEOF {
                encodedBuffer = try fileHandle.read(
                    upToCount: ScanArchiveSectionStreamConstants.encodedReadByteCount
                ) ?? Data()
                encodedOffset = 0
                reachedSourceEOF = encodedBuffer.isEmpty
            }

            let availableSourceByteCount = encodedBuffer.count - encodedOffset
            // The system decoder reads ahead, so drain buffered output before offering the retained byte.
            let offeredSourceByteCount = availableSourceByteCount > 1
                ? availableSourceByteCount - 1
                : (mayConsumeRetainedByte ? availableSourceByteCount : 0)
            var consumedByteCount = 0
            var producedByteCount = 0
            var status = COMPRESSION_STATUS_OK

            encodedBuffer.withUnsafeBytes { rawBuffer in
                let source = rawBuffer.bindMemory(to: UInt8.self)
                if availableSourceByteCount > 0, let baseAddress = source.baseAddress {
                    stream.src_ptr = baseAddress.advanced(by: encodedOffset)
                } else {
                    stream.src_ptr = UnsafePointer(outputBuffer)
                }
                stream.src_size = offeredSourceByteCount
                stream.dst_ptr = outputBuffer
                stream.dst_size = outputByteCount

                let flags = reachedSourceEOF
                    ? Int32(COMPRESSION_STREAM_FINALIZE.rawValue)
                    : 0
                status = compression_stream_process(&stream, flags)
                consumedByteCount = offeredSourceByteCount - stream.src_size
                producedByteCount = outputByteCount - stream.dst_size
            }
            encodedOffset += consumedByteCount

            if status == COMPRESSION_STATUS_ERROR {
                throw reachedSourceEOF
                    ? ScanArchiveSectionStreamError.truncated
                    : ScanArchiveSectionStreamError.corrupted
            }
            if status == COMPRESSION_STATUS_END {
                try validateNoTrailingData()
                reachedStreamEnd = true
                if producedByteCount == 0 {
                    return Data()
                }
                return Data(bytes: outputBuffer, count: producedByteCount)
            }
            if producedByteCount > 0 {
                return Data(bytes: outputBuffer, count: producedByteCount)
            }
            if consumedByteCount > 0 {
                mayConsumeRetainedByte = false
                continue
            }
            if reachedSourceEOF {
                throw ScanArchiveSectionStreamError.truncated
            }
            if availableSourceByteCount == 1, !mayConsumeRetainedByte {
                mayConsumeRetainedByte = true
                continue
            }
            if availableSourceByteCount == 0 {
                continue
            }
            throw ScanArchiveSectionStreamError.noProgress
        }
    }

    private func validateNoTrailingData() throws {
        guard encodedOffset == encodedBuffer.count else {
            throw ScanArchiveSectionStreamError.trailingData
        }
        let trailingData = try fileHandle.read(upToCount: 1) ?? Data()
        guard trailingData.isEmpty else {
            throw ScanArchiveSectionStreamError.trailingData
        }
        reachedSourceEOF = true
    }
}
