import AppKit
import CoreGraphics
import Darwin

/// Pointer colors exposed by the Ventura Accessibility preference pane.
/// Ventura does not provide a public setter, so this uses the same ApplicationServices SPI
/// as the system preference pane. Calls are restricted to macOS 13 and verified by readback.
public struct PointerColorSnapshot: Codable, Equatable {
    public let isOverridden: Bool
    public let fillHex: String?
    public let outlineHex: String?

    public init(isOverridden: Bool, fillHex: String?, outlineHex: String?) {
        self.isOverridden = isOverridden
        self.fillHex = fillHex
        self.outlineHex = outlineHex
    }
}

public struct PointerColorStore {
    private typealias SetColor = @convention(c) (CGColor) -> Void
    private typealias CopyColor = @convention(c) () -> Unmanaged<CGColor>?
    private typealias SetOverride = @convention(c) (Bool) -> Void
    private typealias CopyOverride = @convention(c) () -> Bool

    private struct API {
        let handle: UnsafeMutableRawPointer
        let setFill: SetColor
        let setOutline: SetColor
        let copyFill: CopyColor
        let copyOutline: CopyColor
        let setOverride: SetOverride
        let copyOverride: CopyOverride

        init?() {
            guard ProcessInfo.processInfo.operatingSystemVersion.majorVersion == 13,
                  let handle = dlopen("/System/Library/Frameworks/ApplicationServices.framework/Versions/A/ApplicationServices", RTLD_NOW),
                  let setFill = dlsym(handle, "_AXInterfaceSetCursorColorFill"),
                  let setOutline = dlsym(handle, "_AXInterfaceSetCursorColorOutline"),
                  let copyFill = dlsym(handle, "_AXInterfaceCopyCursorColorFill"),
                  let copyOutline = dlsym(handle, "_AXInterfaceCopyCursorColorOutline"),
                  let setOverride = dlsym(handle, "_AXInterfaceSetCursorIsOverridden"),
                  let copyOverride = dlsym(handle, "_AXInterfaceCursorIsOverridden") else { return nil }
            self.handle = handle
            self.setFill = unsafeBitCast(setFill, to: SetColor.self)
            self.setOutline = unsafeBitCast(setOutline, to: SetColor.self)
            self.copyFill = unsafeBitCast(copyFill, to: CopyColor.self)
            self.copyOutline = unsafeBitCast(copyOutline, to: CopyColor.self)
            self.setOverride = unsafeBitCast(setOverride, to: SetOverride.self)
            self.copyOverride = unsafeBitCast(copyOverride, to: CopyOverride.self)
        }
    }

    private let api: API?

    public init() { api = API() }

    public var isAvailable: Bool { api != nil }

    public func current() -> PointerColorSnapshot? {
        guard let api else { return nil }
        let enabled = api.copyOverride()
        return PointerColorSnapshot(isOverridden: enabled,
                                    fillHex: enabled ? hex(api.copyFill()?.takeRetainedValue()) : nil,
                                    outlineHex: enabled ? hex(api.copyOutline()?.takeRetainedValue()) : nil)
    }

    public func apply(enabled: Bool, fillHex: String? = nil, outlineHex: String? = nil) throws {
        guard let api else {
            throw IconError.unavailable("Настройка цвета указателя доступна через системный API Ventura и отключена на этой версии macOS.")
        }
        let previous = current()
        do {
            guard enabled else {
                api.setOverride(false)
                guard api.copyOverride() == false else { throw IconError.changed }
                return
            }
            let old = previous
            let fill = try color(fillHex ?? old?.fillHex ?? "#000000")
            let outline = try color(outlineHex ?? old?.outlineHex ?? "#FFFFFF")
            api.setFill(fill)
            api.setOutline(outline)
            api.setOverride(true)
            guard let updated = current(), updated.isOverridden,
                  updated.fillHex == hex(fill), updated.outlineHex == hex(outline) else {
                throw IconError.changed
            }
        } catch {
            if let previous { try? write(previous, using: api) }
            throw error
        }
    }

    public func restore(_ snapshot: PointerColorSnapshot) throws {
        guard snapshot.isOverridden else {
            try apply(enabled: false)
            return
        }
        guard let fillHex = snapshot.fillHex, let outlineHex = snapshot.outlineHex else {
            throw IconError.changed
        }
        try apply(enabled: true, fillHex: fillHex, outlineHex: outlineHex)
    }

    private func color(_ hex: String) throws -> CGColor {
        let value = hex.hasPrefix("#") ? String(hex.dropFirst()) : hex
        guard value.count == 6, let raw = UInt32(value, radix: 16) else {
            throw IconError.unavailable("Цвет курсора должен быть в формате #RRGGBB.")
        }
        let red = CGFloat((raw >> 16) & 0xff) / 255
        let green = CGFloat((raw >> 8) & 0xff) / 255
        let blue = CGFloat(raw & 0xff) / 255
        return CGColor(colorSpace: CGColorSpaceCreateDeviceRGB(), components: [red, green, blue, 1])!
    }

    private func write(_ snapshot: PointerColorSnapshot, using api: API) throws {
        guard snapshot.isOverridden else {
            api.setOverride(false)
            return
        }
        guard let fillHex = snapshot.fillHex, let outlineHex = snapshot.outlineHex else { throw IconError.changed }
        api.setFill(try color(fillHex))
        api.setOutline(try color(outlineHex))
        api.setOverride(true)
    }

    private func hex(_ color: CGColor?) -> String? {
        guard let color, let converted = color.converted(to: CGColorSpaceCreateDeviceRGB(), intent: .relativeColorimetric, options: nil),
              let components = converted.components, components.count >= 3 else { return nil }
        let values = components.prefix(3).map { Int((min(1, max(0, $0)) * 255).rounded()) }
        return String(format: "#%02X%02X%02X", values[0], values[1], values[2])
    }
}
