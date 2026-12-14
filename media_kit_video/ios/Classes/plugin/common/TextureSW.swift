#if canImport(Flutter)
  import Flutter
#elseif canImport(FlutterMacOS)
  import FlutterMacOS
#endif
import CoreMedia

public class TextureSW: NSObject, FlutterTexture, ResizableTextureProtocol {
  public typealias UpdateCallback = () -> Void

  private let handle: OpaquePointer
  private let updateCallback: UpdateCallback
  private var renderContext: OpaquePointer?
  private var textureContexts = SwappableObjectManager<TextureSWContext>(
    objects: [],
    skipCheckArgs: true
  )

  // 补帧状态
  private var interpolationEnabled = false
  private var targetFps: Double = 120
  private let outputLock = NSLock()
  private var interpolatedQueue: [CVPixelBuffer] = []
  private var interpolator: FrameInterpolator?

  init(
    handle: OpaquePointer,
    updateCallback: @escaping UpdateCallback
  ) {
    self.handle = handle
    self.updateCallback = updateCallback

    super.init()

    DispatchQueue.main.async {
      self.initMPV()
    }
  }

  deinit {
    disposePixelBuffer()
    disposeMPV()
  }

  public func setFrameInterpolation(enabled: Bool, targetFps: Double) {
    outputLock.lock()
    interpolationEnabled = enabled
    self.targetFps = targetFps
    outputLock.unlock()
    if !enabled {
      flushInterpolation()
    }
  }

  public var pendingFrameCount: Int {
    outputLock.lock()
    defer { outputLock.unlock() }
    return interpolatedQueue.count + (textureContexts.current != nil ? 1 : 0)
  }

  public func copyPixelBuffer() -> Unmanaged<CVPixelBuffer>? {
    outputLock.lock()
    if !interpolatedQueue.isEmpty {
      let buffer = interpolatedQueue.removeFirst()
      outputLock.unlock()
      return Unmanaged.passRetained(buffer)
    }
    outputLock.unlock()

    let textureContext = textureContexts.current
    if textureContext == nil {
      return nil
    }

    return Unmanaged.passRetained(textureContext!.pixelBuffer)
  }

  private func flushInterpolation() {
    outputLock.lock()
    interpolatedQueue.removeAll()
    outputLock.unlock()
    interpolator?.flush()
  }

  private func initMPV() {
    let api = UnsafeMutableRawPointer(
      mutating: (MPV_RENDER_API_TYPE_SW as NSString).utf8String
    )
    var params: [mpv_render_param] = [
      mpv_render_param(type: MPV_RENDER_PARAM_API_TYPE, data: api),
      mpv_render_param(type: MPV_RENDER_PARAM_INVALID, data: nil),
    ]

    MPVHelpers.checkError(
      mpv_render_context_create(&renderContext, handle, &params)
    )

    mpv_render_context_set_update_callback(
      renderContext,
      { (ctx) in
        let that = unsafeBitCast(ctx, to: TextureSW.self)
        DispatchQueue.main.async {
          that.updateCallback()
        }
      },
      UnsafeMutableRawPointer(Unmanaged.passUnretained(self).toOpaque())
    )
  }

  private func disposeMPV() {
    mpv_render_context_set_update_callback(renderContext, nil, nil)
    mpv_render_context_free(renderContext)
  }

  public func resize(_ size: CGSize) {
    if size.width == 0 || size.height == 0 {
      return
    }

    NSLog("TextureSW: resize: \(size.width)x\(size.height)")
    createPixelBuffer(size)
  }

  private func createPixelBuffer(_ size: CGSize) {
    disposePixelBuffer()

    textureContexts.reinit(
      objects: [
        TextureSWContext(size: size),
        TextureSWContext(size: size),
        TextureSWContext(size: size),
      ],
      skipCheckArgs: true
    )
  }

  private func disposePixelBuffer() {
    textureContexts.reinit(objects: [], skipCheckArgs: true)
  }

  public func render(_ size: CGSize) {
    let textureContext = textureContexts.nextAvailable()
    if textureContext == nil {
      return
    }

    CVPixelBufferLockBaseAddress(
      textureContext!.pixelBuffer,
      CVPixelBufferLockFlags(rawValue: 0)
    )
    defer {
      CVPixelBufferUnlockBaseAddress(
        textureContext!.pixelBuffer,
        CVPixelBufferLockFlags(rawValue: 0)
      )
    }

    var ssize: [Int32] = [Int32(size.width), Int32(size.height)]
    let format: String = "bgr0"
    var pitch: Int = CVPixelBufferGetBytesPerRow(textureContext!.pixelBuffer)
    let buffer = CVPixelBufferGetBaseAddress(textureContext!.pixelBuffer)

    // pointers
    let ssizePtr = ssize.withUnsafeMutableBytes {
      $0.baseAddress?.assumingMemoryBound(to: Int32.self)
    }
    let formatPtr = UnsafeMutablePointer(
      mutating: (format as NSString).utf8String
    )
    let pitchPtr = withUnsafeMutablePointer(to: &pitch) { $0 }
    let bufferPtr = buffer!.assumingMemoryBound(to: UInt8.self)

    var params: [mpv_render_param] = [
      mpv_render_param(type: MPV_RENDER_PARAM_SW_SIZE, data: ssizePtr),
      mpv_render_param(type: MPV_RENDER_PARAM_SW_FORMAT, data: formatPtr),
      mpv_render_param(type: MPV_RENDER_PARAM_SW_STRIDE, data: pitchPtr),
      mpv_render_param(type: MPV_RENDER_PARAM_SW_POINTER, data: bufferPtr),
      mpv_render_param(type: MPV_RENDER_PARAM_INVALID, data: nil),
    ]

    mpv_render_context_render(renderContext, &params)

    // 补帧：中间帧入独立队列，当前帧（输入 buffer）走三缓冲
    if interpolationEnabled {
      if #available(iOS 26.0, *) {
        if interpolator == nil {
          interpolator = FrameInterpolator()
        }
        interpolator!.setConfiguration(
          FrameInterpolationConfiguration(enabled: true, targetFps: targetFps)
        )
        let ptsSeconds = MPVHelpers.getVideoPTS(handle)
        let pts = CMTime(seconds: ptsSeconds, preferredTimescale: 1_000_000_000)
        let frames = interpolator!.process(textureContext!.pixelBuffer, pts: pts)
        if frames.count > 1 {
          outputLock.lock()
          interpolatedQueue.append(contentsOf: frames.dropLast())
          outputLock.unlock()
        }
      }
    }

    textureContexts.pushAsReady(textureContext!)
  }
}
