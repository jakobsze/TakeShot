import Foundation

/// The style settings AI apps can read and change, under their names in `StyleConfig`.
enum AIStyle {
    /// Numbers and their limits: the same as the editor's sliders.
    static let ranges: [String: ClosedRange<Double>] = [
        "backgroundBlur": 0...1, "padding": 0...0.3, "cornerRadius": 0...80, "insetPadding": 0...80, "insetAlpha": 0...1,
        "customWidth": 100...7680, "customHeight": 100...7680, "cropX": 0...0.95, "cropY": 0...0.95, "cropW": 0.05...1, "cropH": 0.05...1,
        "shadowIntensity": 0...1, "shadowAngle": 0...360, "shadowDistance": 0...80, "shadowBlur": 0...120,
        "cursorSize": 0.5...5, "cursorTilt": 0...1, "idleCursorDelay": 0.5...10, "clickSoundVolume": 0...1,
        "motionBlurCursor": 0...1, "motionBlurPan": 0...1, "motionBlurZoom": 0...1, "defaultZoom": 1.2...5, "followEdgeMargin": 0...0.45,
        "cameraRoundness": 0...1, "cameraSize": 0.1...0.6, "cameraCustomX": 0...1, "cameraCustomY": 0...1, "cameraScaleDuringZoom": 0.3...1.2,
        "cameraBackgroundBlur": 0...1, "cameraZoom": 1...2.5, "cameraShadow": 0...1, "cameraBorderWidth": 0...16,
        "shortcutsSize": 0.5...2.5, "captionsSize": 0.5...2.5, "captionBackgroundOpacity": 0...1, "captionOutline": 0...1, "captionOffset": 0...0.4,
        "logoSize": 0.04...0.4, "logoOpacity": 0...1, "introDuration": 0.5...15, "outroDuration": 0.5...15,
        "masterVolume": 0...2, "microphoneVolume": 0...2, "systemAudioVolume": 0...2, "backgroundMusicVolume": 0...1, "duckMusicBy": 3...30,
    ]

    static let choices: [String: [String]] = [
        // Pictures and videos from disk are chosen in the editor.
        "backgroundType": [BackgroundType.wallpaper, .gradient, .color].map(\.rawValue),
        "windowFrame": WindowFrameStyle.allCases.map(\.rawValue), "deviceFrame": DeviceFrame.allCases.filter { $0 != .custom }.map(\.rawValue),
        "aspectRatio": AspectRatioOption.allCases.map(\.rawValue), "cursorStyle": CursorStyle.allCases.map(\.rawValue),
        "clickEffect": ClickEffect.allCases.map(\.rawValue), "cameraCorner": CameraCorner.allCases.map(\.rawValue),
        "cameraAspect": CameraAspect.allCases.map(\.rawValue), "logoCorner": CameraCorner.allCases.filter { $0 != .custom }.map(\.rawValue),
        "captionWeight": CaptionWeight.allCases.map(\.rawValue), "captionVertical": CaptionVertical.allCases.map(\.rawValue),
        "captionHorizontal": CaptionHorizontal.allCases.map(\.rawValue), "captionHighlight": CaptionHighlight.allCases.map(\.rawValue),
        "captionAmount": CaptionAmount.allCases.map(\.rawValue), "captionAnimation": CaptionAnimation.allCases.map(\.rawValue),
    ]

    /// Files on the user's disk and exact card layouts stay in the editor.
    private static func isHidden(_ key: String) -> Bool {
        key.hasSuffix("Path") || key.hasSuffix("Placement") || ["customFrameName", "titleCardBackground", "cursorSpring", "zoomSpring"].contains(key)
    }

    static func values(_ style: StyleConfig) -> [String: Any] {
        let all = (try? JSONSerialization.jsonObject(with: JSONEncoder().encode(style))) as? [String: Any] ?? [:]
        return all.filter { !isHidden($0.key) }
    }

    static func describe(_ style: StyleConfig) -> [String: Any] {
        var result: [String: Any] = [
            "style": values(style), "choices": choices,
            "ranges": ranges.mapValues { [$0.lowerBound, $0.upperBound] },
            "presets": PresetStore.names(),
            "wallpapers": Wallpaper.collections.map { ["group": $0.title, "names": $0.wallpapers.map(\.name)] as [String: Any] },
            "notes": "Colours are hex such as FF4F00. padding is a fraction of the video. aspectRatio r9x16 is vertical; custom uses customWidth and customHeight. The intro and outro cards show when introTitle or outroTitle isn't empty, and add their length to the video. gradient.angle: 0 is left to right, 90 top to bottom.",
        ]
        if style.backgroundType == .wallpaper, let path = style.wallpaperPath { result["wallpaper"] = URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent }
        return result
    }

    static func apply(_ changes: [String: Any], to style: StyleConfig) throws -> StyleConfig {
        guard !changes.isEmpty else { return style }
        let known = values(style)
        var changes = changes
        for (key, value) in changes {
            guard let current = known[key] else { throw AIToolError("There is no setting “\(key)”. get_style lists them.") }
            if let allowed = choices[key] {
                guard let text = value as? String, allowed.contains(text) else { throw AIToolError("“\(key)” must be one of: \(allowed.joined(separator: ", ")).") }
            } else if let range = ranges[key] {
                guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(), range.contains(n.doubleValue) else {
                    throw AIToolError("“\(key)” must be a number from \(range.lowerBound) to \(range.upperBound).")
                }
                if key == "customWidth" || key == "customHeight" { changes[key] = n.intValue }
            } else if key.hasSuffix("Hex") {
                guard let text = value as? String, let hex = AIArguments.hex(text) else { throw AIToolError("“\(key)” must be a colour like FF4F00.") }
                changes[key] = hex
            } else if key == "gradient" {
                changes[key] = try gradient(value, style.gradient)
            } else if let n = current as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() {
                guard let v = value as? NSNumber, CFGetTypeID(v) == CFBooleanGetTypeID() else { throw AIToolError("“\(key)” must be true or false.") }
            } else if current is String {
                guard let text = value as? String, text.count <= 500 else { throw AIToolError("“\(key)” must be text.") }
            } else {
                throw AIToolError("“\(key)” can only be changed in the editor.")
            }
        }
        // A new colour or gradient is meant to be seen.
        if changes["backgroundType"] == nil {
            if changes["gradient"] != nil { changes["backgroundType"] = BackgroundType.gradient.rawValue }
            else if changes["backgroundColorHex"] != nil { changes["backgroundType"] = BackgroundType.color.rawValue }
        }
        var result = try LenientJSON.decode(StyleConfig.self, fromObject: changes, defaults: style)
        result.cropW = min(result.cropW, 1 - result.cropX)
        result.cropH = min(result.cropH, 1 - result.cropY)
        return result
    }

    private static func gradient(_ value: Any, _ now: GradientSpec) throws -> [String: Any] {
        guard let object = value as? [String: Any] else { throw AIToolError("“gradient” must be an object with startHex, endHex and angle.") }
        let a = AIArguments(object, allowed: ["startHex", "endHex", "angle"])
        try a.checkNames()
        return ["startHex": try a.hex("startHex") ?? now.startHex, "endHex": try a.hex("endHex") ?? now.endHex, "angle": try a.number("angle") ?? now.angle]
    }
}
