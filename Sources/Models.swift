import Foundation

enum DiscCondition: Equatable {
    case noDrive
    case noMedia
    case blank
    case closedRecorded
    case unclosedOrDamaged
    case unknown
}

struct TrackHealth: Identifiable, Equatable {
    let id: Int
    let trackNumber: Int
    let sessionNumber: Int
    let damaged: Bool
    let packetOrIncremental: Bool
    let blockCount: Int64
    let msf: String
}

struct USBHubInfo: Equatable {
    var connectedViaHub: Bool = false
    var hubDescription: String = ""
    var driveUSBName: String = ""
    var powerMilliamps: Int? = nil
}

struct DriveStatus: Equatable {
    var driveName: String = ""
    var vendor: String = ""
    var product: String = ""
    var interconnect: String = ""
    var deviceNode: String = ""       // e.g. /dev/disk4
    var ioRegistryPath: String = ""
    var trayState: String = ""        // open / closed
    var mediaPresent: Bool = false
    var mediaClass: String = ""       // CD / DVD / Unknown
    var mediaType: String = ""        // CD-R / DVD-R / ...
    var isBlank: Bool = false
    var isAppendable: Bool = false
    var isErasable: Bool = false
    var isOverwritable: Bool = false
    var usedBlocks: Int64 = 0
    var freeBlocks: Int64 = 0
    var overwritableBlocks: Int64 = 0
    var discStatusDesc: String = ""
    var lastSessionStateDesc: String = ""
    var burnSpeeds: [String] = []     // e.g. ["10x", "16x", "24x"]
    var burnSpeedKPS: [Float] = []    // e.g. [1764, 2822, 4233]
    var tracks: [TrackHealth] = []
    var connectedViaHub: Bool = false
    var usbHubDesc: String = ""
    var usbPowerMilliamps: Int? = nil
    var writeBufferKB: Int = 0
    var canTestWriteCD: Bool = false
    var canTestWriteDVD: Bool = false
    var supportsUnderrunProtect: Bool = false

    var condition: DiscCondition {
        if driveName.isEmpty { return .noDrive }
        if !mediaPresent { return .noMedia }
        if isBlank { return .blank }
        let hasBadTrack = tracks.contains { $0.damaged || (!isOverwritable && $0.packetOrIncremental) }
        if hasBadTrack || (!isOverwritable && (isAppendable || discStatusDesc.localizedCaseInsensitiveContains("Incomplete"))) {
            return .unclosedOrDamaged
        }
        if discStatusDesc.localizedCaseInsensitiveContains("Complete") || isOverwritable {
            return .closedRecorded
        }
        return .unknown
    }

    var isReusableRW: Bool {
        if isErasable || isOverwritable { return true }
        let upper = mediaType.uppercased()
        return upper.contains("RW") || upper.contains("RAM") || upper.contains("RE")
    }

    var needsEraseBeforeBurn: Bool {
        mediaPresent && !isBlank && isReusableRW
    }

    var freeSpaceBytes: Int64 {
        freeBlocks * 2048
    }

    var effectiveCapacityBytes: Int64 {
        max(freeBlocks, overwritableBlocks) * 2048
    }

    var usedSpaceBytes: Int64 {
        usedBlocks * 2048
    }

    var recommendedMinSpeed: String {
        burnSpeeds.first ?? (mediaClass == "DVD" ? "4x" : "10x")
    }

    var canTestWriteCurrentMedia: Bool {
        let cls = mediaClass.uppercased()
        if cls == "DVD" { return canTestWriteDVD }
        if cls == "CD" { return canTestWriteCD }
        return canTestWriteCD || canTestWriteDVD
    }

    var hubWarningDetail: String {
        let hubName = usbHubDesc.isEmpty ? "USB 扩展坞" : usbHubDesc
        let powerText = usbPowerMilliamps.map { " · 供电配额 \($0)mA" } ?? ""
        return "检测到刻录机经由扩展坞连接（\(hubName)\(powerText)）：写盘与封盘瞬间功耗较高，请确保扩展坞已接独立 PD 电源（或直连 Mac 机身接口）后再正式刻录。"
    }
}

enum EraseMode: Equatable, Sendable {
    case quick
    case complete

    var displayName: String {
        switch self {
        case .quick: return "快速抹除"
        case .complete: return "完全抹除"
        }
    }
}

enum AuditLevel: Equatable {
    case pass
    case warn
    case fail
}

struct AuditCheckItem: Identifiable, Equatable {
    let id = UUID()
    let title: String
    let level: AuditLevel
    let detail: String
}

struct DiscAuditResult: Equatable {
    let passed: Bool
    let summary: String
    let items: [AuditCheckItem]
    let timestamp: Date
}

struct SourceEntry: Identifiable, Equatable {
    let id = UUID()
    let url: URL
    let isDirectory: Bool
    let sizeBytes: Int64
    let fileCount: Int
}

struct StagingIssue: Identifiable, Equatable {
    let id = UUID()
    let level: AuditLevel
    let message: String
}

struct StagingAnalysis: Equatable {
    var totalBytes: Int64 = 0
    var totalFiles: Int = 0
    var issues: [StagingIssue] = []
    var hasBlockingError: Bool = false
}

struct CleanFileManifestItem: Equatable, Sendable {
    let relativePath: String
    let sizeBytes: Int64
    let sha256Hex: String
}

enum OperationStage: Equatable {
    case idle
    case auditing
    case staging
    case buildingISO
    case burning
    case testBurning
    case verifying
    case verifyingFiles
    case erasing
}
