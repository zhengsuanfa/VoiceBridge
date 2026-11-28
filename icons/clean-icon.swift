// 用法：swift clean-icon.swift 输入.png 输出.png
// 找到图里的蓝色圆角方块，按圆角裁干净（外面全透明），按苹果图标规格放到 1024 画布中间（方块 824px）。
import AppKit
let args = CommandLine.arguments
guard args.count == 3, let img = NSImage(contentsOfFile: args[1]),
      let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil) else { fatalError("读不到图片") }
let w = cg.width, h = cg.height
let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
let px = ctx.data!.bindMemory(to: UInt8.self, capacity: w * h * 4)
// 方块的像素：不透明且偏蓝/青（b 明显大于 r）
func isTile(_ x: Int, _ y: Int) -> Bool {
    let i = (y * w + x) * 4
    let r = Int(px[i]), g = Int(px[i+1]), b = Int(px[i+2]), a = Int(px[i+3])
    return a > 240 && b > 110 && b - r > 60 && g > 80
}
// 每行/列至少 30% 是方块像素才算，避开边缘噪点
var rows: [Int] = [], cols: [Int] = []
for y in 0..<h { var c = 0; for x in 0..<w where isTile(x, y) { c += 1 }; if c > w * 3 / 10 { rows.append(y) } }
for x in 0..<w { var c = 0; for y in 0..<h where isTile(x, y) { c += 1 }; if c > h * 3 / 10 { cols.append(x) } }
guard let y0 = rows.first, let y1 = rows.last, let x0 = cols.first, let x1 = cols.last else { fatalError("没找到方块") }
// 内缩一点，去掉边缘的阴影
let inset = 6
let crop = CGRect(x: x0 + inset, y: y0 + inset, width: x1 - x0 - 2 * inset, height: y1 - y0 - 2 * inset)
print("方块范围（位图坐标）：", crop)
let tile = ctx.makeImage()!.cropping(to: crop)!

let size = 1024, side: CGFloat = 824, margin = (CGFloat(size) - side) / 2
let out = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: size * 4,
                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
out.interpolationQuality = .high
let rect = CGRect(x: margin, y: margin, width: side, height: side)
out.addPath(CGPath(roundedRect: rect, cornerWidth: side * 0.225, cornerHeight: side * 0.225, transform: nil))
out.clip()
out.draw(tile, in: rect)
let rep = NSBitmapImageRep(cgImage: out.makeImage()!)
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: args[2]))
print("已输出", args[2])
