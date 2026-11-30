import AppKit
import Foundation

/// 业务作用：从同一图标源生成当前 macOS 图标尺寸，保留原色与透明边缘。
/// 参数说明:
/// - source: 所选图标的 1024 像素 PNG 原图。
/// - size: 当前图标表示的真实像素边长。
/// - destination: 交给 iconutil 的目标 PNG。
/// 返回：成功时写入完整尺寸的原生 PNG，系统缩放失败时终止打包。
func renderIcon(from source: URL, size: Int, to destination: URL) throws {
    let command = Process()
    command.executableURL = URL(fileURLWithPath: "/usr/bin/sips")
    command.arguments = [
        "-z", String(size), String(size), source.path, "--out", destination.path,
    ]
    command.standardOutput = FileHandle.nullDevice
    try command.run()
    command.waitUntilExit()
    guard command.terminationReason == .exit, command.terminationStatus == 0 else {
        throw NSError(
            domain: "Nate.Icon",
            code: 1,
            userInfo: [NSLocalizedDescriptionKey: "无法生成 \(size) 像素的应用图标。"]
        )
    }
}

let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    .deletingLastPathComponent().appendingPathComponent("assets/icons/nate-1024.png")
let data = try Data(contentsOf: source)
// 配发前先确认原图分辨率和透明通道，避免用错误图片生成整个安装包。
guard let bitmap = NSBitmapImageRep(data: data),
    bitmap.pixelsWide == 1024, bitmap.pixelsHigh == 1024, bitmap.hasAlpha
else {
    throw NSError(
        domain: "Nate.Icon",
        code: 2,
        userInfo: [NSLocalizedDescriptionKey: "应用图标原图必须是 1024 像素的透明 PNG。"]
    )
}

let directory = URL(
    fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "assets/icons"
)
let iconset = directory.appendingPathComponent("Nate.iconset", isDirectory: true)
try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)
for size in [16, 32, 128, 256, 512] {
    try renderIcon(from: source, size: size, to: iconset.appendingPathComponent("icon_\(size)x\(size).png"))
    let retina = iconset.appendingPathComponent("icon_\(size)x\(size)@2x.png")
    if size == 512 {
        try data.write(to: retina)
    }
    else {
        try renderIcon(from: source, size: size * 2, to: retina)
    }
}
let preview = directory.appendingPathComponent("nate-1024.png")
if preview.standardizedFileURL != source.standardizedFileURL {
    try data.write(to: preview)
}
