import Compression
import Foundation

enum IPAInjectorError: LocalizedError {
    case unreadable(URL)
    case noApp
    case noExecutable
    case noDylib
    case badZIP(String)
    case output(String)

    var errorDescription: String? {
        switch self {
        case .unreadable(let url):
            return "cannot read \(url.lastPathComponent)"
        case .noApp:
            return "no Payload/*.app/Info.plist found in .ipa"
        case .noExecutable:
            return "Info.plist has no CFBundleExecutable or executable is missing"
        case .noDylib:
            return "cannot read selected .dylib"
        case .badZIP(let message):
            return "bad zip/.ipa: \(message)"
        case .output(let message):
            return "cannot write output .ipa: \(message)"
        }
    }
}

struct ZIPEntry {
    var name: String
    var data: Data
    var externalAttr: UInt32
    var isDirectory: Bool
}

enum IPAInjector {
    static func inject(ipaURL: URL, dylibURL: URL, weak: Bool = false) throws -> URL {
        let ipaData = try readData(ipaURL, error: .unreadable(ipaURL))
        let dylibData = try readData(dylibURL, error: .noDylib)

        let entries = try readZIP(ipaData)
        guard let appRoot = findAppRoot(entries) else { throw IPAInjectorError.noApp }

        let infoEntry = entries.first { $0.name == appRoot + "Info.plist" }
        guard let infoData = infoEntry?.data,
              let plist = try? PropertyListSerialization.propertyList(from: infoData, options: [], format: nil) as? [String: Any],
              let executableName = plist["CFBundleExecutable"] as? String,
              !executableName.isEmpty else {
            throw IPAInjectorError.noExecutable
        }

        let exeZipName = appRoot + executableName
        guard let originalExeEntry = entries.first(where: { $0.name == exeZipName }) else {
            throw IPAInjectorError.noExecutable
        }

        let dylibName = dylibURL.lastPathComponent.isEmpty ? "injected.dylib" : dylibURL.lastPathComponent
        let frameworksDir = appRoot + "Frameworks/"
        let targetZipName = frameworksDir + dylibName
        let loadPath = "@executable_path/Frameworks/\(dylibName)"

        let injectedExe = try MachOInjector.injectDylibMachO(originalExeEntry.data, loadPath: loadPath, weak: weak)

        var outEntries: [ZIPEntry] = []
        outEntries.reserveCapacity(entries.count + 1)

        for entry in entries {
            if isStaleSignature(entry.name, appRoot: appRoot) { continue }
            if entry.name == targetZipName { continue }

            if entry.name == exeZipName {
                outEntries.append(ZIPEntry(
                    name: entry.name,
                    data: injectedExe,
                    externalAttr: 0o100755 << 16,
                    isDirectory: false
                ))
            } else {
                outEntries.append(entry)
            }
        }

        outEntries.append(ZIPEntry(
            name: targetZipName,
            data: dylibData,
            externalAttr: 0o100755 << 16,
            isDirectory: false
        ))

        let outputName = ipaURL.deletingPathExtension().lastPathComponent + "-injected.ipa"
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let outputDir = documents.appendingPathComponent("IPAInjector", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)
        } catch {
            throw IPAInjectorError.output(error.localizedDescription)
        }
        let outputURL = outputDir.appendingPathComponent(outputName)

        do {
            let zipped = try writeZIP(outEntries)
            try zipped.write(to: outputURL, options: .atomic)
        } catch {
            throw IPAInjectorError.output(error.localizedDescription)
        }

        return outputURL
    }

    private static func readData(_ url: URL, error: IPAInjectorError) throws -> Data {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        do {
            return try Data(contentsOf: url)
        } catch {
            throw error
        }
    }

    private static func findAppRoot(_ entries: [ZIPEntry]) -> String? {
        let names = entries.map { $0.name }
        let candidates = names.filter { name in
            name.hasPrefix("Payload/") &&
            name.hasSuffix(".app/Info.plist") &&
            name.contains(".app/")
        }
        guard let infoName = candidates.sorted(by: { $0.count < $1.count }).first else { return nil }
        return String(infoName.dropLast("Info.plist".count))
    }

    private static func isStaleSignature(_ name: String, appRoot: String) -> Bool {
        name == appRoot + "_CodeSignature" ||
        name.hasPrefix(appRoot + "_CodeSignature/") ||
        name == appRoot + "SC_Info" ||
        name.hasPrefix(appRoot + "SC_Info/")
    }

    // MARK: - ZIP reading

    private static func readZIP(_ data: Data) throws -> [ZIPEntry] {
        guard data.count >= 22 else { throw IPAInjectorError.badZIP("too short") }
        let eocdSig: UInt32 = 0x06054B50
        var eocd: Int?
        let minStart = max(0, data.count - 22 - 65535)
        var i = data.count - 22
        while i >= minStart {
            if readLE32(data, i) == eocdSig {
                eocd = i
                break
            }
            i -= 1
        }
        guard let eocd = eocd else { throw IPAInjectorError.badZIP("no end-of-central-directory") }

        let totalEntries = Int(readLE16(data, eocd + 10))
        let centralOffset = Int(readLE32(data, eocd + 16))
        guard totalEntries >= 0, centralOffset >= 0, centralOffset <= data.count else {
            throw IPAInjectorError.badZIP("bad central directory")
        }

        var entries: [ZIPEntry] = []
        var off = centralOffset

        for _ in 0..<totalEntries {
            guard off + 46 <= data.count, readLE32(data, off) == 0x02014B50 else {
                throw IPAInjectorError.badZIP("bad central header")
            }

            let method = readLE16(data, off + 10)
            let compressedSize = Int(readLE32(data, off + 20))
            let uncompressedSize = Int(readLE32(data, off + 24))
            let nameLen = Int(readLE16(data, off + 28))
            let extraLen = Int(readLE16(data, off + 30))
            let commentLen = Int(readLE16(data, off + 32))
            let externalAttr = readLE32(data, off + 38)
            let localOffset = Int(readLE32(data, off + 42))

            let nameStart = off + 46
            let recEnd = nameStart + nameLen + extraLen + commentLen
            guard recEnd <= data.count else { throw IPAInjectorError.badZIP("truncated central name") }

            let nameData = data[nameStart..<(nameStart + nameLen)]
            let name = String(data: nameData, encoding: .utf8) ?? String(decoding: nameData, as: UTF8.self)

            guard localOffset >= 0, localOffset + 30 <= data.count, readLE32(data, localOffset) == 0x04034B50 else {
                throw IPAInjectorError.badZIP("bad local header")
            }
            let localNameLen = Int(readLE16(data, localOffset + 26))
            let localExtraLen = Int(readLE16(data, localOffset + 28))
            let dataStart = localOffset + 30 + localNameLen + localExtraLen
            let dataEnd = dataStart + compressedSize
            guard dataStart >= 0, dataEnd <= data.count else { throw IPAInjectorError.badZIP("truncated file data") }

            let compressed = data[dataStart..<dataEnd]
            let payload: Data
            if method == 0 {
                payload = Data(compressed)
            } else if method == 8 {
                payload = try inflateRaw(compressed, expectedSize: uncompressedSize)
            } else {
                throw IPAInjectorError.badZIP("unsupported compression method \(method)")
            }

            entries.append(ZIPEntry(
                name: name,
                data: payload,
                externalAttr: externalAttr,
                isDirectory: name.hasSuffix("/")
            ))

            off = recEnd
        }

        return entries
    }

    private static func inflateRaw(_ input: Data, expectedSize: Int) throws -> Data {
        if expectedSize == 0 { return Data() }
        guard expectedSize > 0, input.count > 0 else { throw IPAInjectorError.badZIP("bad deflate size") }

        var output = Data(count: expectedSize)
        let written: size_t = output.withUnsafeMutableBytes { outBuf in
            input.withUnsafeBytes { inBuf in
                guard let outBase = outBuf.baseAddress, let inBase = inBuf.baseAddress else { return 0 }
                return compression_decode_buffer(
                    outBase.assumingMemoryBound(to: UInt8.self),
                    expectedSize,
                    inBase.assumingMemoryBound(to: UInt8.self),
                    input.count,
                    nil,
                    COMPRESSION_ZLIB
                )
            }
        }

        guard written == expectedSize else { throw IPAInjectorError.badZIP("deflate decode failed") }
        if written < output.count { output.removeSubrange(written..<output.count) }
        return output
    }

    // MARK: - ZIP writing

    private static func writeZIP(_ entries: [ZIPEntry]) throws -> Data {
        var out = Data()
        var central = Data()

        for entry in entries {
            let nameBytes = [UInt8](entry.name.utf8)
            let payload = entry.isDirectory ? Data() : entry.data
            let crc = crc32(payload)
            let localOffset = out.count

            guard nameBytes.count <= UInt16.max,
                  payload.count <= UInt32.max,
                  localOffset <= UInt32.max,
                  out.count + 30 + nameBytes.count + payload.count <= UInt32.max else {
                throw IPAInjectorError.output("zip64 not supported")
            }

            appendU32(&out, 0x04034B50)
            appendU16(&out, 20) // version needed
            appendU16(&out, 0x0800) // UTF-8 name
            appendU16(&out, 0) // stored
            appendU16(&out, 0) // time
            appendU16(&out, 0x21) // 1980-01-01
            appendU32(&out, crc)
            appendU32(&out, UInt32(payload.count))
            appendU32(&out, UInt32(payload.count))
            appendU16(&out, UInt16(nameBytes.count))
            appendU16(&out, 0) // extra len
            append(&out, nameBytes)
            append(&out, payload)

            appendU32(&central, 0x02014B50)
            appendU16(&central, 0x031E) // Unix + version 3.0
            appendU16(&central, 20)
            appendU16(&central, 0x0800)
            appendU16(&central, 0)
            appendU16(&central, 0)
            appendU16(&central, 0x21)
            appendU32(&central, crc)
            appendU32(&central, UInt32(payload.count))
            appendU32(&central, UInt32(payload.count))
            appendU16(&central, UInt16(nameBytes.count))
            appendU16(&central, 0) // extra
            appendU16(&central, 0) // comment
            appendU16(&central, 0) // disk
            appendU16(&central, 0) // internal attrs
            appendU32(&central, entry.externalAttr)
            appendU32(&central, UInt32(localOffset))
            append(&central, nameBytes)
        }

        let centralOffset = out.count
        append(&out, central)

        guard entries.count <= UInt16.max,
              central.count <= UInt32.max,
              centralOffset <= UInt32.max else {
            throw IPAInjectorError.output("zip64 not supported")
        }

        appendU32(&out, 0x06054B50)
        appendU16(&out, 0)
        appendU16(&out, 0)
        appendU16(&out, UInt16(entries.count))
        appendU16(&out, UInt16(entries.count))
        appendU32(&out, UInt32(central.count))
        appendU32(&out, UInt32(centralOffset))
        appendU16(&out, 0)

        return out
    }

    private static func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFFFFFF
        for byte in data {
            crc ^= UInt32(byte)
            for _ in 0..<8 {
                if (crc & 1) != 0 {
                    crc = (crc >> 1) ^ 0xEDB88320
                } else {
                    crc >>= 1
                }
            }
        }
        return crc ^ 0xFFFFFFFF
    }

    private static func append(_ data: inout Data, _ bytes: [UInt8]) {
        data.append(contentsOf: bytes)
    }

    private static func append(_ data: inout Data, _ chunk: Data) {
        data.append(chunk)
    }

    private static func appendU16(_ data: inout Data, _ value: UInt16) {
        data.append(UInt8(value & 0xFF))
        data.append(UInt8((value >> 8) & 0xFF))
    }

    private static func appendU32(_ data: inout Data, _ value: UInt32) {
        data.append(UInt8(value & 0xFF))
        data.append(UInt8((value >> 8) & 0xFF))
        data.append(UInt8((value >> 16) & 0xFF))
        data.append(UInt8((value >> 24) & 0xFF))
    }

    private static func readLE16(_ data: Data, _ offset: Int) -> UInt16 {
        guard offset >= 0, offset + 2 <= data.count else { return 0 }
        return UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
    }

    private static func readLE32(_ data: Data, _ offset: Int) -> UInt32 {
        guard offset >= 0, offset + 4 <= data.count else { return 0 }
        return UInt32(data[offset]) |
            (UInt32(data[offset + 1]) << 8) |
            (UInt32(data[offset + 2]) << 16) |
            (UInt32(data[offset + 3]) << 24)
    }
}
