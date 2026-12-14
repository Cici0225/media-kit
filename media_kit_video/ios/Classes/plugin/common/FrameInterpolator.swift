//
//  FrameInterpolator.swift
//  media_kit_video
//
//  PiliPlus 补帧增强（Frame Rate Conversion）。
//  M1 骨架：直通（bypass），先打通 fork 依赖 + CI 编译链路。
//  M2 接入 iOS 26 VideoToolbox VTFrameRateConversionConfiguration 实际补帧。
//  参考：SwiftPili VideoToolboxFrameInterpolationBackend。
//

import CoreMedia
import CoreVideo
import Foundation

/// 补帧配置（由 Dart 层通过 MethodChannel 下发到原生层）。
public struct FrameInterpolationConfiguration {
    /// 是否启用补帧
    public var enabled: Bool = false
    /// 帧率倍率（2 = 2× 源帧率）
    public var multiplier: Int = 2

    public init(enabled: Bool = false, multiplier: Int = 2) {
        self.enabled = enabled
        self.multiplier = multiplier
    }
}

/// 补帧处理器。
/// 职责：缓存上一帧，用 VideoToolbox FRC 合成中间帧，以更高帧率输出。
/// M1：process 直通返回单帧；M2 实现真实插帧。
public final class FrameInterpolator {
    private var configuration = FrameInterpolationConfiguration()
    private var previousPixelBuffer: CVPixelBuffer?
    private var previousPTS: CMTime?

    public init() {}

    public func setConfiguration(_ configuration: FrameInterpolationConfiguration) {
        self.configuration = configuration
        if !configuration.enabled {
            flush()
        }
    }

    /// 输入当前帧，返回需要按序呈现的帧序列。
    /// M1：返回 [pixelBuffer]（直通）。
    /// M2：返回 [midpoint, pixelBuffer]（中间帧 + 当前帧）。
    public func process(_ pixelBuffer: CVPixelBuffer, pts: CMTime) -> [CVPixelBuffer] {
        defer {
            previousPixelBuffer = pixelBuffer
            previousPTS = pts
        }
        guard configuration.enabled else {
            return [pixelBuffer]
        }
        // M1 直通；M2 在此处调用 VTFrameRateConversionConfiguration 合成中间帧。
        return [pixelBuffer]
    }

    public func flush() {
        previousPixelBuffer = nil
        previousPTS = nil
    }
}
