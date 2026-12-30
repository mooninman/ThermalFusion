import CoreImage
import CoreVideo
import UIKit

final class ThermalProcessor {
    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])
    private var cubeCache: [ThermalPalette: Data] = [:]

    /// Converts an RGB color stop list into a 3D CIColorCube (dim=16) mapping luminance -> palette color.
    private func buildCube(for palette: ThermalPalette) -> Data? {
        if let cached = cubeCache[palette] { return cached }
        let stops: [(Float, Float, Float, Float)]
        switch palette {
        case .ironbow:
            stops = [
                (0.00, 0.00, 0.00, 0.12),
                (0.20, 0.25, 0.00, 0.45),
                (0.45, 0.72, 0.05, 0.42),
                (0.70, 0.96, 0.45, 0.05),
                (0.88, 1.00, 0.85, 0.15),
                (1.00, 1.00, 1.00, 0.96)
            ]
        case .rainbow:
            stops = [
                (0.00, 0.00, 0.00, 0.55),
                (0.20, 0.00, 0.40, 1.00),
                (0.40, 0.00, 0.95, 0.85),
                (0.60, 0.15, 0.95, 0.15),
                (0.80, 1.00, 0.90, 0.00),
                (1.00, 1.00, 0.10, 0.05)
            ]
        case .whiteHot:
            stops = [(0.0, 0.0, 0.0, 0.0), (1.0, 1.0, 1.0, 1.0)]
        case .blackHot:
            stops = [(0.0, 1.0, 1.0, 1.0), (1.0, 0.0, 0.0, 0.0)]
        case .lava:
            stops = [
                (0.00, 0.00, 0.00, 0.00),
                (0.30, 0.45, 0.00, 0.00),
                (0.60, 0.95, 0.25, 0.00),
                (0.85, 1.00, 0.75, 0.05),
                (1.00, 1.00, 1.00, 0.90)
            ]
        case .original:
            return nil
        }

        func sample(_ t: Float) -> (Float, Float, Float) {
            for i in 0..<(stops.count - 1) {
                let a = stops[i]
                let b = stops[i + 1]
                if t >= a.0 && t <= b.0 {
                    let f = (t - a.0) / max(0.0001, b.0 - a.0)
                    return (a.1 + (b.1 - a.1) * f, a.2 + (b.2 - a.2) * f, a.3 + (b.3 - a.3) * f)
                }
            }
            let last = stops.last!
            return (last.1, last.2, last.3)
        }

        let dim = 16
        var cube = [Float](repeating: 0, count: dim * dim * dim * 4)
        var idx = 0
        for b in 0..<dim {
            let bf = Float(b) / Float(dim - 1)
            for g in 0..<dim {
                let gf = Float(g) / Float(dim - 1)
                for r in 0..<dim {
                    let rf = Float(r) / Float(dim - 1)
                    let lum = min(1, max(0, 0.2126 * rf + 0.7152 * gf + 0.0722 * bf))
                    let (cr, cg, cb) = sample(lum)
                    cube[idx] = cr
                    cube[idx + 1] = cg
                    cube[idx + 2] = cb
                    cube[idx + 3] = 1.0
                    idx += 4
                }
            }
        }
        let data = Data(bytes: &cube, count: cube.count * MemoryLayout<Float>.size)
        cubeCache[palette] = data
        return data
    }

    /// Detects InfiRay double-height frame (e.g. 256x384 -> top 256x192 image, bottom 256x192 uint16 temp map).
    func extractTemperatureStats(from pixelBuffer: CVPixelBuffer, tapNormalized: CGPoint?) -> TemperatureStats {
        let w = CVPixelBufferGetWidth(pixelBuffer)
        let h = CVPixelBufferGetHeight(pixelBuffer)
        // Check 1.5x height aspect ratio (e.g. 256x384 or 384x576)
        guard w > 0, h > 0, abs(Double(h) / Double(w) - 1.5) < 0.05 else {
            return TemperatureStats(hasRadiometricData: false)
        }

        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        guard !CVPixelBufferIsPlanar(pixelBuffer),
              let base = CVPixelBufferGetBaseAddress(pixelBuffer) else {
            return TemperatureStats(hasRadiometricData: false)
        }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        let pixelFmt = CVPixelBufferGetPixelFormatType(pixelBuffer)
        // InfiRay UVC usually arrives as 2-byte/pixel YUY2/422YpCbCr8 or 16-bit format
        let isTwoBytesPerPixel = (pixelFmt == kCVPixelFormatType_422YpCbCr8 ||
                                  pixelFmt == kCVPixelFormatType_422YpCbCr8_yuvs ||
                                  pixelFmt == kCVPixelFormatType_16Gray)
        guard isTwoBytesPerPixel, bytesPerRow >= w * 2 else {
            return TemperatureStats(hasRadiometricData: false)
        }

        let startY = h / 2
        let subH = h - startY
        var minRaw: UInt16 = .max
        var maxRaw: UInt16 = 0
        var minX = w / 2, minY = subH / 2
        var maxX = w / 2, maxY = subH / 2

        let step = 2
        for y in stride(from: 0, to: subH, by: step) {
            let rowBase = base.advanced(by: (startY + y) * bytesPerRow)
            for x in stride(from: 0, to: w, by: step) {
                let raw = UInt16(littleEndian: rowBase.loadUnaligned(fromByteOffset: x * 2, as: UInt16.self))
                if raw == 0 || raw == .max { continue }
                if raw < minRaw { minRaw = raw; minX = x; minY = y }
                if raw > maxRaw { maxRaw = raw; maxX = x; maxY = y }
            }
        }

        func toCelsius(_ raw: UInt16) -> Float {
            return Float(raw) / 64.0 - 273.15
        }

        let minC = toCelsius(minRaw)
        let maxC = toCelsius(maxRaw)
        // Sanity check: real thermal temperatures fall roughly within -40°C ... 600°C
        guard minRaw < maxRaw, minC > -60, maxC < 700 else {
            return TemperatureStats(hasRadiometricData: false)
        }

        let cx = min(max(0, w / 2), w - 1)
        let cy = min(max(0, subH / 2), subH - 1)
        let centerRaw = UInt16(littleEndian: base.advanced(by: (startY + cy) * bytesPerRow).loadUnaligned(fromByteOffset: cx * 2, as: UInt16.self))

        var spotC: Float? = nil
        if let tap = tapNormalized {
            let tx = min(max(0, Int(tap.x * CGFloat(w))), w - 1)
            let ty = min(max(0, Int(tap.y * CGFloat(subH))), subH - 1)
            let sRaw = UInt16(littleEndian: base.advanced(by: (startY + ty) * bytesPerRow).loadUnaligned(fromByteOffset: tx * 2, as: UInt16.self))
            spotC = toCelsius(sRaw)
        }

        return TemperatureStats(
            hasRadiometricData: true,
            minTempC: minC,
            maxTempC: maxC,
            centerTempC: toCelsius(centerRaw),
            spotTempC: spotC,
            minPoint: CGPoint(x: CGFloat(minX) / CGFloat(w), y: CGFloat(minY) / CGFloat(subH)),
            maxPoint: CGPoint(x: CGFloat(maxX) / CGFloat(w), y: CGFloat(maxY) / CGFloat(subH))
        )
    }

    func renderComposite(
        thermalBuffer: CVPixelBuffer?,
        visibleBuffer: CVPixelBuffer?,
        palette: ThermalPalette,
        mode: FusionMode,
        alignment: AlignmentSettings,
        outputSize: CGSize = CGSize(width: 1280, height: 960)
    ) -> UIImage? {
        let canvas = CGRect(origin: .zero, size: outputSize)
        var result: CIImage?

        // Prepare thermal CIImage (cropping top half if double-height radiometric frame)
        var thermalCI: CIImage?
        if let tb = thermalBuffer {
            let w = CVPixelBufferGetWidth(tb)
            let h = CVPixelBufferGetHeight(tb)
            var ci = CIImage(cvPixelBuffer: tb)
            if abs(Double(h) / Double(w) - 1.5) < 0.05 {
                // In Core Image origin is bottom-left, so top half is y = h/2 ... h
                ci = ci.cropped(to: CGRect(x: 0, y: CGFloat(h / 2), width: CGFloat(w), height: CGFloat(h / 2)))
                ci = ci.transformed(by: CGAffineTransform(translationX: 0, y: -CGFloat(h / 2)))
            }
            if alignment.mirrorThermal {
                ci = ci.transformed(by: CGAffineTransform(scaleX: -1, y: 1).translatedBy(x: -ci.extent.width, y: 0))
            }
            if alignment.thermalRotation != 0 {
                let rad = CGFloat(alignment.thermalRotation) * .pi / 180.0
                ci = ci.transformed(by: CGAffineTransform(rotationAngle: rad))
                ci = ci.transformed(by: CGAffineTransform(translationX: -ci.extent.origin.x, y: -ci.extent.origin.y))
            }
            // Apply color palette LUT
            if let cubeData = buildCube(for: palette),
               let filter = CIFilter(name: "CIColorCube") {
                filter.setValue(16, forKey: "inputCubeDimension")
                filter.setValue(cubeData, forKey: "inputCubeData")
                filter.setValue(ci, forKey: kCIInputImageKey)
                if let colored = filter.outputImage {
                    ci = colored
                }
            }
            thermalCI = fitAspectFill(ci, into: canvas)
        }

        // Prepare visible iPad camera CIImage with zoom/offset calibration
        var visibleCI: CIImage?
        if let vb = visibleBuffer {
            var ci = CIImage(cvPixelBuffer: vb)
            let base = fitAspectFill(ci, into: canvas)
            let scale = CGFloat(alignment.visibleScale)
            let dx = CGFloat(alignment.offsetX)
            let dy = CGFloat(-alignment.offsetY)
            let center = CGPoint(x: canvas.midX, y: canvas.midY)
            let tx = CGAffineTransform(translationX: center.x + dx, y: center.y + dy)
                .scaledBy(x: scale, y: scale)
                .translatedBy(x: -center.x, y: -center.y)
            visibleCI = base.transformed(by: tx).cropped(to: canvas)
        }

        switch mode {
        case .thermalOnly:
            result = thermalCI ?? visibleCI
        case .visibleOnly:
            result = visibleCI ?? thermalCI
        case .blend:
            if let t = thermalCI, let v = visibleCI {
                let tAlpha = t.applyingFilter("CIColorMatrix", parameters: [
                    "inputAVector": CIVector(x: 0, y: 0, z: 0, w: CGFloat(alignment.blendOpacity))
                ])
                result = tAlpha.composited(over: v).cropped(to: canvas)
            } else {
                result = thermalCI ?? visibleCI
            }
        case .msx:
            if let t = thermalCI, let v = visibleCI {
                // FLIR MSX-style crisp edge extraction from visible camera overlaid onto thermal
                let edges = v
                    .applyingFilter("CIColorControls", parameters: [
                        kCIInputSaturationKey: 0.0,
                        kCIInputContrastKey: 1.6
                    ])
                    .applyingFilter("CIEdges", parameters: [
                        kCIInputIntensityKey: CGFloat(alignment.edgeIntensity)
                    ])
                    .applyingFilter("CIColorMatrix", parameters: [
                        "inputRVector": CIVector(x: 1, y: 1, z: 1, w: 0),
                        "inputGVector": CIVector(x: 1, y: 1, z: 1, w: 0),
                        "inputBVector": CIVector(x: 1, y: 1, z: 1, w: 0),
                        "inputAVector": CIVector(x: 0.5, y: 0.5, z: 0.5, w: 0)
                    ])
                    .applyingFilter("CIColorMatrix", parameters: [
                        "inputAVector": CIVector(x: 0, y: 0, z: 0, w: CGFloat(alignment.edgeOpacity))
                    ])
                result = edges.composited(over: t).cropped(to: canvas)
            } else {
                result = thermalCI ?? visibleCI
            }
        case .pip:
            if let t = thermalCI, let v = visibleCI {
                let pipRect = CGRect(x: canvas.width * 0.66, y: canvas.height * 0.66, width: canvas.width * 0.30, height: canvas.height * 0.30)
                let scaledV = fitAspectFill(v, into: pipRect)
                result = scaledV.composited(over: t).cropped(to: canvas)
            } else {
                result = thermalCI ?? visibleCI
            }
        }

        guard let finalCI = result,
              let cgImage = ciContext.createCGImage(finalCI, from: canvas) else {
            return nil
        }
        return UIImage(cgImage: cgImage)
    }

    private func fitAspectFill(_ image: CIImage, into target: CGRect) -> CIImage {
        let src = image.extent
        guard src.width > 0, src.height > 0 else { return image }
        let scale = max(target.width / src.width, target.height / src.height)
        let dx = target.midX - (src.midX * scale)
        let dy = target.midY - (src.midY * scale)
        return image
            .transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            .transformed(by: CGAffineTransform(translationX: dx, y: dy))
            .cropped(to: target)
    }
}
