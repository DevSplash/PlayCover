//
//  DataExtensions.swift
//  PlayCover
//

import Foundation

extension String {
    init(data: Data, offset: Int, commandSize: Int, loadCommandString: lc_str) throws {
        let loadCommandStringOffset = Int(loadCommandString.offset)
        guard offset >= data.startIndex, commandSize >= 0, loadCommandStringOffset >= 0 else {
            throw PlayCoverError.appCorrupted
        }
        let (commandEnd, commandOverflow) = offset.addingReportingOverflow(commandSize)
        let (stringOffset, stringOverflow) = offset.addingReportingOverflow(loadCommandStringOffset)
        guard !commandOverflow, !stringOverflow,
              commandEnd <= data.endIndex, stringOffset <= commandEnd else {
            throw PlayCoverError.appCorrupted
        }
        let rawData = data[stringOffset..<commandEnd]
        let endIndex = rawData.firstIndex(of: 0x00) ?? rawData.endIndex
        guard let value = String(data: data[stringOffset..<endIndex], encoding: .utf8) else {
            throw PlayCoverError.appCorrupted
        }
        self = value
    }
}

extension Data {
    func extract<T>(_ type: T.Type, offset: Int = 0,
                    swap: ((UnsafeMutablePointer<T>, NXByteOrder) -> Void)? = nil) throws -> T {
        let size = MemoryLayout<T>.size
        guard offset >= startIndex, size > 0 else {
            throw PlayCoverError.appCorrupted
        }
        let (end, overflow) = offset.addingReportingOverflow(size)
        guard !overflow, end <= endIndex else {
            throw PlayCoverError.appCorrupted
        }
        let bytes = self[offset..<end]
        var result = try bytes.withUnsafeBytes { raw -> T in
            guard let source = raw.baseAddress else {
                throw PlayCoverError.appCorrupted
            }
            // Mach-O commands are not aligned to T. Copy into aligned storage before loading.
            let aligned = UnsafeMutableRawPointer.allocate(
                byteCount: size,
                alignment: MemoryLayout<T>.alignment
            )
            defer { aligned.deallocate() }
            aligned.copyMemory(from: source, byteCount: size)
            return aligned.load(as: T.self)
        }
        swap?(&result, NXHostByteOrder())
        return result
    }
}
