import Foundation
import AppKit
import CoreGraphics
import ScreenCaptureKit
import VideoToolbox
import CoreImage
import KoalaShared
import CVirtualDisplay

public enum MacEmpiricalDiagnostics {
    private final class ClaritySampleView: NSView {
        let subtitle: String
        init(frame: NSRect, subtitle: String) {
            self.subtitle = subtitle
            super.init(frame: frame)
        }
        required init?(coder: NSCoder) { nil }
        override var isFlipped: Bool { true }
        override func draw(_ dirtyRect: NSRect) {
            NSColor(calibratedWhite: 0.98, alpha: 1.0).setFill()
            dirtyRect.fill()
            let items: [(String, CGFloat, NSFont.Weight)] = [
                ("Koala 清晰度实测", 18, .bold),
                (subtitle, 13, .semibold),
                ("14pt 正文：在 iPhone 上远程查看示例应用与示例浏览器", 14, .regular),
                ("12pt 代码：let stream = SCStream(filter: virtualDisplay)", 12, .medium),
                ("11pt 细节：0123456789 ABCDEFGHIJKLMN 汉字笔画锐度对比", 11, .regular),
                ("10pt 状态：Connected | TLS-PSK | 60fps | Low Latency", 10, .regular)
            ]
            var y: CGFloat = 14
            for (text, size, weight) in items {
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: NSFont.systemFont(ofSize: size, weight: weight),
                    .foregroundColor: NSColor.black
                ]
                (text as NSString).draw(at: NSPoint(x: 14, y: y), withAttributes: attrs)
                y += size + 10
            }
        }
    }

    private static func pumpAppLoop(_ seconds: TimeInterval) {
        let end = Date().addingTimeInterval(seconds)
        if NSApp != nil {
            while Date() < end {
                if let event = NSApp.nextEvent(
                    matching: .any,
                    until: Date().addingTimeInterval(0.02),
                    inMode: .default,
                    dequeue: true
                ) {
                    NSApp.sendEvent(event)
                }
            }
        } else {
            RunLoop.current.run(until: end)
        }
    }

    public static func runAll(outputDirectoryPath: String) throws {
        let outDir = URL(fileURLWithPath: outputDirectoryPath, isDirectory: true)
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

        _ = NSApplication.shared
        NSApp.setActivationPolicy(.accessory)
        pumpAppLoop(0.1)
        let savedMouse = CGEvent(source: nil)?.location ?? CGPoint(x: 200, y: 200)

        let queue = DispatchQueue.main

        // 1. Test raw 832x440 @2x landscape height floor vs 996x526 @2x
        print("=== [实测 1] 横屏高度 525pt 下限与横竖屏 1 秒内动态切换 ===")
        if let rawHandle = PSVirtualDisplayHandle(
            name: "KoalaDiag",
            vendorID: 0x5053,
            productID: 0x1091,
            serialNumber: 91,
            maxPixelsWide: 2600,
            maxPixelsHigh: 1600,
            sizeInMillimeters: CGSize(width: 155, height: 75),
            queue: queue
        ) {
            _ = rawHandle.applyHiDPI(true, modes: [
                PSVirtualDisplayModeSpec(width: 832, height: 440, refreshRate: 60.0),
                PSVirtualDisplayModeSpec(width: 1664, height: 880, refreshRate: 60.0),
                PSVirtualDisplayModeSpec(width: 996, height: 526, refreshRate: 60.0),
                PSVirtualDisplayModeSpec(width: 1992, height: 1052, refreshRate: 60.0)
            ])
            var modes: [CGDisplayMode] = []
            for _ in 0..<40 {
                pumpAppLoop(0.04)
                modes = VirtualDisplayManager.copyAllDisplayModes(displayID: rawHandle.displayID)
                if !modes.isEmpty { break }
            }
            let m440 = modes.first(where: { $0.width == 832 && $0.height == 440 && $0.pixelWidth == 1664 })
            let m526 = modes.first(where: { $0.width == 996 && $0.height == 526 && $0.pixelWidth == 1992 })
            let err440 = m440.map { CGDisplaySetDisplayMode(rawHandle.displayID, $0, nil).rawValue } ?? -1
            let err526 = m526.map { CGDisplaySetDisplayMode(rawHandle.displayID, $0, nil).rawValue } ?? -1
            print("  横屏 832x440 @2x: found=\(m440 != nil) isUsableForDesktopGUI=\(m440?.isUsableForDesktopGUI() ?? false) switchErr=\(err440)")
            print("  横屏 996x526 @2x: found=\(m526 != nil) isUsableForDesktopGUI=\(m526?.isUsableForDesktopGUI() ?? false) switchErr=\(err526)")
            rawHandle.invalidate()
            pumpAppLoop(0.15)
        }

        // Test VirtualDisplayManager rotation speed Portrait <-> Landscape
        let manager = VirtualDisplayManager()
        let portraitLarge = ViewportConfigurationPayload(
            availableWidthPoints: 440,
            availableHeightPoints: 894,
            screenScale: 3.0,
            orientation: .portrait,
            displaySizeTier: .largeText
        )
        let landscapeLarge = ViewportConfigurationPayload(
            availableWidthPoints: 832,
            availableHeightPoints: 440,
            screenScale: 3.0,
            orientation: .landscape,
            displaySizeTier: .largeText
        )

        let t0 = DispatchTime.now().uptimeNanoseconds
        let cfgPortrait = try manager.configure(for: portraitLarge, activeCodec: .hevc)
        let msCreate = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1_000_000.0
        print(String(format: "  首次建立竖屏 %.0fx%.0f (%dx%d @%.1fx): %.1f ms",
                     cfgPortrait.logicalWidth, cfgPortrait.logicalHeight,
                     cfgPortrait.pixelWidth, cfgPortrait.pixelHeight,
                     cfgPortrait.backingScaleFactor, msCreate))

        let tRot1 = DispatchTime.now().uptimeNanoseconds
        let cfgLandscape = try manager.configure(for: landscapeLarge, activeCodec: .hevc)
        let msRot1 = Double(DispatchTime.now().uptimeNanoseconds - tRot1) / 1_000_000.0
        print(String(format: "  竖屏 -> 横屏重配 %.0fx%.0f (%dx%d @%.1fx): %.1f ms (< 1000ms)",
                     cfgLandscape.logicalWidth, cfgLandscape.logicalHeight,
                     cfgLandscape.pixelWidth, cfgLandscape.pixelHeight,
                     cfgLandscape.backingScaleFactor, msRot1))

        let tRot2 = DispatchTime.now().uptimeNanoseconds
        let cfgBack = try manager.configure(for: portraitLarge, activeCodec: .hevc)
        let msRot2 = Double(DispatchTime.now().uptimeNanoseconds - tRot2) / 1_000_000.0
        print(String(format: "  横屏 -> 竖屏重配 %.0fx%.0f (%dx%d @%.1fx): %.1f ms (< 1000ms)",
                     cfgBack.logicalWidth, cfgBack.logicalHeight,
                     cfgBack.pixelWidth, cfgBack.pixelHeight,
                     cfgBack.backingScaleFactor, msRot2))

        // 2. Clarity comparison: 2x HiDPI (大字 526x1068, 标准 604x1228, 更多空间 694x1410) vs 1x Non-HiDPI
        print("\n=== [实测 2] 竖屏三档 HiDPI 与 1x 非 HiDPI 清晰度截图对比 ===")
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 420, height: 240),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.title = "Koala 清晰度对比"
        window.isReleasedWhenClosed = false

        func captureDisplay(_ displayID: CGDirectDisplayID, pixelW: Int, pixelH: Int) -> CGImage? {
            let sem = DispatchSemaphore(value: 0)
            var captured: CGImage?
            Task {
                if let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true),
                   let scDisp = content.displays.first(where: { $0.displayID == displayID }) {
                    let filter = SCContentFilter(display: scDisp, excludingWindows: [])
                    let cfg = SCStreamConfiguration()
                    cfg.width = pixelW
                    cfg.height = pixelH
                    cfg.showsCursor = false
                    cfg.pixelFormat = kCVPixelFormatType_32BGRA
                    captured = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg)
                }
                sem.signal()
            }
            while sem.wait(timeout: .now() + 0.005) == .timedOut {
                pumpAppLoop(0.02)
            }
            return captured
        }

        func savePNG(_ image: CGImage, name: String) {
            let rep = NSBitmapImageRep(cgImage: image)
            if let data = rep.representation(using: .png, properties: [:]) {
                try? data.write(to: outDir.appendingPathComponent(name))
            }
        }

        for tier in DisplaySizeTier.allCases {
            let vp = ViewportConfigurationPayload(
                availableWidthPoints: 440,
                availableHeightPoints: 894,
                screenScale: 3.0,
                orientation: .portrait,
                displaySizeTier: tier
            )
            let cfg = try manager.configure(for: vp, activeCodec: .hevc)
            pumpAppLoop(0.25)
            if let screen = NSScreen.screens.first(where: {
                ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? UInt32) == cfg.displayIdentifier
            }) {
                let vf = screen.visibleFrame
                window.contentView = ClaritySampleView(
                    frame: NSRect(x: 0, y: 0, width: vf.width, height: 240),
                    subtitle: "\(tier.displayTitle) 2x HiDPI: \(Int(cfg.logicalWidth))x\(Int(cfg.logicalHeight)) pt (\(cfg.pixelWidth)x\(cfg.pixelHeight) px)"
                )
                window.setFrame(NSRect(x: vf.minX, y: vf.maxY - 260, width: vf.width, height: 260), display: true)
                window.orderFrontRegardless()
                pumpAppLoop(0.3)
                if let img = captureDisplay(cfg.displayIdentifier, pixelW: Int(cfg.pixelWidth), pixelH: Int(cfg.pixelHeight)) {
                    savePNG(img, name: "tier_\(tier.rawValue)_2x_full.png")
                    if let crop = img.cropping(to: CGRect(x: 0, y: 56, width: min(880, img.width), height: min(440, img.height - 56))) {
                        savePNG(crop, name: "tier_\(tier.rawValue)_2x_crop.png")
                    }
                    print("  \(tier.displayTitle) (2x HiDPI): \(Int(cfg.logicalWidth))x\(Int(cfg.logicalHeight)) pt -> \(img.width)x\(img.height) px, scale=\(screen.backingScaleFactor)")
                }
            }
        }

        // Re-activate LargeText 2x for HEVC/H.264 & Dock tests before destroying manager
        let activeCfg = try manager.configure(for: portraitLarge, activeCodec: .hevc)

        // 3. HEVC vs H.264 Low-Latency Encoding & Decoding Comparison
        print("\n=== [实测 3] HEVC vs H.264 低延迟硬件编解码实测对比 ===")
        if let sampleImage = captureDisplay(activeCfg.displayIdentifier, pixelW: Int(activeCfg.pixelWidth), pixelH: Int(activeCfg.pixelHeight)) {
            let width = sampleImage.width
            let height = sampleImage.height
            var pixelBufferOut: CVPixelBuffer?
            CVPixelBufferCreate(
                kCFAllocatorDefault,
                width,
                height,
                kCVPixelFormatType_32BGRA,
                [kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any]] as CFDictionary,
                &pixelBufferOut
            )
            if let pixelBuffer = pixelBufferOut {
                CIContext().render(CIImage(cgImage: sampleImage), to: pixelBuffer)
                for (codecKind, vtCodec) in [(VideoCodecKind.hevc, kCMVideoCodecType_HEVC), (VideoCodecKind.h264, kCMVideoCodecType_H264)] {
                    var compOut: VTCompressionSession?
                    let status = VTCompressionSessionCreate(
                        allocator: kCFAllocatorDefault,
                        width: Int32(width),
                        height: Int32(height),
                        codecType: vtCodec,
                        encoderSpecification: [kVTVideoEncoderSpecification_EnableLowLatencyRateControl: true] as CFDictionary,
                        imageBufferAttributes: nil,
                        compressedDataAllocator: nil,
                        outputCallback: nil,
                        refcon: nil,
                        compressionSessionOut: &compOut
                    )
                    guard status == noErr, let comp = compOut else {
                        print("  \(codecKind.displayName): 创建失败 \(status)")
                        continue
                    }
                    VTSessionSetProperty(comp, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
                    VTSessionSetProperty(comp, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
                    VTSessionSetProperty(comp, key: kVTCompressionPropertyKey_AverageBitRate, value: NSNumber(value: 8_000_000))
                    VTCompressionSessionPrepareToEncodeFrames(comp)

                    let decoder = HardwareVideoDecoder()
                    var encodeMsList: [Double] = []
                    var decodeUsList: [UInt32] = []
                    var sizes: [Int] = []

                    for idx in 0..<20 {
                        let tStart = DispatchTime.now().uptimeNanoseconds
                        let pts = CMTime(value: CMTimeValue(idx * 16_666), timescale: 1_000_000)
                        var flags = VTEncodeInfoFlags()
                        let props: CFDictionary? = (idx == 0) ? ([kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary) : nil
                        _ = VTCompressionSessionEncodeFrame(comp, imageBuffer: pixelBuffer, presentationTimeStamp: pts, duration: .invalid, frameProperties: props, infoFlagsOut: &flags) { st, _, sbuf in
                            let encMs = Double(DispatchTime.now().uptimeNanoseconds - tStart) / 1_000_000.0
                            encodeMsList.append(encMs)
                            guard st == noErr, let sbuf = sbuf,
                                  let fmt = CMSampleBufferGetFormatDescription(sbuf),
                                  let bb = CMSampleBufferGetDataBuffer(sbuf) else { return }
                            let len = CMBlockBufferGetDataLength(bb)
                            sizes.append(len)
                            var raw = Data(count: len)
                            _ = raw.withUnsafeMutableBytes { ptr in
                                CMBlockBufferCopyDataBytes(bb, atOffset: 0, dataLength: len, destination: ptr.baseAddress!)
                            }
                            if idx == 0, let ps = try? VideoFormatUtilities.extractParameterSets(from: fmt, codec: codecKind) {
                                try? decoder.updateParameterSets(ps)
                            }
                            let framePayload = VideoFramePayload(
                                codec: codecKind,
                                frameSequenceNumber: UInt64(idx),
                                captureTimestampNanoseconds: tStart,
                                presentationTimestampMicroseconds: UInt64(idx * 16_666),
                                isKeyframe: idx == 0,
                                avccOrHvccData: raw
                            )
                            decoder.onDecodedFrame = { _, _, decUs, _ in
                                decodeUsList.append(decUs)
                            }
                            _ = try? decoder.decode(framePayload)
                        }
                        VTCompressionSessionCompleteFrames(comp, untilPresentationTimeStamp: pts)
                    }
                    VTCompressionSessionInvalidate(comp)
                    decoder.invalidate()

                    let avgEnc = encodeMsList.reduce(0, +) / Double(max(1, encodeMsList.count))
                    let avgDecMs = Double(decodeUsList.reduce(0, +)) / Double(max(1, decodeUsList.count)) / 1000.0
                    let idrBytes = sizes.first ?? 0
                    let pBytes = sizes.dropFirst().reduce(0, +) / max(1, sizes.count - 1)
                    print(String(format: "  %@ (%dx%d @8Mbps): avgEncode=%.2fms avgDecode=%.2fms keyframe=%dB avgPFrame=%dB",
                                 codecKind.displayName, width, height, avgEnc, avgDecMs, idrBytes, pBytes))
                }
            }
        }

        // 5. Bottom-edge Dock behavior test on active virtual display (using com.apple.dock PID for Chinese locale!)
        print("\n=== [实测 5] 虚拟屏底边唤出 macOS 原生 Dock 行为 ===")
        let dockPID = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first?.processIdentifier ?? -1
        if let vBounds = manager.currentBounds() {
            func findDockBars(in rect: CGRect) -> [[String: Any]] {
                let list = (CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]]) ?? []
                return list.filter { info in
                    let pid = (info[kCGWindowOwnerPID as String] as? Int32) ?? 0
                    guard pid == dockPID else { return false }
                    let layer = (info[kCGWindowLayer as String] as? Int) ?? 0
                    guard layer > 0, let bDict = info[kCGWindowBounds as String] as? NSDictionary else { return false }
                    var wRect = CGRect.zero
                    guard CGRectMakeWithDictionaryRepresentation(bDict, &wRect) else { return false }
                    return wRect.intersects(rect)
                }
            }
            let before = findDockBars(in: vBounds).count
            let basePt = CGPoint(x: vBounds.midX, y: vBounds.maxY - 1.0)
            for _ in 0..<28 {
                if let ev = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: basePt, mouseButton: .left) {
                    ev.setIntegerValueField(.mouseEventDeltaY, value: 25)
                    ev.post(tap: .cghidEventTap)
                }
                pumpAppLoop(0.05)
            }
            pumpAppLoop(0.25)
            let after = findDockBars(in: vBounds)
            if let dockImg = captureDisplay(activeCfg.displayIdentifier, pixelW: Int(activeCfg.pixelWidth), pixelH: Int(activeCfg.pixelHeight)) {
                savePNG(dockImg, name: "dock_bottom_push_full.png")
            }
            print("  Dock PID=\(dockPID) 虚拟屏 bounds=\(vBounds): 底边推指针前 Dock 栏数=\(before)，推指针后虚拟屏 Dock 栏数=\(after.count)")
            for d in after {
                print("    虚拟屏 Dock 栏: layer=\(d[kCGWindowLayer as String] ?? 0) bounds=\(d[kCGWindowBounds as String] ?? "")")
            }
        }

        // Switch existing active virtual display to 1x Non-HiDPI (526x1068 px=526x1068) & test 440x894 @1x
        print("\n=== [实测 2 续] 1x 非 HiDPI 模式清晰度截图对比 ===")
        let existingModes = VirtualDisplayManager.copyAllDisplayModes(displayID: activeCfg.displayIdentifier)
        let m526_1x = existingModes.first(where: { $0.width == 526 && $0.height == 1068 && $0.pixelWidth == 526 && $0.pixelHeight == 1068 })
        if let m1x = m526_1x {
            let err1x = CGDisplaySetDisplayMode(activeCfg.displayIdentifier, m1x, nil)
            pumpAppLoop(0.3)
            print("  1x 526x1068 (px=526x1068): usable=\(m1x.isUsableForDesktopGUI()) switchErr=\(err1x.rawValue)")
            if err1x == .success,
               let screen = NSScreen.screens.first(where: {
                   ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? UInt32) == activeCfg.displayIdentifier
               }) {
                let vf = screen.visibleFrame
                window.contentView = ClaritySampleView(
                    frame: NSRect(x: 0, y: 0, width: vf.width, height: 240),
                    subtitle: "1x Non-HiDPI: 526x1068 pt (526x1068 px, scale=\(screen.backingScaleFactor))"
                )
                window.setFrame(NSRect(x: vf.minX, y: vf.maxY - 260, width: vf.width, height: 260), display: true)
                window.orderFrontRegardless()
                pumpAppLoop(0.3)
                if let img1x = captureDisplay(activeCfg.displayIdentifier, pixelW: 526, pixelH: 1068) {
                    savePNG(img1x, name: "non_hidpi_1x_full.png")
                    if let crop1x = img1x.cropping(to: CGRect(x: 0, y: 28, width: min(440, img1x.width), height: min(220, img1x.height - 28))) {
                        savePNG(crop1x, name: "non_hidpi_1x_crop.png")
                    }
                    print("  已保存 1x 非 HiDPI 截图：\(img1x.width)x\(img1x.height) px, scale=\(screen.backingScaleFactor)")
                }
            }
        }
        manager.destroy()

        // 4. 120Hz check on dedicated handle
        print("\n=== [实测 4] 120Hz 虚拟显示器模式验证 ===")
        if let handle120 = PSVirtualDisplayHandle(
            name: "Koala120",
            vendorID: 0x5053,
            productID: 0x2120,
            serialNumber: 2120,
            maxPixelsWide: 1600,
            maxPixelsHigh: 3200,
            sizeInMillimeters: CGSize(width: 75, height: 155),
            queue: queue
        ) {
            let applied = handle120.applyHiDPI(true, modes: [
                PSVirtualDisplayModeSpec(width: 526, height: 1068, refreshRate: 120.0),
                PSVirtualDisplayModeSpec(width: 1052, height: 2136, refreshRate: 120.0)
            ])
            var modes120: [CGDisplayMode] = []
            for _ in 0..<20 {
                pumpAppLoop(0.04)
                modes120 = VirtualDisplayManager.copyAllDisplayModes(displayID: handle120.displayID)
                if !modes120.isEmpty { break }
            }
            if let hi120 = modes120.first(where: { $0.width == 526 && $0.height == 1068 && $0.pixelWidth == 1052 && $0.refreshRate >= 119.0 }) {
                let err120 = CGDisplaySetDisplayMode(handle120.displayID, hi120, nil)
                pumpAppLoop(0.1)
                print("  120Hz 2x HiDPI mode found: usable=\(hi120.isUsableForDesktopGUI()) switchErr=\(err120.rawValue)")
            }
            let cur120 = CGDisplayCopyDisplayMode(handle120.displayID)
            print("  120Hz applySettings=\(applied) CGDisplayCopyAllDisplayModes.count=\(modes120.count) activeMode=\(cur120?.width ?? 0)x\(cur120?.height ?? 0) px=\(cur120?.pixelWidth ?? 0)x\(cur120?.pixelHeight ?? 0) @\(cur120?.refreshRate ?? 0)Hz")
            handle120.invalidate()
        }

        if let restoreEv = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: savedMouse, mouseButton: .left) {
            restoreEv.post(tap: .cghidEventTap)
        }
        window.close()
        RunLoop.current.run(until: Date().addingTimeInterval(0.2))
    }
}
