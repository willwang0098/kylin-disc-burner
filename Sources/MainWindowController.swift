import AppKit
import UniformTypeIdentifiers

// MARK: - Drag & Drop Container View

@MainActor
final class FileDropContainerView: NSView {
    var onDropURLs: (([URL]) -> Void)?
    private var isHighlighted = false {
        didSet { needsDisplay = true }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        registerForDraggedTypes([.fileURL])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        let urls = extractFileURLs(from: sender.draggingPasteboard)
        if urls.isEmpty { return [] }
        isHighlighted = true
        return .copy
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        let urls = extractFileURLs(from: sender.draggingPasteboard)
        return urls.isEmpty ? [] : .copy
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        isHighlighted = false
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        isHighlighted = false
        let urls = extractFileURLs(from: sender.draggingPasteboard)
        guard !urls.isEmpty else { return false }
        onDropURLs?(urls)
        return true
    }

    private func extractFileURLs(from pb: NSPasteboard) -> [URL] {
        let options: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingFileURLsOnly: true]
        return (pb.readObjects(forClasses: [NSURL.self], options: options) as? [URL]) ?? []
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let insetRect = bounds.insetBy(dx: 1.5, dy: 1.5)
        let path = NSBezierPath(roundedRect: insetRect, xRadius: 8, yRadius: 8)
        if isHighlighted {
            NSColor.controlAccentColor.withAlphaComponent(0.08).setFill()
            path.fill()
            NSColor.controlAccentColor.setStroke()
            path.lineWidth = 2.0
        } else {
            NSColor.controlBackgroundColor.setFill()
            path.fill()
            NSColor.tertiaryLabelColor.setStroke()
            path.lineWidth = 1.2
        }
        let pattern: [CGFloat] = [6, 4]
        path.setLineDash(pattern, count: 2, phase: 0)
        path.stroke()
    }
}

// MARK: - Main Window Controller

@MainActor
final class MainWindowController: NSWindowController, NSTableViewDataSource, NSTableViewDelegate {

    private var driveStatus = DriveStatus()
    private var auditResult: DiscAuditResult?
    private var sources: [SourceEntry] = []
    private var analysis = StagingAnalysis()
    private var logs: [String] = []
    private var stage: OperationStage = .idle
    private var activeBurnController: BurnController?

    private var isBusy: Bool { stage != .idle }

    // UI Controls - Drive Card
    private let driveIconView = NSImageView()
    private let driveNameLabel = NSTextField(labelWithString: "正在检测光驱...")
    private let statusBadgeLabel = NSTextField(labelWithString: "检测中")
    private let mediaTypeLabel = NSTextField(labelWithString: "")
    private let driveSubtitleLabel = NSTextField(wrappingLabelWithString: "正在查询光驱和盘片状态...")
    private let hubWarningLabel = NSTextField(wrappingLabelWithString: "检测到刻录机当前接在 USB 扩展坞上：写盘及封盘瞬间电流较大，建议直连 Mac 接口后再正式刻录。")
    private let refreshButton = NSButton(title: "刷新", target: nil, action: nil)
    private let auditButton = NSButton(title: "体检当前光盘", target: nil, action: nil)
    private let eraseButton = NSButton(title: "抹除 RW", target: nil, action: nil)
    private let ejectButton = NSButton(title: "弹出", target: nil, action: nil)

    // UI Controls - File Drop Card
    private let dropContainer = FileDropContainerView()
    private let emptyDropPrompt = NSTextField(wrappingLabelWithString: "将需要刻录的文件或文件夹直接拖到这里\n支持 Excel / PDF / Word / 压缩包 / 整个目录；自动过滤 .DS_Store、._* 等 Mac 隐藏文件")
    private let fileScrollView = NSScrollView()
    private let fileTableView = NSTableView()
    private let addFileButton = NSButton(title: "添加文件或文件夹...", target: nil, action: nil)
    private let clearFileButton = NSButton(title: "清空列表", target: nil, action: nil)
    private let totalSummaryLabel = NSTextField(labelWithString: "")
    private let issueBannerBox = NSBox()
    private let issueBannerLabel = NSTextField(wrappingLabelWithString: "")

    // UI Controls - Settings Card
    private let volumeNameField = NSTextField(string: DiscService.defaultVolumeName())
    private let speedPopUp = NSPopUpButton(frame: .zero, pullsDown: false)
    private let forceCloseCheck = NSButton(checkboxWithTitle: "强制封盘（不追加，银河麒麟必选）", target: nil, action: nil)
    private let verifyBurnCheck = NSButton(checkboxWithTitle: "刻后底层校验 + 挂载 SHA-256 核对", target: nil, action: nil)
    private let ejectAfterCheck = NSButton(checkboxWithTitle: "全部验收通过后自动弹出", target: nil, action: nil)
    private let testBurnCheck = NSButton(checkboxWithTitle: "模拟空刻测试 (-test，激光仅定位不真写，不消耗空白盘，用于先测通道与倍速)", target: nil, action: nil)
    private let testBurnBannerBox = NSBox()
    private let testBurnBannerLabel = NSTextField(wrappingLabelWithString: "当前处于【模拟空刻测试】模式：会走完完整打包、USB 传输与光驱模拟写盘，但不会将数据写入空白光盘（空白盘可继续使用）。测通后请取消勾选再正式刻盘。")

    // UI Controls - Audit Card
    private let auditBox = NSBox()
    private let auditStack = NSStackView()

    // UI Controls - Log Card
    private let logBox = NSBox()
    private let logTextView = NSTextView()
    private let copyLogButton = NSButton(title: "复制日志", target: nil, action: nil)

    // UI Controls - Footer
    private let progressBar = NSProgressIndicator()
    private let footerStatusLabel = NSTextField(wrappingLabelWithString: "请放入空白光盘或 DVD-RW / DVD+RW 可擦写盘，或点击“体检当前光盘”")
    private let logToggleButton = NSButton(title: "日志", target: nil, action: nil)
    private let burnISOButton = NSButton(title: "刻录已有 .iso...", target: nil, action: nil)
    private let exportISOButton = NSButton(title: "仅导出纯净 .iso", target: nil, action: nil)
    private let abortBurnButton = NSButton(title: "停止刻录", target: nil, action: nil)
    private let startBurnButton = NSButton(title: "开始刻录到光盘", target: nil, action: nil)

    private var mainScrollContentStack = NSStackView()

    convenience init() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 780, height: 680),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "麒麟刻录助手（Mac / 银河麒麟 V10 / Windows 三端通用）"
        window.minSize = NSSize(width: 720, height: 600)
        window.center()
        self.init(window: window)
        setupUI()
        updateUIState()
        Task {
            await refreshDriveStatus()
        }
    }

    private func setupUI() {
        guard let rootView = window?.contentView else { return }

        let scrollView = NSScrollView()
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.hasVerticalScroller = true
        scrollView.drawsBackground = false

        let docView = FlippedView()
        docView.translatesAutoresizingMaskIntoConstraints = false

        mainScrollContentStack.orientation = .vertical
        mainScrollContentStack.alignment = .leading
        mainScrollContentStack.spacing = 12
        mainScrollContentStack.translatesAutoresizingMaskIntoConstraints = false

        docView.addSubview(mainScrollContentStack)
        scrollView.documentView = docView

        let footerSeparator = NSBox()
        footerSeparator.boxType = .separator
        footerSeparator.translatesAutoresizingMaskIntoConstraints = false

        let footerContainer = buildFooterView()
        footerContainer.translatesAutoresizingMaskIntoConstraints = false

        rootView.addSubview(scrollView)
        rootView.addSubview(footerSeparator)
        rootView.addSubview(footerContainer)

        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(equalTo: rootView.topAnchor),
            scrollView.leadingAnchor.constraint(equalTo: rootView.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: rootView.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: footerSeparator.topAnchor),

            docView.widthAnchor.constraint(equalTo: scrollView.contentView.widthAnchor),
            mainScrollContentStack.topAnchor.constraint(equalTo: docView.topAnchor, constant: 16),
            mainScrollContentStack.leadingAnchor.constraint(equalTo: docView.leadingAnchor, constant: 16),
            mainScrollContentStack.trailingAnchor.constraint(equalTo: docView.trailingAnchor, constant: -16),
            mainScrollContentStack.bottomAnchor.constraint(equalTo: docView.bottomAnchor, constant: -16),

            footerSeparator.leadingAnchor.constraint(equalTo: rootView.leadingAnchor),
            footerSeparator.trailingAnchor.constraint(equalTo: rootView.trailingAnchor),
            footerSeparator.bottomAnchor.constraint(equalTo: footerContainer.topAnchor),

            footerContainer.leadingAnchor.constraint(equalTo: rootView.leadingAnchor),
            footerContainer.trailingAnchor.constraint(equalTo: rootView.trailingAnchor),
            footerContainer.bottomAnchor.constraint(equalTo: rootView.bottomAnchor)
        ])

        let driveBox = buildDriveCard()
        let fileBox = buildFilesCard()
        let settingsBox = buildSettingsCard()
        buildAuditCard()
        buildLogCard()

        for box in [driveBox, fileBox, settingsBox, auditBox, logBox] {
            box.translatesAutoresizingMaskIntoConstraints = false
            mainScrollContentStack.addArrangedSubview(box)
            box.widthAnchor.constraint(equalTo: mainScrollContentStack.widthAnchor).isActive = true
        }

        auditBox.isHidden = true
        logBox.isHidden = true
    }

    private func makeCardBox(title: String) -> NSBox {
        let box = NSBox()
        box.title = title
        box.titleFont = .systemFont(ofSize: 13, weight: .semibold)
        box.boxType = .primary
        box.contentViewMargins = NSSize(width: 12, height: 10)
        return box
    }

    private func buildDriveCard() -> NSBox {
        let box = makeCardBox(title: "光驱与光盘状态")
        let outerStack = NSStackView()
        outerStack.orientation = .vertical
        outerStack.alignment = .leading
        outerStack.spacing = 8
        outerStack.translatesAutoresizingMaskIntoConstraints = false

        let topRow = NSStackView()
        topRow.orientation = .horizontal
        topRow.alignment = .centerY
        topRow.spacing = 10

        driveIconView.image = NSImage(systemSymbolName: "opticaldisc", accessibilityDescription: nil)
        driveIconView.symbolConfiguration = .init(pointSize: 24, weight: .regular)
        driveIconView.setContentHuggingPriority(.required, for: .horizontal)

        driveNameLabel.font = .systemFont(ofSize: 13.5, weight: .semibold)
        statusBadgeLabel.font = .systemFont(ofSize: 11, weight: .semibold)
        statusBadgeLabel.isBezeled = false
        statusBadgeLabel.drawsBackground = true
        statusBadgeLabel.wantsLayer = true
        statusBadgeLabel.layer?.cornerRadius = 5

        mediaTypeLabel.font = .systemFont(ofSize: 11, weight: .medium)
        mediaTypeLabel.textColor = .secondaryLabelColor

        let titleRow = NSStackView(views: [driveNameLabel, statusBadgeLabel, mediaTypeLabel])
        titleRow.orientation = .horizontal
        titleRow.alignment = .centerY
        titleRow.spacing = 8

        driveSubtitleLabel.font = .systemFont(ofSize: 11.5)
        driveSubtitleLabel.textColor = .secondaryLabelColor

        let infoCol = NSStackView(views: [titleRow, driveSubtitleLabel])
        infoCol.orientation = .vertical
        infoCol.alignment = .leading
        infoCol.spacing = 3

        refreshButton.target = self
        refreshButton.action = #selector(onRefreshClicked)
        auditButton.target = self
        auditButton.action = #selector(onAuditClicked)
        eraseButton.target = self
        eraseButton.action = #selector(onEraseClicked)
        ejectButton.target = self
        ejectButton.action = #selector(onEjectClicked)

        let btnRow = NSStackView(views: [refreshButton, auditButton, eraseButton, ejectButton])
        btnRow.orientation = .horizontal
        btnRow.spacing = 6
        btnRow.setContentHuggingPriority(.required, for: .horizontal)

        topRow.addArrangedSubview(driveIconView)
        topRow.addArrangedSubview(infoCol)
        topRow.addArrangedSubview(NSView())
        topRow.addArrangedSubview(btnRow)

        hubWarningLabel.font = .systemFont(ofSize: 11.5)
        hubWarningLabel.textColor = .systemOrange
        hubWarningLabel.isHidden = true

        outerStack.addArrangedSubview(topRow)
        outerStack.addArrangedSubview(hubWarningLabel)
        topRow.widthAnchor.constraint(equalTo: outerStack.widthAnchor).isActive = true

        if let content = box.contentView {
            content.addSubview(outerStack)
            NSLayoutConstraint.activate([
                outerStack.topAnchor.constraint(equalTo: content.topAnchor),
                outerStack.leadingAnchor.constraint(equalTo: content.leadingAnchor),
                outerStack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
                outerStack.bottomAnchor.constraint(equalTo: content.bottomAnchor)
            ])
        }
        return box
    }

    private func buildFilesCard() -> NSBox {
        let box = makeCardBox(title: "第 1 步：选择待刻录内容（支持直接拖入文件或文件夹）")
        let outerStack = NSStackView()
        outerStack.orientation = .vertical
        outerStack.alignment = .leading
        outerStack.spacing = 8
        outerStack.translatesAutoresizingMaskIntoConstraints = false

        dropContainer.translatesAutoresizingMaskIntoConstraints = false
        dropContainer.onDropURLs = { [weak self] urls in
            self?.addURLs(urls)
        }
        dropContainer.heightAnchor.constraint(greaterThanOrEqualToConstant: 145).isActive = true

        emptyDropPrompt.alignment = .center
        emptyDropPrompt.font = .systemFont(ofSize: 12.5)
        emptyDropPrompt.textColor = .secondaryLabelColor
        emptyDropPrompt.translatesAutoresizingMaskIntoConstraints = false

        let nameCol = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("name"))
        nameCol.title = "名称"
        nameCol.width = 430
        let sizeCol = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("size"))
        sizeCol.title = "大小与文件数"
        sizeCol.width = 180
        let delCol = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("del"))
        delCol.title = ""
        delCol.width = 60

        fileTableView.addTableColumn(nameCol)
        fileTableView.addTableColumn(sizeCol)
        fileTableView.addTableColumn(delCol)
        fileTableView.headerView = nil
        fileTableView.rowHeight = 26
        fileTableView.usesAlternatingRowBackgroundColors = false
        fileTableView.backgroundColor = .clear
        fileTableView.dataSource = self
        fileTableView.delegate = self

        fileScrollView.translatesAutoresizingMaskIntoConstraints = false
        fileScrollView.hasVerticalScroller = true
        fileScrollView.drawsBackground = false
        fileScrollView.documentView = fileTableView
        fileScrollView.isHidden = true

        dropContainer.addSubview(emptyDropPrompt)
        dropContainer.addSubview(fileScrollView)

        NSLayoutConstraint.activate([
            emptyDropPrompt.centerXAnchor.constraint(equalTo: dropContainer.centerXAnchor),
            emptyDropPrompt.centerYAnchor.constraint(equalTo: dropContainer.centerYAnchor),
            emptyDropPrompt.leadingAnchor.constraint(greaterThanOrEqualTo: dropContainer.leadingAnchor, constant: 20),
            emptyDropPrompt.trailingAnchor.constraint(lessThanOrEqualTo: dropContainer.trailingAnchor, constant: -20),

            fileScrollView.topAnchor.constraint(equalTo: dropContainer.topAnchor, constant: 6),
            fileScrollView.leadingAnchor.constraint(equalTo: dropContainer.leadingAnchor, constant: 6),
            fileScrollView.trailingAnchor.constraint(equalTo: dropContainer.trailingAnchor, constant: -6),
            fileScrollView.bottomAnchor.constraint(equalTo: dropContainer.bottomAnchor, constant: -6)
        ])

        addFileButton.target = self
        addFileButton.action = #selector(onAddFilesClicked)
        clearFileButton.target = self
        clearFileButton.action = #selector(onClearFilesClicked)
        totalSummaryLabel.font = .systemFont(ofSize: 11.5)
        totalSummaryLabel.textColor = .secondaryLabelColor

        let actionRow = NSStackView(views: [addFileButton, clearFileButton, NSView(), totalSummaryLabel])
        actionRow.orientation = .horizontal
        actionRow.alignment = .centerY
        actionRow.spacing = 8

        issueBannerBox.boxType = .custom
        issueBannerBox.cornerRadius = 6
        issueBannerBox.borderWidth = 0
        issueBannerBox.fillColor = NSColor.systemOrange.withAlphaComponent(0.12)
        issueBannerBox.contentViewMargins = NSSize(width: 10, height: 6)
        issueBannerBox.isHidden = true

        issueBannerLabel.font = .systemFont(ofSize: 11.5)
        issueBannerLabel.translatesAutoresizingMaskIntoConstraints = false
        if let ic = issueBannerBox.contentView {
            ic.addSubview(issueBannerLabel)
            NSLayoutConstraint.activate([
                issueBannerLabel.topAnchor.constraint(equalTo: ic.topAnchor),
                issueBannerLabel.leadingAnchor.constraint(equalTo: ic.leadingAnchor),
                issueBannerLabel.trailingAnchor.constraint(equalTo: ic.trailingAnchor),
                issueBannerLabel.bottomAnchor.constraint(equalTo: ic.bottomAnchor)
            ])
        }

        outerStack.addArrangedSubview(dropContainer)
        outerStack.addArrangedSubview(actionRow)
        outerStack.addArrangedSubview(issueBannerBox)

        dropContainer.widthAnchor.constraint(equalTo: outerStack.widthAnchor).isActive = true
        actionRow.widthAnchor.constraint(equalTo: outerStack.widthAnchor).isActive = true
        issueBannerBox.widthAnchor.constraint(equalTo: outerStack.widthAnchor).isActive = true

        if let content = box.contentView {
            content.addSubview(outerStack)
            NSLayoutConstraint.activate([
                outerStack.topAnchor.constraint(equalTo: content.topAnchor),
                outerStack.leadingAnchor.constraint(equalTo: content.leadingAnchor),
                outerStack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
                outerStack.bottomAnchor.constraint(equalTo: content.bottomAnchor)
            ])
        }
        return box
    }

    private func buildSettingsCard() -> NSBox {
        let box = makeCardBox(title: "第 2 步：跨系统通用兼容参数（银河麒麟 / Windows / Mac）")
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false

        let fmtLabel = NSTextField(labelWithString: "光盘格式：纯净 ISO9660 + Joliet（无 HFS+ / UDF / Apple 分区表，Mac / 银河麒麟 V10 / Windows 三端通读）")
        fmtLabel.font = .systemFont(ofSize: 12, weight: .medium)
        fmtLabel.textColor = .systemGreen

        let volLabel = NSTextField(labelWithString: "光盘卷标（纯英文）：")
        volLabel.font = .systemFont(ofSize: 12)
        volumeNameField.frame = NSRect(x: 0, y: 0, width: 160, height: 24)
        volumeNameField.widthAnchor.constraint(equalToConstant: 160).isActive = true

        let spLabel = NSTextField(labelWithString: "刻录倍速：")
        spLabel.font = .systemFont(ofSize: 12)
        speedPopUp.widthAnchor.constraint(equalToConstant: 185).isActive = true
        speedPopUp.addItem(withTitle: "自动最低稳定倍速")

        let row2 = NSStackView(views: [volLabel, volumeNameField, spLabel, speedPopUp, NSView()])
        row2.orientation = .horizontal
        row2.alignment = .centerY
        row2.spacing = 10

        forceCloseCheck.state = .on
        verifyBurnCheck.state = .on
        ejectAfterCheck.state = .on

        testBurnCheck.state = .off
        testBurnCheck.target = self
        testBurnCheck.action = #selector(onTestBurnToggled)

        let row3 = NSStackView(views: [forceCloseCheck, verifyBurnCheck, ejectAfterCheck])
        row3.orientation = .horizontal
        row3.alignment = .centerY
        row3.spacing = 16

        testBurnBannerBox.boxType = .custom
        testBurnBannerBox.cornerRadius = 6
        testBurnBannerBox.borderWidth = 0
        testBurnBannerBox.fillColor = NSColor.systemOrange.withAlphaComponent(0.14)
        testBurnBannerBox.contentViewMargins = NSSize(width: 10, height: 6)
        testBurnBannerBox.isHidden = true

        testBurnBannerLabel.font = .systemFont(ofSize: 11.5)
        testBurnBannerLabel.textColor = .systemOrange
        testBurnBannerLabel.translatesAutoresizingMaskIntoConstraints = false
        if let tc = testBurnBannerBox.contentView {
            tc.addSubview(testBurnBannerLabel)
            NSLayoutConstraint.activate([
                testBurnBannerLabel.topAnchor.constraint(equalTo: tc.topAnchor),
                testBurnBannerLabel.leadingAnchor.constraint(equalTo: tc.leadingAnchor),
                testBurnBannerLabel.trailingAnchor.constraint(equalTo: tc.trailingAnchor),
                testBurnBannerLabel.bottomAnchor.constraint(equalTo: tc.bottomAnchor)
            ])
        }

        stack.addArrangedSubview(fmtLabel)
        stack.addArrangedSubview(row2)
        stack.addArrangedSubview(row3)
        stack.addArrangedSubview(testBurnCheck)
        stack.addArrangedSubview(testBurnBannerBox)
        row2.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        testBurnBannerBox.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        if let content = box.contentView {
            content.addSubview(stack)
            NSLayoutConstraint.activate([
                stack.topAnchor.constraint(equalTo: content.topAnchor),
                stack.leadingAnchor.constraint(equalTo: content.leadingAnchor),
                stack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
                stack.bottomAnchor.constraint(equalTo: content.bottomAnchor)
            ])
        }
        return box
    }

    private func buildAuditCard() {
        auditBox.title = "光盘体检报告"
        auditBox.titleFont = .systemFont(ofSize: 13, weight: .semibold)
        auditBox.boxType = .primary
        auditBox.contentViewMargins = NSSize(width: 12, height: 10)

        auditStack.orientation = .vertical
        auditStack.alignment = .leading
        auditStack.spacing = 6
        auditStack.translatesAutoresizingMaskIntoConstraints = false

        if let content = auditBox.contentView {
            content.addSubview(auditStack)
            NSLayoutConstraint.activate([
                auditStack.topAnchor.constraint(equalTo: content.topAnchor),
                auditStack.leadingAnchor.constraint(equalTo: content.leadingAnchor),
                auditStack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
                auditStack.bottomAnchor.constraint(equalTo: content.bottomAnchor)
            ])
        }
    }

    private func buildLogCard() {
        logBox.title = "详细执行日志"
        logBox.titleFont = .systemFont(ofSize: 13, weight: .semibold)
        logBox.boxType = .primary
        logBox.contentViewMargins = NSSize(width: 12, height: 10)

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .trailing
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false

        copyLogButton.target = self
        copyLogButton.action = #selector(onCopyLogClicked)
        copyLogButton.controlSize = .small

        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.heightAnchor.constraint(equalToConstant: 140).isActive = true

        logTextView.isEditable = false
        logTextView.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        logTextView.autoresizingMask = [.width]
        scroll.documentView = logTextView

        stack.addArrangedSubview(copyLogButton)
        stack.addArrangedSubview(scroll)
        scroll.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        if let content = logBox.contentView {
            content.addSubview(stack)
            NSLayoutConstraint.activate([
                stack.topAnchor.constraint(equalTo: content.topAnchor),
                stack.leadingAnchor.constraint(equalTo: content.leadingAnchor),
                stack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
                stack.bottomAnchor.constraint(equalTo: content.bottomAnchor)
            ])
        }
    }

    private func buildFooterView() -> NSView {
        let container = NSView()
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false

        progressBar.style = .bar
        progressBar.minValue = 0
        progressBar.maxValue = 1
        progressBar.isHidden = true
        progressBar.translatesAutoresizingMaskIntoConstraints = false

        footerStatusLabel.font = .systemFont(ofSize: 11.5)
        footerStatusLabel.textColor = .secondaryLabelColor
        footerStatusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        logToggleButton.setButtonType(.pushOnPushOff)
        logToggleButton.target = self
        logToggleButton.action = #selector(onToggleLogsClicked)

        burnISOButton.target = self
        burnISOButton.action = #selector(onBurnISOClicked)

        exportISOButton.target = self
        exportISOButton.action = #selector(onExportISOClicked)

        abortBurnButton.target = self
        abortBurnButton.action = #selector(onAbortBurnClicked)
        abortBurnButton.isHidden = true
        if #available(macOS 11.0, *) {
            abortBurnButton.hasDestructiveAction = true
        }

        startBurnButton.bezelStyle = .rounded
        startBurnButton.keyEquivalent = "\r"
        startBurnButton.target = self
        startBurnButton.action = #selector(onStartBurnClicked)
        if #available(macOS 11.0, *) {
            startBurnButton.hasDestructiveAction = false
        }

        let btnRow = NSStackView(views: [footerStatusLabel, NSView(), logToggleButton, burnISOButton, exportISOButton, abortBurnButton, startBurnButton])
        btnRow.orientation = .horizontal
        btnRow.alignment = .centerY
        btnRow.spacing = 8

        stack.addArrangedSubview(progressBar)
        stack.addArrangedSubview(btnRow)
        progressBar.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        btnRow.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        container.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: container.topAnchor, constant: 10),
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -16),
            stack.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -12)
        ])
        return container
    }

    // MARK: - NSTableViewDataSource & Delegate

    func numberOfRows(in tableView: NSTableView) -> Int {
        sources.count
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard row < sources.count else { return nil }
        let entry = sources[row]
        let colID = tableColumn?.identifier.rawValue ?? ""

        if colID == "name" {
            let cell = NSTableCellView()
            let iv = NSImageView(image: NSWorkspace.shared.icon(forFile: entry.url.path))
            iv.translatesAutoresizingMaskIntoConstraints = false
            let tf = NSTextField(labelWithString: entry.url.lastPathComponent)
            tf.lineBreakMode = .byTruncatingMiddle
            tf.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(iv)
            cell.addSubview(tf)
            NSLayoutConstraint.activate([
                iv.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 4),
                iv.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                iv.widthAnchor.constraint(equalToConstant: 18),
                iv.heightAnchor.constraint(equalToConstant: 18),
                tf.leadingAnchor.constraint(equalTo: iv.trailingAnchor, constant: 6),
                tf.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -4),
                tf.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
            ])
            return cell
        } else if colID == "size" {
            let sizeStr = ByteCountFormatter.string(fromByteCount: entry.sizeBytes, countStyle: .file)
            let tf = NSTextField(labelWithString: "\(entry.fileCount) 个文件 · \(sizeStr)")
            tf.alignment = .right
            tf.font = .systemFont(ofSize: 11.5)
            tf.textColor = .secondaryLabelColor
            return tf
        } else {
            let btn = NSButton(title: "移除", target: self, action: #selector(onRemoveRowClicked(_:)))
            btn.tag = row
            btn.bezelStyle = .inline
            btn.controlSize = .small
            btn.isEnabled = !isBusy
            return btn
        }
    }

    // MARK: - Actions

    @objc private func onRefreshClicked() {
        Task { await refreshDriveStatus() }
    }

    @objc private func onAuditClicked() {
        Task { await runAudit() }
    }

    @objc private func onEraseClicked() {
        let mediaDesc = driveStatus.mediaType.isEmpty ? "RW 可擦写光盘" : driveStatus.mediaType
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "选择抹除方式（\(mediaDesc)）"
        alert.informativeText = """
        这将清空当前可擦写光盘上的全部现有数据（不可恢复）：
        • 快速抹除（推荐）：约 20～40 秒，清空目录与会话信息，抹完即可直接重刻；
        • 完全抹除：逐扇区覆写全盘（耗时数分钟），仅在快速抹除异常或排查老化盘片时使用。
        """
        alert.addButton(withTitle: "快速抹除（推荐）")
        alert.addButton(withTitle: "完全抹除")
        alert.addButton(withTitle: "取消")
        let resp = alert.runModal()
        if resp == .alertFirstButtonReturn {
            Task { await eraseRWDisc(mode: .quick) }
        } else if resp == .alertSecondButtonReturn {
            Task { await eraseRWDisc(mode: .complete) }
        }
    }

    @objc private func onEjectClicked() {
        Task { await ejectDisc() }
    }

    @objc private func onAddFilesClicked() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.prompt = "添加到刻录列表"
        if panel.runModal() == .OK {
            addURLs(panel.urls)
        }
    }

    @objc private func onClearFilesClicked() {
        sources.removeAll()
        reanalyzeSources()
    }

    @objc private func onRemoveRowClicked(_ sender: NSButton) {
        let row = sender.tag
        guard row >= 0 && row < sources.count else { return }
        sources.remove(at: row)
        reanalyzeSources()
    }

    @objc private func onToggleLogsClicked() {
        logBox.isHidden = (logToggleButton.state != .on)
    }

    @objc private func onCopyLogClicked() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(logs.joined(separator: "\n"), forType: .string)
    }

    @objc private func onBurnISOClicked() {
        Task { await burnExistingISO() }
    }

    @objc private func onExportISOClicked() {
        Task { await exportPureISOOnly() }
    }

    @objc private func onStartBurnClicked() {
        Task { await burnSourcesToDisc() }
    }

    @objc private func onTestBurnToggled() {
        updateUIState()
    }

    @objc private func onAbortBurnClicked() {
        guard let controller = activeBurnController else { return }
        if stage == .testBurning {
            appendLog("用户主动中止模拟空刻测试...")
            controller.abort()
            updateUIState()
            return
        }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "确认停止当前刻录？"
        alert.informativeText = "若当前正在实际写入数据或封盘，强行中止可能会导致该一次性光盘作废；若已进入校验阶段，中止不会损坏已封盘数据。"
        alert.addButton(withTitle: "继续停止")
        alert.addButton(withTitle: "取消（继续刻录）")
        if alert.runModal() == .alertFirstButtonReturn {
            appendLog("用户确认中止刻录...")
            controller.abort()
            updateUIState()
        }
    }

    // MARK: - Core Logic

    func addURLs(_ urls: [URL]) {
        var changed = false
        for url in urls {
            let std = url.standardizedFileURL
            guard FileManager.default.fileExists(atPath: std.path) else { continue }
            if DiscService.isJunk(std) { continue }
            if sources.contains(where: { $0.url.standardizedFileURL == std }) { continue }
            let vals = try? std.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey])
            let isDir = vals?.isDirectory ?? false
            let (bytes, count) = measureItem(std, isDirectory: isDir)
            sources.append(SourceEntry(url: std, isDirectory: isDir, sizeBytes: bytes, fileCount: count))
            changed = true
        }
        if changed {
            reanalyzeSources()
        }
    }

    private func reanalyzeSources() {
        analysis = sources.isEmpty ? StagingAnalysis() : DiscService.analyzeSources(sources)
        fileTableView.reloadData()
        updateUIState()
    }

    private func measureItem(_ url: URL, isDirectory: Bool) -> (Int64, Int) {
        if !isDirectory {
            let sz = Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            return (sz, 1)
        }
        var totalBytes: Int64 = 0
        var totalFiles = 0
        if let en = FileManager.default.enumerator(
            at: url,
            includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey, .fileSizeKey],
            options: [],
            errorHandler: nil
        ) {
            for case let item as URL in en {
                let vals = try? item.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey, .fileSizeKey])
                if DiscService.isJunk(item) {
                    if vals?.isDirectory == true { en.skipDescendants() }
                    continue
                }
                if vals?.isRegularFile == true {
                    totalBytes += Int64(vals?.fileSize ?? 0)
                    totalFiles += 1
                }
            }
        }
        return (totalBytes, totalFiles)
    }

    private func appendLog(_ text: String) {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        logs.append("[\(f.string(from: Date()))] \(text)")
        if logs.count > 500 {
            logs.removeFirst(logs.count - 500)
        }
        logTextView.string = logs.joined(separator: "\n")
        logTextView.scrollToEndOfDocument(nil)
    }

    private func updateUIState() {
        let s = driveStatus
        driveNameLabel.stringValue = s.driveName.isEmpty ? "未检测到刻录光驱" : s.driveName
        mediaTypeLabel.stringValue = s.mediaType
        mediaTypeLabel.isHidden = s.mediaType.isEmpty
        hubWarningLabel.stringValue = s.hubWarningDetail
        hubWarningLabel.isHidden = !s.connectedViaHub

        let bufSuffix = s.writeBufferKB > 0 ? " · 缓存 \(s.writeBufferKB)KB" : ""

        switch s.condition {
        case .noDrive:
            statusBadgeLabel.stringValue = " 无光驱 "
            statusBadgeLabel.textColor = .secondaryLabelColor
            statusBadgeLabel.backgroundColor = NSColor.gray.withAlphaComponent(0.16)
            driveIconView.contentTintColor = .secondaryLabelColor
            driveSubtitleLabel.stringValue = "请插好 USB 刻录机后点击右侧“刷新”"
        case .noMedia:
            statusBadgeLabel.stringValue = " 无光盘 "
            statusBadgeLabel.textColor = .secondaryLabelColor
            statusBadgeLabel.backgroundColor = NSColor.gray.withAlphaComponent(0.16)
            driveIconView.contentTintColor = .secondaryLabelColor
            let connDesc = s.connectedViaHub ? "\(s.interconnect)（经扩展坞）" : s.interconnect
            driveSubtitleLabel.stringValue = "连接：\(connDesc)\(bufSuffix) · 托盘：\(s.trayState == "open" ? "已打开" : "已关闭") · 请放入空白盘或 DVD-RW / DVD+RW 可擦写盘"
        case .blank:
            statusBadgeLabel.stringValue = s.isReusableRW ? " 空白可擦写 " : " 空白可刻录 "
            statusBadgeLabel.textColor = .systemGreen
            statusBadgeLabel.backgroundColor = NSColor.systemGreen.withAlphaComponent(0.16)
            driveIconView.contentTintColor = .systemGreen
            let free = ByteCountFormatter.string(fromByteCount: s.effectiveCapacityBytes, countStyle: .file)
            driveSubtitleLabel.stringValue = "可用空间：\(free)\(bufSuffix) · 若访达弹出空白光盘提醒，直接点“忽略”即可"
        case .closedRecorded:
            statusBadgeLabel.stringValue = s.isReusableRW ? " 可擦写（已有数据） " : " 已封盘 "
            statusBadgeLabel.textColor = s.isReusableRW ? .systemTeal : .systemBlue
            statusBadgeLabel.backgroundColor = (s.isReusableRW ? NSColor.systemTeal : NSColor.systemBlue).withAlphaComponent(0.16)
            driveIconView.contentTintColor = s.isReusableRW ? .systemTeal : .systemBlue
            let dev = s.deviceNode.isEmpty ? "未知设备" : s.deviceNode
            if s.isReusableRW {
                driveSubtitleLabel.stringValue = "设备：\(dev) · 可直接点“开始刻录”自动抹除并重刻，或点右上角“抹除 RW”清空"
            } else {
                driveSubtitleLabel.stringValue = "设备：\(dev) · 状态：\(s.discStatusDesc) · 可点击右侧“体检当前光盘”核验"
            }
        case .unclosedOrDamaged:
            statusBadgeLabel.stringValue = " 未封盘 / 轨道异常 "
            statusBadgeLabel.textColor = .systemRed
            statusBadgeLabel.backgroundColor = NSColor.systemRed.withAlphaComponent(0.16)
            driveIconView.contentTintColor = .systemRed
            let dev = s.deviceNode.isEmpty ? "未挂载" : s.deviceNode
            if s.isReusableRW {
                driveSubtitleLabel.stringValue = "设备：\(dev) · 可擦写盘异常，建议点右上角“抹除 RW”清空后重刻"
            } else {
                driveSubtitleLabel.stringValue = "设备：\(dev) · 状态：\(s.discStatusDesc) · 建议点击“体检当前光盘”查看问题"
            }
        case .unknown:
            statusBadgeLabel.stringValue = " 已就绪 "
            statusBadgeLabel.textColor = .systemOrange
            statusBadgeLabel.backgroundColor = NSColor.systemOrange.withAlphaComponent(0.16)
            driveIconView.contentTintColor = .systemOrange
            driveSubtitleLabel.stringValue = "状态：\(s.discStatusDesc)"
        }

        // Speed popup
        let prevTitle = speedPopUp.selectedItem?.representedObject as? String
        speedPopUp.removeAllItems()
        if s.burnSpeeds.isEmpty {
            speedPopUp.addItem(withTitle: "自动最低稳定倍速")
            speedPopUp.lastItem?.representedObject = ""
        } else {
            for sp in s.burnSpeeds {
                let title = (sp == s.recommendedMinSpeed) ? "\(sp)（推荐最低速）" : sp
                speedPopUp.addItem(withTitle: title)
                speedPopUp.lastItem?.representedObject = sp
            }
            if let prevTitle, let idx = speedPopUp.itemArray.firstIndex(where: { ($0.representedObject as? String) == prevTitle }) {
                speedPopUp.selectItem(at: idx)
            } else {
                speedPopUp.selectItem(at: 0)
            }
        }

        emptyDropPrompt.isHidden = !sources.isEmpty
        fileScrollView.isHidden = sources.isEmpty
        if sources.isEmpty {
            totalSummaryLabel.stringValue = ""
        } else {
            let sz = ByteCountFormatter.string(fromByteCount: analysis.totalBytes, countStyle: .file)
            totalSummaryLabel.stringValue = "共 \(analysis.totalFiles) 个文件，合计 \(sz)（已过滤隐藏垃圾文件）"
        }

        if analysis.issues.isEmpty {
            issueBannerBox.isHidden = true
        } else {
            issueBannerBox.isHidden = false
            issueBannerBox.fillColor = (analysis.hasBlockingError ? NSColor.systemRed : NSColor.systemOrange).withAlphaComponent(0.12)
            issueBannerLabel.textColor = analysis.hasBlockingError ? .systemRed : .systemOrange
            issueBannerLabel.stringValue = analysis.issues.map {
                ($0.level == .fail ? "✕ " : "⚠ ") + $0.message
            }.joined(separator: "\n")
        }

        eraseButton.isHidden = !(s.isReusableRW && !s.isBlank)

        let supportsTest = s.driveName.isEmpty || s.canTestWriteCurrentMedia
        if !supportsTest {
            testBurnCheck.state = .off
            testBurnCheck.toolTip = "当前光驱或介质不支持模拟空刻测试 (-test)"
        } else {
            testBurnCheck.toolTip = nil
        }

        let isTestMode = (testBurnCheck.state == .on)
        testBurnBannerBox.isHidden = !isTestMode
        if isTestMode {
            startBurnButton.title = "开始模拟空刻测试"
            burnISOButton.title = "模拟空刻 .iso..."
        } else if s.needsEraseBeforeBurn {
            startBurnButton.title = "抹除并刻录到光盘"
            burnISOButton.title = "抹除并刻录 .iso..."
        } else {
            startBurnButton.title = "开始刻录到光盘"
            burnISOButton.title = "刻录已有 .iso..."
        }

        let busy = isBusy
        let canAbort = (activeBurnController != nil) && (stage == .burning || stage == .testBurning || stage == .verifying)
        abortBurnButton.isHidden = !canAbort
        abortBurnButton.isEnabled = canAbort && !(activeBurnController?.isCancelled ?? false)
        abortBurnButton.title = (activeBurnController?.isCancelled ?? false) ? "正在停止..." : "停止刻录"
        burnISOButton.isHidden = canAbort
        exportISOButton.isHidden = canAbort

        refreshButton.isEnabled = !busy
        auditButton.isEnabled = !busy && !s.driveName.isEmpty && s.mediaPresent
        eraseButton.isEnabled = !busy
        ejectButton.isEnabled = !busy && !s.driveName.isEmpty
        addFileButton.isEnabled = !busy
        clearFileButton.isEnabled = !busy && !sources.isEmpty
        volumeNameField.isEnabled = !busy
        speedPopUp.isEnabled = !busy
        forceCloseCheck.isEnabled = !busy
        verifyBurnCheck.isEnabled = !busy && !isTestMode
        ejectAfterCheck.isEnabled = !busy
        testBurnCheck.isEnabled = !busy && supportsTest
        burnISOButton.isEnabled = !busy
        exportISOButton.isEnabled = !busy && !sources.isEmpty && !analysis.hasBlockingError
        startBurnButton.isEnabled = !busy && !sources.isEmpty && !analysis.hasBlockingError
    }

    private func renderAuditResult(_ audit: DiscAuditResult?) {
        for v in auditStack.arrangedSubviews {
            auditStack.removeArrangedSubview(v)
            v.removeFromSuperview()
        }
        guard let audit else {
            auditBox.isHidden = true
            return
        }
        auditBox.isHidden = false

        let head = NSTextField(wrappingLabelWithString: (audit.passed ? "✅ " : "❌ ") + audit.summary)
        head.font = .systemFont(ofSize: 12.5, weight: .semibold)
        head.textColor = audit.passed ? .systemGreen : .systemRed
        auditStack.addArrangedSubview(head)

        for item in audit.items {
            let prefix: String
            let color: NSColor
            switch item.level {
            case .pass: prefix = "✓"; color = .systemGreen
            case .warn: prefix = "⚠"; color = .systemOrange
            case .fail: prefix = "✕"; color = .systemRed
            }
            let rowLabel = NSTextField(wrappingLabelWithString: "\(prefix) \(item.title)：\(item.detail)")
            rowLabel.font = .systemFont(ofSize: 11.5)
            rowLabel.textColor = (item.level == .pass) ? .labelColor : color
            auditStack.addArrangedSubview(rowLabel)
        }
    }

    func refreshDriveStatus() async {
        guard !isBusy else { return }
        footerStatusLabel.stringValue = "正在检测光驱状态..."
        driveStatus = await DiscService.fetchDriveStatus()
        updateUIState()
        switch driveStatus.condition {
        case .noDrive: footerStatusLabel.stringValue = "未检测到外接或内置刻录机"
        case .noMedia: footerStatusLabel.stringValue = "请放入空白光盘或 DVD-RW / DVD+RW 可擦写盘，或放入已刻盘点击“体检当前光盘”"
        case .blank: footerStatusLabel.stringValue = "已就绪：空白 \(driveStatus.mediaType)，拖入文件后即可一键刻录"
        case .closedRecorded:
            if driveStatus.isReusableRW {
                footerStatusLabel.stringValue = "检测到已有数据的可擦写盘（\(driveStatus.mediaType)），拖入新文件后可直接点“抹除并刻录到光盘”"
            } else {
                footerStatusLabel.stringValue = "检测到已封盘光盘，可点击“体检当前光盘”确认是否兼容银河麒麟与 Windows"
            }
        case .unclosedOrDamaged: footerStatusLabel.stringValue = "发现未封盘或异常轨道光盘，请点击“体检当前光盘”查看详细病因"
        case .unknown: footerStatusLabel.stringValue = "光盘状态：\(driveStatus.discStatusDesc)"
        }
    }

    func runAudit() async {
        guard !isBusy else { return }
        stage = .auditing
        progressBar.isHidden = false
        progressBar.isIndeterminate = true
        progressBar.startAnimation(nil)
        footerStatusLabel.stringValue = "正在对当前光盘执行 4 项底层体检，请稍候..."
        updateUIState()
        appendLog("=== 开始光盘体检 ===")

        let (status, result) = await DiscService.auditCurrentDisc { [weak self] msg in
            Task { @MainActor in
                self?.appendLog(msg)
            }
        }
        driveStatus = status
        auditResult = result
        stage = .idle
        progressBar.stopAnimation(nil)
        progressBar.isHidden = true
        footerStatusLabel.stringValue = result.summary
        appendLog("体检结果：\(result.summary)")
        renderAuditResult(result)
        updateUIState()
    }

    private func ejectDisc() async {
        guard !isBusy else { return }
        do {
            appendLog("弹出光盘...")
            try await DiscService.ejectDisc()
            auditResult = nil
            renderAuditResult(nil)
            await refreshDriveStatus()
        } catch {
            showAlert(title: "弹出失败", message: error.localizedDescription)
        }
    }

    private func eraseRWDisc(mode: EraseMode = .quick) async {
        guard !isBusy else { return }
        let devNode = driveStatus.deviceNode
        stage = .erasing
        progressBar.isHidden = false
        progressBar.isIndeterminate = true
        progressBar.startAnimation(nil)
        footerStatusLabel.stringValue = "正在\(mode.displayName) RW 光盘，请勿断开光驱..."
        updateUIState()
        appendLog("=== 开始\(mode.displayName)可擦写光盘 ===")
        do {
            try await DiscService.eraseDisc(
                preferredDeviceNode: devNode,
                mode: mode,
                onStage: { [weak self] newStage, pct, msg in
                    Task { @MainActor in
                        guard let self else { return }
                        self.stage = newStage
                        self.footerStatusLabel.stringValue = msg
                        if let pct {
                            self.progressBar.stopAnimation(nil)
                            self.progressBar.isIndeterminate = false
                            self.progressBar.doubleValue = pct
                        } else {
                            self.progressBar.isIndeterminate = true
                            self.progressBar.startAnimation(nil)
                        }
                    }
                },
                log: { [weak self] line in
                    Task { @MainActor in self?.appendLog(line) }
                }
            )
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            stage = .idle
            progressBar.stopAnimation(nil)
            progressBar.isHidden = true
            auditResult = nil
            renderAuditResult(nil)
            await refreshDriveStatus()
            footerStatusLabel.stringValue = "\(mode.displayName)完成！当前光盘已清空，可以直接刻录新文件。"
            showAlert(title: "\(mode.displayName)完成", message: "可擦写光盘已成功清空，拖入新文件后点击【开始刻录到光盘】即可重刻。")
        } catch {
            stage = .idle
            progressBar.stopAnimation(nil)
            progressBar.isHidden = true
            logBox.isHidden = false
            logToggleButton.state = .on
            await refreshDriveStatus()
            footerStatusLabel.stringValue = "抹除失败（请查看详细日志）"
            updateUIState()
            showAlert(title: "抹除失败", message: error.localizedDescription)
        }
    }

    private func exportPureISOOnly() async {
        guard !isBusy, !sources.isEmpty, !analysis.hasBlockingError else { return }
        let safeVol = DiscService.sanitizeVolumeName(volumeNameField.stringValue)
        volumeNameField.stringValue = safeVol

        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "iso") ?? .diskImage]
        panel.nameFieldStringValue = "\(safeVol).iso"
        panel.prompt = "导出纯净 ISO"
        guard panel.runModal() == .OK, let destURL = panel.url else { return }

        stage = .buildingISO
        progressBar.isHidden = false
        progressBar.isIndeterminate = true
        progressBar.startAnimation(nil)
        footerStatusLabel.stringValue = "正在清理 Mac 隐藏文件并生成纯净 ISO..."
        updateUIState()
        appendLog("=== 开始导出纯净 ISO ===")

        var stagingDir: URL?
        defer {
            if let d = stagingDir { try? FileManager.default.removeItem(at: d) }
        }

        do {
            let sourceSnapshot = sources
            stagingDir = try await Task.detached(priority: .userInitiated) {
                var logLines: [String] = []
                let dir = try DiscService.prepareCleanStagingFolder(from: sourceSnapshot) { msg in
                    logLines.append(msg)
                }
                for l in logLines {
                    await MainActor.run { [weak self] in self?.appendLog(l) }
                }
                return dir
            }.value
            try await DiscService.buildPureISO(
                stagingDir: stagingDir!,
                outputISO: destURL,
                volumeName: safeVol
            ) { [weak self] line in
                Task { @MainActor in self?.appendLog(line) }
            }
            stage = .idle
            progressBar.stopAnimation(nil)
            progressBar.isHidden = true
            footerStatusLabel.stringValue = "已导出纯净 ISO：\(destURL.lastPathComponent)"
            updateUIState()
            showAlert(title: "导出成功", message: "已生成兼容银河麒麟 V10 的纯净 ISO 镜像：\n\(destURL.path)")
        } catch {
            stage = .idle
            progressBar.stopAnimation(nil)
            progressBar.isHidden = true
            footerStatusLabel.stringValue = "导出失败：\(error.localizedDescription)"
            updateUIState()
            showAlert(title: "导出失败", message: error.localizedDescription)
        }
    }

    private func confirmHubBeforeRealBurnIfNeeded(fresh: DriveStatus) -> Bool {
        guard fresh.connectedViaHub else { return true }
        let hubName = fresh.usbHubDesc.isEmpty ? "USB 扩展坞" : fresh.usbHubDesc
        let powerText = fresh.usbPowerMilliamps.map { "（供电配额 \($0)mA）" } ?? ""
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "刻录机当前接在 USB 扩展坞上，确认供电稳定并继续？"
        alert.informativeText = """
        检测到刻录机正通过「\(hubName)」\(powerText)连接。

        写盘及封盘瞬间功耗较高，若扩展坞未接独立供电，极易因压降导致 0x80020063 校验失败。
        • 请确认扩展坞已插好独立 PD 电源（或直接连到 Mac 机身接口）；
        • 若尚未确认接线稳定性，可点取消后勾选【模拟空刻测试 (-test)】先测通。
        """
        alert.addButton(withTitle: "已确认供电，继续刻录")
        alert.addButton(withTitle: "取消")
        return alert.runModal() == .alertFirstButtonReturn
    }

    private func prepareMediaForBurnIfNeeded(
        initialFresh: DriveStatus,
        isTestBurn: Bool,
        requiredBytes: Int64
    ) async -> DriveStatus? {
        if initialFresh.isBlank {
            if requiredBytes > 0 && initialFresh.effectiveCapacityBytes > 0 && requiredBytes > initialFresh.effectiveCapacityBytes - 10 * 1024 * 1024 {
                showAlert(title: "光盘空间不足", message: "待刻文件体积超过当前光盘可用容量，请更换更大容量光盘或精简文件。")
                return nil
            }
            if !isTestBurn && !confirmHubBeforeRealBurnIfNeeded(fresh: initialFresh) {
                appendLog("用户已取消本次在 USB 扩展坞上的正式刻录。")
                return nil
            }
            return initialFresh
        }

        guard initialFresh.isReusableRW else {
            let mediaName = initialFresh.mediaType.isEmpty ? "一次性光盘" : initialFresh.mediaType
            showAlert(
                title: "当前不是空白光盘",
                message: "当前光盘（\(mediaName)）已有数据或已封盘（\(initialFresh.discStatusDesc)），一次性盘无法抹除重刻。\n\n请更换全新空白盘，或改用 DVD-RW / DVD+RW 可擦写盘。"
            )
            return nil
        }

        if isTestBurn {
            showAlert(
                title: "请先清空可擦写盘",
                message: "模拟空刻测试 (-test) 需要空白介质。检测到当前 \(initialFresh.mediaType) 已有数据，请先点右上角【抹除 RW】清空后再测。"
            )
            return nil
        }

        if requiredBytes > 0 && initialFresh.effectiveCapacityBytes > 0 && requiredBytes > initialFresh.effectiveCapacityBytes - 10 * 1024 * 1024 {
            showAlert(title: "光盘空间不足", message: "待刻文件体积超过当前可擦写光盘总容量，已中止操作（未抹除原有数据）。")
            return nil
        }

        if !confirmHubBeforeRealBurnIfNeeded(fresh: initialFresh) {
            appendLog("用户已取消本次在 USB 扩展坞上的正式刻录。")
            return nil
        }

        let needsSeparateErase = initialFresh.isErasable
        let alert = NSAlert()
        alert.alertStyle = .warning
        if needsSeparateErase {
            alert.messageText = "检测到已有数据的可擦写盘（\(initialFresh.mediaType)），是否先抹除再刻录？"
            alert.informativeText = "确认后将先执行【快速抹除】（约 20～40 秒，清空旧数据），随后自动打包并刻录新的三端通用纯净 ISO9660 光盘，最后执行 5 项验收与 SHA-256 核对。"
            alert.addButton(withTitle: "先快速抹除并刻录（推荐）")
            alert.addButton(withTitle: "取消")
        } else {
            alert.messageText = "检测到可覆写光盘（\(initialFresh.mediaType)），是否直接整盘覆写刻录？"
            alert.informativeText = "确认后将自动卸载旧卷并整盘覆写为新的三端通用纯净 ISO9660 光盘（原有文件将被覆盖），随后执行 5 项验收与 SHA-256 核对。"
            alert.addButton(withTitle: "直接覆写并刻录")
            alert.addButton(withTitle: "取消")
        }
        guard alert.runModal() == .alertFirstButtonReturn else {
            appendLog("用户已取消自动抹除并刻录 RW 光盘。")
            return nil
        }

        if needsSeparateErase {
            stage = .erasing
            auditResult = nil
            renderAuditResult(nil)
            progressBar.isHidden = false
            progressBar.isIndeterminate = true
            progressBar.startAnimation(nil)
            footerStatusLabel.stringValue = "前置步骤：正在快速抹除旧 RW 数据，抹完将自动开始刻录..."
            updateUIState()
            appendLog("=== 前置步骤：自动快速抹除 \(initialFresh.mediaType)，完成后直接刻录新数据 ===")

            do {
                try await DiscService.eraseDisc(
                    preferredDeviceNode: initialFresh.deviceNode,
                    mode: .quick,
                    onStage: { [weak self] newStage, pct, msg in
                        Task { @MainActor in
                            guard let self else { return }
                            self.stage = newStage
                            self.footerStatusLabel.stringValue = "前置步骤：" + msg
                            if let pct {
                                self.progressBar.stopAnimation(nil)
                                self.progressBar.isIndeterminate = false
                                self.progressBar.doubleValue = pct
                            } else {
                                self.progressBar.isIndeterminate = true
                                self.progressBar.startAnimation(nil)
                            }
                        }
                    },
                    log: { [weak self] line in
                        Task { @MainActor in self?.appendLog(line) }
                    }
                )
            } catch {
                stage = .idle
                progressBar.stopAnimation(nil)
                progressBar.isHidden = true
                logBox.isHidden = false
                logToggleButton.state = .on
                await refreshDriveStatus()
                footerStatusLabel.stringValue = "自动抹除 RW 失败（请查看日志）"
                updateUIState()
                showAlert(title: "抹除 RW 失败", message: error.localizedDescription)
                return nil
            }

            try? await Task.sleep(nanoseconds: 1_500_000_000)
            let refreshed = await DiscService.fetchDriveStatus()
            driveStatus = refreshed
            updateUIState()

            guard refreshed.mediaPresent && (refreshed.isBlank || refreshed.isOverwritable) else {
                stage = .idle
                progressBar.stopAnimation(nil)
                progressBar.isHidden = true
                footerStatusLabel.stringValue = "抹除后光盘未进入可写状态，请点刷新查看"
                updateUIState()
                showAlert(title: "抹除后状态异常", message: "已完成快速抹除，但光驱尚未报告光盘进入空白/可写状态（\(refreshed.discStatusDesc)）。建议点【刷新】确认，或尝试【完全抹除】。")
                return nil
            }
            if requiredBytes > 0 && refreshed.effectiveCapacityBytes > 0 && requiredBytes > refreshed.effectiveCapacityBytes - 10 * 1024 * 1024 {
                stage = .idle
                progressBar.stopAnimation(nil)
                progressBar.isHidden = true
                updateUIState()
                showAlert(title: "光盘空间不足", message: "待刻文件体积超过抹除后的光盘可用容量，请精简文件后再刻录。")
                return nil
            }
            return refreshed
        } else {
            appendLog("=== 前置步骤：检测到可覆写介质（\(initialFresh.mediaType)），卸载旧卷后直接整盘覆写 ===")
            await DiscService.unmountOpticalVolumeIfNeeded(deviceNode: initialFresh.deviceNode) { [weak self] msg in
                Task { @MainActor in self?.appendLog(msg) }
            }
            return initialFresh
        }
    }

    private func completeBurnAndVerify(
        freshDrive: DriveStatus,
        manifest: [CleanFileManifestItem]?,
        ejectAfter: Bool
    ) async {
        stage = .verifyingFiles
        progressBar.isHidden = false
        progressBar.isIndeterminate = true
        progressBar.startAnimation(nil)
        footerStatusLabel.stringValue = "刻录已完成，正在挂载光盘并执行 5 项验收与 SHA-256 核对..."
        updateUIState()
        appendLog("=== 开始刻后留盘挂载验收 ===")

        let mountURL = await DiscService.findMountedVolume(
            preferredDeviceNode: freshDrive.deviceNode,
            timeoutSeconds: 12.0
        ) { [weak self] msg in
            Task { @MainActor in self?.appendLog(msg) }
        }

        let (verifiedStatus, baseAudit) = await DiscService.auditCurrentDisc { [weak self] msg in
            Task { @MainActor in self?.appendLog(msg) }
        }

        var finalItems = baseAudit.items
        if let mountURL {
            appendLog("正在核对挂载目录文件内容与 SHA-256（不会弹出文件明文）...")
            let contentItem = await Task.detached(priority: .userInitiated) {
                DiscService.verifyMountedVolume(at: mountURL, manifest: manifest, log: nil)
            }.value
            appendLog("第 5 项验收：\(contentItem.detail)")
            finalItems.append(contentItem)
        } else {
            let failTitle = manifest != nil ? "5. 挂载文件内容与 SHA-256 核对" : "5. 挂载文件内容回读"
            let failItem = AuditCheckItem(
                title: failTitle,
                level: .fail,
                detail: "系统在 12 秒内未能重新挂载该光盘，无法读取目录内容；该盘极可能在银河麒麟 V10 上同样无法挂载。"
            )
            appendLog("✕ \(failItem.title)：\(failItem.detail)")
            finalItems.append(failItem)
        }

        let allPassed = baseAudit.passed && !finalItems.contains { $0.level == .fail }
        let summary: String
        if allPassed {
            summary = "全部 5 项验收通过：已封盘、TOC 正常、轨道完整、纯净 ISO9660，且挂载文件与 SHA-256 一致，可带去单位使用。"
        } else {
            let failCount = finalItems.filter { $0.level == .fail }.count
            summary = "刻录后验收未通过（共 \(failCount) 项异常）：光盘已留在光驱内，请勿带去单位。"
        }

        let finalAudit = DiscAuditResult(
            passed: allPassed,
            summary: summary,
            items: finalItems,
            timestamp: Date()
        )

        driveStatus = verifiedStatus
        auditResult = finalAudit
        renderAuditResult(finalAudit)

        if allPassed && ejectAfter {
            appendLog("全部 5 项验收全绿，正在自动弹出光盘...")
            do {
                try await DiscService.ejectDisc()
                stage = .idle
                progressBar.stopAnimation(nil)
                progressBar.isHidden = true
                await refreshDriveStatus()
                footerStatusLabel.stringValue = "刻录并全部 5 项验收通过，光盘已自动弹出！"
                showAlert(
                    title: "刻录并全部验收通过",
                    message: "已完成纯净 ISO9660 + Joliet 打包、低速写盘、强制封盘、物理层体检，且已由 Mac 重新挂载逐字节核对文件（SHA-256 全一致）。\n\n光盘已自动弹出，可直接带去单位银河麒麟 V10 使用。"
                )
            } catch {
                stage = .idle
                progressBar.stopAnimation(nil)
                progressBar.isHidden = true
                updateUIState()
                footerStatusLabel.stringValue = "验收全部通过，但自动弹出失败，可手动按光驱退盘键。"
                showAlert(title: "验收通过（弹出提示）", message: "全部 5 项验收均已通过！自动退盘时出错（\(error.localizedDescription)），请点右上角【弹出】或按光驱物理退盘键。")
            }
        } else {
            stage = .idle
            progressBar.stopAnimation(nil)
            progressBar.isHidden = true
            if !allPassed {
                logBox.isHidden = false
                logToggleButton.state = .on
            }
            footerStatusLabel.stringValue = summary
            updateUIState()
            if allPassed {
                showAlert(
                    title: "刻录并全部验收通过",
                    message: "全部 5 项检查均已通过（封盘、TOC、轨道、纯净 ISO9660、挂载 SHA-256 文件一致）。可点击右上角【弹出】取出光盘。"
                )
            } else {
                showAlert(
                    title: "刻录后验收未通过",
                    message: "已保留光盘在光驱内未自动弹出，请查看下方【光盘体检报告】与【详细执行日志】排查原因，勿直接带去单位。"
                )
            }
        }
    }

    private func burnSourcesToDisc() async {
        guard !isBusy, !sources.isEmpty, !analysis.hasBlockingError else { return }

        let initialFresh = await DiscService.fetchDriveStatus()
        driveStatus = initialFresh
        updateUIState()

        guard !initialFresh.driveName.isEmpty else {
            showAlert(title: "未检测到光驱", message: "请检查 USB 刻录机连接后重试。")
            return
        }
        guard initialFresh.mediaPresent else {
            showAlert(title: "请放入空白光盘", message: "光驱内未检测到光盘，请放入空白光盘或 DVD-RW / DVD+RW 可擦写盘（如访达弹窗请点“忽略”）。")
            return
        }

        let isTestBurn = (testBurnCheck.state == .on)
        guard let fresh = await prepareMediaForBurnIfNeeded(
            initialFresh: initialFresh,
            isTestBurn: isTestBurn,
            requiredBytes: analysis.totalBytes
        ) else {
            return
        }

        let safeVol = DiscService.sanitizeVolumeName(volumeNameField.stringValue)
        volumeNameField.stringValue = safeVol
        let chosenSpeed = (speedPopUp.selectedItem?.representedObject as? String) ?? ""
        let fClose = (forceCloseCheck.state == .on)
        let vBurn = (verifyBurnCheck.state == .on)
        let eject = (ejectAfterCheck.state == .on)

        stage = .staging
        auditResult = nil
        renderAuditResult(nil)
        progressBar.isHidden = false
        progressBar.isIndeterminate = true
        progressBar.startAnimation(nil)
        footerStatusLabel.stringValue = isTestBurn
            ? "第 1/3 步：正在清理 Mac 隐藏文件准备模拟测试..."
            : "第 1/3 步：正在清理 Mac 隐藏文件并计算 SHA-256 校验基线..."
        updateUIState()
        appendLog(isTestBurn
            ? "=== 开始模拟空刻测试 (-test，激光仅定位不真写，不消耗空白盘) ==="
            : "=== 开始一键刻录（银河麒麟 V10 纯净模式 · DiscRecording 原生引擎） ===")

        let tempISO = FileManager.default.temporaryDirectory
            .appendingPathComponent("KylinDiscBurner_\(UUID().uuidString).iso")
        var stagingDir: URL?
        let sourceSnapshot = sources
        let burnController = BurnController()
        activeBurnController = burnController

        defer {
            activeBurnController = nil
            if let d = stagingDir { try? FileManager.default.removeItem(at: d) }
            try? FileManager.default.removeItem(at: tempISO)
        }

        do {
            let (preparedDir, manifest): (URL, [CleanFileManifestItem]?) = try await Task.detached(priority: .userInitiated) {
                var logLines: [String] = []
                let dir = try DiscService.prepareCleanStagingFolder(from: sourceSnapshot) { msg in
                    logLines.append(msg)
                }
                for l in logLines {
                    await MainActor.run { [weak self] in self?.appendLog(l) }
                }
                let mf = isTestBurn ? nil : try DiscService.buildManifest(forStagingDir: dir)
                return (dir, mf)
            }.value
            stagingDir = preparedDir

            if let manifest {
                appendLog("已建立刻前文件 SHA-256 清单（共 \(manifest.count) 个文件，用于刻后挂载核对）。")
            }

            stage = .buildingISO
            footerStatusLabel.stringValue = "第 2/3 步：正在打包纯净 ISO9660 + Joliet 镜像..."
            updateUIState()
            try await DiscService.buildPureISO(
                stagingDir: stagingDir!,
                outputISO: tempISO,
                volumeName: safeVol
            ) { [weak self] line in
                Task { @MainActor in self?.appendLog(line) }
            }

            stage = isTestBurn ? .testBurning : .burning
            footerStatusLabel.stringValue = isTestBurn
                ? "第 3/3 步：正在执行模拟空刻测试 (-test)，请勿断开光驱..."
                : "第 3/3 步：正在通过 DiscRecording 低速写盘与封盘，请勿拔出光驱..."
            updateUIState()

            try await DiscService.burnISO(
                isoURL: tempISO,
                preferredDeviceNode: fresh.deviceNode,
                speedNumeric: chosenSpeed,
                forceClose: fClose,
                verifyBurn: vBurn,
                testBurn: isTestBurn,
                ejectOnFinishByEngine: false,
                controller: burnController,
                onStage: { [weak self] newStage, pct, msg in
                    Task { @MainActor in
                        guard let self else { return }
                        self.stage = newStage
                        self.footerStatusLabel.stringValue = msg
                        if let pct {
                            self.progressBar.stopAnimation(nil)
                            self.progressBar.isIndeterminate = false
                            self.progressBar.doubleValue = pct
                        } else {
                            self.progressBar.isIndeterminate = true
                            self.progressBar.startAnimation(nil)
                        }
                        self.updateUIState()
                    }
                },
                log: { [weak self] line in
                    Task { @MainActor in self?.appendLog(line) }
                }
            )

            activeBurnController = nil

            if isTestBurn {
                stage = .idle
                progressBar.stopAnimation(nil)
                progressBar.isHidden = true
                appendLog("=== 模拟空刻测试 (-test) 成功完成，当前空白盘未写入任何数据 ===")
                await refreshDriveStatus()
                footerStatusLabel.stringValue = "模拟空刻测试通过！数据通道与光驱正常，空白盘未消耗。"
                updateUIState()
                showAlert(
                    title: "模拟空刻测试通过",
                    message: "已完成镜像打包、USB 传输与光驱模拟写入流程（-test），当前空白盘未受到消耗。\n\n如需正式写入数据，请取消勾选【模拟空刻测试】后点击【开始刻录到光盘】。"
                )
            } else {
                appendLog("=== 底层写盘阶段结束，进入留盘挂载与 5 项验收 ===")
                await completeBurnAndVerify(freshDrive: fresh, manifest: manifest, ejectAfter: eject)
            }
        } catch DiscError.cancelled {
            activeBurnController = nil
            stage = .idle
            progressBar.stopAnimation(nil)
            progressBar.isHidden = true
            appendLog("=== 刻录已被用户停止 ===")
            await refreshDriveStatus()
            footerStatusLabel.stringValue = "操作已停止（光盘已保留在光驱内）"
            updateUIState()
            showAlert(title: "操作已停止", message: "已中止当前刻录/测试任务。当前光盘状态已刷新显示。")
        } catch {
            activeBurnController = nil
            stage = .idle
            progressBar.stopAnimation(nil)
            progressBar.isHidden = true
            logBox.isHidden = false
            logToggleButton.state = .on
            await refreshDriveStatus()
            footerStatusLabel.stringValue = isTestBurn ? "模拟测试失败（请查看日志）" : "刻录失败（已自动弹出异常盘防止系统卡死，请查看日志）"
            updateUIState()
            showAlert(title: "刻录失败", message: error.localizedDescription)
        }
    }

    private func burnExistingISO() async {
        guard !isBusy else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [UTType(filenameExtension: "iso") ?? .diskImage]
        panel.prompt = "选择此 ISO"
        guard panel.runModal() == .OK, let isoURL = panel.url else { return }

        let initialFresh = await DiscService.fetchDriveStatus()
        driveStatus = initialFresh
        updateUIState()
        guard !initialFresh.driveName.isEmpty && initialFresh.mediaPresent else {
            showAlert(title: "请先放入光盘", message: "请确认已连接光驱并放入空白光盘或 DVD-RW / DVD+RW 可擦写盘后再试。")
            return
        }

        let isoSize = Int64((try? isoURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        let isTestBurn = (testBurnCheck.state == .on)
        guard let fresh = await prepareMediaForBurnIfNeeded(
            initialFresh: initialFresh,
            isTestBurn: isTestBurn,
            requiredBytes: isoSize
        ) else {
            return
        }

        let chosenSpeed = (speedPopUp.selectedItem?.representedObject as? String) ?? ""
        let fClose = (forceCloseCheck.state == .on)
        let vBurn = (verifyBurnCheck.state == .on)
        let eject = (ejectAfterCheck.state == .on)

        stage = isTestBurn ? .testBurning : .burning
        auditResult = nil
        renderAuditResult(nil)
        progressBar.isHidden = false
        progressBar.isIndeterminate = true
        progressBar.startAnimation(nil)
        footerStatusLabel.stringValue = isTestBurn
            ? "正在对已有 ISO 执行模拟空刻测试 (-test)..."
            : "正在通过 DiscRecording 刻录 ISO 镜像..."
        let burnController = BurnController()
        activeBurnController = burnController
        updateUIState()
        appendLog(isTestBurn
            ? "=== 开始模拟空刻已有 ISO：\(isoURL.lastPathComponent) ==="
            : "=== 开始刻录已有 ISO：\(isoURL.lastPathComponent) ===")

        defer {
            activeBurnController = nil
        }

        do {
            try await DiscService.burnISO(
                isoURL: isoURL,
                preferredDeviceNode: fresh.deviceNode,
                speedNumeric: chosenSpeed,
                forceClose: fClose,
                verifyBurn: vBurn,
                testBurn: isTestBurn,
                ejectOnFinishByEngine: false,
                controller: burnController,
                onStage: { [weak self] newStage, pct, msg in
                    Task { @MainActor in
                        guard let self else { return }
                        self.stage = newStage
                        self.footerStatusLabel.stringValue = msg
                        if let pct {
                            self.progressBar.stopAnimation(nil)
                            self.progressBar.isIndeterminate = false
                            self.progressBar.doubleValue = pct
                        } else {
                            self.progressBar.isIndeterminate = true
                            self.progressBar.startAnimation(nil)
                        }
                        self.updateUIState()
                    }
                },
                log: { [weak self] line in
                    Task { @MainActor in self?.appendLog(line) }
                }
            )
            activeBurnController = nil

            if isTestBurn {
                stage = .idle
                progressBar.stopAnimation(nil)
                progressBar.isHidden = true
                appendLog("=== ISO 模拟空刻测试 (-test) 成功完成，空白盘未消耗 ===")
                await refreshDriveStatus()
                footerStatusLabel.stringValue = "ISO 模拟空刻测试通过！"
                updateUIState()
                showAlert(
                    title: "模拟空刻测试通过",
                    message: "已有 ISO 镜像已顺利走完模拟刻录测试流程（-test），空白盘未被写入。"
                )
            } else {
                await completeBurnAndVerify(freshDrive: fresh, manifest: nil, ejectAfter: eject)
            }
        } catch DiscError.cancelled {
            activeBurnController = nil
            stage = .idle
            progressBar.stopAnimation(nil)
            progressBar.isHidden = true
            appendLog("=== ISO 刻录已被用户停止 ===")
            await refreshDriveStatus()
            footerStatusLabel.stringValue = "操作已停止（光盘已保留在光驱内）"
            updateUIState()
            showAlert(title: "操作已停止", message: "已中止当前刻录/测试任务。当前光盘状态已刷新显示。")
        } catch {
            activeBurnController = nil
            stage = .idle
            progressBar.stopAnimation(nil)
            progressBar.isHidden = true
            logBox.isHidden = false
            logToggleButton.state = .on
            await refreshDriveStatus()
            footerStatusLabel.stringValue = isTestBurn ? "模拟测试失败（请查看日志）" : "刻录失败（已自动弹出异常盘防止系统卡死，请查看日志）"
            updateUIState()
            showAlert(title: "刻录失败", message: error.localizedDescription)
        }
    }

    private func showAlert(title: String, message: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: "好")
        if let w = window {
            alert.beginSheetModal(for: w)
        } else {
            alert.runModal()
        }
    }
}

private final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}
