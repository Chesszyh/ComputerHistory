import Compression
import Darwin
import Foundation

/// 使用系统内置 Apple `Compression` 框架（`COMPRESSION_LZMA`）流式读写标准 `.xz` 归档，不依赖外部二进制。
extension EventArchive {
    private static let xzChunkSize = 64 * 1024

    private final class ErrorBox: @unchecked Sendable {
        private let lock = NSLock()
        private var error: Error?

        func set(_ newError: Error) {
            lock.lock()
            defer { lock.unlock() }
            if error == nil { error = newError }
        }

        func get() -> Error? {
            lock.lock()
            defer { lock.unlock() }
            return error
        }
    }

    static func compressXZ(source: URL, destination: URL) throws {
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        let fm = FileManager.default
        guard fm.createFile(
            atPath: destination.path,
            contents: nil,
            attributes: [.posixPermissions: 0o600]
        ) else {
            throw ArchiveError.failed("无法创建 xz 临时归档文件：\(destination.path)")
        }
        let output = try FileHandle(forWritingTo: destination)
        defer { try? output.close() }

        let dummy = UnsafeMutablePointer<UInt8>.allocate(capacity: 1)
        defer { dummy.deallocate() }
        var stream = compression_stream(
            dst_ptr: dummy,
            dst_size: 0,
            src_ptr: dummy,
            src_size: 0,
            state: nil
        )
        guard compression_stream_init(&stream, COMPRESSION_STREAM_ENCODE, COMPRESSION_LZMA) == COMPRESSION_STATUS_OK else {
            throw ArchiveError.failed("无法初始化 LZMA 压缩流。")
        }
        defer { compression_stream_destroy(&stream) }

        var dstBuffer = [UInt8](repeating: 0, count: xzChunkSize)
        var reachedEOF = false
        while true {
            let chunk: Data
            if reachedEOF {
                chunk = Data()
            } else {
                chunk = try input.read(upToCount: xzChunkSize) ?? Data()
                if chunk.isEmpty { reachedEOF = true }
            }
            let flags: Int32 = reachedEOF ? Int32(COMPRESSION_STREAM_FINALIZE.rawValue) : 0
            let finished = try chunk.withUnsafeBytes { rawSrc -> Bool in
                let srcBase = rawSrc.bindMemory(to: UInt8.self).baseAddress ?? UnsafePointer(dummy)
                stream.src_ptr = srcBase
                stream.src_size = rawSrc.count
                while true {
                    let status = dstBuffer.withUnsafeMutableBufferPointer { dst -> compression_status in
                        stream.dst_ptr = dst.baseAddress!
                        stream.dst_size = dst.count
                        return compression_stream_process(&stream, flags)
                    }
                    let produced = dstBuffer.count - stream.dst_size
                    if produced > 0 {
                        try output.write(contentsOf: dstBuffer.prefix(produced))
                    }
                    switch status {
                    case COMPRESSION_STATUS_OK:
                        if stream.src_size == 0 && (!reachedEOF || produced == 0) {
                            return false
                        }
                    case COMPRESSION_STATUS_END:
                        return true
                    case COMPRESSION_STATUS_ERROR:
                        throw ArchiveError.failed("xz 流式压缩失败。")
                    default:
                        throw ArchiveError.failed("xz 压缩返回未知状态。")
                    }
                }
            }
            if finished { break }
        }
    }

    static func withXZReader<T>(
        at url: URL,
        consumesEntireFile: Bool,
        _ body: (FileHandle) throws -> T
    ) throws -> T {
        let pipe = Pipe()
        let writeFD = pipe.fileHandleForWriting.fileDescriptor
        // 提前关闭读端（如仅读取首条事件）时避免触发进程级 SIGPIPE。
        _ = fcntl(writeFD, F_SETNOSIGPIPE, 1)

        let errorBox = ErrorBox()
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global(qos: .utility).async {
            defer {
                try? pipe.fileHandleForWriting.close()
                group.leave()
            }
            do {
                try decompressXZ(from: url, toFD: writeFD, ignoreBrokenPipe: !consumesEntireFile)
            } catch {
                errorBox.set(error)
            }
        }

        let result: Result<T, Error>
        do {
            let value = try body(pipe.fileHandleForReading)
            result = .success(value)
        } catch {
            result = .failure(error)
        }
        try? pipe.fileHandleForReading.close()
        group.wait()

        switch result {
        case .success(let value):
            if consumesEntireFile, let decodeError = errorBox.get() {
                throw decodeError
            }
            return value
        case .failure(let error):
            throw error
        }
    }

    private static func decompressXZ(from url: URL, toFD writeFD: Int32, ignoreBrokenPipe: Bool) throws {
        let input = try FileHandle(forReadingFrom: url)
        defer { try? input.close() }

        let dummy = UnsafeMutablePointer<UInt8>.allocate(capacity: 1)
        defer { dummy.deallocate() }
        var stream = compression_stream(
            dst_ptr: dummy,
            dst_size: 0,
            src_ptr: dummy,
            src_size: 0,
            state: nil
        )
        guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_LZMA) == COMPRESSION_STATUS_OK else {
            throw ArchiveError.failed("无法初始化 LZMA 解压流。")
        }
        defer { compression_stream_destroy(&stream) }

        var dstBuffer = [UInt8](repeating: 0, count: xzChunkSize)
        var reachedEOF = false
        var sawStreamEnd = false
        while !sawStreamEnd {
            let chunk: Data
            if reachedEOF {
                chunk = Data()
            } else {
                chunk = try input.read(upToCount: xzChunkSize) ?? Data()
                if chunk.isEmpty { reachedEOF = true }
            }
            let flags: Int32 = reachedEOF ? Int32(COMPRESSION_STREAM_FINALIZE.rawValue) : 0
            let stopEarly = try chunk.withUnsafeBytes { rawSrc -> Bool in
                let srcBase = rawSrc.bindMemory(to: UInt8.self).baseAddress ?? UnsafePointer(dummy)
                stream.src_ptr = srcBase
                stream.src_size = rawSrc.count
                while true {
                    let status = dstBuffer.withUnsafeMutableBufferPointer { dst -> compression_status in
                        stream.dst_ptr = dst.baseAddress!
                        stream.dst_size = dst.count
                        return compression_stream_process(&stream, flags)
                    }
                    let produced = dstBuffer.count - stream.dst_size
                    if produced > 0 {
                        let writtenOK = writeAll(
                            fd: writeFD,
                            bytes: dstBuffer,
                            count: produced,
                            ignoreBrokenPipe: ignoreBrokenPipe
                        )
                        if !writtenOK { return true }
                    }
                    switch status {
                    case COMPRESSION_STATUS_OK:
                        if stream.src_size == 0 && (produced == 0 || !reachedEOF) {
                            return false
                        }
                    case COMPRESSION_STATUS_END:
                        sawStreamEnd = true
                        return false
                    case COMPRESSION_STATUS_ERROR:
                        throw ArchiveError.failed("xz 归档损坏或无法解压。")
                    default:
                        throw ArchiveError.failed("xz 解压返回未知状态。")
                    }
                }
            }
            if stopEarly { return }
            if reachedEOF && !sawStreamEnd {
                throw ArchiveError.failed("xz 归档不完整：未检测到流结束标记。")
            }
        }
    }

    private static func writeAll(fd: Int32, bytes: [UInt8], count: Int, ignoreBrokenPipe: Bool) -> Bool {
        bytes.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return true }
            var offset = 0
            while offset < count {
                let written = Darwin.write(fd, base.advanced(by: offset), count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    if errno == EPIPE && ignoreBrokenPipe { return false }
                    return false
                }
                if written == 0 { return false }
                offset += written
            }
            return true
        }
    }
}
