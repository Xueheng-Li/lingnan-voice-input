import AppKit

/// `Voice2Text --render-ui-snapshots <dir>`: renders the real capsule / fallback-card view classes
/// offscreen (light + dark) to PNG files and exits with status 0. Checked at the very top of
/// `AppDelegate.main()`, so no status item, hotkey tap, recorder or Esc tap is ever created.
///
/// Offscreen caching draws behind-window vibrancy (`NSVisualEffectView`) as transparent, so every
/// snapshot sits on an opaque backdrop and gets a rounded "material substitute" fill behind the view.
@MainActor
enum UISnapshotRenderer {
    nonisolated static let flag = "--render-ui-snapshots"

    nonisolated static func outputDirectory(from arguments: [String]) -> URL? {
        guard let index = arguments.firstIndex(of: flag) else { return nil }
        let next = arguments.index(after: index)
        let path = next < arguments.endIndex ? arguments[next] : "ui-snapshots"
        return URL(fileURLWithPath: (path as NSString).expandingTildeInPath, isDirectory: true)
    }

    private struct Theme {
        let suffix: String
        let appearance: NSAppearance
        let backdrop: NSColor
        let material: NSColor
    }

    private static let themes: [Theme] = [
        Theme(suffix: "light", appearance: NSAppearance(named: .aqua)!,
              backdrop: NSColor(srgbRed: 0.88, green: 0.89, blue: 0.91, alpha: 1),
              material: NSColor(srgbRed: 0.97, green: 0.97, blue: 0.98, alpha: 1)),
        Theme(suffix: "dark", appearance: NSAppearance(named: .darkAqua)!,
              backdrop: NSColor(srgbRed: 0.11, green: 0.11, blue: 0.12, alpha: 1),
              material: NSColor(srgbRed: 0.20, green: 0.20, blue: 0.22, alpha: 1))
    ]

    /// (file stem, state, input RMS for the level meter)
    private static var capsuleStates: [(String, DictationCapsuleState, Float)] {
        let listening = CapsuleRecordingFace(activity: .listening, elapsedSeconds: 83, mode: .ai,
                                             onFallback: false, locked: false)
        var hybrid = listening
        hybrid.activity = .provisional
        hybrid.mode = .hybrid
        hybrid.onFallback = true
        hybrid.locked = true
        hybrid.elapsedSeconds = 12
        var slot = listening
        slot.activity = .slot(.transcribed(12))
        var withheld = listening
        withheld.activity = .slot(.withheld)
        var recovering = listening
        recovering.activity = .recovering
        var rawListening = listening
        rawListening.mode = .raw
        return [
            ("capsule_warming", .warming(slow: true), 0),
            ("capsule_warming_compact", .warming(slow: false), 0),
            ("capsule_recording_raw", .recording(rawListening), 0.05),
            ("capsule_recovering", .recording(recovering), 0),
            ("capsule_recognizing_public", .finishing(polishing: false, onFallback: true), 0),
            ("capsule_recording", .recording(listening), 0.06),
            ("capsule_recording_hybrid_locked_public", .recording(hybrid), 0.03),
            ("capsule_recognizing", .finishing(polishing: false, onFallback: false), 0),
            ("capsule_polishing", .finishing(polishing: true, onFallback: false), 0),
            ("capsule_slot_transcribed", .recording(slot), 0.04),
            ("capsule_slot_withheld", .recording(withheld), 0.04),
            ("capsule_done_copied", .terminal(.done(insertedChars: 36, copied: true, sent: false)), 0),
            ("capsule_cancelled", .terminal(.cancelled(keptChars: 12)), 0),
            ("capsule_failed", .terminal(.failed(.transcriptionFailed)), 0),
            ("capsule_partial", .terminal(.partial(insertedChars: 24, withheldSegments: 2, copied: true)), 0),
            ("capsule_empty", .terminal(.empty), 0)
        ]
    }

    private static var cardItems: [InsertFallbackItem] {
        let wechat = InsertionTarget(pid: 101, bundleId: "com.tencent.xinWeChat", displayName: "微信")
        let safari = InsertionTarget(pid: 102, bundleId: "com.apple.Safari", displayName: "Safari")
        return [
            InsertFallbackItem(text: "下周三下午三点在岭南堂开课题组会，请大家提前把进度表发到群里。",
                               reason: .targetChanged(from: wechat, to: safari)),
            InsertFallbackItem(text: "另外记得带上上次讨论的实验数据。",
                               reason: .targetChanged(from: wechat, to: safari))
        ]
    }

    private static var secureInputItem: InsertFallbackItem {
        InsertFallbackItem(text: "我的银行卡密码是多少来着，先记一下待会儿再改。", reason: .secureInput)
    }

    /// Enough text to pass 8 lines → the body scrolls.
    private static var longCardItems: [InsertFallbackItem] {
        let wechat = InsertionTarget(pid: 101, bundleId: "com.tencent.xinWeChat", displayName: "微信")
        let notes = InsertionTarget(pid: 103, bundleId: "com.apple.Notes", displayName: "备忘录")
        let texts = [
            "第一段：本周课题组例会改到周四上午十点，地点仍在岭南堂二楼会议室，请各位提前准备好进度汇报。",
            "第二段：汇报内容包括文献阅读、模型推导和实验设计三部分，每人控制在十分钟以内。",
            "第三段：上次讨论的问卷需要再改一版，重点是第二部分的情景描述，请负责的同学周三前发到群里。",
            "第四段：另外，下个月的学术会议投稿截止日期是十五号，有意向的同学尽快和我约时间讨论。"
        ]
        return texts.map { InsertFallbackItem(text: $0, reason: .targetChanged(from: wechat, to: notes)) }
    }

    static func run(outputDirectory: URL) -> Never {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        do {
            try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
        } catch {
            FileHandle.standardError.write("Cannot create \(outputDirectory.path): \(error)\n".data(using: .utf8)!)
            exit(1)
        }
        var written: [String] = []
        for theme in themes {
            for (stem, state, rms) in capsuleStates {
                let view = renderCapsule(state: state, rms: rms, theme: theme)
                if let url = write(view, appearance: theme.appearance, name: "\(stem)_\(theme.suffix).png", in: outputDirectory) {
                    written.append(url.lastPathComponent)
                }
            }
            let card = renderCard(items: cardItems, theme: theme)
            if let url = write(card, appearance: theme.appearance, name: "fallback_card_two_items_\(theme.suffix).png", in: outputDirectory) {
                written.append(url.lastPathComponent)
            }
            let single = renderCard(items: [cardItems[0]], theme: theme)
            if let url = write(single, appearance: theme.appearance, name: "fallback_card_single_\(theme.suffix).png", in: outputDirectory) {
                written.append(url.lastPathComponent)
            }
            let secure = renderCard(items: [secureInputItem], theme: theme)
            if let url = write(secure, appearance: theme.appearance, name: "fallback_card_secure_input_\(theme.suffix).png", in: outputDirectory) {
                written.append(url.lastPathComponent)
            }
            let long = renderCard(items: longCardItems, theme: theme)
            if let url = write(long, appearance: theme.appearance, name: "fallback_card_scrolling_\(theme.suffix).png", in: outputDirectory) {
                written.append(url.lastPathComponent)
            }

            // 「增强对比度」: opaque window background + 1 pt border instead of the material.
            DictationCapsuleView.increaseContrastOverride = true
            InsertFallbackCardView.increaseContrastOverride = true
            let listening = CapsuleRecordingFace(activity: .listening, elapsedSeconds: 83, mode: .ai,
                                                 onFallback: false, locked: false)
            let contrastCapsule = renderCapsule(state: .recording(listening), rms: 0.06, theme: theme, increaseContrast: true)
            if let url = write(contrastCapsule, appearance: theme.appearance, name: "capsule_recording_contrast_\(theme.suffix).png", in: outputDirectory) {
                written.append(url.lastPathComponent)
            }
            let contrastDone = renderCapsule(state: .terminal(.done(insertedChars: 36, copied: true, sent: false)), rms: 0, theme: theme, increaseContrast: true)
            if let url = write(contrastDone, appearance: theme.appearance, name: "capsule_done_contrast_\(theme.suffix).png", in: outputDirectory) {
                written.append(url.lastPathComponent)
            }
            let contrastCard = renderCard(items: cardItems, theme: theme, increaseContrast: true)
            if let url = write(contrastCard, appearance: theme.appearance, name: "fallback_card_contrast_\(theme.suffix).png", in: outputDirectory) {
                written.append(url.lastPathComponent)
            }
            DictationCapsuleView.increaseContrastOverride = nil
            InsertFallbackCardView.increaseContrastOverride = nil
        }
        print("[UISnapshot] wrote \(written.count) files to \(outputDirectory.path)")
        for name in written { print("  \(name)") }
        exit(0)
    }

    // MARK: - Composition

    private static let margin: CGFloat = 24

    private static func renderCapsule(state: DictationCapsuleState, rms: Float, theme: Theme, increaseContrast: Bool = false) -> NSView {
        let pad = DictationCapsuleView.shadowPad
        let capsule = DictationCapsuleView(frame: NSRect(x: 0, y: 0, width: 400, height: CapsuleStyle.height + pad * 2))
        capsule.appearance = theme.appearance
        var width: CGFloat = 0
        theme.appearance.performAsCurrentDrawingAppearance {
            width = capsule.apply(state, reduceMotion: true)
        }
        capsule.setFrameSize(NSSize(width: width + pad * 2, height: CapsuleStyle.height + pad * 2))
        capsule.layoutSubtreeIfNeeded()
        if rms > 0 { capsule.setInputLevel(rms) }

        let size = NSSize(width: capsule.frame.width + margin * 2, height: capsule.frame.height + margin * 2)
        let container = backdrop(size: size, theme: theme)
        let bodyFrame = NSRect(x: margin + pad, y: margin + pad, width: width, height: CapsuleStyle.height)
        if !increaseContrast {
            container.addSubview(materialSubstitute(frame: bodyFrame, radius: CapsuleStyle.cornerRadius, theme: theme))
        }
        capsule.setFrameOrigin(NSPoint(x: margin, y: margin))
        container.addSubview(capsule)
        // Increased contrast draws an opaque, non-vibrant body itself (state .inactive) — keep it.
        if !increaseContrast { flattenVibrancy(in: capsule) }
        container.layoutSubtreeIfNeeded()
        return container
    }

    private static func renderCard(items: [InsertFallbackItem], theme: Theme, increaseContrast: Bool = false) -> NSView {
        let card = InsertFallbackCardView(frame: NSRect(x: 0, y: 0, width: InsertFallbackCardView.width, height: 200))
        card.appearance = theme.appearance
        theme.appearance.performAsCurrentDrawingAppearance {
            card.configure(items: items)
            card.setCountdown(fraction: 0.65)
        }
        card.layoutSubtreeIfNeeded()
        let cardSize = card.fittingSize
        card.translatesAutoresizingMaskIntoConstraints = true
        card.setFrameSize(cardSize)
        let size = NSSize(width: cardSize.width + margin * 2, height: cardSize.height + margin * 2)
        let container = backdrop(size: size, theme: theme)
        let frame = NSRect(x: margin, y: margin, width: cardSize.width, height: cardSize.height)
        if !increaseContrast {
            container.addSubview(materialSubstitute(frame: frame, radius: 14, theme: theme))
        }
        card.setFrameOrigin(frame.origin)
        container.addSubview(card)
        if !increaseContrast { flattenVibrancy(in: card) }
        container.layoutSubtreeIfNeeded()
        return container
    }

    /// Behind-window vibrancy has nothing to sample offscreen; switch every effect view to in-window
    /// blending so it tints the opaque material substitute underneath instead of drawing flat gray.
    private static func flattenVibrancy(in view: NSView) {
        if let effect = view as? NSVisualEffectView {
            effect.blendingMode = .withinWindow
            effect.state = .active
        }
        for sub in view.subviews { flattenVibrancy(in: sub) }
    }

    private static func backdrop(size: NSSize, theme: Theme) -> NSView {
        let view = NSView(frame: NSRect(origin: .zero, size: size))
        view.appearance = theme.appearance
        view.wantsLayer = true
        view.layer?.backgroundColor = theme.backdrop.cgColor
        return view
    }

    private static func materialSubstitute(frame: NSRect, radius: CGFloat, theme: Theme) -> NSView {
        let view = NSView(frame: frame)
        view.wantsLayer = true
        view.layer?.cornerRadius = radius
        view.layer?.backgroundColor = theme.material.cgColor
        view.layer?.shadowColor = NSColor.black.cgColor
        view.layer?.shadowOpacity = 0.18
        view.layer?.shadowRadius = 6
        view.layer?.shadowOffset = CGSize(width: 0, height: -2)
        return view
    }

    // MARK: - Output (2x)

    private static func write(_ view: NSView, appearance: NSAppearance, name: String, in directory: URL) -> URL? {
        let scale: CGFloat = 2
        let bounds = view.bounds
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: Int(bounds.width * scale),
            pixelsHigh: Int(bounds.height * scale),
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else { return nil }
        rep.size = bounds.size
        appearance.performAsCurrentDrawingAppearance {
            view.displayIfNeeded()
            view.cacheDisplay(in: bounds, to: rep)
        }
        guard let data = rep.representation(using: .png, properties: [:]) else { return nil }
        let url = directory.appendingPathComponent(name)
        do {
            try data.write(to: url)
            return url
        } catch {
            FileHandle.standardError.write("Cannot write \(url.path): \(error)\n".data(using: .utf8)!)
            return nil
        }
    }
}
