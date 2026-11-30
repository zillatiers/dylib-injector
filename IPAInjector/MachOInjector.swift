import Foundation

enum MachOError: LocalizedError {
    case notMachO
    case truncated
    case invalidLoadCommand
    case noHeaderSlack(needed: Int, available: Int)
    case unsupportedFat
    case sizeOverflow

    var errorDescription: String? {
        switch self {
        case .notMachO:
            return "not a Mach-O executable"
        case .truncated:
            return "truncated Mach-O file"
        case .invalidLoadCommand:
            return "invalid Mach-O load command"
        case .noHeaderSlack(let needed, let available):
            return "no header slack for LC_LOAD_DYLIB (\(available) bytes free, \(needed) needed)"
        case .unsupportedFat:
            return "unsupported fat Mach-O layout"
        case .sizeOverflow:
            return "Mach-O file too large"
        }
    }
}

enum MachOEndian {
    case little
    case big
}

enum MachOInjector {
    static let MH_MAGIC: UInt32 = 0xFEEDFACE
    static let MH_CIGAM: UInt32 = 0xCEFAEDFE
    static let MH_MAGIC_64: UInt32 = 0xFEEDFACF
    static let MH_CIGAM_64: UInt32 = 0xCFFAEDFE

    static let FAT_MAGIC: UInt32 = 0xCAFEBABE
    static let FAT_CIGAM: UInt32 = 0xBEBAFECA
    static let FAT_MAGIC_64: UInt32 = 0xCAFEBABF
    static let FAT_CIGAM_64: UInt32 = 0xBFBAFECA

    static let LC_SEGMENT: UInt32 = 0x01
    static let LC_LOAD_DYLIB: UInt32 = 0x0C
    static let LC_LOAD_WEAK_DYLIB: UInt32 = 0x80000018
    static let LC_SEGMENT_64: UInt32 = 0x19

    static let DYLIB_COMMAND_SIZE = 24
    static let VERSION_1_0_0: UInt32 = 0x00010000

    static func injectDylibMachO(_ data: Data, loadPath: String, weak: Bool = false) throws -> Data {
        let fatMagicBE = readU32(data, 0, .big) ?? 0
        if fatMagicBE == FAT_MAGIC || fatMagicBE == FAT_CIGAM || fatMagicBE == FAT_MAGIC_64 || fatMagicBE == FAT_CIGAM_64 {
            return try injectFat(data, magic: fatMagicBE, loadPath: loadPath, weak: weak)
        }
        return try injectThin(data, loadPath: loadPath, weak: weak, sliceLength: data.count)
    }

    private static func injectFat(_ data: Data, magic: UInt32, loadPath: String, weak: Bool) throws -> Data {
        let fatEndian: MachOEndian = (magic == FAT_CIGAM || magic == FAT_CIGAM_64) ? .little : .big
        let isFat64 = magic == FAT_MAGIC_64 || magic == FAT_CIGAM_64
        let nfatArch = Int(readFatU32(data, 4, fatEndian) ?? 0)
        let recordSize = isFat64 ? 32 : 20
        let headerSize = 8

        guard headerSize + nfatArch * recordSize <= data.count, nfatArch > 0 else {
            throw MachOError.unsupportedFat
        }

        var out = data
        for i in 0..<nfatArch {
            let rec = headerSize + i * recordSize
            let offset: Int
            let size: Int

            if isFat64 {
                guard let off64 = readFatU64(data, rec + 8, fatEndian),
                      let size64 = readFatU64(data, rec + 16, fatEndian) else {
                    throw MachOError.truncated
                }
                offset = Int(off64)
                size = Int(size64)
            } else {
                guard let off32 = readFatU32(data, rec + 8, fatEndian),
                      let size32 = readFatU32(data, rec + 12, fatEndian) else {
                    throw MachOError.truncated
                }
                offset = Int(off32)
                size = Int(size32)
            }

            guard offset >= 0, size >= 0, offset + size <= out.count else {
                throw MachOError.truncated
            }

            let slice = Data(out[offset..<(offset + size)])
            let injected = try injectThin(slice, loadPath: loadPath, weak: weak, sliceLength: size)
            guard injected.count == size else { throw MachOError.sizeOverflow }
            out.replaceSubrange(offset..<(offset + size), with: injected)
        }
        return out
    }

    private static func injectThin(_ data: Data, loadPath: String, weak: Bool, sliceLength: Int) throws -> Data {
        let (endian, _magic, is64) = try machoMagic(data, base: 0)
        let headerSize = is64 ? 32 : 28
        guard data.count >= headerSize else { throw MachOError.truncated }

        guard let ncmdsU32 = readU32(data, 16, endian),
              let sizeofcmdsU32 = readU32(data, 20, endian) else {
            throw MachOError.truncated
        }
        let ncmds = Int(ncmdsU32)
        let sizeofcmds = Int(sizeofcmdsU32)
        let cmdsStart = headerSize
        let cmdsEnd = cmdsStart + sizeofcmds
        guard sizeofcmds >= 0, cmdsEnd <= data.count else { throw MachOError.truncated }

        let firstData = try firstDataOffset(
            data: data,
            sliceLength: sliceLength,
            endian: endian,
            is64: is64,
            headerSize: headerSize,
            ncmds: ncmds,
            sizeofcmds: sizeofcmds
        )

        let command = buildDylibCommand(loadPath: loadPath, weak: weak, endian: endian)
        let newCmdSize = command.count
        let used = headerSize + sizeofcmds
        let available = firstData - used
        if available < newCmdSize {
            throw MachOError.noHeaderSlack(needed: newCmdSize, available: available)
        }

        var out = data
        out.replaceSubrange(cmdsEnd..<(cmdsEnd + newCmdSize), with: command)
        writeU32(&out, 16, UInt32(ncmds + 1), endian)
        writeU32(&out, 20, UInt32(sizeofcmds + newCmdSize), endian)
        return out
    }

    private static func machoMagic(_ data: Data, base: Int) throws -> (MachOEndian, UInt32, Bool) {
        guard let le = readU32(data, base, .little), let be = readU32(data, base, .big) else {
            throw MachOError.truncated
        }
        if le == MH_MAGIC || le == MH_MAGIC_64 { return (.little, le, le == MH_MAGIC_64) }
        if le == MH_CIGAM || le == MH_CIGAM_64 { return (.big, le, le == MH_CIGAM_64) }
        if be == MH_MAGIC || be == MH_MAGIC_64 { return (.big, be, be == MH_MAGIC_64) }
        if be == MH_CIGAM || be == MH_CIGAM_64 { return (.little, be, be == MH_CIGAM_64) }
        throw MachOError.notMachO
    }

    private static func firstDataOffset(
        data: Data,
        sliceLength: Int,
        endian: MachOEndian,
        is64: Bool,
        headerSize: Int,
        ncmds: Int,
        sizeofcmds: Int
    ) throws -> Int {
        var first = sliceLength
        let cmdsStart = headerSize
        let cmdsEnd = cmdsStart + sizeofcmds
        var cmdOff = cmdsStart

        for _ in 0..<ncmds {
            guard let cmd = readU32(data, cmdOff, endian),
                  let cmdsizeU32 = readU32(data, cmdOff + 4, endian) else {
                throw MachOError.truncated
            }
            let cmdsize = Int(cmdsizeU32)
            if cmdsize < 8 || cmdOff + cmdsize > cmdsEnd { throw MachOError.invalidLoadCommand }
            if cmdsize % 4 != 0 { throw MachOError.invalidLoadCommand }

            if cmd == LC_SEGMENT || cmd == LC_SEGMENT_64 {
                let seg64 = cmd == LC_SEGMENT_64
                if is64 != seg64 { throw MachOError.invalidLoadCommand }

                let segFileOff: UInt64
                let segFileSize: UInt64
                let nsects: Int
                let sectStart: Int
                let sectSize: Int
                let sectOffsetField: Int
                let sectSizeField: Int

                if seg64 {
                    guard cmdsize >= 72,
                          let off = readU64(data, cmdOff + 40, endian),
                          let size = readU64(data, cmdOff + 48, endian),
                          let n = readU32(data, cmdOff + 64, endian) else {
                        throw MachOError.truncated
                    }
                    segFileOff = off
                    segFileSize = size
                    nsects = Int(n)
                    sectStart = cmdOff + 72
                    sectSize = 80
                    sectOffsetField = 48
                    sectSizeField = 40
                } else {
                    guard cmdsize >= 56,
                          let off = readU32(data, cmdOff + 32, endian),
                          let size = readU32(data, cmdOff + 36, endian),
                          let n = readU32(data, cmdOff + 48, endian) else {
                        throw MachOError.truncated
                    }
                    segFileOff = UInt64(off)
                    segFileSize = UInt64(size)
                    nsects = Int(n)
                    sectStart = cmdOff + 56
                    sectSize = 68
                    sectOffsetField = 40
                    sectSizeField = 36
                }

                if segFileOff != 0 && segFileSize != 0 {
                    first = min(first, Int(segFileOff))
                }

                let expected = sectStart + nsects * sectSize
                if expected > cmdOff + cmdsize || expected > data.count { throw MachOError.truncated }

                for s in 0..<nsects {
                    let sOff = sectStart + s * sectSize
                    guard let sectionOffset = readU32(data, sOff + sectOffsetField, endian),
                          let sectionSize = readU32(data, sOff + sectSizeField, endian) else {
                        throw MachOError.truncated
                    }
                    if sectionOffset != 0 && sectionSize != 0 {
                        first = min(first, Int(sectionOffset))
                    }
                }
            }

            cmdOff += cmdsize
        }

        return first
    }

    private static func buildDylibCommand(loadPath: String, weak: Bool, endian: MachOEndian) -> [UInt8] {
        let name = [UInt8](loadPath.utf8) + [0]
        var cmdsize = DYLIB_COMMAND_SIZE + name.count
        cmdsize = (cmdsize + 7) & ~7
        var out = [UInt8](repeating: 0, count: cmdsize)

        appendU32(weak ? LC_LOAD_WEAK_DYLIB : LC_LOAD_DYLIB, to: &out, at: 0, endian: endian)
        appendU32(UInt32(cmdsize), to: &out, at: 4, endian: endian)
        appendU32(UInt32(DYLIB_COMMAND_SIZE), to: &out, at: 8, endian: endian)
        appendU32(0, to: &out, at: 12, endian: endian)
        appendU32(VERSION_1_0_0, to: &out, at: 16, endian: endian)
        appendU32(VERSION_1_0_0, to: &out, at: 20, endian: endian)

        for (i, b) in name.enumerated() {
            out[DYLIB_COMMAND_SIZE + i] = b
        }
        return out
    }

    private static func readU32(_ data: Data, _ offset: Int, _ endian: MachOEndian) -> UInt32? {
        guard offset >= 0, offset + 4 <= data.count else { return nil }
        let b0 = UInt32(data[offset])
        let b1 = UInt32(data[offset + 1])
        let b2 = UInt32(data[offset + 2])
        let b3 = UInt32(data[offset + 3])
        switch endian {
        case .little: return b0 | (b1 << 8) | (b2 << 16) | (b3 << 24)
        case .big: return (b0 << 24) | (b1 << 16) | (b2 << 8) | b3
        }
    }

    private static func readU64(_ data: Data, _ offset: Int, _ endian: MachOEndian) -> UInt64? {
        guard offset >= 0, offset + 8 <= data.count else { return nil }
        var value: UInt64 = 0
        switch endian {
        case .little:
            for i in 0..<8 { value |= UInt64(data[offset + i]) << UInt64(i * 8) }
        case .big:
            for i in 0..<8 { value = (value << 8) | UInt64(data[offset + i]) }
        }
        return value
    }

    private static func readFatU32(_ data: Data, _ offset: Int, _ endian: MachOEndian) -> UInt32? {
        readU32(data, offset, endian)
    }

    private static func readFatU64(_ data: Data, _ offset: Int, _ endian: MachOEndian) -> UInt64? {
        readU64(data, offset, endian)
    }

    private static func writeU32(_ data: inout Data, _ offset: Int, _ value: UInt32, _ endian: MachOEndian) {
        guard offset >= 0, offset + 4 <= data.count else { return }
        switch endian {
        case .little:
            data[offset] = UInt8(value & 0xFF)
            data[offset + 1] = UInt8((value >> 8) & 0xFF)
            data[offset + 2] = UInt8((value >> 16) & 0xFF)
            data[offset + 3] = UInt8((value >> 24) & 0xFF)
        case .big:
            data[offset] = UInt8((value >> 24) & 0xFF)
            data[offset + 1] = UInt8((value >> 16) & 0xFF)
            data[offset + 2] = UInt8((value >> 8) & 0xFF)
            data[offset + 3] = UInt8(value & 0xFF)
        }
    }

    private static func appendU32(_ value: UInt32, to out: inout [UInt8], at offset: Int, endian: MachOEndian) {
        switch endian {
        case .little:
            out[offset] = UInt8(value & 0xFF)
            out[offset + 1] = UInt8((value >> 8) & 0xFF)
            out[offset + 2] = UInt8((value >> 16) & 0xFF)
            out[offset + 3] = UInt8((value >> 24) & 0xFF)
        case .big:
            out[offset] = UInt8((value >> 24) & 0xFF)
            out[offset + 1] = UInt8((value >> 16) & 0xFF)
            out[offset + 2] = UInt8((value >> 8) & 0xFF)
            out[offset + 3] = UInt8(value & 0xFF)
        }
    }
}
