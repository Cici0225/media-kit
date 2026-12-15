//
//  FrameInterpolator.swift
//  media_kit_video
//
//  PiliPlus 补帧增强（Frame Rate Conversion）。
//  基于 iOS 26 VideoToolbox VTLowLatencyFrameInterpolationConfiguration。
//  参考：SwiftPili VideoToolboxFrameInterpolationBackend（接口签名与调用模式）。
//
//  档位：目标帧率 60 / 120。
//  倍率自适应（dyadic）：
//    - 源 ~30fps → 60fps = 2×（插 1 帧，phase 0.5）
//    - 源 ~30fps → 120fps = 4×（插 3 帧，phase 0.25/0.5/0.75）
//    - 源 ~60fps → 120fps = 2×（插 1 帧）
//  输入为 TextureSW 产出的 kCVPixelFormatType_32BGRA 帧；失败一律回退直通。
//
//  注意：为避免把 iOS 26 专属类型作为存储属性导致类级可用性约束扩散，
//  VTFrameProcessor / VTLowLatencyFrameInterpolationConfiguration 以
//  AnyObject 持有，仅在 @available(iOS 26.0, *) 方法内转换与调用。
//

import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

/// 补帧配置（由 Dart 层通过 MethodChannel 下发）。
public struct FrameInterpolationConfiguration {
    /// 是否启用补帧
    public var enabled: Bool
    /// 目标帧率（60 或 120）
    public var targetFps: Double

    public init(enabled: Bool = false, targetFps: Double = 120) {
        self.enabled = enabled
        self.targetFps = targetFps
    }
}

/// 补帧处理器：缓存上一帧，按源帧率与目标帧率动态选择 2×/4× 插帧。
public final class FrameInterpolator {
    private var configuration = FrameInterpolationConfiguration()
    private var processor: AnyObject?          // VTFrameProcessor
    private var nativeConfiguration: AnyObject? // VTLowLatencyFrameInterpolationConfiguration
    private var outputPool: CVPixelBufferPool?
    private var previousBuffer: CVPixelBuffer?
    private var previousPTS: CMTime?
    private var width = 0
    private var height = 0
    private var level = 0  // 0 = 未初始化，1 = 2×，2 = 4×

    public init() {}

    public func setConfiguration(_ configuration: FrameInterpolationConfiguration) {
        self.configuration = configuration
        if !configuration.enabled {
            flush()
        }
    }

    /// 输入当前帧，返回按序呈现的帧序列（中间帧… + 当前帧）。
    /// 未启用 / 首帧 / 源帧率已达标 / 插帧失败时返回 `[buffer]`（直通）。
    public func process(_ buffer: CVPixelBuffer, pts: CMTime) -> [CVPixelBuffer] {
        let previous = previousBuffer
        let previousPTS = self.previousPTS
        self.previousBuffer = buffer
        self.previousPTS = pts

        guard configuration.enabled, let previous, let previousPTS else {
            return [buffer]
        }
        let interval = pts.seconds - previousPTS.seconds
        guard interval > 0 else {
            return [buffer]
        }
        let sourceFps = 1.0 / interval
        let ratio = configuration.targetFps / sourceFps
        guard ratio >= 1.5 else {
            return [buffer]
        }
        let newLevel: Int = ratio >= 3.5 ? 2 : 1

        if #available(iOS 26.0, *) {
            guard let frames = interpolate(
                previous: previous,
                previousPTS: previousPTS,
                current: buffer,
                currentPTS: pts,
                level: newLevel
            ) else {
                return [buffer]
            }
            return frames
        }
        return [buffer]
    }

    public func flush() {
        previousBuffer = nil
        previousPTS = nil
        if #available(iOS 26.0, *) {
            (processor as? VTFrameProcessor)?.endSession()
        }
        processor = nil
        nativeConfiguration = nil
        outputPool = nil
        level = 0
    }

    @available(iOS 26.0, *)
    private func ensureSession(for buffer: CVPixelBuffer, level: Int) throws -> VTFrameProcessor {
        if let existing = processor as? VTFrameProcessor,
           nativeConfiguration != nil,
           self.level == level {
            return existing
        }
        flush()
        let w = CVPixelBufferGetWidth(buffer)
        let h = CVPixelBufferGetHeight(buffer)
        guard let config = VTLowLatencyFrameInterpolationConfiguration(
            frameWidth: w,
            frameHeight: h,
            numberOfInterpolatedFrames: level
        ) else {
            throw NSError(
                domain: "FrameInterpolator",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "FRC configuration unavailable"]
            )
        }
        let processor = VTFrameProcessor()
        try processor.startSession(configuration: config)
        self.processor = processor
        self.nativeConfiguration = config
        self.width = w
        self.height = h
        self.level = level
        return processor
    }

    @available(iOS 26.0, *)
    private func interpolate(
        previous: CVPixelBuffer,
        previousPTS: CMTime,
        current: CVPixelBuffer,
        currentPTS: CMTime,
        level: Int
    ) -> [CVPixelBuffer]? {
        do {
            let processor = try ensureSession(for: current, level: level)
            guard let source = VTFrameProcessorFrame(
                buffer: current,
                presentationTimeStamp: currentPTS
            ), let previousFrame = VTFrameProcessorFrame(
                buffer: previous,
                presentationTimeStamp: previousPTS
            ) else {
                return nil
            }

            let phases: [Double] = level == 2 ? [0.25, 0.5, 0.75] : [0.5]
            let interval = currentPTS.seconds - previousPTS.seconds
            var destinations: [VTFrameProcessorFrame] = []
            var outputBuffers: [CVPixelBuffer] = []
            for phase in phases {
                let t = previousPTS.seconds + interval * phase
                let time = CMTime(seconds: t, preferredTimescale: 1_000_000_000)
                guard let out = allocateOutputBuffer(width: width, height: height),
                      let destination = VTFrameProcessorFrame(
                          buffer: out,
                          presentationTimeStamp: time
                      )
                else {
                    return nil
                }
                destinations.append(destination)
                outputBuffers.append(out)
            }

            guard let parameters = VTLowLatencyFrameInterpolationParameters(
                sourceFrame: source,
                previousFrame: previousFrame,
                interpolationPhase: phases.map { Float($0) },
                destinationFrames: destinations
            ) else {
                return nil
            }

            var processError: Error?
            let semaphore = DispatchSemaphore(value: 0)
            processor.process(parameters: parameters) { _, error in
                processError = error
                semaphore.signal()
            }
            semaphore.wait()
            if let error = processError {
                throw error
            }

            var result = outputBuffers
            result.append(current)
            return result
        } catch {
            return nil
        }
    }

    private func allocateOutputBuffer(width: Int, height: Int) -> CVPixelBuffer? {
        if outputPool == nil {
            let attrs: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:],
            ]
            var pool: CVPixelBufferPool?
            guard CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary, &pool) == kCVReturnSuccess,
                  let pool
            else {
                return nil
            }
            outputPool = pool
        }
        guard let pool = outputPool else { return nil }
        var buffer: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) == kCVReturnSuccess,
              let buffer
        else {
            return nil
        }
        return buffer
    }
}
