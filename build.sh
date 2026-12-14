#!/bin/bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")" && pwd)"
APP_NAME="麒麟刻录助手"
APP_BUNDLE="$ROOT_DIR/build/${APP_NAME}.app"
CONTENTS_DIR="$APP_BUNDLE/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RES_DIR="$CONTENTS_DIR/Resources"
EXEC_NAME="KylinDiscBurner"

rm -rf "$APP_BUNDLE"
mkdir -p "$MACOS_DIR" "$RES_DIR"

echo "正在编译 Swift 原生应用..."
swiftc \
  -O \
  -target arm64-apple-macosx13.0 \
  -framework AppKit \
  -framework UniformTypeIdentifiers \
  -framework DiscRecording \
  "$ROOT_DIR/Sources/Models.swift" \
  "$ROOT_DIR/Sources/DiscService.swift" \
  "$ROOT_DIR/Sources/MainWindowController.swift" \
  "$ROOT_DIR/Sources/main.swift" \
  -o "$MACOS_DIR/$EXEC_NAME"

cat > "$CONTENTS_DIR/Info.plist" << 'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>zh_CN</string>
    <key>CFBundleDisplayName</key>
    <string>麒麟刻录助手</string>
    <key>CFBundleExecutable</key>
    <string>KylinDiscBurner</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>local.tools.kylindiscburner</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>麒麟刻录助手</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>1.2.1</string>
    <key>CFBundleVersion</key>
    <string>4</string>
    <key>LSMinimumSystemVersion</key>
    <string>13.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>CFBundleDocumentTypes</key>
    <array>
        <dict>
            <key>CFBundleTypeName</key>
            <string>All Files and Folders</string>
            <key>CFBundleTypeRole</key>
            <string>Viewer</string>
            <key>LSItemContentTypes</key>
            <array>
                <string>public.item</string>
                <string>public.folder</string>
            </array>
        </dict>
    </array>
</dict>
</plist>
PLIST

# 生成矢量级光盘应用图标
ICONSET_DIR="$(mktemp -d -t kylin_iconset).iconset"
mkdir -p "$ICONSET_DIR"
swift - "$ICONSET_DIR" << 'ICONSWIFT'
import AppKit

let outDir = CommandLine.arguments[1]
let sizes: [(Int, String)] = [
    (16, "icon_16x16.png"),
    (32, "icon_16x16@2x.png"),
    (32, "icon_32x32.png"),
    (64, "icon_32x32@2x.png"),
    (128, "icon_128x128.png"),
    (256, "icon_128x128@2x.png"),
    (256, "icon_256x256.png"),
    (512, "icon_256x256@2x.png"),
    (512, "icon_512x512.png"),
    (1024, "icon_512x512@2x.png")
]

for (px, name) in sizes {
    let img = NSImage(size: NSSize(width: px, height: px))
    img.lockFocus()
    let rect = NSRect(x: 0, y: 0, width: px, height: px)
    let pad = CGFloat(px) * 0.08
    let bgRect = rect.insetBy(dx: pad, dy: pad)
    let corner = CGFloat(px) * 0.22
    let bgPath = NSBezierPath(roundedRect: bgRect, xRadius: corner, yRadius: corner)
    let grad = NSGradient(colors: [
        NSColor(calibratedRed: 0.10, green: 0.36, blue: 0.78, alpha: 1.0),
        NSColor(calibratedRed: 0.06, green: 0.19, blue: 0.48, alpha: 1.0)
    ])
    grad?.draw(in: bgPath, angle: -65)

    // 光盘外圈
    let center = NSPoint(x: CGFloat(px) / 2.0, y: CGFloat(px) / 2.0)
    let outerR = CGFloat(px) * 0.30
    let discRect = NSRect(x: center.x - outerR, y: center.y - outerR, width: outerR * 2, height: outerR * 2)
    let discPath = NSBezierPath(ovalIn: discRect)
    let discGrad = NSGradient(colors: [
        NSColor(calibratedWhite: 0.96, alpha: 0.95),
        NSColor(calibratedRed: 0.72, green: 0.86, blue: 0.98, alpha: 0.95),
        NSColor(calibratedWhite: 0.88, alpha: 0.95)
    ])
    discGrad?.draw(in: discPath, angle: 45)

    // 光盘中孔
    let innerR = CGFloat(px) * 0.095
    let holeRect = NSRect(x: center.x - innerR, y: center.y - innerR, width: innerR * 2, height: innerR * 2)
    NSColor(calibratedRed: 0.08, green: 0.26, blue: 0.60, alpha: 1.0).setFill()
    NSBezierPath(ovalIn: holeRect).fill()

    // 绿色通过角标点缀
    let badgeR = CGFloat(px) * 0.11
    let badgeCenter = NSPoint(x: center.x + outerR * 0.72, y: center.y - outerR * 0.72)
    let badgeRect = NSRect(x: badgeCenter.x - badgeR, y: badgeCenter.y - badgeR, width: badgeR * 2, height: badgeR * 2)
    NSColor(calibratedRed: 0.16, green: 0.76, blue: 0.42, alpha: 1.0).setFill()
    NSBezierPath(ovalIn: badgeRect).fill()

    img.unlockFocus()
    if let tiff = img.tiffRepresentation,
       let rep = NSBitmapImageRep(data: tiff),
       let png = rep.representation(using: .png, properties: [:]) {
        try? png.write(to: URL(fileURLWithPath: "\(outDir)/\(name)"))
    }
}
ICONSWIFT

iconutil -c icns "$ICONSET_DIR" -o "$RES_DIR/AppIcon.icns"
rm -rf "$ICONSET_DIR"

chmod +x "$ROOT_DIR/scripts/burn_for_kylin.sh" "$ROOT_DIR/scripts/check_disc.sh" "$ROOT_DIR/scripts/smoke_test.sh"
codesign --force --deep --sign - "$APP_BUNDLE" >/dev/null 2>&1 || true

echo "构建完成: $APP_BUNDLE"
