//
//  Macho.swift
//  PlayCover
//

import Foundation

class Macho {
    static func stripBinary(_ binary: inout Data) throws {
        var header = try binary.extract(fat_header.self)
        var offset = MemoryLayout.size(ofValue: header)
        let shouldSwap = header.magic == FAT_CIGAM

        if header.magic == FAT_MAGIC || header.magic == FAT_CIGAM {
            // Make sure the endianness is correct
            if shouldSwap {
                swap_fat_header(&header, NXHostByteOrder())
            }

            for _ in 0..<header.nfat_arch {
                var arch = try binary.extract(fat_arch.self, offset: offset)
                if shouldSwap {
                    swap_fat_arch(&arch, 1, NXHostByteOrder())
                }

                if arch.cputype == CPU_TYPE_ARM64 {
                    print("Found ARM64 arch in fat binary")

                    let sliceStart = Int(arch.offset)
                    let (sliceEnd, sliceOverflow) = sliceStart.addingReportingOverflow(Int(arch.size))
                    guard sliceStart >= 0, !sliceOverflow, sliceEnd <= binary.count else {
                        throw PlayCoverError.appCorrupted
                    }
                    binary = binary.subdata(in: sliceStart..<sliceEnd)

                    return
                }

                offset += Int(MemoryLayout.size(ofValue: arch))
            }

            throw PlayCoverError.failedToStripBinary
        }
    }

    static func convertMacho(_ macho: URL) throws {
        print("Converting MachO at \(macho.path)")

        var binary = try Data(contentsOf: macho)

        print("Stripping MachO...")
        try stripBinary(&binary)
        print("Replacing version command...")
        try replaceVersionCommand(&binary)
        print("Replacing instances of @rpath dylibs...")
        try replaceLibraries(&binary)

        print("Writing revised MachO...")
        try FileManager.default.removeItem(at: macho)
        try binary.write(to: macho)
    }

    static func replaceLibraries(_ binary: inout Data) throws {
        let dylibsToReplace = ["libswiftUIKit"]

        for dylib in dylibsToReplace {
            let rpathDylib = "@rpath/\(dylib).dylib"
            let libDylib = "/System/iOSSupport/usr/lib/swift/\(dylib).dylib"

            // 1. Check if dylib LC exists
            // 2. If it exists, take notes of its command type and dylib struct
            // 3. Replace existing LC with new dylib path

            try replaceLibrary(&binary, rpathDylib, libDylib)
        }
    }

    static func replaceLibrary(_ binary: inout Data, _ rpath: String, _ lib: String) throws {
        var dylibCommandType: UInt32 = 0
        var oldDylib: dylib?

        try replaceLastCommand(&binary, satisfy: {commandData, shouldSwap in
            // Perform steps 1-2
            let loadCommand = try commandData.extract(load_command.self,
                                                      offset: commandData.startIndex,
                                                      swap: shouldSwap ? swap_load_command:nil)
            if ![LC_LOAD_WEAK_DYLIB, UInt32(LC_LOAD_DYLIB)].contains(loadCommand.cmd) {
                return false
            }
            let dylibCommand = try commandData.extract(dylib_command.self,
                                                       offset: commandData.startIndex,
                                                       swap: shouldSwap ? swap_dylib_command:nil)
            if try String(data: commandData,
                          offset: commandData.startIndex,
                          commandSize: Int(dylibCommand.cmdsize),
                          loadCommandString: dylibCommand.dylib.name) != rpath {
                return false
            }
            dylibCommandType = dylibCommand.cmd
            oldDylib = dylibCommand.dylib
            return true

        }, with: {shouldSwap in
            guard var newDylib = oldDylib else {
                // dylib with given rpath was not found in binary
                return nil
            }

            print("Found \(rpath) in binary")

            // Perform step 3
            let dylibCommandFixedSize = MemoryLayout<dylib_command>.size
            let stringLength = lib.lengthOfBytes(using: String.Encoding.utf8)
            // Align to 8 bytes, leave at least 1 zero for C-style string ending
            let padding = 8 - (stringLength % 8)
            let newDylibCommandSize = dylibCommandFixedSize + stringLength + padding

            newDylib.name = lc_str(offset: UInt32(dylibCommandFixedSize))
            var command = dylib_command(cmd: dylibCommandType,
                                        cmdsize: UInt32(newDylibCommandSize),
                                        dylib: newDylib)
            guard let stringData = lib.data(using: String.Encoding.utf8) else {
                print("Failed to replace dylib command: unrecognized character in target path")
                return nil
            }
            if shouldSwap {
                swap_dylib_command(&command, NX_BigEndian)
            }
            var commandData = Data(bytes: &command, count: dylibCommandFixedSize)
            commandData.append(stringData)
            commandData.append(Data(count: padding))
            return commandData
        }, atEnd: false)
    }

    static func replaceVersionCommand(_ binary: inout Data) throws {

        var macCatalystCommand = build_version_command(cmd: UInt32(LC_BUILD_VERSION),
                                                       cmdsize: 24,
                                                       platform: UInt32(PLATFORM_MACCATALYST),
                                                       minos: 0x000b0000,
                                                       sdk: 0x000e0000,
                                                       ntools: 0)

        try replaceLastCommand(&binary, satisfy: {data, shouldSwap in
            let loadCommand = try data.extract(load_command.self,
                                               offset: data.startIndex,
                                               swap: shouldSwap ? swap_load_command:nil)
            return [UInt32(LC_VERSION_MIN_IPHONEOS),
                    UInt32(LC_VERSION_MIN_MACOSX),
                    UInt32(LC_BUILD_VERSION)]
                .contains(loadCommand.cmd)

        }, with: {shouldSwap in
            if shouldSwap {
                swap_build_version_command(&macCatalystCommand, NX_BigEndian)
            }
            return Data(bytes: &macCatalystCommand, count: MemoryLayout<build_version_command>.size)
        }, atEnd: true)
    }

    static func replaceLastCommand(_ binary: inout Data,
                                   satisfy isTargetCommand: (Data, Bool) throws -> Bool,
                                   with getNewCommandData: (Bool) -> Data?,
                                   atEnd shouldAppend: Bool) throws {
        let headerSize = MemoryLayout<mach_header_64>.size
        var header = try binary.extract(mach_header_64.self)
        var shouldSwap = false

        var oldCommandStart = headerSize
        var oldCommandSize: UInt32 = 0

        let movedCommandsEnd = try iterateLoadCommands(binary: binary) { offset, needSwap in
            let loadCommand = try binary.extract(load_command.self,
                                                 offset: offset,
                                                 swap: needSwap ? swap_load_command:nil)
            let commandSize = Int(loadCommand.cmdsize)
            let (commandEnd, commandOverflow) = offset.addingReportingOverflow(commandSize)
            guard !commandOverflow, offset >= binary.startIndex, commandEnd <= binary.endIndex else {
                throw PlayCoverError.appCorrupted
            }
            if try isTargetCommand(binary[offset..<commandEnd], needSwap) {
                oldCommandStart = offset
                oldCommandSize = loadCommand.cmdsize
                shouldSwap = needSwap
            }
            return false
        }
        if movedCommandsEnd != headerSize + Int(header.sizeofcmds) {
            print("Error while replacing load command: end of commands mismatch")
        }

        let (oldCommandEnd, oldEndOverflow) = oldCommandStart.addingReportingOverflow(Int(oldCommandSize))
        guard !oldEndOverflow,
              oldCommandStart >= binary.startIndex,
              oldCommandEnd <= movedCommandsEnd,
              movedCommandsEnd <= binary.endIndex else {
            throw PlayCoverError.appCorrupted
        }
        guard let newCommandData = getNewCommandData(shouldSwap) else {
            return
        }
        let newCommandSize = UInt32(newCommandData.count)

        var resultingCommandsData = binary[oldCommandEnd..<movedCommandsEnd]
        if shouldAppend {
            resultingCommandsData.append(newCommandData)
        } else {
            resultingCommandsData.insert(contentsOf: newCommandData,
                                         at: resultingCommandsData.startIndex)
        }

        let (afterRemoval, removalOverflow) = movedCommandsEnd.subtractingReportingOverflow(Int(oldCommandSize))
        let (injectionEnd, injectionOverflow) = afterRemoval.addingReportingOverflow(Int(newCommandSize))
        guard !removalOverflow, !injectionOverflow,
              injectionEnd >= oldCommandStart,
              injectionEnd <= binary.endIndex else {
            throw PlayCoverError.appCorrupted
        }
        if injectionEnd > movedCommandsEnd {
            if let nonZero = binary[movedCommandsEnd..<injectionEnd].first(where: {$0 != 0}) {
                print("Non zero value \(nonZero) found after load commands. Injection may overlap data section")
            }
        } else {
            binary.replaceSubrange(injectionEnd..<movedCommandsEnd,
                                   with: Data(count: movedCommandsEnd - injectionEnd))
        }
        binary.replaceSubrange(oldCommandStart..<injectionEnd, with: resultingCommandsData)

        // Write new header data
        header.sizeofcmds -= oldCommandSize
        header.sizeofcmds += newCommandSize
        let newHeaderData = Data(bytes: &header, count: headerSize)
        binary.replaceSubrange(0..<headerSize, with: newHeaderData)
    }

    static func iterateLoadCommands(binary: Data, _ evaluate: (Int, Bool) throws -> Bool) throws -> Int {
        let headerSize = MemoryLayout<mach_header_64>.size
        var header = try binary.extract(mach_header_64.self)
        var offset = headerSize
        let shouldSwap = header.magic == MH_CIGAM_64
        if  shouldSwap {
            swap_mach_header_64(&header, NXHostByteOrder())
            print("Slim Mach-O has reversed byte order")
        }

        let allCommandsEnd = headerSize + Int(header.sizeofcmds)
        if allCommandsEnd >= binary.count || allCommandsEnd <= headerSize {
            print("Cannot iterate load commands: Mach-O file is corrupted(-1)")
            throw PlayCoverError.appCorrupted
        }
        for index in 0..<header.ncmds {
            let loadCommand = try binary.extract(load_command.self,
                                                 offset: offset,
                                                 swap: shouldSwap ? swap_load_command:nil)
            let (commandEnd, commandOverflow) = offset.addingReportingOverflow(Int(loadCommand.cmdsize))
            if commandOverflow || commandEnd > allCommandsEnd || commandEnd <= offset {
                print("Cannot iterate load commands: Mach-O file is corrupted(\(index))")
                throw PlayCoverError.appCorrupted
            }
            let terminated = try evaluate(offset, shouldSwap)
            offset = commandEnd
            if terminated {
                break
            }
        }
        return offset
    }

    static func isMachoEncrypted(atURL url: URL) throws -> Bool {
        var binary = try Data(contentsOf: url)
        try stripBinary(&binary)
        var result = false
        _ = try iterateLoadCommands(binary: binary) { offset, shouldSwap in
            let loadCommand = try binary.extract(load_command.self,
                                                 offset: offset,
                                                 swap: shouldSwap ? swap_load_command:nil)
            if loadCommand.cmd == UInt32(LC_ENCRYPTION_INFO_64) {
                let infoCommand = try binary.extract(encryption_info_command_64.self,
                                                 offset: offset,
                                                 swap: shouldSwap ? swap_encryption_command_64:nil)
                result = infoCommand.cryptid != 0
                return true
            }
            return false
        }
        return result
    }

    static func isMachoValidArch(_ url: URL) throws -> Bool {
        var binary = try Data(contentsOf: url)
        try stripBinary(&binary)
        var result = false
        _ = try iterateLoadCommands(binary: binary) { offset, shouldSwap in
            let loadCommand = try binary.extract(load_command.self,
                                                 offset: offset,
                                                 swap: shouldSwap ? swap_load_command:nil)
            if loadCommand.cmd == UInt32(LC_BUILD_VERSION) {
                let versionCommand = try binary.extract(build_version_command.self,
                                                    offset: offset,
                                                    swap: shouldSwap ? swap_build_version_command:nil)
                result = versionCommand.platform == PLATFORM_MACCATALYST
                return true
            }
            return false
        }
        return result
    }

    /// Bytes that stay the same when the same Mach-O is signed again.
    /// Drops the code-signature blob and the load-command fields codesign rewrites.
    static func signatureStableImage(_ binary: Data) -> Data {
        guard binary.count >= 4, let magic = try? binary.extract(UInt32.self) else {
            return binary
        }
        if magic == FAT_MAGIC || magic == FAT_CIGAM {
            return stableFatImage(binary) ?? binary
        }
        if magic == MH_MAGIC_64 || magic == MH_CIGAM_64 {
            return stableThinImage(binary) ?? binary
        }
        return binary
    }

    private static func stableFatImage(_ binary: Data) -> Data? {
        guard var header = try? binary.extract(fat_header.self) else { return nil }
        let shouldSwap = header.magic == FAT_CIGAM
        if shouldSwap {
            swap_fat_header(&header, NXHostByteOrder())
        }
        guard header.nfat_arch > 0, header.nfat_arch < 32 else { return nil }
        var pieces: [(Int32, Data)] = []
        var offset = MemoryLayout<fat_header>.size
        for _ in 0..<header.nfat_arch {
            guard var arch = try? binary.extract(fat_arch.self, offset: offset) else { return nil }
            if shouldSwap {
                swap_fat_arch(&arch, 1, NXHostByteOrder())
            }
            let start = Int(arch.offset)
            let (end, overflow) = start.addingReportingOverflow(Int(arch.size))
            guard start >= 0, !overflow, end <= binary.count else { return nil }
            guard let thin = stableThinImage(binary.subdata(in: start..<end)) else { return nil }
            pieces.append((arch.cputype, thin))
            offset += MemoryLayout<fat_arch>.size
        }
        pieces.sort { $0.0 < $1.0 }
        var result = Data()
        for (cpu, image) in pieces {
            var cpuBE = cpu.bigEndian
            withUnsafeBytes(of: &cpuBE) { result.append(contentsOf: $0) }
            result.append(image)
        }
        return result
    }

    private static func stableThinImage(_ binary: Data) -> Data? {
        guard let magic = try? binary.extract(UInt32.self),
              magic == MH_MAGIC_64 || magic == MH_CIGAM_64,
              var header = try? binary.extract(mach_header_64.self) else { return nil }
        let shouldSwap = header.magic == MH_CIGAM_64
        if shouldSwap {
            swap_mach_header_64(&header, NXHostByteOrder())
        }
        let headerSize = MemoryLayout<mach_header_64>.size
        var offset = headerSize
        var zeroRanges: [Range<Int>] = []
        var excludeRanges: [Range<Int>] = []
        for _ in 0..<header.ncmds {
            guard let command = try? binary.extract(load_command.self,
                                                    offset: offset,
                                                    swap: shouldSwap ? swap_load_command : nil) else {
                return nil
            }
            let commandSize = Int(command.cmdsize)
            let (commandEnd, commandOverflow) = offset.addingReportingOverflow(commandSize)
            guard commandSize >= 8, !commandOverflow, commandEnd <= binary.count else { return nil }
            if command.cmd == UInt32(LC_CODE_SIGNATURE) {
                guard let link = try? binary.extract(linkedit_data_command.self,
                                                     offset: offset,
                                                     swap: shouldSwap ? swap_linkedit_data_command : nil) else {
                    return nil
                }
                zeroRanges.append((offset + 8)..<(offset + 16))
                let blobStart = Int(link.dataoff)
                let (blobEnd, blobOverflow) = blobStart.addingReportingOverflow(Int(link.datasize))
                guard blobStart >= commandEnd, !blobOverflow, blobEnd <= binary.count else { return nil }
                excludeRanges.append(blobStart..<blobEnd)
            } else if command.cmd == UInt32(LC_SEGMENT_64), segmentName(binary, at: offset) == "__LINKEDIT" {
                // codesign rewrites these when the signature blob changes size.
                zeroRanges.append((offset + 32)..<(offset + 40))
                zeroRanges.append((offset + 48)..<(offset + 56))
            }
            offset = commandEnd
        }
        var mutable = binary
        for range in zeroRanges {
            guard range.lowerBound >= 0, range.upperBound <= mutable.count else { return nil }
            mutable.replaceSubrange(range, with: Data(repeating: 0, count: range.count))
        }
        for range in excludeRanges.sorted(by: { $0.lowerBound > $1.lowerBound }) {
            guard range.lowerBound >= 0, range.upperBound <= mutable.count else { return nil }
            mutable.removeSubrange(range)
        }
        return mutable
    }

    private static func segmentName(_ binary: Data, at command: Int) -> String {
        let start = command + 8
        let end = start + 16
        guard start >= 0, end <= binary.count else { return "" }
        let bytes = binary[start..<end].prefix { $0 != 0 }
        return String(data: Data(bytes), encoding: .utf8) ?? ""
    }
}
