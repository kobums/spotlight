import CoreGraphics
import Foundation

/// 내장 디스플레이 밝기 (비공개 DisplayServices).
///
/// 내장 화면은 DDC 대상이 아니라 시스템이 직접 다룬다. 밝기 키를 시스템에 넘기는 것만으로는
/// 어느 화면이 바뀔지 우리가 정할 수 없어, 포커스가 내장 화면에 있으면 여기서 직접 바꾼다.
enum BuiltInBrightness {
    private typealias CanChange = @convention(c) (CGDirectDisplayID) -> Bool
    private typealias GetBrightness = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32
    private typealias SetBrightness = @convention(c) (CGDirectDisplayID, Float) -> Int32

    private static let api: (canChange: CanChange, get: GetBrightness, set: SetBrightness)? = {
        guard let handle = dlopen(
                "/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_LAZY),
              let canChange = dlsym(handle, "DisplayServicesCanChangeBrightness"),
              let get = dlsym(handle, "DisplayServicesGetBrightness"),
              let set = dlsym(handle, "DisplayServicesSetBrightness") else { return nil }
        return (unsafeBitCast(canChange, to: CanChange.self),
                unsafeBitCast(get, to: GetBrightness.self),
                unsafeBitCast(set, to: SetBrightness.self))
    }()

    /// 현재 밝기에서 delta(%)만큼 바꾸고 적용된 값(0~100)을 돌려준다.
    /// API가 없거나 실패하면 nil — 호출자가 키를 시스템에 넘긴다.
    static func adjust(by delta: Int, display: CGDirectDisplayID) -> Int? {
        guard let api, api.canChange(display) else { return nil }
        var current: Float = 0
        guard api.get(display, &current) == 0 else { return nil }
        let value = max(0, min(1, current + Float(delta) / 100))
        guard api.set(display, value) == 0 else { return nil }
        return Int((value * 100).rounded())
    }
}
