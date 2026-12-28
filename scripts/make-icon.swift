// アプリのアイコンを描いて .icns にする。図柄は、5を数えるときの印（tally marks）。
//   swift scripts/make-icon.swift Resources/AppIcon.icns
import AppKit
import SwiftUI

func rgb(_ hex: UInt32) -> Color {
    Color(.sRGB, red: Double(hex >> 16 & 255) / 255, green: Double(hex >> 8 & 255) / 255, blue: Double(hex & 255) / 255)
}

struct AppIcon: View {
    private let bar: CGFloat = 70
    private let slashAngle = Angle.degrees(62)

    var body: some View {
        // 1024px のうち 824px を角丸の面に使う、macOS のアイコンの標準の寸法。
        let tile = RoundedRectangle(cornerRadius: 185, style: .continuous)
        ZStack {
            tile.fill(LinearGradient(colors: [rgb(0x2b3447), rgb(0x10151f)], startPoint: .top, endPoint: .bottom))
                .overlay {
                    tile.strokeBorder(LinearGradient(colors: [.white.opacity(0.45), .white.opacity(0.05)],
                                                     startPoint: .top, endPoint: .bottom), lineWidth: 5)
                }
                .shadow(color: .black.opacity(0.28), radius: 12, y: 10)
            ZStack {
                HStack(spacing: 56) {
                    ForEach(0..<4, id: \.self) { _ in Capsule().fill(rgb(0x4aa0ff)).frame(width: bar, height: 440) }
                }
                // 斜めの線の周りは縦の線を切り抜いて、重なりを見分けやすくする。
                Capsule().frame(width: bar + 44, height: 720).rotationEffect(slashAngle).blendMode(.destinationOut)
            }
            .compositingGroup()
            Capsule().fill(rgb(0xff7a3d)).frame(width: bar, height: 660).rotationEffect(slashAngle)
        }
        .frame(width: 824, height: 824)
        .frame(width: 1024, height: 1024)
    }
}

MainActor.assumeIsolated {
    let output = URL(fileURLWithPath: CommandLine.arguments[1])
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).iconset")
    try! FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    for size in [16, 32, 128, 256, 512] {
        for scale in [1, 2] {
            let renderer = ImageRenderer(content: AppIcon())
            renderer.scale = CGFloat(size * scale) / 1024
            let name = "icon_\(size)x\(size)\(scale == 2 ? "@2x" : "").png"
            try! NSBitmapImageRep(cgImage: renderer.cgImage!).representation(using: .png, properties: [:])!
                .write(to: folder.appendingPathComponent(name))
        }
    }
    let iconutil = Process()
    iconutil.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
    iconutil.arguments = ["-c", "icns", folder.path, "-o", output.path]
    try! iconutil.run()
    iconutil.waitUntilExit()
    try? FileManager.default.removeItem(at: folder)
    exit(iconutil.terminationStatus)
}
