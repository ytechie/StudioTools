import AppKit
import CoreGraphics
import Foundation
import StudioToolsCore

enum BrightnessError: Error { case unavailable, failed(Int32) }

/// Reads/writes panel brightness through the system DisplayServices framework,
/// loaded at runtime. If it is unavailable, brightness features are disabled.
final class DisplayServicesBrightness: BrightnessSystem {
    private typealias GetFn = @convention(c) (UInt32, UnsafeMutablePointer<Float>) -> Int32
    private typealias SetFn = @convention(c) (UInt32, Float) -> Int32
    private typealias CanFn = @convention(c) (UInt32) -> Bool
    private typealias BoolOutFn = @convention(c) (UInt32, UnsafeMutablePointer<DarwinBoolean>) -> Int32

    private let getFn: GetFn?
    private let setFn: SetFn?
    private let canFn: CanFn?
    private let alcFn: BoolOutFn?

    init() {
        let handle = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_LAZY)
        func sym<T>(_ name: String, _: T.Type) -> T? {
            guard let handle, let p = dlsym(handle, name) else { return nil }
            return unsafeBitCast(p, to: T.self)
        }
        getFn = sym("DisplayServicesGetBrightness", GetFn.self)
        setFn = sym("DisplayServicesSetBrightness", SetFn.self)
        canFn = sym("DisplayServicesCanChangeBrightness", CanFn.self)
        alcFn = sym("DisplayServicesAmbientLightCompensationEnabled", BoolOutFn.self)
    }

    var isAvailable: Bool { getFn != nil && setFn != nil }

    func displays() -> [DisplayInfo] {
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetOnlineDisplayList(count, &ids, &count) == .success else { return [] }
        let names: [CGDirectDisplayID: String] = Dictionary(NSScreen.screens.compactMap { s in
            (s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber).map { ($0.uint32Value, s.localizedName) }
        }, uniquingKeysWith: { a, _ in a })
        return ids.prefix(Int(count)).map { id in
            DisplayInfo(
                key: DisplayKey(vendor: CGDisplayVendorNumber(id), model: CGDisplayModelNumber(id), serial: CGDisplaySerialNumber(id)),
                runtimeID: id,
                name: names[id] ?? "Display \(id)",
                originX: Double(CGDisplayBounds(id).minX),
                isBuiltin: CGDisplayIsBuiltin(id) != 0,
                canChangeBrightness: isAvailable && (canFn?(id) ?? true)
            )
        }
    }

    func brightness(runtimeID: UInt32) -> Double? {
        guard let getFn else { return nil }
        var v: Float = -1
        guard getFn(runtimeID, &v) == 0, (0...1).contains(v) else { return nil }
        return Double(v)
    }

    func setBrightness(_ value: Double, runtimeID: UInt32) throws {
        guard let setFn else { throw BrightnessError.unavailable }
        let status = setFn(runtimeID, Float(min(max(value, 0), 1)))
        guard status == 0 else { throw BrightnessError.failed(status) }
    }

    func autoBrightnessEnabled(runtimeID: UInt32) -> Bool? {
        guard let alcFn else { return nil }
        var v: DarwinBoolean = false
        return alcFn(runtimeID, &v) == 0 ? v.boolValue : nil
    }
}
