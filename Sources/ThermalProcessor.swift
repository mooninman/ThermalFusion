import CoreImage
import CoreVideo
import UIKit

final class ThermalProcessor {
    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])
    private var cubeCache: [ThermalPalette: Data] = [:]

    /// Converts palette color stops into a 3D CIColorCube (dim=16) mapping luminance -> palette color.
    private func buildCube(for palette: ThermalPalette) -> Data? {
        if palette == .original { return nil }
        if let cached = cubeCache[palette] { return cached }
        let stops = palette.colorStops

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

    // MARK: - Coordinate transforms between raw sensor (top-left) and rotated/mirrored display (top-left)

    private func rawToDisplay(_ pt: CGPoint, mirror: Bool, rotationCW: Int) -> CGPoint {
        var u = mirror ? (1.0 - pt.x) : pt.x
        var v = pt.y
        let rot = ((rotationCW % 360) + 360) % 360
        switch rot {
        case 90:
            (u, v) = (1.0 - v, u)
        case 180:
            (u, v) = (1.0 - u, 1.0 - v)
        case 270:
            (u, v) = (v, 1.0 - u)
        default:
            break
        }
        return CGPoint(x: min(max(0, u), 1), y: min(max(0, v), 1))
    }

    private func displayToRaw(_ pt: CGPoint, mirror: Bool, rotationCW: Int) -> CGPoint {
        var u = pt.x
        var v = pt.y
        let rot = ((rotationCW % 360) + 360) % 360
        switch rot {
        case 90:
            (u, v) = (v, 1.0 - u)
        case 180:
            (u, v) = (1.0 - u, 1.0 - v)
        case 270:
            (u, v) = (1.0 - v, u)
        default:
            break
        }
        if mirror {
            u = 1.0 - u
        }
        return CGPoint(x: min(max(0, u), 1), y: min(max(0, v), 1))
    }

    /// Detects InfiRay double-height frame (e.g. 256x384 -> top 256x192 image, bottom 256x192 uint16 temp map).
    func extractTemperatureStats(
        from pixelBuffer: CVPixelBuffer,
        tapNormalized: CGPoint?,
        alignment: AlignmentSnapshot
    ) -> TemperatureStats {
        let w = CVPixelBufferGetWidth(pixelBuffer)
        let h = CVPixelBufferGetHeight(pixelBuffer)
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
        guard minRaw < maxRaw, minC > -60, maxC < 700 else {
            return TemperatureStats(hasRadiometricData: false)
        }

        let cx = min(max(0, w / 2), w - 1)
        let cy = min(max(0, subH / 2), subH - 1)
        let centerRaw = UInt16(littleEndian: base.advanced(by: (startY + cy) * bytesPerRow).loadUnaligned(fromByteOffset: cx * 2, as: UInt16.self))

        var spotC: Float? = nil
        if let tapDisplay = tapNormalized {
            let rawTap = displayToRaw(tapDisplay, mirror: alignment.mirrorThermal, rotationCW: alignment.thermalRotation)
            let tx = min(max(0, Int(rawTap.x * CGFloat(w))), w - 1)
            let ty = min(max(0, Int(rawTap.y * CGFloat(subH))), subH - 1)
            let sRaw = UInt16(littleEndian: base.advanced(by: (startY + ty) * bytesPerRow).loadUnaligned(fromByteOffset: tx * 2, as: UInt16.self))
            spotC = toCelsius(sRaw)
        }

        let minPtDisplay = rawToDisplay(
            CGPoint(x: CGFloat(minX) / CGFloat(w), y: CGFloat(minY) / CGFloat(subH)),
            mirror: alignment.mirrorThermal,
            rotationCW: alignment.thermalRotation
        )
        let maxPtDisplay = rawToDisplay(
            CGPoint(x: CGFloat(maxX) / CGFloat(w), y: CGFloat(maxY) / CGFloat(subH)),
            mirror: alignment.mirrorThermal,
            rotationCW: alignment.thermalRotation
        )

        return TemperatureStats(
            hasRadiometricData: true,
            minTempC: minC,
            maxTempC: maxC,
            centerTempC: toCelsius(centerRaw),
            spotTempC: spotC,
            minPoint: minPtDisplay,
            maxPoint: maxPtDisplay
        )
    }

    func renderComposite(
        thermalBuffer: CVPixelBuffer?,
        visibleBuffer: CVPixelBuffer?,
        palette: ThermalPalette,
        mode: FusionMode,
        alignment: AlignmentSnapshot,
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
                // Core Image origin is bottom-left, so top visual half is y = h/2 ... h
                ci = ci.cropped(to: CGRect(x: 0, y: CGFloat(h / 2), width: CGFloat(w), height: CGFloat(h / 2)))
                ci = ci.transformed(by: CGAffineTransform(translationX: 0, y: -CGFloat(h / 2)))
            }
            if alignment.mirrorThermal {
                ci = ci.transformed(by: CGAffineTransform(scaleX: -1, y: 1).translatedBy(x: -ci.extent.width, y: 0))
            }
            let rot = ((alignment.thermalRotation % 360) + 360) % 360
            if rot != 0 {
                // Negative angle = clockwise rotation in Core Image bottom-left coordinate space
                let rad = -CGFloat(rot) * .pi / 180.0
                ci = ci.transformed(by: CGAffineTransform(rotationAngle: rad))
                ci = ci.transformed(by: CGAffineTransform(translationX: -ci.extent.origin.x, y: -ci.extent.origin.y))
            }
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
            let ci = CIImage(cvPixelBuffer: vb)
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
                result = t.applyingFilter("CIDissolveTransition", parameters: [
                    kCIInputTargetImageKey: v,
                    kCIInputTimeKey: CGFloat(1.0 - alignment.blendOpacity)
                ]).cropped(to: canvas)
            } else {
                result = thermalCI ?? visibleCI
            }
        case .msx:
            if let t = thermalCI, let v = visibleCI {
                // True FLIR MSX-style embossed high-pass luminance detail via 3x3 emboss + HardLight blend.
                // Flat regions map to neutral 0.5 gray (no color distortion); edges produce dark+light relief
                // that stays crisp on both dark cold areas and bright white-hot hotspots.
                let k = CGFloat(alignment.edgeIntensity) * 0.28
                let weights: [CGFloat] = [
                    -k, -k,  0,
                    -k,  0,  k,
                     0,  k,  k
                ]
                let gray = v
                    .applyingFilter("CIColorControls", parameters: [
                        kCIInputSaturationKey: 0.0,
                        kCIInputContrastKey: 1.25
                    ])
                    .clampedToExtent()
                    .applyingFilter("CIGaussianBlur", parameters: [
                        kCIInputRadiusKey: 0.65
                    ])
                    .applyingFilter("CIConvolution3X3", parameters: [
                        "inputWeights": CIVector(values: weights, count: 9),
                        "inputBias": 0.5
                    ])
                    .cropped(to: canvas)

                let hardLit = gray.applyingFilter("CIHardLightBlendMode", parameters: [
                    kCIInputBackgroundImageKey: t
                ]).cropped(to: canvas)

                result = t.applyingFilter("CIDissolveTransition", parameters: [
                    kCIInputTargetImageKey: hardLit,
                    kCIInputTimeKey: CGFloat(alignment.edgeOpacity)
                ]).cropped(to: canvas)
            } else {
                result = thermalCI ?? visibleCI
            }
        case .pip:
            if let t = thermalCI, let v = visibleCI {
                let pipRect = CGRect(
                    x: canvas.width * 0.66,
                    y: canvas.height * 0.66,
                    width: canvas.width * 0.30,
                    height: canvas.height * 0.30
                )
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

    /// Burns crosshair, temperature markers, and right-side color bar into a snapshot for inspection reports.
    static func renderSnapshotWithHUD(
        baseImage: UIImage,
        stats: TemperatureStats,
        tapPoint: CGPoint?,
        palette: ThermalPalette,
        mode: FusionMode
    ) -> UIImage {
        let size = baseImage.size
        let renderer = UIGraphicsImageRenderer(size: size)
        return renderer.image { ctx in
            let cg = ctx.cgContext
            baseImage.draw(in: CGRect(origin: .zero, size: size))

            // Crosshair
            let cx = size.width / 2
            let cy = size.height / 2
            cg.setStrokeColor(UIColor.white.withAlphaComponent(0.85).cgColor)
            cg.setLineWidth(2.5)
            cg.move(to: CGPoint(x: cx - 16, y: cy))
            cg.addLine(to: CGPoint(x: cx + 16, y: cy))
            cg.move(to: CGPoint(x: cx, y: cy - 16))
            cg.addLine(to: CGPoint(x: cx, y: cy + 16))
            cg.strokePath()

            func drawTag(_ text: String, at pt: CGPoint, color: UIColor, circle: Bool) {
                if circle {
                    cg.setStrokeColor(color.cgColor)
                    cg.setLineWidth(3)
                    cg.strokeEllipse(in: CGRect(x: pt.x - 10, y: pt.y - 10, width: 20, height: 20))
                }
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: UIFont.monospacedDigitSystemFont(ofSize: 20, weight: .bold),
                    .foregroundColor: color
                ]
                let ns = text as NSString
                let textSize = ns.size(withAttributes: attrs)
                let box = CGRect(
                    x: min(max(8, pt.x - textSize.width / 2 - 8), size.width - textSize.width - 24),
                    y: min(max(8, pt.y + (circle ? 14 : -textSize.height - 22)), size.height - textSize.height - 16),
                    width: textSize.width + 16,
                    height: textSize.height + 8
                )
                let path = UIBezierPath(roundedRect: box, cornerRadius: 8)
                UIColor.black.withAlphaComponent(0.72).setFill()
                path.fill()
                ns.draw(at: CGPoint(x: box.minX + 8, y: box.minY + 4), withAttributes: attrs)
            }

            if stats.hasRadiometricData {
                drawTag(String(format: "%.1f°C", stats.centerTempC), at: CGPoint(x: cx, y: cy), color: .white, circle: false)
                drawTag(
                    String(format: "MAX %.1f°C", stats.maxTempC),
                    at: CGPoint(x: stats.maxPoint.x * size.width, y: stats.maxPoint.y * size.height),
                    color: .systemRed,
                    circle: true
                )
                drawTag(
                    String(format: "MIN %.1f°C", stats.minTempC),
                    at: CGPoint(x: stats.minPoint.x * size.width, y: stats.minPoint.y * size.height),
                    color: .cyan,
                    circle: true
                )
                if let tap = tapPoint, let spotC = stats.spotTempC {
                    drawTag(
                        String(format: "%.1f°C", spotC),
                        at: CGPoint(x: tap.x * size.width, y: tap.y * size.height),
                        color: .systemYellow,
                        circle: true
                    )
                }
            }

            // Right-side vertical palette scale bar (when thermal is shown)
            if mode != .visibleOnly {
                let barRect = CGRect(x: size.width - 36, y: size.height * 0.22, width: 16, height: size.height * 0.56)
                let stops = palette.colorStops.reversed()
                let cgColors = stops.map { UIColor(red: CGFloat($0.1), green: CGFloat($0.2), blue: CGFloat($0.3), alpha: 1).cgColor } as CFArray
                let locations: [CGFloat] = stops.map { CGFloat(1.0 - $0.0) }
                if let grad = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: cgColors, locations: locations) {
                    cg.saveGState()
                    UIBezierPath(roundedRect: barRect, cornerRadius: 6).addClip()
                    cg.drawLinearGradient(grad, start: CGPoint(x: barRect.midX, y: barRect.minY), end: CGPoint(x: barRect.midX, y: barRect.maxY), options: [])
                    cg.restoreGState()
                }
                UIColor.white.withAlphaComponent(0.6).setStroke()
                let border = UIBezierPath(roundedRect: barRect, cornerRadius: 6)
                border.lineWidth = 1.5
                border.stroke()

                if stats.hasRadiometricData {
                    drawTag(String(format: "%.1f°", stats.maxTempC), at: CGPoint(x: barRect.midX - 18, y: barRect.minY - 8), color: .orange, circle: false)
                    drawTag(String(format: "%.1f°", stats.minTempC), at: CGPoint(x: barRect.midX - 18, y: barRect.maxY + 34), color: .cyan, circle: false)
                }
            }
        }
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
