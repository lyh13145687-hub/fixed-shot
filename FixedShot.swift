import AppKit
import Carbon
import ColorSync
import CoreGraphics
import CoreMedia
import Foundation
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers
import VideoToolbox

// MARK: - Models

struct Region: Codable, Equatable {
    var x: Int
    var y: Int
    var width: Int
    var height: Int
    var displayUUID: String? = nil

    var label: String { "\(width)×\(height) @ (\(x), \(y))" }
    var localRect: CGRect { CGRect(x: x, y: y, width: width, height: height) }
}

enum CaptureOutput: String, Codable, CaseIterable {
    case clipboard, folder, both

    var copies: Bool { self != .folder }
    var saves: Bool { self != .clipboard }

    var title: String {
        switch self {
        case .clipboard: return "复制到剪贴板"
        case .folder: return "保存为 PNG"
        case .both: return "复制并保存"
        }
    }
}

struct AppConfig: Codable {
    var region: Region? = nil
    var hotkey = "cmd+shift+2"
    var output = CaptureOutput.clipboard
    var saveDir: String? = nil

    private enum CodingKeys: String, CodingKey { case region, hotkey, output, saveDir }
    private enum LegacyKeys: String, CodingKey {
        case autoSave
        case pythonAutoSave = "auto_save"
        case pythonSaveDir = "save_dir"
    }

    init() {}

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let legacy = try decoder.container(keyedBy: LegacyKeys.self)
        region = try values.decodeIfPresent(Region.self, forKey: .region)
        hotkey = try values.decodeIfPresent(String.self, forKey: .hotkey) ?? hotkey
        saveDir = try values.decodeIfPresent(String.self, forKey: .saveDir)
            ?? legacy.decodeIfPresent(String.self, forKey: .pythonSaveDir)
        if saveDir?.isEmpty == true { saveDir = nil }

        if let savedOutput = try values.decodeIfPresent(CaptureOutput.self, forKey: .output) {
            output = savedOutput
        } else {
            let autoSave = try legacy.decodeIfPresent(Bool.self, forKey: .autoSave)
                ?? legacy.decodeIfPresent(Bool.self, forKey: .pythonAutoSave)
            if autoSave == true, saveDir != nil { output = .both }
        }
        if output.saves && saveDir == nil { output = .clipboard }
    }

    static var configURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".fixed_shot_config.json")
    }

    static func load() -> AppConfig {
        guard let data = try? Data(contentsOf: configURL),
              let obj = try? JSONDecoder().decode(AppConfig.self, from: data) else {
            return AppConfig()
        }
        return obj
    }

    func save() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(self).write(to: AppConfig.configURL, options: .atomic)
    }
}

// MARK: - Helpers

enum ScreenPermission {
    static var isGranted: Bool { CGPreflightScreenCaptureAccess() }

    static func openSettings() {
        let candidates = [
            "x-apple.systempreferences:com.apple.Settings.PrivacySecurity.extension?Privacy_ScreenCapture",
            "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture",
        ]
        for item in candidates {
            if let url = URL(string: item), NSWorkspace.shared.open(url) {
                return
            }
        }
    }
}

extension NSScreen {
    var displayID: CGDirectDisplayID? {
        (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }

    var displayUUID: String? {
        guard let displayID, let uuid = CGDisplayCreateUUIDFromDisplayID(displayID) else { return nil }
        return CFUUIDCreateString(nil, uuid.takeRetainedValue()) as String
    }
}

enum CaptureError: LocalizedError {
    case displayUnavailable, regionOutsideDisplay, wrongDisplay, frameUnavailable, frameTimedOut, pngEncoding

    var errorDescription: String? {
        switch self {
        case .displayUnavailable: return "原显示器当前不可用，请重新连接或重新框选"
        case .regionOutsideDisplay: return "原区域已超出屏幕范围，请重新框选"
        case .wrongDisplay: return "请在系统选择器中选中截图区域所在的显示器"
        case .frameUnavailable: return "没能读取屏幕画面，请再试一次"
        case .frameTimedOut: return "等待屏幕画面超时，请再试一次"
        case .pngEncoding: return "无法生成 PNG"
        }
    }
}

enum CaptureService {
    @MainActor
    static func displayID(for region: Region) throws -> CGDirectDisplayID {
        if let uuid = region.displayUUID {
            guard let id = NSScreen.screens.first(where: { $0.displayUUID == uuid })?.displayID else {
                throw CaptureError.displayUnavailable
            }
            return id
        }
        // 旧版仅存储显示器内坐标，按主屏坐标读取。
        return CGMainDisplayID()
    }

    static func matchesDisplay(_ filter: SCContentFilter, displayID: CGDirectDisplayID) -> Bool {
        guard filter.style == .display else { return false }
        if #available(macOS 15.2, *), !filter.includedDisplays.isEmpty {
            return filter.includedDisplays.count == 1 && filter.includedDisplays[0].displayID == displayID
        }
        return filter.contentRect == CGDisplayBounds(displayID)
    }

    @MainActor
    static func captureImage(_ region: Region, selectedDisplay: SCContentFilter? = nil) async throws -> CGImage {
        let displayID = try displayID(for: region)
        let displayBounds = CGDisplayBounds(displayID)
        let sourceRect = region.localRect
        let displayLocalBounds = CGRect(origin: .zero, size: displayBounds.size)
        guard !displayBounds.isEmpty else { throw CaptureError.displayUnavailable }
        guard region.width >= 2, region.height >= 2, displayLocalBounds.contains(sourceRect) else {
            throw CaptureError.regionOutsideDisplay
        }

        if let selectedDisplay {
            guard matchesDisplay(selectedDisplay, displayID: displayID) else { throw CaptureError.wrongDisplay }
            let config = streamConfiguration(for: sourceRect, filter: selectedDisplay)
            return try await captureSelectedDisplay(selectedDisplay, configuration: config)
        }

        // Quartz 的全局坐标与框选区域一样，以左上角为原点。
        if #available(macOS 15.2, *) {
            let screenRect = sourceRect.offsetBy(dx: displayBounds.minX, dy: displayBounds.minY)
            return try await SCScreenshotManager.captureImage(in: screenRect)
        }

        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first(where: { $0.displayID == displayID }) else {
            throw CaptureError.displayUnavailable
        }

        let filter = SCContentFilter(display: display, excludingWindows: [])
        let config = streamConfiguration(for: sourceRect, filter: filter)
        return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
    }

    private static func streamConfiguration(for sourceRect: CGRect, filter: SCContentFilter) -> SCStreamConfiguration {
        let config = SCStreamConfiguration()
        config.sourceRect = sourceRect
        config.showsCursor = false
        config.colorSpaceName = CGColorSpace.sRGB
        let scale = CGFloat(filter.pointPixelScale)
        config.width = Int((sourceRect.width * scale).rounded())
        config.height = Int((sourceRect.height * scale).rounded())
        return config
    }

    private static func captureSelectedDisplay(_ filter: SCContentFilter, configuration: SCStreamConfiguration) async throws -> CGImage {
        // SCScreenshotManager 使用系统级权限，SCStream 支持系统选择器授予的显示器权限。
        configuration.pixelFormat = kCVPixelFormatType_32BGRA
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: 10)
        configuration.queueDepth = 2

        let (frames, completion) = AsyncThrowingStream<CGImage, Error>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let receiver = ScreenshotFrameReceiver(completion: completion)
        let stream = SCStream(filter: filter, configuration: configuration, delegate: receiver)
        try stream.addStreamOutput(receiver, type: .screen, sampleHandlerQueue: .init(label: "local.fixedshot.frame"))
        try await stream.startCapture()

        let timeout = Task {
            try await Task.sleep(for: .seconds(5))
            completion.finish(throwing: CaptureError.frameTimedOut)
        }
        defer { timeout.cancel() }
        do {
            var iterator = frames.makeAsyncIterator()
            guard let image = try await iterator.next() else { throw CaptureError.frameUnavailable }
            try? await stream.stopCapture()
            return image
        } catch {
            try? await stream.stopCapture()
            throw error
        }
    }

    static func pngData(_ image: CGImage) throws -> Data {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else {
            throw CaptureError.pngEncoding
        }
        CGImageDestinationAddImage(dest, image, nil)
        guard CGImageDestinationFinalize(dest) else { throw CaptureError.pngEncoding }
        return data as Data
    }

    static func savePNG(_ data: Data, in directory: String) throws -> URL {
        let path = (directory as NSString).expandingTildeInPath
        let dir = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd_HHmmss_SSS"
        let stamp = formatter.string(from: Date())
        var fileURL = dir.appendingPathComponent("fixed_shot_\(stamp).png")
        var index = 1
        while FileManager.default.fileExists(atPath: fileURL.path) {
            fileURL = dir.appendingPathComponent("fixed_shot_\(stamp)_\(index).png")
            index += 1
        }

        try data.write(to: fileURL, options: .atomic)
        return fileURL
    }
}

private final class ScreenshotFrameReceiver: NSObject, SCStreamOutput, SCStreamDelegate {
    private let completion: AsyncThrowingStream<CGImage, Error>.Continuation
    private var receivedFrame = false

    init(completion: AsyncThrowingStream<CGImage, Error>.Continuation) {
        self.completion = completion
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard !receivedFrame, type == .screen, sampleBuffer.isValid,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
                  as? [[SCStreamFrameInfo: Any]],
              let status = attachments.first?[.status] as? Int,
              status == SCFrameStatus.complete.rawValue,
              let buffer = sampleBuffer.imageBuffer else { return }

        receivedFrame = true
        var image: CGImage?
        if VTCreateCGImageFromCVPixelBuffer(buffer, options: nil, imageOut: &image) == noErr, let image {
            completion.yield(image)
            completion.finish()
        } else {
            completion.finish(throwing: CaptureError.frameUnavailable)
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        completion.finish(throwing: error)
    }
}

// MARK: - Hotkey parsing / Carbon

struct ParsedHotkey {
    let keyCode: UInt32
    let modifiers: UInt32
}

enum HotkeyParser {
    static func parse(_ text: String) -> ParsedHotkey? {
        let parts = text.lowercased().split(separator: "+").map(String.init)
        guard !parts.isEmpty else { return nil }

        var modifiers: UInt32 = 0
        var keyName: String?

        for part in parts {
            switch part {
            case "cmd", "command": modifiers |= UInt32(cmdKey)
            case "shift": modifiers |= UInt32(shiftKey)
            case "alt", "option", "opt": modifiers |= UInt32(optionKey)
            case "ctrl", "control": modifiers |= UInt32(controlKey)
            default:
                guard keyName == nil else { return nil }
                keyName = part
            }
        }

        guard let keyName, modifiers != 0, let code = keyCode(for: keyName) else { return nil }
        return ParsedHotkey(keyCode: code, modifiers: modifiers)
    }

    static func keyCode(for name: String) -> UInt32? {
        let map: [String: Int] = [
            "a": kVK_ANSI_A, "b": kVK_ANSI_B, "c": kVK_ANSI_C, "d": kVK_ANSI_D,
            "e": kVK_ANSI_E, "f": kVK_ANSI_F, "g": kVK_ANSI_G, "h": kVK_ANSI_H,
            "i": kVK_ANSI_I, "j": kVK_ANSI_J, "k": kVK_ANSI_K, "l": kVK_ANSI_L,
            "m": kVK_ANSI_M, "n": kVK_ANSI_N, "o": kVK_ANSI_O, "p": kVK_ANSI_P,
            "q": kVK_ANSI_Q, "r": kVK_ANSI_R, "s": kVK_ANSI_S, "t": kVK_ANSI_T,
            "u": kVK_ANSI_U, "v": kVK_ANSI_V, "w": kVK_ANSI_W, "x": kVK_ANSI_X,
            "y": kVK_ANSI_Y, "z": kVK_ANSI_Z,
            "0": kVK_ANSI_0, "1": kVK_ANSI_1, "2": kVK_ANSI_2, "3": kVK_ANSI_3,
            "4": kVK_ANSI_4, "5": kVK_ANSI_5, "6": kVK_ANSI_6, "7": kVK_ANSI_7,
            "8": kVK_ANSI_8, "9": kVK_ANSI_9,
            "space": kVK_Space, "tab": kVK_Tab, "enter": kVK_Return, "return": kVK_Return,
            "esc": kVK_Escape, "escape": kVK_Escape,
            "f1": kVK_F1, "f2": kVK_F2, "f3": kVK_F3, "f4": kVK_F4,
            "f5": kVK_F5, "f6": kVK_F6, "f7": kVK_F7, "f8": kVK_F8,
            "f9": kVK_F9, "f10": kVK_F10, "f11": kVK_F11, "f12": kVK_F12,
        ]
        return map[name].map { UInt32($0) }
    }

    static func name(for keyCode: UInt16) -> String? {
        let pairs: [(Int, String)] = [
            (kVK_ANSI_A, "a"), (kVK_ANSI_B, "b"), (kVK_ANSI_C, "c"), (kVK_ANSI_D, "d"),
            (kVK_ANSI_E, "e"), (kVK_ANSI_F, "f"), (kVK_ANSI_G, "g"), (kVK_ANSI_H, "h"),
            (kVK_ANSI_I, "i"), (kVK_ANSI_J, "j"), (kVK_ANSI_K, "k"), (kVK_ANSI_L, "l"),
            (kVK_ANSI_M, "m"), (kVK_ANSI_N, "n"), (kVK_ANSI_O, "o"), (kVK_ANSI_P, "p"),
            (kVK_ANSI_Q, "q"), (kVK_ANSI_R, "r"), (kVK_ANSI_S, "s"), (kVK_ANSI_T, "t"),
            (kVK_ANSI_U, "u"), (kVK_ANSI_V, "v"), (kVK_ANSI_W, "w"), (kVK_ANSI_X, "x"),
            (kVK_ANSI_Y, "y"), (kVK_ANSI_Z, "z"),
            (kVK_ANSI_0, "0"), (kVK_ANSI_1, "1"), (kVK_ANSI_2, "2"), (kVK_ANSI_3, "3"),
            (kVK_ANSI_4, "4"), (kVK_ANSI_5, "5"), (kVK_ANSI_6, "6"), (kVK_ANSI_7, "7"),
            (kVK_ANSI_8, "8"), (kVK_ANSI_9, "9"),
            (kVK_Space, "space"), (kVK_Tab, "tab"), (kVK_Return, "enter"), (kVK_Escape, "esc"),
            (kVK_F1, "f1"), (kVK_F2, "f2"), (kVK_F3, "f3"), (kVK_F4, "f4"),
            (kVK_F5, "f5"), (kVK_F6, "f6"), (kVK_F7, "f7"), (kVK_F8, "f8"),
            (kVK_F9, "f9"), (kVK_F10, "f10"), (kVK_F11, "f11"), (kVK_F12, "f12"),
        ]
        return pairs.first { $0.0 == Int(keyCode) }?.1
    }
}

final class HotKeyCenter {
    static let shared = HotKeyCenter()
    private var hotKeyRef: EventHotKeyRef?
    private var handlerRef: EventHandlerRef?
    var onHotKey: (() -> Void)?

    func register(hotkey: String) -> Bool {
        unregister()
        guard let parsed = HotkeyParser.parse(hotkey) else { return false }

        let hotKeyID = EventHotKeyID(signature: OSType(0x46534854), id: 1) // 'FSHT'
        let status = RegisterEventHotKey(
            parsed.keyCode,
            parsed.modifiers,
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &hotKeyRef
        )
        guard status == noErr else { return false }

        var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let callback: EventHandlerUPP = { (_, event, userData) -> OSStatus in
            guard let userData else { return noErr }
            let center = Unmanaged<HotKeyCenter>.fromOpaque(userData).takeUnretainedValue()
            var hkID = EventHotKeyID()
            GetEventParameter(
                event,
                EventParamName(kEventParamDirectObject),
                EventParamType(typeEventHotKeyID),
                nil,
                MemoryLayout<EventHotKeyID>.size,
                nil,
                &hkID
            )
            if hkID.id == 1 {
                DispatchQueue.main.async { center.onHotKey?() }
            }
            return noErr
        }

        let handlerStatus = InstallEventHandler(
            GetApplicationEventTarget(),
            callback,
            1,
            &eventType,
            UnsafeMutableRawPointer(Unmanaged.passUnretained(self).toOpaque()),
            &handlerRef
        )
        guard handlerStatus == noErr else {
            unregister()
            return false
        }
        return true
    }

    func unregister() {
        if let hotKeyRef {
            UnregisterEventHotKey(hotKeyRef)
            self.hotKeyRef = nil
        }
        if let handlerRef {
            RemoveEventHandler(handlerRef)
            self.handlerRef = nil
        }
    }
}

// MARK: - Overlay

final class OverlayView: NSView {
    var onConfirm: ((Region) -> Void)?
    var onCancel: (() -> Void)?
    var onStart: (() -> Void)?
    private var start: CGPoint?
    private var current: CGPoint?

    override var acceptsFirstResponder: Bool { true }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .crosshair)
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeKey()
        window?.makeFirstResponder(self)
        onStart?()
        start = convert(event.locationInWindow, from: nil)
        current = start
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        current = convert(event.locationInWindow, from: nil)
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        current = convert(event.locationInWindow, from: nil)
        needsDisplay = true
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 36 || event.keyCode == 76 { // Return / Enter
            if let region = selectedRegion() {
                onConfirm?(region)
            }
        } else if event.keyCode == 53 { // Esc
            onCancel?()
        } else {
            super.keyDown(with: event)
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.clear.setFill()
        dirtyRect.fill(using: .copy)
        let shade = NSBezierPath(rect: bounds)
        if let selectedRect { shade.appendRect(selectedRect) }
        shade.windingRule = .evenOdd
        NSColor.black.withAlphaComponent(0.35).setFill()
        shade.fill()

        let tip = "拖拽框选截图区域  |  Enter 确认  |  Esc 取消" as NSString
        let attrs: [NSAttributedString.Key: Any] = [
            .foregroundColor: NSColor.white,
            .font: NSFont.boldSystemFont(ofSize: 18),
        ]
        let size = tip.size(withAttributes: attrs)
        tip.draw(
            at: CGPoint(x: (bounds.width - size.width) / 2, y: bounds.height - 64),
            withAttributes: attrs
        )

        guard let rect = selectedRect else { return }
        NSColor.controlAccentColor.setStroke()
        let path = NSBezierPath(rect: rect)
        path.lineWidth = 2
        path.stroke()
    }

    func clearSelection() {
        start = nil
        current = nil
        needsDisplay = true
    }

    private var selectedRect: CGRect? {
        guard let start, let current else { return nil }
        let dragRect = CGRect(
            x: min(start.x, current.x),
            y: min(start.y, current.y),
            width: abs(current.x - start.x),
            height: abs(current.y - start.y)
        )
        let rect = dragRect.integral.intersection(bounds)
        return rect.isEmpty ? nil : rect
    }

    private func selectedRegion() -> Region? {
        guard let rect = selectedRect, rect.width >= 2, rect.height >= 2 else { return nil }
        // AppKit 从左下计数，截图区域从左上计数。
        return Region(
            x: Int(rect.minX),
            y: Int(bounds.maxY - rect.maxY),
            width: Int(rect.width),
            height: Int(rect.height)
        )
    }
}

final class OverlayWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

// MARK: - Main Controller

@main
@MainActor
final class AppController: NSObject, NSApplicationDelegate {
    static func main() {
        let app = NSApplication.shared
        let delegate = AppController()
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        app.run()
    }

    private var config = AppConfig.load()
    private var window: NSWindow!
    private var regionLabel: NSTextField!
    private var hotkeyLabel: NSTextField!
    private var saveDirLabel: NSTextField!
    private var permissionLabel: NSTextField!
    private var permissionButton: NSButton!
    private var statusLabel: NSTextField!
    private var outputPicker: NSPopUpButton!
    private var overlays: [OverlayWindow] = []
    private var localMonitor: Any?
    private var isListening = false
    private var isCapturing = false
    private var directCaptureRejected = false
    private var selectedDisplay: SCContentFilter?
    private var pickerRequest: (displayID: CGDirectDisplayID, captureAfterSelection: Bool)?

    private var canCaptureDirectly: Bool { !directCaptureRejected && ScreenPermission.isGranted }

    func applicationDidFinishLaunching(_ notification: Notification) {
        buildMenu()
        buildUI()
        SCContentSharingPicker.shared.add(self)
        HotKeyCenter.shared.onHotKey = { [weak self] in self?.capture() }
        showSettingsWindow()
        updatePermissionUI()
        if config.region == nil {
            refreshLabels()
            DispatchQueue.main.async { self.selectRegion() }
        } else {
            startListening()
        }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        if permissionLabel != nil { updatePermissionUI() }
    }

    func applicationDidChangeScreenParameters(_ notification: Notification) {
        if !overlays.isEmpty { cancelRegionSelection() }
        updatePermissionUI()
    }

    func applicationWillTerminate(_ notification: Notification) {
        let picker = SCContentSharingPicker.shared
        picker.remove(self)
        if picker.isActive { picker.isActive = false }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if overlays.isEmpty { showSettingsWindow() }
        return false
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    private func buildMenu() {
        let menu = NSMenu()
        let appItem = NSMenuItem()
        menu.addItem(appItem)
        let appMenu = NSMenu(title: "固定位截图")
        let settingsItem = appMenu.addItem(withTitle: "系统录屏设置…", action: #selector(openPermissionSettings), keyEquivalent: "")
        settingsItem.target = self
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "隐藏固定位截图", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(withTitle: "退出固定位截图", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        NSApp.mainMenu = menu
    }

    private func buildUI() {
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 490, height: 354),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        win.title = "固定位截图"
        win.center()
        window = win

        guard let content = win.contentView else { return }

        func addRow(_ title: String, at y: CGFloat) -> NSTextField {
            content.addSubview(label(title, frame: NSRect(x: 24, y: y, width: 76, height: 22)))
            let value = label("", frame: NSRect(x: 106, y: y, width: 220, height: 22))
            value.lineBreakMode = .byTruncatingMiddle
            content.addSubview(value)
            return value
        }

        regionLabel = addRow("截图区域", at: 294)
        hotkeyLabel = addRow("全局快捷键", at: 255)
        saveDirLabel = addRow("保存文件夹", at: 216)
        permissionLabel = addRow("屏幕授权", at: 138)

        content.addSubview(button("框选区域", y: 294, action: #selector(selectRegion)))
        content.addSubview(button("设置快捷键", y: 255, action: #selector(setHotkey)))
        content.addSubview(button("选择文件夹", y: 216, action: #selector(chooseSaveDir)))
        permissionButton = button("选择截图屏幕", y: 138, action: #selector(chooseCaptureDisplay))
        content.addSubview(permissionButton)

        let outputLabel = label("截图后", frame: NSRect(x: 24, y: 177, width: 76, height: 22))
        content.addSubview(outputLabel)
        outputPicker = NSPopUpButton(frame: NSRect(x: 103, y: 175, width: 220, height: 27), pullsDown: false)
        outputPicker.setAccessibilityLabel("截图后")
        outputPicker.addItems(withTitles: CaptureOutput.allCases.map(\.title))
        outputPicker.target = self
        outputPicker.action = #selector(changeOutput)
        content.addSubview(outputPicker)

        let divider = NSBox(frame: NSRect(x: 24, y: 120, width: 442, height: 1))
        divider.boxType = .separator
        content.addSubview(divider)

        statusLabel = NSTextField(wrappingLabelWithString: "")
        statusLabel.frame = NSRect(x: 24, y: 60, width: 442, height: 46)
        statusLabel.font = .systemFont(ofSize: 12)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.maximumNumberOfLines = 3
        content.addSubview(statusLabel)
        content.addSubview(button("试截一张", y: 20, action: #selector(captureOnce)))
    }

    private func label(_ text: String, frame: NSRect) -> NSTextField {
        let field = NSTextField(labelWithString: text)
        field.frame = frame
        field.font = .systemFont(ofSize: 13)
        return field
    }

    private func button(_ title: String, y: CGFloat, action: Selector) -> NSButton {
        let button = NSButton(title: title, target: self, action: action)
        button.frame = NSRect(x: 332, y: y - 2, width: 134, height: 26)
        button.bezelStyle = .rounded
        return button
    }

    private func showSettingsWindow() {
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func refreshLabels() {
        regionLabel.stringValue = config.region?.label ?? "未设置"
        hotkeyLabel.stringValue = config.hotkey
        saveDirLabel.stringValue = config.saveDir.map { ($0 as NSString).abbreviatingWithTildeInPath } ?? "未选择"
        saveDirLabel.toolTip = config.saveDir
        outputPicker.selectItem(withTitle: config.output.title)

        if config.region == nil {
            statusLabel.stringValue = "拖拽框选一个固定区域，按回车确认。"
        } else if isListening {
            statusLabel.stringValue = "快捷键已启用。可最小化此窗口，在其他应用中截图。"
        } else {
            statusLabel.stringValue = "快捷键不可用，请选择新的组合。"
        }
    }

    private func saveConfig() {
        refreshLabels()
        do {
            try config.save()
        } catch {
            statusLabel.stringValue = "设置已在本次运行中生效，无法写入配置文件。\(error.localizedDescription)"
        }
    }

    @objc private func selectRegion() {
        guard !isCapturing, pickerRequest == nil, overlays.isEmpty, localMonitor == nil else { return }

        for screen in NSScreen.screens {
            guard let uuid = screen.displayUUID else { continue }
            let overlay = OverlayWindow(
                contentRect: screen.frame,
                styleMask: .borderless,
                backing: .buffered,
                defer: false
            )
            overlay.setFrame(screen.frame, display: false)
            overlay.isOpaque = false
            overlay.backgroundColor = .clear
            overlay.hasShadow = false
            overlay.level = .screenSaver
            overlay.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

            let view = OverlayView(frame: CGRect(origin: .zero, size: screen.frame.size))
            view.onStart = { [weak self, weak view] in
                for overlay in self?.overlays ?? [] {
                    guard let other = overlay.contentView as? OverlayView, other !== view else { continue }
                    other.clearSelection()
                }
            }
            view.onConfirm = { [weak self] region in
                var selection = region
                selection.displayUUID = uuid
                self?.finishRegionSelection(selection)
            }
            view.onCancel = { [weak self] in self?.cancelRegionSelection() }
            overlay.contentView = view
            overlays.append(overlay)
        }

        guard !overlays.isEmpty else {
            statusLabel.stringValue = "找不到可框选的显示器。"
            return
        }

        window.orderOut(nil)
        overlays.forEach { $0.orderFront(nil) }
        let keyOverlay = overlays.first { $0.frame.contains(NSEvent.mouseLocation) } ?? overlays[0]
        keyOverlay.makeKeyAndOrderFront(nil)
        keyOverlay.makeFirstResponder(keyOverlay.contentView)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func finishRegionSelection(_ region: Region) {
        closeOverlays()
        showSettingsWindow()
        config.region = region
        updatePermissionUI()
        if !isListening { startListening() }
        saveConfig()
    }

    private func cancelRegionSelection() {
        closeOverlays()
        showSettingsWindow()
        refreshLabels()
        statusLabel.stringValue = "已取消框选。"
    }

    private func closeOverlays() {
        overlays.forEach { $0.orderOut(nil) }
        overlays.removeAll()
    }

    private func pickSaveDir() -> String? {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.title = "选择截图保存文件夹"
        panel.prompt = "选择"
        if let directory = config.saveDir {
            let path = (directory as NSString).expandingTildeInPath
            panel.directoryURL = URL(fileURLWithPath: path, isDirectory: true)
        }
        return panel.runModal() == .OK ? panel.url?.path : nil
    }

    @objc private func chooseSaveDir() {
        guard let directory = pickSaveDir() else { return }
        config.saveDir = directory
        if config.output == .clipboard { config.output = .both }
        saveConfig()
    }

    @objc private func changeOutput() {
        let index = outputPicker.indexOfSelectedItem
        guard CaptureOutput.allCases.indices.contains(index) else { return }
        let output = CaptureOutput.allCases[index]
        if output.saves && config.saveDir == nil {
            guard let directory = pickSaveDir() else {
                outputPicker.selectItem(withTitle: config.output.title)
                return
            }
            config.saveDir = directory
        }
        config.output = output
        saveConfig()
    }

    @objc private func setHotkey() {
        guard !isCapturing, localMonitor == nil else { return }
        isListening = false
        HotKeyCenter.shared.unregister()
        statusLabel.stringValue = "请按下新的快捷键组合，按 Esc 取消。"

        localMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            if event.keyCode == UInt16(kVK_Escape) {
                self.finishHotkeyRecording(nil)
                return nil
            }

            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            var parts: [String] = []
            if flags.contains(.command) { parts.append("cmd") }
            if flags.contains(.control) { parts.append("ctrl") }
            if flags.contains(.option) { parts.append("alt") }
            if flags.contains(.shift) { parts.append("shift") }
            if !parts.isEmpty, let key = HotkeyParser.name(for: event.keyCode) {
                parts.append(key)
                self.finishHotkeyRecording(parts.joined(separator: "+"))
            }
            return nil
        }
    }

    private func finishHotkeyRecording(_ hotkey: String?) {
        if let localMonitor { NSEvent.removeMonitor(localMonitor) }
        localMonitor = nil
        guard let hotkey else {
            startListening()
            return
        }
        guard HotKeyCenter.shared.register(hotkey: hotkey) else {
            startListening()
            statusLabel.stringValue = isListening
                ? "这组快捷键不可用，已恢复原快捷键。"
                : "这组快捷键不可用，请换一组。"
            return
        }
        isListening = true
        config.hotkey = hotkey
        saveConfig()
    }

    private func startListening() {
        isListening = HotKeyCenter.shared.register(hotkey: config.hotkey)
        refreshLabels()
    }

    private func updatePermissionUI() {
        if let selectedDisplay, let region = config.region,
           let displayID = try? CaptureService.displayID(for: region),
           CaptureService.matchesDisplay(selectedDisplay, displayID: displayID) {
            permissionLabel.stringValue = "当前屏幕已授权"
        } else {
            selectedDisplay = nil
            permissionLabel.stringValue = canCaptureDirectly ? "系统录屏已授权" : "请通过系统选择屏幕"
        }
        permissionButton.isEnabled = pickerRequest == nil
    }

    @objc private func openPermissionSettings() {
        directCaptureRejected = false
        ScreenPermission.openSettings()
    }

    @objc private func chooseCaptureDisplay() {
        presentDisplayPicker(captureAfterSelection: false)
    }

    private func presentDisplayPicker(captureAfterSelection: Bool) {
        guard !isCapturing, pickerRequest == nil, overlays.isEmpty, localMonitor == nil else { return }
        guard let region = config.region else {
            statusLabel.stringValue = "请先框选截图区域。"
            return
        }
        let displayID: CGDirectDisplayID
        do {
            displayID = try CaptureService.displayID(for: region)
        } catch {
            statusLabel.stringValue = error.localizedDescription
            return
        }

        let name = NSScreen.screens.first(where: { $0.displayID == displayID })?.localizedName ?? "截图区域所在的显示器"
        pickerRequest = (displayID, captureAfterSelection)
        statusLabel.stringValue = "请在 macOS 选择\(name)，然后确认共享屏幕。"
        updatePermissionUI()
        var configuration = SCContentSharingPickerConfiguration()
        configuration.allowedPickerModes = [.singleDisplay]
        configuration.allowsChangingSelectedContent = false
        let picker = SCContentSharingPicker.shared
        picker.defaultConfiguration = configuration
        picker.isActive = true
        picker.present(using: .display)
    }

    private func finishDisplayPicker(_ result: Result<SCContentFilter?, Error>) {
        guard let request = pickerRequest else { return }
        pickerRequest = nil
        updatePermissionUI()

        switch result {
        case .failure(let error):
            statusLabel.stringValue = "无法授权屏幕。\(error.localizedDescription)"
        case .success(nil):
            statusLabel.stringValue = "已取消选择屏幕。"
        case .success(let filter?):
            guard CaptureService.matchesDisplay(filter, displayID: request.displayID) else {
                statusLabel.stringValue = CaptureError.wrongDisplay.localizedDescription
                return
            }
            selectedDisplay = filter
            updatePermissionUI()
            statusLabel.stringValue = "屏幕已授权。按 \(config.hotkey) 截图。"
            if request.captureAfterSelection { capture(hideSettings: true) }
        }
    }

    @objc private func captureOnce() {
        capture(hideSettings: true)
    }

    private func capture(hideSettings: Bool = false) {
        guard !isCapturing, pickerRequest == nil, overlays.isEmpty, localMonitor == nil, NSApp.modalWindow == nil else { return }
        guard let region = config.region else {
            statusLabel.stringValue = "请先框选要截取的区域。"
            return
        }
        updatePermissionUI()
        let filter = selectedDisplay
        guard filter != nil || canCaptureDirectly else {
            if hideSettings {
                presentDisplayPicker(captureAfterSelection: true)
            } else {
                showSettingsWindow()
                statusLabel.stringValue = "请点击「选择截图屏幕」，在系统窗口确认一次。"
            }
            return
        }

        let output = config.output
        let directory = config.saveDir
        isCapturing = true
        statusLabel.stringValue = "正在截图…"
        if hideSettings { NSApp.hide(nil) }

        Task { @MainActor in
            defer {
                isCapturing = false
                if hideSettings && NSApp.isHidden { NSApp.unhide(nil) }
            }

            do {
                if hideSettings { try await Task.sleep(for: .milliseconds(250)) }
                let image = try await CaptureService.captureImage(region, selectedDisplay: filter)
                let png = try await Task.detached(priority: .userInitiated) {
                    try CaptureService.pngData(image)
                }.value

                var results: [String] = []
                var failures: [String] = []
                if output.copies {
                    let item = NSPasteboardItem()
                    if item.setData(png, forType: .png) {
                        NSPasteboard.general.clearContents()
                        if NSPasteboard.general.writeObjects([item]) {
                            results.append("已复制到剪贴板")
                        } else {
                            failures.append("无法写入剪贴板")
                        }
                    } else {
                        failures.append("无法生成剪贴板图片")
                    }
                }
                if output.saves, let directory {
                    do {
                        let saved = try await Task.detached(priority: .userInitiated) {
                            try CaptureService.savePNG(png, in: directory)
                        }.value
                        results.append("已保存 \(saved.lastPathComponent)")
                    } catch {
                        failures.append("保存失败，请检查文件夹及写入权限")
                    }
                }

                statusLabel.stringValue = (results + failures).joined(separator: "。")
                if failures.isEmpty {
                    NSSound(named: "Tink")?.play()
                } else {
                    NSSound.beep()
                }
            } catch {
                let streamError = (error as? SCStreamError)?.code
                let refused = streamError == .userDeclined || streamError == .missingEntitlements
                if filter == nil && (refused || !ScreenPermission.isGranted) {
                    directCaptureRejected = true
                    updatePermissionUI()
                    statusLabel.stringValue = "macOS 拒绝了系统录屏权限。请点击「选择截图屏幕」为当前应用授权。"
                } else if filter != nil && (refused || streamError == .userStopped) {
                    selectedDisplay = nil
                    updatePermissionUI()
                    statusLabel.stringValue = "屏幕授权已结束，请重新选择截图屏幕。"
                } else {
                    statusLabel.stringValue = "截图失败。\(error.localizedDescription)"
                }
                NSSound.beep()
            }
        }
    }
}

extension AppController: SCContentSharingPickerObserver {
    nonisolated func contentSharingPicker(_ picker: SCContentSharingPicker, didCancelFor stream: SCStream?) {
        guard stream == nil else { return }
        Task { @MainActor in finishDisplayPicker(.success(nil)) }
    }

    nonisolated func contentSharingPicker(_ picker: SCContentSharingPicker, didUpdateWith filter: SCContentFilter, for stream: SCStream?) {
        guard stream == nil else { return }
        Task { @MainActor in finishDisplayPicker(.success(filter)) }
    }

    nonisolated func contentSharingPickerStartDidFailWithError(_ error: Error) {
        Task { @MainActor in finishDisplayPicker(.failure(error)) }
    }
}
