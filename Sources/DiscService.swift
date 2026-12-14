import Foundation
import DiscRecording
import CryptoKit

struct CommandResult {
    let exitCode: Int32
    let stdout: String
    let stderr: String
}

enum DiscError: LocalizedError {
    case commandFailed(String)
    case noBlankDisc(String)
    case cancelled

    var errorDescription: String? {
        switch self {
        case .commandFailed(let msg): return msg
        case .noBlankDisc(let msg): return msg
        case .cancelled: return "操作已取消"
        }
    }
}

final class BurnController: @unchecked Sendable {
    private let lock = NSLock()
    private var activeBurn: DRBurn?
    private var cancelled = false

    func attach(_ burn: DRBurn) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if cancelled { return false }
        activeBurn = burn
        return true
    }

    func abort() {
        lock.lock()
        cancelled = true
        let burn = activeBurn
        lock.unlock()
        burn?.abort()
    }

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }
}

final class DiscService {
    static let junkFileNames: Set<String> = [
        ".DS_Store",
        ".Spotlight-V100",
        ".Trashes",
        ".fseventsd",
        ".TemporaryItems",
        ".VolumeIcon.icns",
        ".apdisk"
    ]

    static func isJunk(_ url: URL) -> Bool {
        let name = url.lastPathComponent
        if junkFileNames.contains(name) { return true }
        if name.hasPrefix("._") { return true }
        return false
    }

    static func sanitizeVolumeName(_ raw: String) -> String {
        let alnum = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789")
        let upper = raw.uppercased()
        var out = ""
        for scalar in upper.unicodeScalars {
            if alnum.contains(scalar) {
                out.unicodeScalars.append(scalar)
            } else if scalar == " " || scalar == "-" || scalar == "_" {
                if !out.isEmpty && !out.hasSuffix("_") {
                    out.append("_")
                }
            }
            if out.count >= 16 { break }
        }
        out = out.trimmingCharacters(in: CharacterSet(charactersIn: "_"))
        return out.isEmpty ? defaultVolumeName() : out
    }

    static func defaultVolumeName() -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd"
        return "DATA_\(f.string(from: Date()))"
    }

    private final class PipeState: @unchecked Sendable {
        let lock = NSLock()
        var outData = Data()
        var errData = Data()
        var outBuffer = ""
        var errBuffer = ""

        func appendOut(_ data: Data, onLine: ((String) -> Void)?) {
            lock.lock()
            outData.append(data)
            emitLines(from: &outBuffer, newData: data, onLine: onLine)
            lock.unlock()
        }

        func appendErr(_ data: Data, onLine: ((String) -> Void)?) {
            lock.lock()
            errData.append(data)
            emitLines(from: &errBuffer, newData: data, onLine: onLine)
            lock.unlock()
        }

        func finish(remOut: Data, remErr: Data, onLine: ((String) -> Void)?) -> (String, String) {
            lock.lock()
            defer { lock.unlock() }
            if !remOut.isEmpty {
                outData.append(remOut)
                emitLines(from: &outBuffer, newData: remOut, onLine: onLine)
            }
            if !remErr.isEmpty {
                errData.append(remErr)
                emitLines(from: &errBuffer, newData: remErr, onLine: onLine)
            }
            let remO = outBuffer.trimmingCharacters(in: .whitespacesAndNewlines)
            if !remO.isEmpty { onLine?(remO) }
            let remE = errBuffer.trimmingCharacters(in: .whitespacesAndNewlines)
            if !remE.isEmpty { onLine?(remE) }
            let finalOut = String(data: outData, encoding: .utf8) ?? ""
            let finalErr = String(data: errData, encoding: .utf8) ?? ""
            return (finalOut, finalErr)
        }

        private func emitLines(from buffer: inout String, newData: Data, onLine: ((String) -> Void)?) {
            guard let chunk = String(data: newData, encoding: .utf8) ?? String(data: newData, encoding: .ascii) else {
                return
            }
            buffer += chunk.replacingOccurrences(of: "\r", with: "\n")
            while let range = buffer.range(of: "\n") {
                let line = String(buffer[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
                buffer.removeSubrange(..<range.upperBound)
                if !line.isEmpty {
                    onLine?(line)
                }
            }
        }
    }

    static func runCommand(
        _ executable: String,
        arguments: [String],
        onOutput: (@Sendable (String) -> Void)? = nil
    ) async throws -> CommandResult {
        try await withCheckedThrowingContinuation { continuation in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = arguments

            let outPipe = Pipe()
            let errPipe = Pipe()
            process.standardOutput = outPipe
            process.standardError = errPipe

            let state = PipeState()

            outPipe.fileHandleForReading.readabilityHandler = { handle in
                let data = handle.availableData
                if !data.isEmpty {
                    state.appendOut(data, onLine: onOutput)
                }
            }

            errPipe.fileHandleForReading.readabilityHandler = { handle in
                let data = handle.availableData
                if !data.isEmpty {
                    state.appendErr(data, onLine: onOutput)
                }
            }

            process.terminationHandler = { proc in
                outPipe.fileHandleForReading.readabilityHandler = nil
                errPipe.fileHandleForReading.readabilityHandler = nil

                let remOut = outPipe.fileHandleForReading.readDataToEndOfFile()
                let remErr = errPipe.fileHandleForReading.readDataToEndOfFile()
                let (finalOut, finalErr) = state.finish(remOut: remOut, remErr: remErr, onLine: onOutput)

                continuation.resume(returning: CommandResult(
                    exitCode: proc.terminationStatus,
                    stdout: finalOut,
                    stderr: finalErr
                ))
            }

            do {
                try process.run()
            } catch {
                continuation.resume(throwing: error)
            }
        }
    }

    // MARK: - Drive Status & Hardware Capabilities

    private static func selectDRDevice(preferredDeviceNode: String) -> DRDevice? {
        let devices = (DRDevice.devices() as? [DRDevice]) ?? []
        guard !devices.isEmpty else { return nil }
        let cleanNode = preferredDeviceNode
            .replacingOccurrences(of: "/dev/", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanNode.isEmpty {
            if let exact = devices.first(where: { ($0.bsdName() ?? "") == cleanNode }) {
                return exact
            }
        }
        return devices.first(where: { $0.writesCD() || $0.writesDVD() }) ?? devices.first
    }

    static func fetchDriveStatus() async -> DriveStatus {
        var status = DriveStatus()

        let xmlRes = try? await runCommand("/usr/bin/drutil", arguments: ["status", "-xml"])
        let txtRes = try? await runCommand("/usr/bin/drutil", arguments: ["status"])

        if let txt = txtRes?.stdout {
            if let match = txt.range(of: #"Name:\s*(/dev/disk\d+)"#, options: .regularExpression) {
                let matched = String(txt[match])
                if let devRange = matched.range(of: #"/dev/disk\d+"#, options: .regularExpression) {
                    status.deviceNode = String(matched[devRange])
                }
            }
        }

        if let xmlStr = xmlRes?.stdout {
            parseStatusXML(xmlStr, into: &status)
        }

        // 合并原生 DiscRecording 设备能力与真实 KPS 倍速数组
        if let drDevice = selectDRDevice(preferredDeviceNode: status.deviceNode) {
            if status.driveName.isEmpty {
                status.driveName = drDevice.displayName() ?? ""
            }
            if status.deviceNode.isEmpty, let bsd = drDevice.bsdName(), !bsd.isEmpty {
                status.deviceNode = "/dev/\(bsd)"
            }
            status.ioRegistryPath = drDevice.ioRegistryEntryPath() ?? ""

            if let info = drDevice.info() as? [String: Any] {
                if status.interconnect.isEmpty {
                    status.interconnect = (info[DRDevicePhysicalInterconnectKey] as? String) ?? ""
                }
                if status.vendor.isEmpty {
                    status.vendor = (info[DRDeviceVendorNameKey] as? String) ?? ""
                }
                if status.product.isEmpty {
                    status.product = (info[DRDeviceProductNameKey] as? String) ?? ""
                }
                status.writeBufferKB = (info[DRDeviceWriteBufferSizeKey] as? NSNumber)?.intValue ?? 0

                if let caps = info[DRDeviceWriteCapabilitiesKey] as? [String: Any] {
                    status.canTestWriteCD = (caps[DRDeviceCanTestWriteCDKey] as? NSNumber)?.boolValue ?? false
                    status.canTestWriteDVD = (caps[DRDeviceCanTestWriteDVDKey] as? NSNumber)?.boolValue ?? false
                    let uCD = (caps[DRDeviceCanUnderrunProtectCDKey] as? NSNumber)?.boolValue ?? false
                    let uDVD = (caps[DRDeviceCanUnderrunProtectDVDKey] as? NSNumber)?.boolValue ?? false
                    status.supportsUnderrunProtect = uCD || uDVD
                }
            }

            if let drStatus = drDevice.status() as? [String: Any] {
                if status.mediaPresent,
                   let mediaInfo = drStatus[DRDeviceMediaInfoKey] as? [String: Any] {
                    if let isEr = (mediaInfo[DRDeviceMediaIsErasableKey] as? NSNumber)?.boolValue, isEr {
                        status.isErasable = true
                    }
                    if let isOw = (mediaInfo[DRDeviceMediaIsOverwritableKey] as? NSNumber)?.boolValue, isOw {
                        status.isOverwritable = true
                    }
                    if let owBlocks = (mediaInfo[DRDeviceMediaBlocksOverwritableKey] as? NSNumber)?.int64Value, owBlocks > 0 {
                        status.overwritableBlocks = max(status.overwritableBlocks, owBlocks)
                    }
                    if status.freeBlocks == 0,
                       let freeBlks = (mediaInfo[DRDeviceMediaBlocksFreeKey] as? NSNumber)?.int64Value, freeBlks > 0 {
                        status.freeBlocks = freeBlks
                    }
                    if let kpsNums = mediaInfo[DRDeviceBurnSpeedsKey] as? [NSNumber] {
                        let kpsList = kpsNums.map { $0.floatValue }
                        status.burnSpeedKPS = kpsList
                        if status.burnSpeeds.isEmpty && !kpsList.isEmpty {
                            status.burnSpeeds = kpsList.map { kps in
                                let xf = DRDeviceXFactorForKPS(drDevice, kps)
                                return "\(max(1, Int(round(xf))))x"
                            }
                        }
                    }
                }
            }
        }

        // 检查刻录机是否接在 USB 扩展坞上，并提取 Hub 厂商及供电配额 (mA)
        let isUSB = status.interconnect.uppercased().contains("USB")
            || status.ioRegistryPath.localizedCaseInsensitiveContains("USB")
        if isUSB {
            let usbRes = try? await runCommand("/usr/sbin/ioreg", arguments: ["-p", "IOUSB", "-w0", "-l"])
            let hubInfo = parseUSBHubInfo(
                ioregOutput: usbRes?.stdout ?? "",
                ioRegistryPath: status.ioRegistryPath,
                productHint: status.product
            )
            status.connectedViaHub = hubInfo.connectedViaHub
            status.usbHubDesc = hubInfo.hubDescription
            status.usbPowerMilliamps = hubInfo.powerMilliamps
        }

        return status
    }

    static func parseStatusXML(_ xmlStr: String, into status: inout DriveStatus) {
        let cleanedXML: String
        if let range = xmlStr.range(of: "<statusdoc") {
            cleanedXML = String(xmlStr[range.lowerBound...])
        } else {
            cleanedXML = xmlStr
        }

        guard let doc = try? XMLDocument(xmlString: cleanedXML, options: []) else {
            return
        }

        if let deviceEl = (try? doc.nodes(forXPath: "//statusfordevice/device"))?.first as? XMLElement {
            status.driveName = deviceEl.attribute(forName: "name")?.stringValue ?? ""
            status.vendor = (try? deviceEl.nodes(forXPath: "vendor/@name"))?.first?.stringValue ?? ""
            status.product = (try? deviceEl.nodes(forXPath: "product/@name"))?.first?.stringValue ?? ""
            status.interconnect = (try? deviceEl.nodes(forXPath: "interconnect/@name"))?.first?.stringValue ?? ""
        }

        if let devStatus = (try? doc.nodes(forXPath: "//statusfordevice/deviceStatus"))?.first as? XMLElement {
            status.trayState = (try? devStatus.nodes(forXPath: "trayState/@value"))?.first?.stringValue ?? ""
            status.mediaPresent = !((try? devStatus.nodes(forXPath: "mediaIsPresent"))?.isEmpty ?? true)

            if let mediaInfo = (try? devStatus.nodes(forXPath: "mediaInfo"))?.first as? XMLElement {
                status.isBlank = !((try? mediaInfo.nodes(forXPath: "blank"))?.isEmpty ?? true)
                status.isAppendable = !((try? mediaInfo.nodes(forXPath: "appendable"))?.isEmpty ?? true)
                status.isErasable = !((try? mediaInfo.nodes(forXPath: "erasable"))?.isEmpty ?? true)
                status.isOverwritable = !((try? mediaInfo.nodes(forXPath: "overwritable"))?.isEmpty ?? true)
                status.mediaClass = (try? mediaInfo.nodes(forXPath: "mediaClass/@value"))?.first?.stringValue ?? ""
                status.mediaType = (try? mediaInfo.nodes(forXPath: "mediaType/@value"))?.first?.stringValue ?? ""

                if let usedStr = (try? mediaInfo.nodes(forXPath: "usedSpace/@blockCount"))?.first?.stringValue {
                    status.usedBlocks = Int64(usedStr) ?? 0
                }
                if let freeStr = (try? mediaInfo.nodes(forXPath: "freeSpace/@blockCount"))?.first?.stringValue {
                    status.freeBlocks = Int64(freeStr) ?? 0
                }
                if let owStr = (try? mediaInfo.nodes(forXPath: "overwritableSpace/@blockCount"))?.first?.stringValue {
                    status.overwritableBlocks = Int64(owStr) ?? 0
                }

                if let speedNodes = try? mediaInfo.nodes(forXPath: "burnSpeedList/burnSpeed") as? [XMLElement] {
                    var speeds: [String] = []
                    for node in speedNodes {
                        if let s = node.attribute(forName: "cdXFactor")?.stringValue ??
                                   node.attribute(forName: "dvdXFactor")?.stringValue ??
                                   node.attribute(forName: "bdXFactor")?.stringValue {
                            speeds.append(s)
                        }
                    }
                    status.burnSpeeds = speeds
                }

                status.discStatusDesc = (try? mediaInfo.nodes(forXPath: "discInfo/discInfoBlock/discStatus/@description"))?.first?.stringValue ?? ""
                status.lastSessionStateDesc = (try? mediaInfo.nodes(forXPath: "discInfo/discInfoBlock/LastSessionState/@description"))?.first?.stringValue ?? ""

                if let trackNodes = try? mediaInfo.nodes(forXPath: "trackInfoList/trackinfo") as? [XMLElement] {
                    var list: [TrackHealth] = []
                    for node in trackNodes {
                        let tn = Int((try? node.nodes(forXPath: "trackNumber/@value"))?.first?.stringValue ?? "") ?? 0
                        let sn = Int((try? node.nodes(forXPath: "sessionNumber/@value"))?.first?.stringValue ?? "") ?? 0
                        let damaged = !((try? node.nodes(forXPath: "damaged"))?.isEmpty ?? true)
                        let pkt = !((try? node.nodes(forXPath: "packetOrIncremental"))?.isEmpty ?? true)
                        let blocks = Int64((try? node.nodes(forXPath: "size/@blockCount"))?.first?.stringValue ?? "") ?? 0
                        let msf = (try? node.nodes(forXPath: "size/@msf"))?.first?.stringValue ?? ""
                        if tn > 0 {
                            list.append(TrackHealth(
                                id: tn,
                                trackNumber: tn,
                                sessionNumber: sn,
                                damaged: damaged,
                                packetOrIncremental: pkt,
                                blockCount: blocks,
                                msf: msf
                            ))
                        }
                    }
                    status.tracks = list
                }
            }
        }
    }

    private struct IORegUSBNode {
        let depth: Int
        let rawName: String
        var displayName: String {
            rawName.components(separatedBy: "@").first?.trimmingCharacters(in: .whitespaces) ?? rawName
        }
        var vendorString: String = ""
        var productString: String = ""
        var powerMilliamps: Int? = nil

        var isHostController: Bool {
            let u = rawName.uppercased()
            return u.contains("XHCI") || u.contains("EHCI") || u.contains("OHCI") || u.contains("UHCI")
                || rawName.localizedCaseInsensitiveContains("Root Hub")
        }

        var isHub: Bool {
            if isHostController { return false }
            let combined = rawName + " " + productString
            return rawName.localizedCaseInsensitiveContains("Hub@")
                || combined.localizedCaseInsensitiveContains("USB2.0 Hub")
                || combined.localizedCaseInsensitiveContains("USB3.0 Hub")
                || combined.localizedCaseInsensitiveContains("USB 2.0 Hub")
                || combined.localizedCaseInsensitiveContains("USB 3.0 Hub")
                || combined.localizedCaseInsensitiveContains("USB Hub")
                || combined.localizedCaseInsensitiveContains("Generic Hub")
                || rawName.localizedCaseInsensitiveContains(" Hub@")
        }
    }

    static func parseUSBHubInfo(
        ioregOutput: String,
        ioRegistryPath: String,
        productHint: String
    ) -> USBHubInfo {
        let pathComponents = ioRegistryPath.components(separatedBy: "/").filter { !$0.isEmpty }
        // 提取 ioRegistryPath 中的精确 USB 设备节点候选（在 Host Controller 之后，--Storage/SCSI 之前，且不含内部 AppleUSB driver nub）
        var usbPathNames: Set<String> = []
        var pathHubFallbackName: String? = nil
        for seg in pathComponents {
            let upper = seg.uppercased()
            if seg.hasPrefix("IOService") || seg == "AppleARMPE" || seg == "arm-io" { continue }
            if upper.contains("XHCI") || upper.contains("EHCI") || upper.contains("STORAGE")
                || upper.contains("USB-DRD") || upper.hasPrefix("APPLEUSB") || upper.hasPrefix("IOSCSI")
                || upper.hasPrefix("IODVD") || upper.hasPrefix("IOCD") || upper.hasPrefix("IOBD")
                || upper.contains("IOUSBMASSSTORAGE") {
                continue
            }
            guard seg.contains("@") else { continue }
            if seg.localizedCaseInsensitiveContains("Hub@") || seg.localizedCaseInsensitiveContains(" Hub") {
                if pathHubFallbackName == nil {
                    pathHubFallbackName = seg.components(separatedBy: "@").first
                }
            } else {
                usbPathNames.insert(seg)
            }
        }

        var stack: [IORegUSBNode] = []
        var matchedDriveAncestors: [IORegUSBNode]? = nil
        var matchedDriveNode: IORegUSBNode? = nil

        let keywords = [
            productHint,
            "Super Multi Drive",
            "DVDRAM",
            "SuperDrive",
            "Optical",
            "DVD-RW",
            "BD-RE"
        ].map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
         .filter { !$0.isEmpty }

        func extractQuotedStringValue(from line: String, key: String) -> String? {
            guard line.contains("\"\(key)\"") else { return nil }
            guard let eqRange = line.range(of: "=") else { return nil }
            let rhs = line[eqRange.upperBound...].trimmingCharacters(in: .whitespaces)
            if rhs.hasPrefix("\"") && rhs.hasSuffix("\"") && rhs.count >= 2 {
                return String(rhs.dropFirst().dropLast())
            }
            return rhs
        }

        func extractIntValue(from line: String, key: String) -> Int? {
            guard line.contains("\"\(key)\"") else { return nil }
            guard let eqRange = line.range(of: "=") else { return nil }
            let rhs = line[eqRange.upperBound...].trimmingCharacters(in: .whitespaces)
            return Int(rhs)
        }

        func nodeMatchesDrive(_ node: IORegUSBNode) -> Bool {
            if node.isHostController || node.isHub { return false }
            if usbPathNames.contains(node.rawName) { return true }
            if usbPathNames.contains(where: { $0.components(separatedBy: "@").first == node.displayName && !node.displayName.isEmpty }) {
                return true
            }
            return keywords.contains {
                node.rawName.localizedCaseInsensitiveContains($0)
                    || node.productString.localizedCaseInsensitiveContains($0)
            }
        }

        func finalizeTopIfMatched() {
            guard matchedDriveNode == nil, let top = stack.last else { return }
            if nodeMatchesDrive(top) {
                matchedDriveNode = top
                matchedDriveAncestors = Array(stack.dropLast())
            }
        }

        for rawLine in ioregOutput.components(separatedBy: .newlines) {
            if let marker = rawLine.range(of: "+-o ") {
                // 在切换树节点前先结算前一个节点是否命中（以保留刚读取的属性如 UsbPowerSinkAllocation）
                finalizeTopIfMatched()
                if matchedDriveNode != nil { break }

                let depth = rawLine.distance(from: rawLine.startIndex, to: marker.lowerBound)
                while let last = stack.last, last.depth >= depth {
                    stack.removeLast()
                }
                let afterMarker = String(rawLine[marker.upperBound...])
                let nodeName: String
                if let ltIdx = afterMarker.range(of: "  <") ?? afterMarker.range(of: "<") {
                    nodeName = String(afterMarker[..<ltIdx.lowerBound]).trimmingCharacters(in: .whitespaces)
                } else {
                    nodeName = afterMarker.trimmingCharacters(in: .whitespaces)
                }
                stack.append(IORegUSBNode(depth: depth, rawName: nodeName))
            } else if !stack.isEmpty {
                let idx = stack.count - 1
                if let vendor = extractQuotedStringValue(from: rawLine, key: "kUSBVendorString") {
                    stack[idx].vendorString = vendor
                } else if let prod = extractQuotedStringValue(from: rawLine, key: "kUSBProductString") {
                    stack[idx].productString = prod
                } else if let ma = extractIntValue(from: rawLine, key: "UsbPowerSinkAllocation") {
                    stack[idx].powerMilliamps = ma
                }
            }
        }
        finalizeTopIfMatched()

        if let drive = matchedDriveNode, let ancestors = matchedDriveAncestors {
            let hubs = ancestors.filter { $0.isHub }
            if let hub = hubs.last {
                let vendor = hub.vendorString.trimmingCharacters(in: .whitespacesAndNewlines)
                let hubLabel = hub.displayName.isEmpty ? "USB Hub" : hub.displayName
                let desc: String
                if !vendor.isEmpty && !hubLabel.localizedCaseInsensitiveContains(vendor) {
                    desc = "\(vendor) \(hubLabel)"
                } else {
                    desc = hubLabel
                }
                return USBHubInfo(
                    connectedViaHub: true,
                    hubDescription: desc,
                    driveUSBName: drive.displayName,
                    powerMilliamps: drive.powerMilliamps
                )
            }
            return USBHubInfo(
                connectedViaHub: false,
                hubDescription: "",
                driveUSBName: drive.displayName,
                powerMilliamps: drive.powerMilliamps
            )
        }

        // 若 ioreg 未命中节点但 IOService 路径里明确经过了 Hub
        if let fallbackHub = pathHubFallbackName {
            return USBHubInfo(
                connectedViaHub: true,
                hubDescription: fallbackHub,
                driveUSBName: productHint,
                powerMilliamps: nil
            )
        }
        return USBHubInfo()
    }

    // MARK: - 4-Item Physical & Filesystem Audit

    static func auditCurrentDisc(log: ((String) -> Void)? = nil) async -> (DriveStatus, DiscAuditResult) {
        log?("正在获取光驱与光盘物理状态 (drutil status -xml)...")
        let status = await fetchDriveStatus()
        var items: [AuditCheckItem] = []

        if status.driveName.isEmpty {
            items.append(AuditCheckItem(title: "光驱连接", level: .fail, detail: "未检测到刻录光驱，请检查 USB 连接。"))
            return (status, DiscAuditResult(passed: false, summary: "未检测到光驱", items: items, timestamp: Date()))
        }

        if !status.mediaPresent {
            items.append(AuditCheckItem(title: "光盘检测", level: .fail, detail: "光驱内未放入光盘。"))
            return (status, DiscAuditResult(passed: false, summary: "光驱内无光盘", items: items, timestamp: Date()))
        }

        if status.isBlank {
            items.append(AuditCheckItem(title: "光盘状态", level: .warn, detail: "这是一张空白 \(status.mediaType)，尚未写入数据，可以直接刻录。"))
            return (status, DiscAuditResult(passed: false, summary: "当前为空白盘，尚无数据可检", items: items, timestamp: Date()))
        }

        // 1. 封盘与会话状态
        let isClosed = !status.isAppendable && !status.discStatusDesc.localizedCaseInsensitiveContains("Incomplete")
        let isOverwritableReady = status.isOverwritable && !status.isBlank
        if isClosed {
            let desc = status.discStatusDesc.isEmpty ? "Complete" : status.discStatusDesc
            let rwHint = status.isReusableRW ? "（可擦写盘，三端可读，日后可抹除重刻）" : "（不可再追加）"
            items.append(AuditCheckItem(
                title: "1. 封盘状态",
                level: .pass,
                detail: "已正常封盘（\(desc)）\(rwHint)。"
            ))
        } else if isOverwritableReady {
            items.append(AuditCheckItem(
                title: "1. 封盘状态",
                level: .pass,
                detail: "可覆写介质（\(status.mediaType)）写入已完成，Mac / 银河麒麟 / Windows 均可直接读取，日后可抹除或覆写重刻。"
            ))
        } else {
            items.append(AuditCheckItem(
                title: "1. 封盘状态",
                level: .fail,
                detail: "光盘未封盘（appendable / \(status.discStatusDesc)）。Linux 与内网软件通常直接拒读未封盘光盘。"
            ))
        }

        // 2. TOC 目录表检测
        log?("正在读取光盘目录表 (drutil toc)...")
        let tocRes = try? await runCommand("/usr/bin/drutil", arguments: ["toc"])
        let tocCombined = (tocRes?.stdout ?? "") + "\n" + (tocRes?.stderr ?? "")
        if (tocRes?.exitCode ?? 1) != 0 || tocCombined.localizedCaseInsensitiveContains("Error reading TOC") {
            items.append(AuditCheckItem(
                title: "2. 光盘 TOC 目录表",
                level: .fail,
                detail: "读取 TOC/ATIP 失败（Error reading TOC/ATIP）。银河麒麟内核会在读盘第一步报错退出。"
            ))
        } else {
            items.append(AuditCheckItem(
                title: "2. 光盘 TOC 目录表",
                level: .pass,
                detail: "TOC 目录表读取正常，无底层错误。"
            ))
        }

        // 3. 轨道健康度（注意：DVD+RW / DVD-RAM 物理上采用 16 扇区 ECC 覆写块，packetOrIncremental=true 属正常结构，仅检查 damaged）
        let badTracks = status.tracks.filter { $0.damaged || (!status.isOverwritable && $0.packetOrIncremental) }
        if status.tracks.isEmpty {
            items.append(AuditCheckItem(
                title: "3. 轨道健康度",
                level: .warn,
                detail: "未返回轨道列表，建议确认光驱是否正在就绪。"
            ))
        } else if badTracks.isEmpty {
            let summaryTracks = status.tracks.map { "Track \($0.trackNumber): \($0.blockCount) 块" }.joined(separator: "；")
            let rwNote = status.isOverwritable ? "（可覆写 ECC 区块结构正常）" : ""
            items.append(AuditCheckItem(
                title: "3. 轨道健康度",
                level: .pass,
                detail: "共 \(status.tracks.count) 个轨道，全部健康无损（\(summaryTracks)）\(rwNote)。"
            ))
        } else {
            let badDesc = badTracks.map { t in
                var flags: [String] = []
                if t.damaged { flags.append("damage=true") }
                if !status.isOverwritable && t.packetOrIncremental { flags.append("增量封包未闭合") }
                return "Track \(t.trackNumber) [\(flags.joined(separator: ", ")), \(t.blockCount) 块]"
            }.joined(separator: "；")
            items.append(AuditCheckItem(
                title: "3. 轨道健康度",
                level: .fail,
                detail: "检测到异常/损坏轨道：\(badDesc)。"
            ))
        }

        // 4. 文件系统格式检查 (diskutil info + hdiutil fsid)
        var targetNode = status.deviceNode
        if !targetNode.isEmpty {
            let s0Node = targetNode + "s0"
            if FileManager.default.fileExists(atPath: s0Node) {
                targetNode = s0Node
            }
        }

        if targetNode.isEmpty {
            items.append(AuditCheckItem(
                title: "4. 文件系统格式",
                level: .fail,
                detail: "系统未能为该光盘分配块设备节点（/dev/disk*），光盘可能已物理损坏或格式完全无法识别。"
            ))
        } else {
            log?("正在检测文件系统与分区布局 (\(targetNode))...")
            let diskInfoRes = try? await runCommand("/usr/sbin/diskutil", arguments: ["info", targetNode])
            let diskInfoText = diskInfoRes?.stdout ?? ""
            var personality = ""
            for line in diskInfoText.components(separatedBy: .newlines) {
                if line.contains("File System Personality:") {
                    personality = line.components(separatedBy: "File System Personality:").last?.trimmingCharacters(in: .whitespaces) ?? ""
                    break
                }
            }

            let fsidRes = try? await runCommand("/usr/bin/hdiutil", arguments: ["fsid", targetNode])
            let fsidText = (fsidRes?.stdout ?? "") + "\n" + (fsidRes?.stderr ?? "")

            let hasISO = fsidText.contains("ISO9660") || personality.localizedCaseInsensitiveContains("ISO")
            let hasAPM = fsidText.contains("Apple_partition_map") || fsidText.contains("Driver Descriptor Map")
            let hasHFS = fsidText.contains("Apple_HFS") || personality.localizedCaseInsensitiveContains("HFS")
            let hasUDF = fsidText.contains("Apple_UDF") || personality.localizedCaseInsensitiveContains("UDF")
            let hasAPFS = fsidText.contains("APFS") || personality.localizedCaseInsensitiveContains("APFS")

            if hasISO && !hasAPM && !hasHFS && !hasUDF && !hasAPFS {
                items.append(AuditCheckItem(
                    title: "4. 文件系统格式",
                    level: .pass,
                    detail: "纯净 ISO9660 标准格式（\(personality.isEmpty ? "ISO9660" : personality)），无苹果混合分区或 UDF 残留，Mac / 银河麒麟 V10 / Windows 三端通用。"
                ))
            } else {
                var unwanted: [String] = []
                if hasAPM { unwanted.append("Apple_partition_map") }
                if hasHFS { unwanted.append("Apple_HFS") }
                if hasUDF { unwanted.append("UDF(\(personality))") }
                if hasAPFS { unwanted.append("APFS") }
                if !hasISO { unwanted.append("缺少 ISO9660") }

                items.append(AuditCheckItem(
                    title: "4. 文件系统格式",
                    level: .fail,
                    detail: "检测到非纯净结构：\(unwanted.joined(separator: "、"))。macOS 混合盘或 UDF/HFS+ 在银河麒麟或内网摆渡机上极易挂载失败。"
                ))
            }
        }

        let hasFail = items.contains { $0.level == .fail }
        let summary = hasFail
            ? "体检不通过：存在导致银河麒麟或 Windows 无法读取的硬伤，建议更换新盘或抹除 RW 后重刻。"
            : "体检全部通过：已封盘、TOC 正常、轨道完整、纯净 ISO9660，Mac / 银河麒麟 V10 / Windows 均可直接读取。"
        return (status, DiscAuditResult(passed: !hasFail, summary: summary, items: items, timestamp: Date()))
    }

    // MARK: - Source Validation & Clean Staging

    static func analyzeSources(_ entries: [SourceEntry]) -> StagingAnalysis {
        var analysis = StagingAnalysis()
        let fm = FileManager.default

        var seenTopNames: Set<String> = []
        var seenTopLowerNames: Set<String> = []
        let invalidChars = CharacterSet(charactersIn: "\\/:*?\"<>|")
        let maxIsoFileBytes: Int64 = 4_294_967_295 // 4 GiB - 1

        var oversizedFiles: [String] = []
        var longNames: [String] = []
        var invalidCharNames: [String] = []
        var winTrailingNames: [String] = []
        var caseCollisionNames: [String] = []
        var dmgFiles: [String] = []
        var isoFiles: [String] = []
        var duplicateNames: [String] = []

        for entry in entries {
            let baseName = entry.url.lastPathComponent
            let lowerBase = baseName.lowercased()
            if seenTopNames.contains(baseName) {
                duplicateNames.append(baseName)
            } else {
                seenTopNames.insert(baseName)
                if seenTopLowerNames.contains(lowerBase) {
                    caseCollisionNames.append(baseName)
                } else {
                    seenTopLowerNames.insert(lowerBase)
                }
            }

            let ext = entry.url.pathExtension.lowercased()
            if !entry.isDirectory {
                if ext == "dmg" { dmgFiles.append(baseName) }
                if ext == "iso" { isoFiles.append(baseName) }
            }

            func checkCrossPlatformName(_ name: String, relName: String) {
                if name.count > 64 {
                    longNames.append(relName)
                }
                if name.rangeOfCharacter(from: invalidChars) != nil {
                    invalidCharNames.append(relName)
                }
                if name.hasSuffix(".") || name.hasSuffix(" ") {
                    winTrailingNames.append(relName)
                }
            }

            func inspectFile(_ url: URL, relName: String) {
                if isJunk(url) { return }
                let name = url.lastPathComponent
                checkCrossPlatformName(name, relName: relName)
                if let vals = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                   vals.isRegularFile == true {
                    let size = Int64(vals.fileSize ?? 0)
                    analysis.totalBytes += size
                    analysis.totalFiles += 1
                    if size > maxIsoFileBytes {
                        oversizedFiles.append(relName)
                    }
                }
            }

            if entry.isDirectory {
                if let enumerator = fm.enumerator(
                    at: entry.url,
                    includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey, .fileSizeKey],
                    options: [],
                    errorHandler: nil
                ) {
                    for case let itemURL as URL in enumerator {
                        let isDir = (try? itemURL.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                        if isJunk(itemURL) {
                            if isDir { enumerator.skipDescendants() }
                            continue
                        }
                        if !isDir {
                            inspectFile(itemURL, relName: itemURL.lastPathComponent)
                        } else {
                            let dname = itemURL.lastPathComponent
                            checkCrossPlatformName(dname, relName: dname)
                        }
                    }
                }
            } else {
                inspectFile(entry.url, relName: baseName)
            }
        }

        if !duplicateNames.isEmpty {
            analysis.hasBlockingError = true
            analysis.issues.append(StagingIssue(
                level: .fail,
                message: "存在同名文件/文件夹（\(duplicateNames.joined(separator: "、"))），请先重命名或放进不同子目录后再刻录。"
            ))
        }
        if !oversizedFiles.isEmpty {
            analysis.hasBlockingError = true
            analysis.issues.append(StagingIssue(
                level: .fail,
                message: "检测到超过 4GB 的单文件（\(oversizedFiles.prefix(3).joined(separator: "、"))）。ISO9660/Joliet 单文件上限为 4GB，请先压缩分卷后再刻录。"
            ))
        }
        if !dmgFiles.isEmpty {
            analysis.issues.append(StagingIssue(
                level: .warn,
                message: "检测到苹果 .dmg 文件（\(dmgFiles.joined(separator: "、"))）：银河麒麟和 Windows 均无法直接打开 .dmg，请先在 Mac 上双击打开并把里面的真实文件拖进来。"
            ))
        }
        if !isoFiles.isEmpty {
            analysis.issues.append(StagingIssue(
                level: .warn,
                message: "检测到 .iso 文件（\(isoFiles.joined(separator: "、"))）：当前模式会把它当作普通文件打包；如要直接把该镜像展开刻盘，请点右下角“刻录已有 .iso...”。"
            ))
        }
        if !caseCollisionNames.isEmpty {
            analysis.issues.append(StagingIssue(
                level: .warn,
                message: "存在仅大小写不同的同名项（\(caseCollisionNames.joined(separator: "、"))）：Windows 不区分文件名大小写，刻录后在 Windows 下可能互相覆盖或异常，建议改名。"
            ))
        }
        if !longNames.isEmpty {
            analysis.issues.append(StagingIssue(
                level: .warn,
                message: "有 \(longNames.count) 个名称超过 64 字符（例如：\(longNames[0])）。Joliet 标准下在 Windows / 银河麒麟里可能被截断，建议适当缩短。"
            ))
        }
        if !invalidCharNames.isEmpty {
            analysis.issues.append(StagingIssue(
                level: .warn,
                message: "部分名称含特殊字符（如 \\ / : * ? \" < > |），在 Windows / 银河麒麟读取时可能异常，建议提前重命名。"
            ))
        }
        if !winTrailingNames.isEmpty {
            analysis.issues.append(StagingIssue(
                level: .warn,
                message: "有 \(winTrailingNames.count) 个名称以空格或英文句点结尾（例如：\(winTrailingNames[0])），Windows 资源管理器无法正常打开，建议去掉末尾空格或句点。"
            ))
        }

        return analysis
    }

    static func prepareCleanStagingFolder(from entries: [SourceEntry], log: (String) -> Void) throws -> URL {
        let fm = FileManager.default
        let stagingRoot = fm.temporaryDirectory
            .appendingPathComponent("KylinDiscBurner_Staging_\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: stagingRoot, withIntermediateDirectories: true)

        var copiedCount = 0

        func copyCleanItem(src: URL, dst: URL) throws {
            if isJunk(src) { return }
            let vals = try src.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            if vals.isSymbolicLink == true {
                let resolved = src.resolvingSymlinksInPath()
                if fm.fileExists(atPath: resolved.path) && resolved != src {
                    try copyCleanItem(src: resolved, dst: dst)
                }
                return
            }
            if vals.isDirectory == true {
                try fm.createDirectory(at: dst, withIntermediateDirectories: true)
                let children = try fm.contentsOfDirectory(at: src, includingPropertiesForKeys: nil, options: [])
                for child in children {
                    if isJunk(child) { continue }
                    try copyCleanItem(src: child, dst: dst.appendingPathComponent(child.lastPathComponent))
                }
            } else {
                try fm.copyItem(at: src, to: dst)
                copiedCount += 1
            }
        }

        for entry in entries {
            let target = stagingRoot.appendingPathComponent(entry.url.lastPathComponent)
            try copyCleanItem(src: entry.url, dst: target)
        }

        log("已清理 Mac 隐藏垃圾文件（.DS_Store / ._* 等），共准备 \(copiedCount) 个干净文件。")
        return stagingRoot
    }

    // MARK: - SHA-256 Manifest & Mounted Disc Verification

    static func sha256Hex(of fileURL: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        var hasher = SHA256()
        let chunkSize = 1024 * 1024
        while true {
            let chunk = try handle.read(upToCount: chunkSize)
            if let chunk, !chunk.isEmpty {
                hasher.update(data: chunk)
            } else {
                break
            }
        }
        let digest = hasher.finalize()
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    static func buildManifest(forStagingDir stagingDir: URL) throws -> [CleanFileManifestItem] {
        let fm = FileManager.default
        let resolvedRoot = stagingDir.standardizedFileURL.resolvingSymlinksInPath()
        let rootPath = resolvedRoot.path
        let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"

        var items: [CleanFileManifestItem] = []
        if let enumerator = fm.enumerator(
            at: resolvedRoot,
            includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey, .fileSizeKey],
            options: []
        ) {
            for case let url as URL in enumerator {
                let resolvedItem = url.standardizedFileURL.resolvingSymlinksInPath()
                let vals = try resolvedItem.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
                guard vals.isRegularFile == true else { continue }
                let fullPath = resolvedItem.path
                guard fullPath.hasPrefix(prefix) else { continue }
                let rel = String(fullPath.dropFirst(prefix.count))
                let size = Int64(vals.fileSize ?? 0)
                let hash = try sha256Hex(of: resolvedItem)
                items.append(CleanFileManifestItem(relativePath: rel, sizeBytes: size, sha256Hex: hash))
            }
        }
        return items.sorted { $0.relativePath < $1.relativePath }
    }

    static func parseMountPoint(fromDiskutilPlist data: Data) -> String? {
        guard let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
              let mp = plist["MountPoint"] as? String,
              !mp.isEmpty else {
            return nil
        }
        return mp
    }

    static func findMountedVolume(
        preferredDeviceNode: String,
        timeoutSeconds: TimeInterval = 12.0,
        log: (@Sendable (String) -> Void)? = nil
    ) async -> URL? {
        let fm = FileManager.default
        var currentBase = preferredDeviceNode
        var attemptedExplicitMount = false
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        var loopIndex = 0

        while Date() < deadline {
            if currentBase.isEmpty || loopIndex % 4 == 2 {
                let st = await fetchDriveStatus()
                if !st.deviceNode.isEmpty {
                    currentBase = st.deviceNode
                }
            }

            if !currentBase.isEmpty {
                let s0 = currentBase + "s0"
                let candidates = fm.fileExists(atPath: s0) ? [s0, currentBase] : [currentBase]
                for node in candidates {
                    let infoRes = try? await runCommand("/usr/sbin/diskutil", arguments: ["info", "-plist", node])
                    if let outData = infoRes?.stdout.data(using: .utf8),
                       let mp = parseMountPoint(fromDiskutilPlist: outData),
                       fm.fileExists(atPath: mp) {
                        log?("已检测到光盘挂载点：\(mp)")
                        return URL(fileURLWithPath: mp, isDirectory: true)
                    }
                }

                // 若约 2.5 秒后系统尚未自动挂载，主动执行一次 diskutil mount
                if !attemptedExplicitMount && loopIndex >= 5 {
                    attemptedExplicitMount = true
                    let mountTarget = fm.fileExists(atPath: s0) ? s0 : currentBase
                    log?("正在触发系统挂载已刻录光盘 (diskutil mount \(mountTarget))...")
                    _ = try? await runCommand("/usr/sbin/diskutil", arguments: ["mount", mountTarget])
                }
            }

            loopIndex += 1
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
        return nil
    }

    static func verifyMountedVolume(
        at mountURL: URL,
        manifest: [CleanFileManifestItem]?,
        log: ((String) -> Void)? = nil
    ) -> AuditCheckItem {
        let fm = FileManager.default
        let resolvedRoot = mountURL.standardizedFileURL.resolvingSymlinksInPath()
        let rootPath = resolvedRoot.path
        let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"

        var actualByNormalizedRel: [String: (url: URL, rel: String, size: Int64)] = [:]
        var junkFound: [String] = []

        if let enumerator = fm.enumerator(
            at: resolvedRoot,
            includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey, .fileSizeKey],
            options: []
        ) {
            for case let url as URL in enumerator {
                let resolvedItem = url.standardizedFileURL.resolvingSymlinksInPath()
                let vals = try? resolvedItem.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey, .fileSizeKey])
                let fullPath = resolvedItem.path
                guard fullPath.hasPrefix(prefix) else { continue }
                let rel = String(fullPath.dropFirst(prefix.count))
                if isJunk(resolvedItem) {
                    junkFound.append(rel)
                    if vals?.isDirectory == true { enumerator.skipDescendants() }
                    continue
                }
                guard vals?.isRegularFile == true else { continue }
                let sz = Int64(vals?.fileSize ?? 0)
                let normKey = rel.precomposedStringWithCanonicalMapping
                actualByNormalizedRel[normKey] = (resolvedItem, rel, sz)
            }
        }

        if let manifest {
            if manifest.isEmpty {
                return AuditCheckItem(
                    title: "5. 挂载文件内容与 SHA-256 核对",
                    level: actualByNormalizedRel.isEmpty ? .pass : .warn,
                    detail: "空目录镜像挂载正常（0 个文件）。"
                )
            }

            var missingCount = 0
            var sizeMismatchCount = 0
            var hashMismatchCount = 0
            var readErrorCount = 0
            var expectedKeys: Set<String> = []

            for expected in manifest {
                let key = expected.relativePath.precomposedStringWithCanonicalMapping
                expectedKeys.insert(key)

                guard let actual = actualByNormalizedRel[key] else {
                    missingCount += 1
                    continue
                }
                if actual.size != expected.sizeBytes {
                    sizeMismatchCount += 1
                    continue
                }
                do {
                    let discHash = try sha256Hex(of: actual.url)
                    if discHash != expected.sha256Hex {
                        hashMismatchCount += 1
                    }
                } catch {
                    readErrorCount += 1
                }
            }

            let extraCount = actualByNormalizedRel.keys.filter { !expectedKeys.contains($0) }.count

            if missingCount == 0 && sizeMismatchCount == 0 && hashMismatchCount == 0 && readErrorCount == 0 && extraCount == 0 && junkFound.isEmpty {
                let totalBytes = manifest.reduce(Int64(0)) { $0 + $1.sizeBytes }
                let sizeText = ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file)
                let msg = "重新挂载读取成功：\(manifest.count) 个文件（共 \(sizeText)）大小与 SHA-256 全部逐字节一致。"
                log?(msg)
                return AuditCheckItem(title: "5. 挂载文件内容与 SHA-256 核对", level: .pass, detail: msg)
            }

            var problems: [String] = []
            if missingCount > 0 { problems.append("缺失 \(missingCount) 个文件") }
            if sizeMismatchCount > 0 { problems.append("\(sizeMismatchCount) 个文件体积不一致") }
            if hashMismatchCount > 0 { problems.append("\(hashMismatchCount) 个文件 SHA-256 校验不一致") }
            if readErrorCount > 0 { problems.append("\(readErrorCount) 个文件回读 I/O 报错") }
            if extraCount > 0 { problems.append("多出 \(extraCount) 个未知文件") }
            if !junkFound.isEmpty { problems.append("残留隐藏文件 \(junkFound.count) 个") }

            let detail = "光盘重新挂载后校验异常：\(problems.joined(separator: "、"))。请勿将该盘带去单位，建议排查直连供电后重刻。"
            log?(detail)
            return AuditCheckItem(title: "5. 挂载文件内容与 SHA-256 核对", level: .fail, detail: detail)
        } else {
            // burnExistingISO 场景：无原始文件夹清单，逐文件完整读取并校验扇区可读性
            guard !actualByNormalizedRel.isEmpty else {
                return AuditCheckItem(
                    title: "5. 挂载文件内容回读",
                    level: .fail,
                    detail: "光盘已挂载但目录内无任何可读文件。"
                )
            }
            var totalBytes: Int64 = 0
            var readErrors = 0
            for (_, entry) in actualByNormalizedRel.sorted(by: { $0.key < $1.key }) {
                totalBytes += entry.size
                do {
                    _ = try sha256Hex(of: entry.url)
                } catch {
                    readErrors += 1
                }
            }
            if readErrors > 0 {
                let detail = "已挂载光盘目录，但回读文件内容时有 \(readErrors) 个文件报 I/O 错误。"
                log?(detail)
                return AuditCheckItem(title: "5. 挂载文件内容回读", level: .fail, detail: detail)
            }
            let sizeText = ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file)
            let msg = "已挂载 ISO 光盘目录并通过全文件回读测试：共 \(actualByNormalizedRel.count) 个文件（\(sizeText)），可读无误。"
            log?(msg)
            return AuditCheckItem(title: "5. 挂载文件内容回读", level: .pass, detail: msg)
        }
    }

    // MARK: - Build Pure ISO9660 + Joliet Image

    static func buildPureISO(
        stagingDir: URL,
        outputISO: URL,
        volumeName: String,
        log: @escaping @Sendable (String) -> Void
    ) async throws {
        let safeVol = sanitizeVolumeName(volumeName)
        log("正在生成纯净 ISO9660 + Joliet 镜像（无 HFS+ / UDF / Apple 分区表），卷标：\(safeVol)...")
        let res = try await runCommand(
            "/usr/bin/hdiutil",
            arguments: [
                "makehybrid",
                "-iso",
                "-joliet",
                "-default-volume-name", safeVol,
                "-ov",
                "-o", outputISO.path,
                stagingDir.path
            ],
            onOutput: log
        )
        if res.exitCode != 0 {
            throw DiscError.commandFailed("生成 ISO 失败（退出码 \(res.exitCode)）：\(res.stderr.isEmpty ? res.stdout : res.stderr)")
        }
    }

    // MARK: - Speed & Error Helpers

    static func resolveSpeedKPS(
        speedNumeric: String,
        availableKPS: [Float],
        availableLabels: [String],
        device: DRDevice? = nil
    ) -> (kps: Float, displayLabel: String) {
        let trimmed = speedNumeric.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        if lower.isEmpty || lower == "auto" || lower == "min" {
            if let minKPS = availableKPS.min() {
                let minLabel: String
                if let idx = availableKPS.firstIndex(of: minKPS), idx < availableLabels.count {
                    minLabel = availableLabels[idx]
                } else if let dev = device {
                    minLabel = "\(max(1, Int(round(DRDeviceXFactorForKPS(dev, minKPS)))))x"
                } else {
                    minLabel = "最低稳定倍速"
                }
                return (minKPS, "\(minLabel)（自动最低速）")
            }
            return (DRDeviceBurnSpeedMax, "驱动默认稳定倍速")
        }

        let numText = lower.replacingOccurrences(of: "x", with: "").trimmingCharacters(in: .whitespaces)
        if let idx = availableLabels.firstIndex(where: {
            $0.lowercased().replacingOccurrences(of: "x", with: "") == numText
        }), idx < availableKPS.count {
            return (availableKPS[idx], availableLabels[idx])
        }

        if let reqX = Float(numText), reqX > 0 {
            if let dev = device {
                let exactKPS = DRDeviceKPSForXFactor(dev, reqX)
                return (exactKPS, "\(Int(round(reqX)))x")
            }
            return (reqX * DRDeviceBurnSpeedCD1x, "\(Int(round(reqX)))x")
        }

        if let minKPS = availableKPS.min() {
            return (minKPS, "最低稳定倍速")
        }
        return (DRDeviceBurnSpeedMax, "驱动默认稳定倍速")
    }

    static func formatDRErrorStatus(_ errorDict: [AnyHashable: Any]) -> (code: Int32?, formatted: String, isCancelled: Bool) {
        let codeNum = errorDict[DRErrorStatusErrorKey] as? NSNumber
        let code = codeNum?.int32Value
        let userCanceledCode = Int32(bitPattern: 0x80020066)
        let isCancelled = (code == userCanceledCode)

        let codeHex = code.map { String(format: "0x%08X", UInt32(bitPattern: $0)) } ?? "未知"
        let errStr = (errorDict[DRErrorStatusErrorStringKey] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let infoStr = (errorDict[DRErrorStatusErrorInfoStringKey] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let senseCodeStr = (errorDict[DRErrorStatusSenseCodeStringKey] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let addSenseStr = (errorDict[DRErrorStatusAdditionalSenseStringKey] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let senseData = errorDict[DRErrorStatusSenseKey] as? Data

        var parts: [String] = []
        parts.append("错误码：\(codeHex)")
        if !errStr.isEmpty { parts.append("原因：\(errStr)") }
        if !infoStr.isEmpty { parts.append("补充信息：\(infoStr)") }
        if !senseCodeStr.isEmpty || !addSenseStr.isEmpty {
            let sc = [senseCodeStr, addSenseStr].filter { !$0.isEmpty }.joined(separator: " / ")
            parts.append("光驱 SCSI Sense：\(sc)")
        }
        if let senseData, !senseData.isEmpty {
            let hexBytes = senseData.prefix(18).map { String(format: "%02X", $0) }.joined(separator: " ")
            parts.append("Sense 原始帧：[\(hexBytes)]")
        }

        if let code {
            let uCode = UInt32(bitPattern: code)
            switch uCode {
            case 0x80020063:
                parts.append("排查建议：刻录后逐扇区回读校验失败（已自动弹出坏盘避免系统卡死）。除 USB 扩展坞未插电（500mA 限流压降）外，常见原因还包括：这批 CD-R 盘片染料老化，或便携光驱 780nm CD 激光头衰减/透镜积灰。建议：① 给扩展坞插上 PD 电源（或直连 Mac 口）；② 换一张 DVD-R（走独立的 650nm 红光激光头）或另一品牌新盘交叉验证。")
            case 0x8002006D:
                parts.append("排查建议：激光功率校准（OPC）失败，未能真正下盘写入（盘通常仍为空白）。常见原因为 USB 扩展坞供电不足或盘片表面介质不良。")
            case 0x8002006E:
                parts.append("排查建议：刻录过程中介质写入错误，请检查光驱放置平稳避免震动、直连 Mac 供电，并更换另一张光盘。")
            case 0x80020060:
                parts.append("排查建议：刻录缓存欠载（Buffer Underrun），建议关闭后台高磁盘负载程序并改用最低倍速。")
            case 0x80020020, 0x80020021, 0x80020022, 0x80020024:
                parts.append("排查建议：光驱通信中断或忙（请拔掉 USB 扩展坞直连 Mac，并确保访达弹出的空白盘提示已点“忽略”）。")
            case 0x80020040, 0x80020042, 0x80020044:
                parts.append("排查建议：当前光盘非空白盘或不可写，请点击【刷新】确认后更换全新空白 CD-R / DVD-R。")
            default:
                break
            }
        }

        return (code, parts.joined(separator: "\n"), isCancelled)
    }

    // MARK: - Native DiscRecording Burn Engine

    private final class DRBurnNotificationBridge: NSObject {
        let onStatus: ([AnyHashable: Any]) -> Void
        init(onStatus: @escaping ([AnyHashable: Any]) -> Void) {
            self.onStatus = onStatus
        }
        @objc func handleNotification(_ note: Notification) {
            if let userInfo = note.userInfo {
                onStatus(userInfo)
            }
        }
    }

    private final class BurnRuntimeState {
        var finished = false
        var lastState = ""
        var lastLoggedPctBucket = -1
        var finalStatus: [AnyHashable: Any] = [:]
        var abortDeadline: Date? = nil
    }

    static func burnISO(
        isoURL: URL,
        preferredDeviceNode: String = "",
        speedNumeric: String,
        forceClose: Bool,
        verifyBurn: Bool,
        testBurn: Bool,
        ejectOnFinishByEngine: Bool = false,
        controller: BurnController? = nil,
        onStage: @escaping @Sendable (OperationStage, Double?, String) -> Void,
        log: @escaping @Sendable (String) -> Void
    ) async throws {
        guard FileManager.default.fileExists(atPath: isoURL.path) else {
            throw DiscError.commandFailed("找不到待刻录的 ISO 镜像文件：\(isoURL.path)")
        }

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let worker = Thread {
                autoreleasepool {
                    do {
                        try performDRBurnSync(
                            isoURL: isoURL,
                            preferredDeviceNode: preferredDeviceNode,
                            speedNumeric: speedNumeric,
                            forceClose: forceClose,
                            verifyBurn: verifyBurn,
                            testBurn: testBurn,
                            ejectOnFinishByEngine: ejectOnFinishByEngine,
                            controller: controller,
                            onStage: onStage,
                            log: log
                        )
                        continuation.resume(returning: ())
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
            worker.name = "KylinDiscBurner.DRBurnWorker"
            worker.start()
        }
    }

    static func preferredBurnStrategy(
        forDRMediaType drMediaType: String,
        forceClose: Bool
    ) -> (strategies: [String]?, description: String) {
        guard forceClose else {
            return (nil, "自动策略")
        }
        switch drMediaType {
        case DRDeviceMediaTypeCDR, DRDeviceMediaTypeCDRW:
            return ([DRBurnStrategyCDSAO], "CD-SAO 整盘连续写入")
        case DRDeviceMediaTypeDVDR, DRDeviceMediaTypeDVDRW, DRDeviceMediaTypeDVDRDualLayer:
            return ([DRBurnStrategyDVDDAO], "DVD-DAO 整盘连续写入")
        case DRDeviceMediaTypeBDR:
            return ([DRBurnStrategyBDDAO], "BD-DAO 整盘连续写入")
        default:
            // DVD+RW / DVD+R / DVD+R DL / DVD-RAM / BD-RE 等介质原生不走 DVD-DAO，交由驱动自动选择兼容策略
            return (nil, "介质原生自动策略（\(drMediaType.replacingOccurrences(of: "DRDeviceMediaType", with: ""))）")
        }
    }

    private static func performDRBurnSync(
        isoURL: URL,
        preferredDeviceNode: String,
        speedNumeric: String,
        forceClose: Bool,
        verifyBurn: Bool,
        testBurn: Bool,
        ejectOnFinishByEngine: Bool,
        controller: BurnController?,
        onStage: @escaping @Sendable (OperationStage, Double?, String) -> Void,
        log: @escaping @Sendable (String) -> Void
    ) throws {
        guard let device = selectDRDevice(preferredDeviceNode: preferredDeviceNode) else {
            throw DiscError.commandFailed("未检测到可用光驱，请检查 USB 连接后重试。")
        }

        let devName = device.displayName() ?? "Optical Drive"
        let bsd = device.bsdName() ?? ""
        let devStatus = (device.status() as? [String: Any]) ?? [:]
        let mediaState = (devStatus[DRDeviceMediaStateKey] as? String) ?? ""
        guard mediaState == DRDeviceMediaStateMediaPresent else {
            throw DiscError.noBlankDisc("光驱内未检测到可用光盘（mediaState=\(mediaState)）。")
        }

        if device.mediaIsBusy() {
            log("⚠ 注意：检测到光驱当前正被其他进程占用（mediaIsBusy=true），将尝试由系统刻录引擎仲裁接管。")
        }

        guard let layout = DRBurn.layout(forImageFile: isoURL.path) else {
            throw DiscError.commandFailed("DiscRecording 无法解析该 ISO 镜像布局：\(isoURL.lastPathComponent)")
        }

        let mediaInfo = devStatus[DRDeviceMediaInfoKey] as? [String: Any]
        let drMediaType = (mediaInfo?[DRDeviceMediaTypeKey] as? String) ?? ""
        let kpsNums = (mediaInfo?[DRDeviceBurnSpeedsKey] as? [NSNumber]) ?? []
        let kpsList = kpsNums.map { $0.floatValue }
        let labelsList = kpsList.map { kps -> String in
            let xf = DRDeviceXFactorForKPS(device, kps)
            return "\(max(1, Int(round(xf))))x"
        }
        let speedChoice = resolveSpeedKPS(
            speedNumeric: speedNumeric,
            availableKPS: kpsList,
            availableLabels: labelsList,
            device: device
        )

        guard let burn = DRBurn(device: device) else {
            throw DiscError.commandFailed("无法为光驱 \(devName) 创建 DRBurn 会话。")
        }
        let effectiveVerify = testBurn ? false : verifyBurn
        let completionAction = ejectOnFinishByEngine ? DRBurnCompletionActionEject : DRBurnCompletionActionMount
        let failureAction = testBurn ? DRBurnFailureActionNone : DRBurnFailureActionEject
        let strategyChoice = preferredBurnStrategy(forDRMediaType: drMediaType, forceClose: forceClose)

        var props: [AnyHashable: Any] = [
            DRBurnAppendableKey: !forceClose,
            DRBurnVerifyDiscKey: effectiveVerify,
            DRBurnUnderrunProtectionKey: true,
            DRBurnTestingKey: testBurn,
            DRBurnCompletionActionKey: completionAction,
            DRBurnFailureActionKey: failureAction
        ]
        if let strategies = strategyChoice.strategies {
            props[DRBurnStrategyKey] = strategies
            props[DRBurnStrategyIsRequiredKey] = false
        }
        if speedChoice.kps > 0 && speedChoice.kps < DRDeviceBurnSpeedMax {
            props[DRBurnRequestedSpeedKey] = NSNumber(value: speedChoice.kps)
        }
        burn.setProperties(props)

        if let controller, !controller.attach(burn) {
            throw DiscError.cancelled
        }

        let trackDesc: String
        if let singleTrack = layout as? DRTrack {
            let len = (singleTrack.properties()?[DRTrackLengthKey] as? NSNumber)?.int64Value ?? 0
            trackDesc = "单轨道 \(len) 块 (约 \(len * 2048 / 1024) KB)"
        } else if let arr = layout as? [Any] {
            trackDesc = "多轨道布局 (\(arr.count) 项)"
        } else {
            trackDesc = "镜像轨道"
        }

        let strategyDesc = strategyChoice.description
        log("启动原生 DiscRecording (DRBurn)：设备=\(devName) (/dev/\(bsd))，\(trackDesc)")
        log("刻录参数：倍速=\(speedChoice.displayLabel) (\(String(format: "%.1f", speedChoice.kps)) KB/s)，策略=\(strategyDesc)，强制封盘=\(forceClose)，防欠载(BURN-Proof)=true，硬件校验=\(effectiveVerify)，模拟空刻=\(testBurn)")

        let runtime = BurnRuntimeState()
        let stagePrefix = testBurn ? "【模拟空刻】" : ""

        func processStatus(_ dict: [AnyHashable: Any]) {
            let state = (dict[DRStatusStateKey] as? String) ?? ""
            let pctNum = dict[DRStatusPercentCompleteKey] as? NSNumber
            let pctVal = pctNum?.doubleValue
            let progressInfo = dict[DRStatusProgressInfoKey] as? [AnyHashable: Any]
            let curX = (progressInfo?[DRStatusProgressCurrentXFactor] as? NSNumber)?.doubleValue

            let stateChanged = (state != runtime.lastState)
            if stateChanged {
                runtime.lastState = state
                runtime.lastLoggedPctBucket = -1
            }

            if state == DRStatusStatePreparing {
                if stateChanged { log("\(stagePrefix)状态变更 -> 正在准备并校准激光功率 (Preparing)...") }
                onStage(testBurn ? .testBurning : .burning, nil, "\(stagePrefix)正在校准激光并准备刻录，请勿断开光驱...")
            } else if state == DRStatusStateSessionOpen {
                if stateChanged { log("\(stagePrefix)状态变更 -> 正在打开光盘会话 (Opening Session)...") }
                onStage(testBurn ? .testBurning : .burning, nil, "\(stagePrefix)正在打开会话...")
            } else if state == DRStatusStateTrackOpen {
                if stateChanged { log("\(stagePrefix)状态变更 -> 正在打开轨道 (Opening Track)...") }
                onStage(testBurn ? .testBurning : .burning, nil, "\(stagePrefix)正在打开轨道...")
            } else if state == DRStatusStateTrackWrite {
                if stateChanged { log("\(stagePrefix)状态变更 -> 开始写入轨道数据 (Writing Track)...") }
                if let pctVal {
                    let clamped = min(max(pctVal, 0.0), 1.0)
                    let pctInt = Int(round(clamped * 100.0))
                    let bucket = pctInt / 10
                    let speedSuffix = curX.map { String(format: " · 实时 %.1fx", $0) } ?? ""
                    if bucket != runtime.lastLoggedPctBucket && pctInt > 0 {
                        runtime.lastLoggedPctBucket = bucket
                        log("\(stagePrefix)写盘进度：\(pctInt)%\(speedSuffix)")
                    }
                    onStage(testBurn ? .testBurning : .burning, clamped, "\(stagePrefix)正在写入轨道：\(pctInt)%\(speedSuffix)")
                } else {
                    onStage(testBurn ? .testBurning : .burning, nil, "\(stagePrefix)正在写入轨道...")
                }
            } else if state == DRStatusStateTrackClose {
                if stateChanged { log("\(stagePrefix)状态变更 -> 正在关闭轨道 (Closing Track)...") }
                onStage(testBurn ? .testBurning : .burning, nil, "\(stagePrefix)正在关闭数据轨道...")
            } else if state == DRStatusStateSessionClose {
                if stateChanged { log("\(stagePrefix)状态变更 -> 正在关闭会话并写入 Lead-Out 封盘 (Closing Session)...") }
                onStage(testBurn ? .testBurning : .burning, nil, "\(stagePrefix)正在写入 Lead-Out 并强制封盘...")
            } else if state == DRStatusStateFinishing {
                if stateChanged { log("\(stagePrefix)状态变更 -> 正在完成收尾并更新 TOC (Finishing)...") }
                onStage(testBurn ? .testBurning : .burning, nil, "\(stagePrefix)正在完成封盘与 TOC 写入...")
            } else if state == DRStatusStateVerifying {
                if stateChanged { log("状态变更 -> 正在逐扇区回读校验光盘 (Verifying)...") }
                if let pctVal {
                    let clamped = min(max(pctVal, 0.0), 1.0)
                    let pctInt = Int(round(clamped * 100.0))
                    let bucket = pctInt / 20
                    if bucket != runtime.lastLoggedPctBucket && pctInt > 0 {
                        runtime.lastLoggedPctBucket = bucket
                        log("硬件回读校验进度：\(pctInt)%")
                    }
                    onStage(.verifying, clamped, "正在逐扇区回读校验：\(pctInt)%")
                } else {
                    onStage(.verifying, nil, "正在逐扇区回读校验...")
                }
            } else if state == DRStatusStateDone {
                if !runtime.finished {
                    runtime.finished = true
                    runtime.finalStatus = dict
                    log("\(stagePrefix)DiscRecording 底层报告：\(testBurn ? "模拟空刻完成" : "刻录与硬件校验完成") (Done)")
                }
            } else if state == DRStatusStateFailed {
                if !runtime.finished {
                    runtime.finished = true
                    runtime.finalStatus = dict
                    log("\(stagePrefix)DiscRecording 底层报告失败状态 (Failed)")
                }
            }
        }

        let nc = DRNotificationCenter.currentRunLoop()
        let notifName = NSNotification.Name.DRBurnStatusChanged.rawValue
        let observer = DRBurnNotificationBridge { dict in
            processStatus(dict)
        }
        nc?.addObserver(observer, selector: #selector(DRBurnNotificationBridge.handleNotification(_:)), name: notifName, object: burn)
        defer {
            nc?.removeObserver(observer, name: notifName, object: burn)
        }

        burn.writeLayout(layout)

        while !runtime.finished {
            RunLoop.current.run(mode: .default, before: Date(timeIntervalSinceNow: 0.2))
            if let polled = burn.status() {
                processStatus(polled)
            }
            if let controller, controller.isCancelled {
                if runtime.abortDeadline == nil {
                    runtime.abortDeadline = Date().addingTimeInterval(25.0)
                    log("收到停止刻录指令，正在等待光驱硬件安全终止并清理...")
                    onStage(testBurn ? .testBurning : .burning, nil, "正在停止刻录并等待光驱硬件复位...")
                } else if let deadline = runtime.abortDeadline, Date() > deadline {
                    log("等待光驱中止收尾超时，已提前退出等待。")
                    throw DiscError.cancelled
                }
            }
        }

        let finalState = (runtime.finalStatus[DRStatusStateKey] as? String) ?? ""
        if finalState == DRStatusStateDone {
            if let controller, controller.isCancelled {
                throw DiscError.cancelled
            }
            return
        }

        if let errDict = runtime.finalStatus[DRErrorStatusKey] as? [AnyHashable: Any] {
            let parsed = formatDRErrorStatus(errDict)
            log("刻录底层错误详情：\n\(parsed.formatted)")
            if parsed.isCancelled || (controller?.isCancelled ?? false) {
                throw DiscError.cancelled
            } else {
                throw DiscError.commandFailed(parsed.formatted)
            }
        } else if controller?.isCancelled ?? false {
            throw DiscError.cancelled
        } else {
            throw DiscError.commandFailed("刻录结束但状态异常（\(finalState)），未返回详细错误字典。")
        }
    }

    static func ejectDisc() async throws {
        let res = try await runCommand("/usr/bin/drutil", arguments: ["tray", "eject"])
        if res.exitCode != 0 {
            throw DiscError.commandFailed("弹出光盘失败：\(res.stderr.isEmpty ? res.stdout : res.stderr)")
        }
    }

    static func unmountOpticalVolumeIfNeeded(
        deviceNode: String,
        log: (@Sendable (String) -> Void)? = nil
    ) async {
        let trimmed = deviceNode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let res = try? await runCommand("/usr/sbin/diskutil", arguments: ["unmountDisk", "force", trimmed])
        if let res, res.exitCode == 0 {
            log?("已先卸载旧光盘卷（\(trimmed)），释放访达占用。")
        }
    }

    static func eraseDisc(
        preferredDeviceNode: String = "",
        mode: EraseMode = .quick,
        onStage: @escaping @Sendable (OperationStage, Double?, String) -> Void,
        log: @escaping @Sendable (String) -> Void
    ) async throws {
        await unmountOpticalVolumeIfNeeded(deviceNode: preferredDeviceNode, log: log)

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let worker = Thread {
                autoreleasepool {
                    do {
                        try performDREraseSync(
                            preferredDeviceNode: preferredDeviceNode,
                            mode: mode,
                            onStage: onStage,
                            log: log
                        )
                        continuation.resume(returning: ())
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
            worker.name = "KylinDiscBurner.DREraseWorker"
            worker.start()
        }
    }

    private static func performDREraseSync(
        preferredDeviceNode: String,
        mode: EraseMode,
        onStage: @escaping @Sendable (OperationStage, Double?, String) -> Void,
        log: @escaping @Sendable (String) -> Void
    ) throws {
        guard let device = selectDRDevice(preferredDeviceNode: preferredDeviceNode) else {
            throw DiscError.commandFailed("未检测到可用光驱，请检查 USB 连接后重试。")
        }

        let devName = device.displayName() ?? "Optical Drive"
        let devStatus = (device.status() as? [String: Any]) ?? [:]
        let mediaState = (devStatus[DRDeviceMediaStateKey] as? String) ?? ""
        guard mediaState == DRDeviceMediaStateMediaPresent else {
            throw DiscError.noBlankDisc("光驱内未检测到可抹除光盘（mediaState=\(mediaState)）。")
        }

        guard let erase = DRErase(device: device) else {
            throw DiscError.commandFailed("无法为光驱 \(devName) 创建原生 DRErase 抹除会话。")
        }

        let eraseType = (mode == .quick) ? DREraseTypeQuick : DREraseTypeComplete
        erase.setProperties([
            DREraseTypeKey: eraseType
        ])

        log("启动原生 DiscRecording (DRErase)：设备=\(devName)，模式=\(mode.displayName)（\(mode == .quick ? "Quick" : "Complete")）")

        let runtime = BurnRuntimeState()

        func processStatus(_ dict: [AnyHashable: Any]) {
            let state = (dict[DRStatusStateKey] as? String) ?? ""
            let pctVal = (dict[DRStatusPercentCompleteKey] as? NSNumber)?.doubleValue
            let stateChanged = (state != runtime.lastState)
            if stateChanged {
                runtime.lastState = state
                runtime.lastLoggedPctBucket = -1
            }

            if state == DRStatusStatePreparing {
                if stateChanged { log("抹除状态 -> 正在准备抹除可擦写光盘 (Preparing)...") }
                onStage(.erasing, nil, "正在准备\(mode.displayName)可擦写光盘，请勿断开光驱...")
            } else if state == DRStatusStateErasing {
                if stateChanged { log("抹除状态 -> 正在执行\(mode.displayName) (Erasing)...") }
                if let pctVal, pctVal >= 0 {
                    let clamped = min(max(pctVal, 0.0), 1.0)
                    let pctInt = Int(round(clamped * 100.0))
                    let bucket = pctInt / 20
                    if bucket != runtime.lastLoggedPctBucket && pctInt > 0 {
                        runtime.lastLoggedPctBucket = bucket
                        log("抹除进度：\(pctInt)%")
                    }
                    onStage(.erasing, clamped, "正在\(mode.displayName) RW 光盘：\(pctInt)%")
                } else {
                    onStage(.erasing, nil, "正在\(mode.displayName) RW 光盘，请稍候...")
                }
            } else if state == DRStatusStateDone {
                if !runtime.finished {
                    runtime.finished = true
                    runtime.finalStatus = dict
                    log("DiscRecording 底层报告：\(mode.displayName)完成 (Done)")
                }
            } else if state == DRStatusStateFailed {
                if !runtime.finished {
                    runtime.finished = true
                    runtime.finalStatus = dict
                    log("DiscRecording 底层报告抹除失败 (Failed)")
                }
            }
        }

        let nc = DRNotificationCenter.currentRunLoop()
        let notifName = NSNotification.Name.DREraseStatusChanged.rawValue
        let observer = DRBurnNotificationBridge { dict in
            processStatus(dict)
        }
        nc?.addObserver(observer, selector: #selector(DRBurnNotificationBridge.handleNotification(_:)), name: notifName, object: erase)
        defer {
            nc?.removeObserver(observer, name: notifName, object: erase)
        }

        erase.start()

        while !runtime.finished {
            RunLoop.current.run(mode: .default, before: Date(timeIntervalSinceNow: 0.2))
            if let polled = erase.status() {
                processStatus(polled)
            }
        }

        let finalState = (runtime.finalStatus[DRStatusStateKey] as? String) ?? ""
        if finalState == DRStatusStateDone {
            return
        }

        if let errDict = runtime.finalStatus[DRErrorStatusKey] as? [AnyHashable: Any] {
            let parsed = formatDRErrorStatus(errDict)
            log("抹除底层错误详情：\n\(parsed.formatted)")
            throw DiscError.commandFailed(parsed.formatted)
        } else {
            throw DiscError.commandFailed("抹除结束但状态异常（\(finalState)），请确认当前光盘确为 DVD-RW / DVD+RW / CD-RW 可擦写盘。")
        }
    }

    static func quickEraseRW(log: @escaping @Sendable (String) -> Void) async throws {
        try await eraseDisc(mode: .quick, onStage: { _, _, _ in }, log: log)
    }
}
