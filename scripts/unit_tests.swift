import Foundation
import DiscRecording

func assertTrue(_ cond: Bool, _ msg: String) {
    if !cond {
        fputs("FAIL: \(msg)\n", stderr)
        exit(1)
    }
}

func runAllTests() async throws {
    // 1. Filename / volume sanitization
    assertTrue(DiscService.isJunk(URL(fileURLWithPath: "/tmp/.DS_Store")), ".DS_Store should be junk")
    assertTrue(DiscService.isJunk(URL(fileURLWithPath: "/tmp/._年度报表.xlsx")), "._ prefix should be junk")
    assertTrue(!DiscService.isJunk(URL(fileURLWithPath: "/tmp/年度报表.xlsx")), "Real xlsx should not be junk")
    assertTrue(DiscService.sanitizeVolumeName("年度报表-2026 test!") == "2026_TEST", "Volume sanitize mismatch")
    assertTrue(DiscService.sanitizeVolumeName("年度报表---").hasPrefix("DATA_"), "Chinese-only volume name should fallback to DATA_")

    // 2. USB Hub detection (via hub, direct with sibling hub, fallback)
    let hubIoreg = """
      +-o AppleT6000USBXHCI@02000000  <class AppleT6000USBXHCI, id 0x1>
      | +-o USB2.0 Hub@02100000  <class IOUSBHostDevice, id 0x2>
      | | |   "kUSBProductString" = "USB2.0 Hub"
      | | |   "kUSBVendorString" = "VIA Labs, Inc."
      | | +-o Portable Super Multi Drive@02140000  <class IOUSBHostDevice, id 0x3>
      | |       "UsbPowerSinkAllocation" = 500
      | |       "kUSBProductString" = "Portable Super Multi Drive"
    """
    let drivePathHub = "IOService:/AppleARMPE/arm-io/AppleT600xIO/usb-drd2@2280000/AppleT6000USBXHCI@02000000/usb-drd2-port-hs@02100000/USB2.0 Hub@02100000/AppleUSB20Hub@02100000/AppleUSB20HubPort@02140000/Portable Super Multi Drive@02140000/6238--Storage@0"
    let hubRes = DiscService.parseUSBHubInfo(ioregOutput: hubIoreg, ioRegistryPath: drivePathHub, productHint: "DVDRAM GP75N")
    assertTrue(hubRes.connectedViaHub, "Should detect drive behind USB2.0 Hub")
    assertTrue(hubRes.hubDescription.contains("VIA Labs, Inc."), "Should extract VIA Labs vendor: \(hubRes.hubDescription)")
    assertTrue(hubRes.powerMilliamps == 500, "Should extract 500mA power sink")

    let directWithSiblingHub = """
      +-o AppleT6000USBXHCI@02000000  <class AppleT6000USBXHCI, id 0x1>
      | +-o USB2.0 Hub@02100000  <class IOUSBHostDevice, id 0x2>
      | |     "kUSBProductString" = "USB2.0 Hub"
      | +-o Portable Super Multi Drive@02200000  <class IOUSBHostDevice, id 0x3>
      |       "UsbPowerSinkAllocation" = 900
      |       "kUSBProductString" = "Portable Super Multi Drive"
    """
    let directPath = "IOService:/AppleARMPE/arm-io/AppleT600xIO/usb-drd2@2280000/AppleT6000USBXHCI@02000000/usb-drd2-port-ss@02200000/Portable Super Multi Drive@02200000/6238--Storage@0"
    let directRes = DiscService.parseUSBHubInfo(ioregOutput: directWithSiblingHub, ioRegistryPath: directPath, productHint: "DVDRAM GP75N")
    assertTrue(!directRes.connectedViaHub, "Sibling hub must NOT falsely mark direct connection as hub")
    assertTrue(directRes.powerMilliamps == 900, "Should extract 900mA power sink on direct port")

    let fallbackRes = DiscService.parseUSBHubInfo(ioregOutput: "", ioRegistryPath: drivePathHub, productHint: "DVDRAM GP75N")
    assertTrue(fallbackRes.connectedViaHub, "Fallback IOService path should detect Hub")

    // 3. Speed resolution
    let sp10 = DiscService.resolveSpeedKPS(speedNumeric: "10x", availableKPS: [1764, 2822, 4233], availableLabels: ["10x", "16x", "24x"])
    assertTrue(sp10.kps == 1764, "10x speed mismatch")
    let spAuto = DiscService.resolveSpeedKPS(speedNumeric: "", availableKPS: [1764, 2822, 4233], availableLabels: ["10x", "16x", "24x"])
    assertTrue(spAuto.kps == 1764, "Auto speed should pick minimum 1764 KPS")

    // 4. Error formatting
    let errDict: [AnyHashable: Any] = [
        DRErrorStatusErrorKey: NSNumber(value: Int32(bitPattern: 0x80020063)),
        DRErrorStatusErrorStringKey: "验证已刻录的数据失败。",
        DRErrorStatusSenseKey: Data([0x70, 0x00, 0x03, 0x00, 0x00]),
        DRErrorStatusSenseCodeStringKey: "Medium Error",
        DRErrorStatusAdditionalSenseStringKey: "Write Error"
    ]
    let fmt = DiscService.formatDRErrorStatus(errDict)
    assertTrue(!fmt.isCancelled, "0x80020063 should not be cancelled")
    assertTrue(fmt.formatted.contains("0x80020063") && fmt.formatted.contains("70 00 03") && fmt.formatted.contains("Medium Error"), "Error formatting incomplete")

    let cancelDict: [AnyHashable: Any] = [
        DRErrorStatusErrorKey: NSNumber(value: Int32(bitPattern: 0x80020066))
    ]
    assertTrue(DiscService.formatDRErrorStatus(cancelDict).isCancelled, "0x80020066 must map to isCancelled")

    // 5. Staging + Manifest + Pure ISO + DRBurn.layout + Mount + SHA256 Round-Trip
    let tmpBase = FileManager.default.temporaryDirectory.appendingPathComponent("kylin_unit_\(UUID().uuidString)", isDirectory: true)
    let srcDir = tmpBase.appendingPathComponent("测试材料", isDirectory: true)
    let subDir = srcDir.appendingPathComponent("分表", isDirectory: true)
    try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)
    let f1 = srcDir.appendingPathComponent("测试数据汇总表（示例）.xlsx")
    let f2 = subDir.appendingPathComponent("说明文档.txt")
    try Data("xlsx-payload-123".utf8).write(to: f1)
    try Data("txt-payload-456".utf8).write(to: f2)
    try Data().write(to: srcDir.appendingPathComponent(".DS_Store"))
    try Data("appledouble".utf8).write(to: srcDir.appendingPathComponent("._测试数据汇总表（示例）.xlsx"))

    let entry = SourceEntry(url: srcDir, isDirectory: true, sizeBytes: 100, fileCount: 2)
    let analysis = DiscService.analyzeSources([entry])
    assertTrue(!analysis.hasBlockingError && analysis.totalFiles == 2, "Analysis should count exactly 2 clean files")

    var stagingURL: URL?
    let isoURL = tmpBase.appendingPathComponent("UNIT_TEST.iso")
    let mntDir = tmpBase.appendingPathComponent("mnt", isDirectory: true)
    try FileManager.default.createDirectory(at: mntDir, withIntermediateDirectories: true)

    defer {
        if let s = stagingURL { try? FileManager.default.removeItem(at: s) }
        try? FileManager.default.removeItem(at: tmpBase)
    }

    let cleanDir = try DiscService.prepareCleanStagingFolder(from: [entry]) { _ in }
    stagingURL = cleanDir
    let manifest = try DiscService.buildManifest(forStagingDir: cleanDir)
    assertTrue(manifest.count == 2, "Manifest should contain 2 clean files, got \(manifest.count)")

    try await DiscService.buildPureISO(stagingDir: cleanDir, outputISO: isoURL, volumeName: "UNIT_TEST") { _ in }
    let layout = DRBurn.layout(forImageFile: isoURL.path)
    assertTrue(layout is DRTrack, "DRBurn.layout(forImageFile:) must produce valid DRTrack")

    let preOpticalNode = (await DiscService.fetchDriveStatus()).deviceNode
    let attachRes = try await DiscService.runCommand("/usr/sbin/diskutil", arguments: ["image", "attach", "--noMount", isoURL.path])
    assertTrue(attachRes.exitCode == 0, "diskutil image attach failed: \(attachRes.stderr)")
    let diskDev = attachRes.stdout
        .components(separatedBy: .whitespacesAndNewlines)
        .first(where: { $0.hasPrefix("/dev/disk") }) ?? ""
    assertTrue(!diskDev.isEmpty, "Failed to locate attached device node: \(attachRes.stdout)")
    assertTrue(preOpticalNode.isEmpty || diskDev != preOpticalNode, "Refusing to mount or eject physical optical drive node")

    let mntRes = try await DiscService.runCommand("/sbin/mount_cd9660", arguments: ["-r", diskDev, mntDir.path])
    assertTrue(mntRes.exitCode == 0, "mount_cd9660 failed: \(mntRes.stderr)")

    let checkPass = DiscService.verifyMountedVolume(at: mntDir, manifest: manifest)
    assertTrue(checkPass.level == .pass, "Mounted volume SHA-256 verification failed: \(checkPass.detail)")

    let badManifest = [CleanFileManifestItem(relativePath: manifest[0].relativePath, sizeBytes: manifest[0].sizeBytes, sha256Hex: "0000")]
    let checkFail = DiscService.verifyMountedVolume(at: mntDir, manifest: badManifest)
    assertTrue(checkFail.level == .fail, "Corrupt SHA-256 must trigger fail")

    _ = try? await DiscService.runCommand("/sbin/umount", arguments: [mntDir.path])
    _ = try? await DiscService.runCommand("/usr/bin/hdiutil", arguments: ["detach", diskDev, "-quiet"])

    // 6. RW / Overwritable XML parsing & Windows cross-platform checks
    let dvdPlusRWXML = """
    <statusdoc>
      <statusfordevice>
        <device name="HL-DT-ST DVDRAM GP75N">
          <vendor name="HL-DT-ST"/>
          <product name="DVDRAM GP75N"/>
          <interconnect name="USB"/>
        </device>
        <deviceStatus>
          <trayState value="closed"/>
          <mediaIsPresent/>
          <mediaInfo>
            <erasable/>
            <overwritable/>
            <mediaClass value="DVD"/>
            <mediaType value="DVD+RW"/>
            <usedSpace blockCount="2295104"/>
            <freeSpace blockCount="0"/>
            <overwritableSpace blockCount="2295104"/>
            <discInfo><discInfoBlock><discStatus description="Complete"/></discInfoBlock></discInfo>
          </mediaInfo>
        </deviceStatus>
      </statusfordevice>
    </statusdoc>
    """
    var rwStatus = DriveStatus()
    DiscService.parseStatusXML(dvdPlusRWXML, into: &rwStatus)
    assertTrue(rwStatus.isErasable && rwStatus.isOverwritable, "DVD+RW should parse erasable & overwritable")
    assertTrue(rwStatus.isReusableRW && rwStatus.needsEraseBeforeBurn, "Recorded DVD+RW should be reusable and need erase/overwrite")
    assertTrue(rwStatus.condition == .closedRecorded, "Recorded DVD+RW should map to closedRecorded")
    assertTrue(rwStatus.effectiveCapacityBytes == 2295104 * 2048, "Overwritable capacity bytes mismatch")

    // DVD+RW with packetInc track + appendable flag must still classify cleanly as closedRecorded (not unclosedOrDamaged)
    var plusRWTrackStatus = rwStatus
    plusRWTrackStatus.isAppendable = true
    plusRWTrackStatus.tracks = [TrackHealth(id: 1, trackNumber: 1, sessionNumber: 1, damaged: false, packetOrIncremental: true, blockCount: 2295104, msf: "")]
    assertTrue(plusRWTrackStatus.condition == .closedRecorded, "Recorded DVD+RW with packetInc track should remain closedRecorded")

    // Burn strategy mapping per media type (prevent 0x80020200 on DVD+RW / DVD+R)
    assertTrue(DiscService.preferredBurnStrategy(forDRMediaType: DRDeviceMediaTypeDVDPlusRW, forceClose: true).strategies == nil, "DVD+RW must not force DVD-DAO strategy")
    assertTrue(DiscService.preferredBurnStrategy(forDRMediaType: DRDeviceMediaTypeDVDPlusR, forceClose: true).strategies == nil, "DVD+R must not force DVD-DAO strategy")
    assertTrue(DiscService.preferredBurnStrategy(forDRMediaType: DRDeviceMediaTypeDVDR, forceClose: true).strategies == [DRBurnStrategyDVDDAO], "DVD-R should use DVD-DAO")
    assertTrue(DiscService.preferredBurnStrategy(forDRMediaType: DRDeviceMediaTypeDVDRW, forceClose: true).strategies == [DRBurnStrategyDVDDAO], "DVD-RW should use DVD-DAO")
    assertTrue(DiscService.preferredBurnStrategy(forDRMediaType: DRDeviceMediaTypeCDR, forceClose: true).strategies == [DRBurnStrategyCDSAO], "CD-R should use CD-SAO")

    let winCheckDir = FileManager.default.temporaryDirectory.appendingPathComponent("kylin_win_\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: winCheckDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: winCheckDir) }
    let badWinFile = winCheckDir.appendingPathComponent("report. ")
    try Data("x".utf8).write(to: badWinFile)
    let winAnalysis = DiscService.analyzeSources([SourceEntry(url: badWinFile, isDirectory: false, sizeBytes: 1, fileCount: 1)])
    assertTrue(winAnalysis.issues.contains(where: { $0.message.contains("Windows") }), "Should warn about Windows trailing space/dot")

    // 7. Live Read-Only DRDevice check (if any optical drive is connected)
    let liveStatus = await DiscService.fetchDriveStatus()
    if !liveStatus.driveName.isEmpty {
        print("Live Drive Detected: \(liveStatus.driveName), buffer=\(liveStatus.writeBufferKB)KB, canTestCD=\(liveStatus.canTestWriteCD), viaHub=\(liveStatus.connectedViaHub), hub=\(liveStatus.usbHubDesc), mA=\(liveStatus.usbPowerMilliamps ?? -1), speedsKPS=\(liveStatus.burnSpeedKPS)")
        assertTrue(!liveStatus.driveName.isEmpty, "Live drive name should not be empty")
    }

    print("ALL_UNIT_AND_MOUNT_TESTS_PASSED")
}

@main
struct UnitTestRunner {
    static func main() async {
        do {
            try await runAllTests()
        } catch {
            fputs("TEST ERROR: \(error)\n", stderr)
            exit(2)
        }
    }
}
