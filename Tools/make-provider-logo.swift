#!/usr/bin/env swift
//
//  make-provider-logo.swift
//  kimi-companion
//
//  把上游官方图标转成菜单栏可用的 **template image**（`provider_commandcode@2x/@3x.png`）。
//
//  为什么不直接拷官方 PNG：Command Code 的 favicon 是「不透明圆角方块 + 白色绳结」。
//  菜单栏 logo 以 template 方式渲染，AppKit 只看 alpha 通道并整体着色 —— 直接拷过去
//  会得到一个实心方块，里面的绳结反而看不见。所以这里做一次「取白色线条、丢底色」：
//  只保留接近白色的像素作为不透明区域，其余（深色底 + 外围透明）一律透明。
//
//  用法：
//      swift Tools/make-provider-logo.swift <源图.png> [输出目录]
//  默认输出到 `Resources/`，产出 `provider_commandcode@2x.png`（32px）与
//  `@3x.png`（48px），与其它 provider logo 的尺寸档位一致。
//

import AppKit
import Foundation

// MARK: - 参数

let args = CommandLine.arguments
let sourcePath = args.count > 1 ? args[1] : "provider_commandcode.png"
let outputDir = args.count > 2 ? args[2] : "Resources"

guard let sourceImage = NSImage(contentsOfFile: sourcePath),
      let sourceRep = NSBitmapImageRep(data: sourceImage.tiffRepresentation!)
else {
    FileHandle.standardError.write(Data("错误: 读不到源图 \(sourcePath)\n".utf8))
    exit(1)
}

let sourceSide = sourceRep.pixelsWide
guard sourceSide == sourceRep.pixelsHigh else {
    FileHandle.standardError.write(Data("错误: 源图不是正方形（\(sourceRep.pixelsWide)×\(sourceRep.pixelsHigh)）\n".utf8))
    exit(1)
}

// MARK: - 取白色线条

/// 源图是灰阶 + alpha。判定一个像素属于「白色线条」的条件：
/// 本身可见（alpha 有意义）、且足够亮。阈值 0.55 落在深色底（≈0）与白线（1）之间，
/// 同时把圆角边缘的抗锯齿过渡像素排除在外，避免描出方块轮廓。
private let whiteThreshold: CGFloat = 0.55

/// 提取后的线条遮罩：`side × side` 的 alpha 数组，1 = 线条，0 = 透明。
private func extractStrokeMask(from rep: NSBitmapImageRep, side: Int) -> [CGFloat] {
    var mask = [CGFloat](repeating: 0, count: side * side)
    for y in 0..<side {
        for x in 0..<side {
            guard let color = rep.colorAt(x: x, y: y) else { continue }
            // 素材是灰阶（`NSCalibratedWhiteColorSpace`）：直接取 RGB 分量会抛异常，
            // 必须先在 RGB 色彩空间里转换一次再取亮度。
            guard let rgb = color.usingColorSpace(.deviceRGB) else { continue }
            let brightness = (rgb.redComponent + rgb.greenComponent + rgb.blueComponent) / 3
            mask[y * side + x] = brightness >= whiteThreshold ? 1 : 0
        }
    }
    return mask
}

let mask = extractStrokeMask(from: sourceRep, side: sourceSide)

// 裁掉四周空白：把线条外接矩形裁成正方形（保持比例），这样缩放后线条能顶格。
private func boundingBox(_ mask: [CGFloat], side: Int) -> (minX: Int, minY: Int, maxX: Int, maxY: Int)? {
    var minX = side, minY = side, maxX = -1, maxY = -1
    for y in 0..<side {
        for x in 0..<side where mask[y * side + x] > 0 {
            if x < minX { minX = x }
            if x > maxX { maxX = x }
            if y < minY { minY = y }
            if y > maxY { maxY = y }
        }
    }
    return maxX < 0 ? nil : (minX, minY, maxX, maxY)
}

guard let box = boundingBox(mask, side: sourceSide) else {
    FileHandle.standardError.write(Data("错误: 源图里没有找到白色线条\n".utf8))
    exit(1)
}

// 外接框扩成正方形并留一点边距（8%），保证线条不顶到画布边缘。
let tightW = box.maxX - box.minX + 1
let tightH = box.maxY - box.minY + 1
let pad = Int(Double(max(tightW, tightH)) * 0.08)
let squareSide = max(tightW, tightH) + pad * 2
let cropOriginX = (box.minX + box.maxX) / 2 - squareSide / 2
let cropOriginY = (box.minY + box.maxY) / 2 - squareSide / 2

// MARK: - 渲染

/// 把遮罩做成一张「白色线条 + 透明背景」的源分辨率位图，供后续高质量缩放。
/// 直接在目标尺寸上逐像素画会得到锯齿（nearest 放大）；先出全尺寸位图，
/// 再交给 Core Graphics 做带插值的缩放，边缘才平滑。
private func maskImage() -> CGImage? {
    var bytes = [UInt8](repeating: 0, count: sourceSide * sourceSide * 4)
    for i in 0..<(sourceSide * sourceSide) where mask[i] > 0 {
        bytes[i * 4 + 0] = 255
        bytes[i * 4 + 1] = 255
        bytes[i * 4 + 2] = 255
        bytes[i * 4 + 3] = 255
    }
    guard let provider = CGDataProvider(data: Data(bytes) as CFData) else { return nil }
    return CGImage(
        width: sourceSide,
        height: sourceSide,
        bitsPerComponent: 8,
        bitsPerPixel: 32,
        bytesPerRow: sourceSide * 4,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
        provider: provider,
        decode: nil,
        shouldInterpolate: true,
        intent: .defaultIntent
    )
}

/// 按目标像素数输出 PNG：裁剪到线条外接正方形（含边距），再缩放到目标尺寸。
private func render(side: Int) -> Data? {
    guard let full = maskImage(),
          let cropped = full.cropping(to: CGRect(
              x: cropOriginX,
              y: cropOriginY,
              width: squareSide,
              height: squareSide
          ))
    else { return nil }

    guard let ctx = CGContext(
        data: nil,
        width: side,
        height: side,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else { return nil }

    ctx.clear(CGRect(x: 0, y: 0, width: side, height: side))
    ctx.interpolationQuality = .high
    ctx.draw(cropped, in: CGRect(x: 0, y: 0, width: side, height: side))

    guard let cgImage = ctx.makeImage() else { return nil }
    let rep = NSBitmapImageRep(cgImage: cgImage)
    return rep.representation(using: .png, properties: [:])
}

let outputs: [(name: String, side: Int)] = [
    ("provider_commandcode@2x.png", 32),
    ("provider_commandcode@3x.png", 48),
]

for output in outputs {
    guard let data = render(side: output.side) else {
        FileHandle.standardError.write(Data("错误: 渲染 \(output.name) 失败\n".utf8))
        exit(1)
    }
    let path = "\(outputDir)/\(output.name)"
    do {
        try data.write(to: URL(fileURLWithPath: path))
        print("==> \(path)  (\(output.side)×\(output.side))")
    } catch {
        FileHandle.standardError.write(Data("错误: 写 \(path) 失败: \(error)\n".utf8))
        exit(1)
    }
}
