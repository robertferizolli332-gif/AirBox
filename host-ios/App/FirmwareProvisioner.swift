import Compression
import Foundation
import SwiftUI
import zlib

struct AirBoxFirmwareRelease: Identifiable, Hashable {
    let id: String
    let name: String
    let deviceIdentifier: String
    let build: String
    let url: URL
    let expectedBytes: Int64
    let signed: Bool
}

private struct AirBoxZIPEntry {
    let name: String
    let method: UInt16
    let compressedSize: UInt64
    let uncompressedSize: UInt64
    let localHeaderOffset: UInt64
}

/// Streaming ZIP-entry decompressor supporting Store (0), DEFLATE (8) and
/// Apple LZFSE (99) using zlib and the Apple Compression framework.
private final class AirBoxDecompressor {
    enum Method: UInt16 {
        case store = 0
        case deflate = 8
        case lzfse = 99
    }

    private let method: Method
    private var inflateStream = z_stream()
    /// Zero-initialized raw storage: Xcode 27.2 imports `compression_stream`'s
    /// pointer fields as non-optional, so a memberwise `nil` initializer is
    /// unavailable. `compression_stream_init` populates the struct after we
    /// hand it zeroed memory (C NULL pointers).
    private let compressionStream: UnsafeMutablePointer<compression_stream> = {
        let size = MemoryLayout<compression_stream>.size
        let raw = UnsafeMutableRawPointer.allocate(byteCount: size,
                                                  alignment: MemoryLayout<compression_stream>.alignment)
        raw.initializeMemory(as: UInt8.self, repeating: 0, count: size)
        return raw.bindMemory(to: compression_stream.self, capacity: 1)
    }()
    private var lzfseActive = false

    init(method: UInt16) throws {
        guard let known = Method(rawValue: method) else {
            compressionStream.deallocate()
            throw AirBoxProvisionerError.invalidArchive("unsupported compression method \(method)")
        }
        self.method = known
        switch known {
        case .deflate:
            let status = inflateInit2_(&inflateStream,
                                       -MAX_WBITS,
                                       zlibVersion(),
                                       Int32(MemoryLayout<z_stream>.size))
            guard status == Z_OK else {
                throw AirBoxProvisionerError.decompressionFailed("inflateInit2_ returned \(status)")
            }
        case .lzfse:
            let status = compression_stream_init(compressionStream,
                                                 COMPRESSION_STREAM_DECODE,
                                                 COMPRESSION_LZFSE)
            guard status == COMPRESSION_STATUS_OK else {
                throw AirBoxProvisionerError.decompressionFailed("compression_stream_init failed")
            }
            lzfseActive = true
        case .store:
            break
        }
    }

    deinit {
        if method == .deflate {
            _ = inflateEnd(&inflateStream)
        } else if lzfseActive {
            _ = compression_stream_destroy(compressionStream)
        }
        compressionStream.deinitialize(count: 1)
        compressionStream.deallocate()
    }

    /// Feeds one compressed chunk and returns all decoded bytes produced.
    func push(_ bytes: [UInt8], finalize: Bool) throws -> Data {
        switch method {
        case .store:
            return Data(bytes)
        case .deflate:
            return try pushDeflate(bytes, finalize: finalize)
        case .lzfse:
            return try pushLZFSE(bytes, finalize: finalize)
        }
    }

    private func pushDeflate(_ bytes: [UInt8], finalize: Bool) throws -> Data {
        let outputLimit = 1 << 18
        let dst = UnsafeMutablePointer<UInt8>.allocate(capacity: outputLimit)
        let src = UnsafeMutablePointer<UInt8>.allocate(capacity: max(bytes.count, 1))
        defer {
            dst.deallocate()
            src.deallocate()
        }
        if !bytes.isEmpty {
            bytes.withUnsafeBufferPointer { buffer in
                src.initialize(from: buffer.baseAddress!, count: bytes.count)
            }
        }
        inflateStream.next_in = src
        inflateStream.avail_in = uInt(bytes.count)
        var output = Data()
        var finished = false
        repeat {
            inflateStream.next_out = dst
            inflateStream.avail_out = uInt(outputLimit)
            let status = inflate(&inflateStream, finalize ? Z_FINISH : Z_NO_FLUSH)
            let produced = outputLimit - Int(inflateStream.avail_out)
            if produced > 0 {
                output.append(dst, count: produced)
            }
            if status == Z_STREAM_END {
                finished = true
                break
            }
            if status != Z_OK && status != Z_BUF_ERROR {
                throw AirBoxProvisionerError.decompressionFailed("inflate returned \(status)")
            }
            if inflateStream.avail_in == 0 && produced == 0 {
                break
            }
        } while !finished
        return output
    }

    private func pushLZFSE(_ bytes: [UInt8], finalize: Bool) throws -> Data {
        let outputLimit = 1 << 18
        let dst = UnsafeMutablePointer<UInt8>.allocate(capacity: outputLimit)
        let src = UnsafeMutablePointer<UInt8>.allocate(capacity: max(bytes.count, 1))
        defer {
            dst.deallocate()
            src.deallocate()
        }
        if !bytes.isEmpty {
            bytes.withUnsafeBufferPointer { buffer in
                src.initialize(from: buffer.baseAddress!, count: bytes.count)
            }
        }
        compressionStream.pointee.src_ptr = UnsafePointer(src)
        compressionStream.pointee.src_size = bytes.count
        var output = Data()
        repeat {
            compressionStream.pointee.dst_ptr = dst
            compressionStream.pointee.dst_size = outputLimit
            let flags: Int32 = finalize ? Int32(COMPRESSION_STREAM_FINALIZE.rawValue) : 0
            let status = compression_stream_process(compressionStream, flags)
            let produced = outputLimit - compressionStream.pointee.dst_size
            if produced > 0 {
                output.append(dst, count: produced)
            }
            if status == COMPRESSION_STATUS_END {
                return output
            }
            if status == COMPRESSION_STATUS_ERROR {
                throw AirBoxProvisionerError.decompressionFailed("compression_stream_process failed")
            }
            if compressionStream.pointee.src_size == 0 && produced == 0 {
                break
            }
        } while true
        return output
    }
}

enum AirBoxProvisionerError: LocalizedError {
    case invalidArchive(String)
    case decompressionFailed(String)
    case networkFailed(String)
    case missingFirmware(String)
    case fileIOFailed(String)

    var errorDescription: String? {
        switch self {
        case .invalidArchive(let detail): return "Invalid IPSW archive: \(detail)"
        case .decompressionFailed(let detail): return "Decompression failed: \(detail)"
        case .networkFailed(let detail): return "Download failed: \(detail)"
        case .missingFirmware(let detail): return "Firmware incomplete: \(detail)"
        case .fileIOFailed(let detail): return "File I/O failed: \(detail)"
        }
    }
}

final class FirmwareProvisioner: NSObject, ObservableObject, URLSessionDownloadDelegate {
    static let shared = FirmwareProvisioner()

    @Published private(set) var isBusy = false
    @Published private(set) var progress: Double = 0
    @Published private(set) var statusMessage = "Ready to provision tvOS firmware."
    @Published private(set) var releases: [AirBoxFirmwareRelease] = FirmwareProvisioner.defaultManifest
    @Published private(set) var selectedRelease: AirBoxFirmwareRelease?

    private var session: URLSession!
    private var activeDownload: URLSessionDownloadTask?
    private var extractBaseProgress: Double = 0
    private var preferredMemoryMB: UInt = 3072

    /// Official Apple CDN firmware URLs for Apple TV HD (AppleTV5,3) and
    /// Apple TV 4K (AppleTV6,2), plus a full OTA fallback for AppleTV6,2.
    static let defaultManifest: [AirBoxFirmwareRelease] = [
        AirBoxFirmwareRelease(
            id: "AppleTV5,3-18M60",
            name: "Apple TV HD (AppleTV5,3) · tvOS 14.7 (18M60)",
            deviceIdentifier: "AppleTV5,3",
            build: "18M60",
            url: URL(string: "https://updates.cdn-apple.com/2021SummerFCS/fullrestores/071-21018/44074CDE-BB78-4AFB-A928-BF05CD304FF6/AppleTV5,3_14.7_18M60_Restore.ipsw")!,
            expectedBytes: 2_997_496_093,
            signed: false),
        AirBoxFirmwareRelease(
            id: "AppleTV5,3-18J386",
            name: "Apple TV HD (AppleTV5,3) · tvOS 14.0 (18J386)",
            deviceIdentifier: "AppleTV5,3",
            build: "18J386",
            url: URL(string: "https://updates.cdn-apple.com/2020SummerFCS/fullrestores/041-32406/CEA5A7EB-2514-4EA3-B872-E3AB19716E11/AppleTV5,3_14.0_18J386_Restore.ipsw")!,
            expectedBytes: 2_660_341_350,
            signed: false),
        AirBoxFirmwareRelease(
            id: "AppleTV6,2-18J386-OTA",
            name: "Apple TV 4K (AppleTV6,2) · tvOS 14.0 (18J386) Full OTA",
            deviceIdentifier: "AppleTV6,2",
            build: "18J386",
            url: URL(string: "https://updates-http.cdn-apple.com/2020SummerFCS/patches/041-32404/00A5C893-B5F3-4917-BFC1-FBC2034E090B/com_apple_MobileAsset_SoftwareUpdate/c8540b04f73285d6c5a3c08d0f893ecf6003688b.zip")!,
            expectedBytes: 2_360_000_000,
            signed: false),
    ]

    private override init() {
        super.init()
        session = URLSession(configuration: .default, delegate: self, delegateQueue: .main)
    }

    private var vmDirectory: URL {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return documents.appendingPathComponent("AirBoxVM", isDirectory: true)
    }

    /// Resolves currently signed Apple CDN firmware URLs from the ipsw.me
    /// metadata API, falling back to the preloaded official CDN manifest.
    func refreshManifest() {
        let group = DispatchGroup()
        var discovered: [AirBoxFirmwareRelease] = []
        let lock = NSLock()
        for model in ["AppleTV5,3", "AppleTV6,2"] {
            guard let url = URL(string: "https://api.ipsw.me/v4/ipsw/\(model)") else { continue }
            group.enter()
            session.dataTask(with: url) { data, _, _ in
                defer { group.leave() }
                guard let data = data,
                      let array = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return }
                for entry in array {
                    guard let signed = entry["signed"] as? Bool, signed,
                          let version = entry["version"] as? String,
                          let buildID = entry["buildid"] as? String,
                          let urlString = entry["url"] as? String,
                          let firmwareURL = URL(string: urlString),
                          firmwareURL.host?.contains("apple.com") == true else { continue }
                    let release = AirBoxFirmwareRelease(
                        id: "\(model)-\(buildID)",
                        name: "Apple TV (\(model)) · tvOS \(version) (\(buildID))",
                        deviceIdentifier: model,
                        build: buildID,
                        url: firmwareURL,
                        expectedBytes: (entry["size"] as? NSNumber)?.int64Value ?? 0,
                        signed: true)
                    lock.lock()
                    discovered.append(release)
                    lock.unlock()
                    break
                }
            }.resume()
        }
        group.notify(queue: .main) {
            if !discovered.isEmpty {
                self.releases = discovered + Self.defaultManifest
                self.statusMessage = "Found \(discovered.count) signed Apple firmware release(s)."
            } else {
                self.statusMessage = "Using preloaded Apple CDN firmware manifest."
            }
        }
    }

    func autoProvisionAndBoot(memoryMB: UInt = 3072) {
        let preferred = releases.first(where: { $0.signed }) ?? releases.first
        guard let release = preferred else {
            statusMessage = "No firmware release available."
            return
        }
        preferredMemoryMB = (memoryMB == 2048 || memoryMB == 4096) ? memoryMB : 3072
        selectedRelease = release
        downloadAndProvision(from: release.url, displayName: release.name)
    }

    func provision(from localURL: URL, memoryMB: UInt = 3072) {
        let copied = vmDirectory.appendingPathComponent(localURL.lastPathComponent)
        do {
            try FileManager.default.createDirectory(at: vmDirectory, withIntermediateDirectories: true)
            if copied.standardizedFileURL != localURL.standardizedFileURL {
                if FileManager.default.fileExists(atPath: copied.path) {
                    try FileManager.default.removeItem(at: copied)
                }
                try FileManager.default.copyItem(at: localURL, to: copied)
            }
        } catch {
            statusMessage = "Unable to stage IPSW: \(error.localizedDescription)"
            return
        }
        selectedRelease = AirBoxFirmwareRelease(
            id: localURL.lastPathComponent,
            name: localURL.lastPathComponent,
            deviceIdentifier: "local",
            build: "local",
            url: copied,
            expectedBytes: 0,
            signed: true)
        preferredMemoryMB = (memoryMB == 2048 || memoryMB == 4096) ? memoryMB : 3072
        extractBaseProgress = 0.05
        extractAndBoot(archiveURL: copied, displayName: localURL.lastPathComponent)
    }

    private func downloadAndProvision(from url: URL, displayName: String) {
        guard !isBusy else { return }
        isBusy = true
        progress = 0
        extractBaseProgress = 0
        statusMessage = "Downloading \(displayName)…"
        do {
            try FileManager.default.createDirectory(at: vmDirectory, withIntermediateDirectories: true)
        } catch {
            isBusy = false
            statusMessage = "Unable to create VM directory: \(error.localizedDescription)"
            return
        }
        activeDownload = session.downloadTask(with: url)
        activeDownload?.resume()
    }

    func urlSession(_ session: URLSession,
                    downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        let fraction = totalBytesExpectedToWrite > 0
            ? Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)
            : 0
        progress = min(0.75, fraction * 0.75)
        let mb = Double(totalBytesWritten) / (1024 * 1024)
        statusMessage = String(format: "Downloading firmware… %.0f MB (%.0f%%)", mb, progress * 100)
    }

    func urlSession(_ session: URLSession,
                    downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        let name = selectedRelease?.url.lastPathComponent ?? "tvOS.ipsw"
        let destination = vmDirectory.appendingPathComponent(name)
        do {
            if FileManager.default.fileExists(atPath: destination.path) {
                try FileManager.default.removeItem(at: destination)
            }
            try FileManager.default.moveItem(at: location, to: destination)
            extractBaseProgress = 0.75
            extractAndBoot(archiveURL: destination, displayName: selectedRelease?.name ?? name)
        } catch {
            isBusy = false
            statusMessage = "Unable to save firmware: \(error.localizedDescription)"
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error = error else { return }
        activeDownload = nil
        isBusy = false
        statusMessage = "Download failed: \(error.localizedDescription)"
    }

    private func extractAndBoot(archiveURL: URL, displayName: String) {
        isBusy = true
        statusMessage = "Extracting \(displayName)…"
        progress = extractBaseProgress > 0 ? extractBaseProgress : 0.05
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let prepared = try self.prepareRawDisk(from: archiveURL) { fraction in
                    let base = self.extractBaseProgress > 0 ? self.extractBaseProgress : 0.05
                    DispatchQueue.main.async {
                        self.progress = base + fraction * (0.97 - base)
                    }
                }
                DispatchQueue.main.async {
                    self.progress = 1.0
                    self.statusMessage = "Booting tvOS from \(displayName)…"
                    self.isBusy = false
                    QEMUBridge.shared().startVM(ipswPath: archiveURL.path,
                                               rootfsPath: prepared.path,
                                               memoryMB: self.preferredMemoryMB)
                }
            } catch {
                DispatchQueue.main.async {
                    self.isBusy = false
                    self.statusMessage = error.localizedDescription
                }
            }
        }
    }

    // MARK: - Raw VirtIO disk assembly

    /// Streams the IPSW's rootfs DMG, kernelcache, DeviceTree and
    /// dyld_shared_cache into `Documents/AirBoxVM/tvos-rootfs.img`:
    ///   0..4095:      AIRBOXFW1 text manifest with 4 KiB-aligned blob offsets
    ///   4096+:        decompressed firmware payloads
    private func prepareRawDisk(from archiveURL: URL,
                                onProgress: (Double) -> Void) throws -> URL {
        let handle = try FileHandle(forReadingFrom: archiveURL)
        defer { try? handle.close() }
        let fileSize = try sizeOf(handle)
        let entries = try readZIPEntries(handle, fileSize: fileSize)

        let diskURL = vmDirectory.appendingPathComponent("tvos-rootfs.img")
        if FileManager.default.fileExists(atPath: diskURL.path) {
            try FileManager.default.removeItem(at: diskURL)
        }
        guard FileManager.default.createFile(atPath: diskURL.path, contents: nil) else {
            throw AirBoxProvisionerError.fileIOFailed("cannot create tvos-rootfs.img")
        }
        let out = try FileHandle(forWritingTo: diskURL)
        defer { try? out.close() }

        out.write(Data(repeating: 0, count: 4096))

        let interesting = entries.filter { entry in
            let lower = entry.name.lowercased()
            return lower.contains("kernelcache") ||
                   lower.contains("devicetree") ||
                   lower.contains("dyld_shared_cache") ||
                   lower.hasSuffix(".dmg") ||
                   lower.hasSuffix(".aea")
        }
        guard !interesting.isEmpty else {
            throw AirBoxProvisionerError.missingFirmware(
                "no kernelcache, DeviceTree, dyld_shared_cache, or rootfs DMG found")
        }

        var manifestLines = ["AIRBOXFW1"]
        var offset: UInt64 = 4096
        for (index, entry) in interesting.enumerated() {
            try seek(handle, to: entry.localHeaderOffset)
            guard let local = try readExactly(handle, count: 30) else {
                throw AirBoxProvisionerError.invalidArchive("truncated local header")
            }
            guard readLE32(local, 0) == 0x04034b50 else {
                throw AirBoxProvisionerError.invalidArchive("bad local header signature")
            }
            let nameLength = Int(readLE16(local, 26))
            let extraLength = Int(readLE16(local, 28))
            let dataOffset = entry.localHeaderOffset + 30 + UInt64(nameLength + extraLength)
            let key = entry.name.split(separator: "/").last.map(String.init) ?? entry.name
            let sanitized = key.replacingOccurrences(of: " ", with: "_")
                .replacingOccurrences(of: "\n", with: "")
            let alignedOffset = (offset + 4095) & ~UInt64(4095)
            if alignedOffset > offset {
                out.write(Data(repeating: 0, count: Int(alignedOffset - offset)))
                offset = alignedOffset
            }
            let written = try streamEntry(handle,
                                          entry: entry,
                                          dataOffset: dataOffset,
                                          to: out)
            manifestLines.append("\(sanitized)=\(offset),\(written)")
            offset += written
            onProgress(Double(index + 1) / Double(interesting.count))
        }

        var header = manifestLines.joined(separator: "\n").data(using: .utf8) ?? Data()
        header.append(0)
        header.append(Data(repeating: 0, count: max(0, 4096 - header.count)))
        try seek(out, to: 0)
        out.write(header.prefix(4096))
        return diskURL
    }

    private func streamEntry(_ input: FileHandle,
                             entry: AirBoxZIPEntry,
                             dataOffset: UInt64,
                             to output: FileHandle) throws -> UInt64 {
        try seek(input, to: dataOffset)
        let chunkSize = 1 << 16
        var remaining = entry.compressedSize
        var written: UInt64 = 0
        let decompressor = try AirBoxDecompressor(method: entry.method)

        while remaining > 0 {
            let toRead = Int(min(remaining, UInt64(chunkSize)))
            guard let compressed = try readExactly(input, count: toRead) else {
                throw AirBoxProvisionerError.invalidArchive("truncated entry data")
            }
            remaining -= UInt64(compressed.count)
            let decoded = try decompressor.push([UInt8](compressed), finalize: remaining == 0)
            if !decoded.isEmpty {
                output.write(decoded)
                written += UInt64(decoded.count)
            }
        }
        return written
    }

    // MARK: - Minimal ZIP reader

    private func readZIPEntries(_ handle: FileHandle, fileSize: UInt64) throws -> [AirBoxZIPEntry] {
        let tailLength = Int(min(fileSize, 65557))
        try seek(handle, to: fileSize - UInt64(tailLength))
        guard let tail = try readExactly(handle, count: tailLength) else {
            throw AirBoxProvisionerError.invalidArchive("cannot read end of archive")
        }
        var eocd = -1
        for i in stride(from: tail.count - 22, through: 0, by: -1) {
            if readLE32(tail, i) == 0x06054b50 {
                eocd = i
                break
            }
        }
        guard eocd >= 0 else {
            throw AirBoxProvisionerError.invalidArchive("end of central directory not found")
        }
        let count = Int(readLE16(tail, eocd + 10))
        let directorySize = UInt64(readLE32(tail, eocd + 12))
        let directoryOffset = UInt64(readLE32(tail, eocd + 16))
        guard directoryOffset + directorySize <= fileSize else {
            throw AirBoxProvisionerError.invalidArchive("central directory out of range")
        }
        try seek(handle, to: directoryOffset)
        guard let directory = try readExactly(handle, count: Int(directorySize)) else {
            throw AirBoxProvisionerError.invalidArchive("truncated central directory")
        }
        var entries: [AirBoxZIPEntry] = []
        var position = 0
        for _ in 0..<count {
            guard position + 46 <= directory.count,
                  readLE32(directory, position) == 0x02014b50 else { break }
            let method = readLE16(directory, position + 10)
            let compressedSize = UInt64(readLE32(directory, position + 20))
            let uncompressedSize = UInt64(readLE32(directory, position + 24))
            let nameLength = Int(readLE16(directory, position + 28))
            let extraLength = Int(readLE16(directory, position + 30))
            let commentLength = Int(readLE16(directory, position + 32))
            let localHeaderOffset = UInt64(readLE32(directory, position + 42))
            let recordLength = 46 + nameLength + extraLength + commentLength
            guard position + recordLength <= directory.count else { break }
            let nameData = directory.subdata(in: (position + 46)..<(position + 46 + nameLength))
            let name = String(decoding: nameData, as: UTF8.self)
            entries.append(AirBoxZIPEntry(name: name,
                                          method: method,
                                          compressedSize: compressedSize,
                                          uncompressedSize: uncompressedSize,
                                          localHeaderOffset: localHeaderOffset))
            position += recordLength
        }
        return entries
    }

    private func sizeOf(_ handle: FileHandle) throws -> UInt64 {
        do {
            let position = try handle.offset()
            let end = try handle.seekToEnd()
            try handle.seek(toOffset: position)
            return end
        } catch {
            throw AirBoxProvisionerError.fileIOFailed(error.localizedDescription)
        }
    }

    private func seek(_ handle: FileHandle, to offset: UInt64) throws {
        do {
            try handle.seek(toOffset: offset)
        } catch {
            throw AirBoxProvisionerError.fileIOFailed(error.localizedDescription)
        }
    }

    private func readExactly(_ handle: FileHandle, count: Int) throws -> Data? {
        guard count > 0 else { return Data() }
        var result = Data()
        while result.count < count {
            guard let chunk = try? handle.read(upToCount: count - result.count), !chunk.isEmpty else {
                return nil
            }
            result.append(chunk)
        }
        return result
    }

    private func readLE16(_ data: Data, _ offset: Int) -> UInt16 {
        guard offset + 2 <= data.count else { return 0 }
        return UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
    }

    private func readLE32(_ data: Data, _ offset: Int) -> UInt32 {
        guard offset + 4 <= data.count else { return 0 }
        return UInt32(data[offset])
             | (UInt32(data[offset + 1]) << 8)
             | (UInt32(data[offset + 2]) << 16)
             | (UInt32(data[offset + 3]) << 24)
    }
}
