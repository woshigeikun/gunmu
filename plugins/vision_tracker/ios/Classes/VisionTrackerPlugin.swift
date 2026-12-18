import Flutter
import UIKit
import Vision
import CoreGraphics
import CoreImage
import CoreML
import CoreMedia
import ReplayKit
import AVFoundation

/// 原生相机帧的 Flutter 纹理:把一个 CVPixelBuffer 交给 Flutter 直接显示。
/// 这是"自己拥有相机管线"的第一步 —— 有了它,帧在**任何时刻**(包括录像中)
/// 都能拿到,不必再用 ReplayKit 抓屏。
public class CameraPreviewTexture: NSObject, FlutterTexture {
  var latest: CVPixelBuffer?
  public func copyPixelBuffer() -> Unmanaged<CVPixelBuffer>? {
    guard let b = latest else { return nil }
    return Unmanaged.passRetained(b)
  }
}
#if canImport(onnxruntime_objc)
import onnxruntime_objc
#endif

/// 用 iOS Vision 框架跟踪一个框选目标。
///
/// 为什么交给系统做:Vision 的 VNTrackObjectRequest 是苹果硬件/系统级实现,
/// 自带尺度与外观模型的自适应,比手写的 SAD 块匹配稳得多,而且不增加任何
/// 第三方依赖(只要 iOS 13+)。
///
/// 坐标系注意:Vision 的 boundingBox 是**归一化且原点在左下角**,
/// 而入参给出的框是"跟踪帧像素、原点左上角",两边要互相换算。
/// 两个重负载开关:出问题时可以单独恢复,而不用翻代码
/// (视觉跟踪 + 背景光流都已停用 —— 用户反馈发烫,且收益不达预期)
let kLiveVisionOn = false
let kLiveFlowOn = false

public class VisionTrackerPlugin: NSObject, FlutterPlugin,
  AVCaptureVideoDataOutputSampleBufferDelegate
{
  // ── 原生相机源 ──
  private var camSession: AVCaptureSession?
  private var camOut: AVCaptureVideoDataOutput?
  private var camTex: CameraPreviewTexture?
  private var camTexId: Int64 = -1
  private var texRegistry: FlutterTextureRegistry?
  private let camQueue = DispatchQueue(label: "cam.frames")
  /// 原生相机模式下的 YOLO 节流
  private var nativeYoloLast: CFAbsoluteTime = 0

  public static func register(with registrar: FlutterPluginRegistrar) {
    let channel = FlutterMethodChannel(
      name: "vision_tracker", binaryMessenger: registrar.messenger())
    let instance = VisionTrackerPlugin()
    registrar.addMethodCallDelegate(instance, channel: channel)
    instance.texRegistry = registrar.textures()

    // 实时跟踪的事件通道:只回传**框坐标**(每帧 4~5 个数),
    // 不传图像 —— 抓屏一帧 1170×2532 约 3MB,传图像平台通道撑不住。
    let live = FlutterEventChannel(
      name: "vision_tracker/live", binaryMessenger: registrar.messenger())
    live.setStreamHandler(LiveTrackerStreamHandler(plugin: instance))
  }

  public func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "trackGray":
      handleTrack(call, result: result)
    case "detectTargets":
      handleDetect(call, result: result)
    case "probeReplay":
      handleProbeReplay(result: result)
    case "startLiveTracking":
      handleStartLive(call, result: result)
    case "stopLiveTracking":
      stopLive()
      result(nil)
    case "updateLiveBox":
      handleUpdateLiveBox(call, result: result)
    case "listYoloModels":
      result(listYoloModels())
    case "loadYoloModel":
      result(loadYoloModel(call))
    case "detectYolo":
      handleDetectYolo(call, result: result)
    case "perfInfo":
      result(perfInfo())
    case "deviceInfo":
      var u = utsname()
      uname(&u)
      let model = withUnsafePointer(to: &u.machine) {
        $0.withMemoryRebound(to: CChar.self, capacity: 1) { String(cString: $0) }
      }
      result([
        "model": model,
        "system": UIDevice.current.systemName,
        "version": UIDevice.current.systemVersion,
      ])
    case "startCamera":
      handleStartCamera(call, result: result)
    case "stopCamera":
      handleStopCamera()
      result(nil)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  // ─────────────── 原生相机源(自建管线)───────────────

  /// 启动自带相机会话,返回 Flutter 纹理 id(失败 -1)。
  /// 关键:用 AVCaptureVideoDataOutput 而不是 MovieFileOutput ——
  /// 这样**任何时刻**(含录制中)都能拿到帧,不再需要 ReplayKit 抓屏,
  /// 这也是抖音式实时特效的基础。
  private func handleStartCamera(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    if camSession != nil {
      result(Int(camTexId))
      return
    }
    guard let dev = AVCaptureDevice.default(
      .builtInWideAngleCamera, for: .video, position: .back)
    else {
      result(-1)
      return
    }
    let s = AVCaptureSession()
    // 采集用 1080p:这一步的分辨率将来就是录像分辨率,不能按"预览够用"来选。
    // 预览与 YOLO 在下游各自缩放(用 hd1280x720 会让成品也被限在 720p)。
    s.sessionPreset = .hd1920x1080
    do {
      let input = try AVCaptureDeviceInput(device: dev)
      guard s.canAddInput(input) else {
        result(-1)
        return
      }
      s.addInput(input)
      let out = AVCaptureVideoDataOutput()
      out.videoSettings = [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
      ]
      out.alwaysDiscardsLateVideoFrames = true
      out.setSampleBufferDelegate(self, queue: camQueue)
      guard s.canAddOutput(out) else {
        result(-1)
        return
      }
      s.addOutput(out)
      // 竖屏取景:让输出帧本身就是竖向,预览与坐标都少一层换算
      if let conn = out.connection(with: .video), conn.isVideoOrientationSupported {
        conn.videoOrientation = .portrait
      }
      let tex = CameraPreviewTexture()
      let tid = texRegistry?.register(tex) ?? -1
      camTex = tex
      camTexId = Int64(tid)
      camOut = out
      s.startRunning()
      camSession = s
      nativeYoloLast = 0
      result(Int(tid))
    } catch {
      result(-1)
    }
  }

  private func handleStopCamera() {
    camSession?.stopRunning()
    camSession = nil
    camOut = nil
    if camTexId >= 0 {
      texRegistry?.unregisterTexture(camTexId)
    }
    camTexId = -1
    camTex = nil
  }

  /// 每帧回调:刷新预览纹理 + 在**相机帧**上跑 YOLO(构图与训练一致)。
  public func captureOutput(
    _ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
    from connection: AVCaptureConnection
  ) {
    guard let px = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
    camTex?.latest = px
    if camTexId >= 0 {
      texRegistry?.textureFrameAvailable(camTexId)
    }
    // YOLO:约 12fps。坐标是**帧归一化**(整帧就是预览图),
    // Dart 侧直接用 _imageRectToScreen 换算即可。
    let now = CFAbsoluteTimeGetCurrent()
    guard yoloModel != nil, now - nativeYoloLast > 0.08 else { return }
    nativeYoloLast = now
    guard let cg = downscaled(px, targetW: 640) else { return }
    let dets = runYolo(on: cg)
    var flat: [Double] = []
    for d in dets {
      flat.append(contentsOf: [
        Double(d.box.minX), Double(d.box.minY),
        Double(d.box.width), Double(d.box.height),
        d.score, Double(d.cls),
      ])
    }
    DispatchQueue.main.async { [weak self] in
      self?.liveSink?(["ydet": flat])
    }
  }

  // ─────────────── YOLO(可导入模型)───────────────

  private var yoloModel: VNCoreMLModel?
  /// ONNX Runtime 路径(同一份 .onnx 也能在 iOS 上用,与安卓共用模型)
  // 用 AnyObject 存,避免在没装 ONNX Runtime 时引用其类型导致编译失败
  private var ortEnv: AnyObject?
  private var ortSession: AnyObject?
  private var ortInputName = ""
  private var ortOutputName = ""
  private var yoloInputW = 640
  private var yoloInputH = 640
  private var yoloModelName = ""

  /// 列出 Documents 目录下可用的模型。支持:
  ///   * xxx.mlmodelc(已编译的目录,推荐 —— 直接加载,不用等)
  ///   * xxx.mlpackage / xxx.mlmodel(首次加载时现场编译)
  private func listYoloModels() -> [[String: Any]] {
    var out: [[String: Any]] = []
    let dirs = [FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first]
    for dir in dirs.compactMap({ $0 }) {
      let items = (try? FileManager.default.contentsOfDirectory(
        at: dir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
      for u in items {
        let ext = u.pathExtension.lowercased()
        if ext == "mlmodelc" || ext == "mlpackage" || ext == "mlmodel" || ext == "onnx" {
          out.append(["name": u.lastPathComponent, "path": u.path])
        }
      }
    }
    return out.sorted { ($0["name"] as? String ?? "") < ($1["name"] as? String ?? "") }
  }

  private func loadYoloModel(_ call: FlutterMethodCall) -> [String: Any] {
    guard let args = call.arguments as? [String: Any],
      let path = args["path"] as? String, !path.isEmpty
    else {
      yoloModel = nil
      yoloModelName = ""
      return ["ok": false, "message": "未指定模型"]
    }
    do {
      let url = URL(fileURLWithPath: path)
      // .onnx 走 ONNX Runtime(与安卓共用同一份模型)
      if url.pathExtension.lowercased() == "onnx" {
#if canImport(onnxruntime_objc)
        let env = try ORTEnv(loggingLevel: .warning)
        let opts = try ORTSessionOptions()
        let session = try ORTSession(
          env: env, modelPath: path, sessionOptions: opts)
        guard let inName = session.inputNames.first,
          let outName = session.outputNames.first
        else {
          return ["ok": false, "message": "ONNX 模型缺少输入/输出"]
        }
        ortEnv = env
        ortSession = session
        ortInputName = inName
        ortOutputName = outName
        yoloModel = nil // 切到 ORT 路径
        yoloModelName = url.lastPathComponent
        // YOLO 导出默认是 640×640;这里按导出约定固定,预处理用它做 letterbox
        yoloInputW = 640
        yoloInputH = 640
        return [
          "ok": true,
          "message": "已加载(ONNX) \(url.lastPathComponent)",
          "input": "640x640",
        ]
#else
        return [
          "ok": false,
          "message": "本构建未包含 ONNX Runtime,请改用 .mlmodelc 模型",
        ]
#endif
      }
      var modelURL = url
      if url.pathExtension.lowercased() != "mlmodelc" {
        // .mlpackage/.mlmodel 必须先编译;编译产物放临时目录
        modelURL = try MLModel.compileModel(at: url)
      }
      let cfg = MLModelConfiguration()
      cfg.computeUnits = .all
      let ml = try MLModel(contentsOf: modelURL, configuration: cfg)
      let vn = try VNCoreMLModel(for: ml)
      // 记录输入尺寸:解码输出时要把像素坐标归一化
      if let d = ml.modelDescription.inputDescriptionsByName.values.first,
        let ic = d.imageConstraint
      {
        yoloInputW = ic.pixelsWide > 0 ? ic.pixelsWide : 640
        yoloInputH = ic.pixelsHigh > 0 ? ic.pixelsHigh : 640
      }
      yoloModel = vn
      ortSession = nil // 切回 Core ML 路径
      yoloModelName = url.lastPathComponent
      return ["ok": true, "message": "已加载 \(url.lastPathComponent)", "input": "\(yoloInputW)x\(yoloInputH)"]
    } catch {
      yoloModel = nil
      return ["ok": false, "message": "加载失败: \(error.localizedDescription)"]
    }
  }

  /// 在一帧灰度图上跑 YOLO 推理,返回归一化检测框。
  /// 交给 VNCoreMLRequest:缩放/归一化由系统处理,避免手写预处理出错。
  private func handleDetectYolo(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    guard let args = call.arguments as? [String: Any],
      let typed = args["bytes"] as? FlutterStandardTypedData,
      let w = args["w"] as? Int,
      let h = args["h"] as? Int,
      let vn = yoloModel
    else {
      result([])
      return
    }
    let thr = (args["threshold"] as? NSNumber)?.doubleValue ?? 0.25
    guard w > 8, h > 8, typed.data.count >= w * h,
      let provider = CGDataProvider(data: typed.data as CFData),
      let img = CGImage(
        width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: w,
        space: CGColorSpaceCreateDeviceGray(),
        bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
        provider: provider, decode: nil, shouldInterpolate: false,
        intent: .defaultIntent)
    else {
      result([])
      return
    }
    let req = VNCoreMLRequest(model: vn)
    req.imageCropAndScaleOption = .scaleFill
    let handler = VNImageRequestHandler(cgImage: img, options: [:])
    do {
      try handler.perform([req])
    } catch {
      result([])
      return
    }
    // ① 模型自带 NMS 的情况:Vision 直接给识别框
    if let obs = req.results as? [VNRecognizedObjectObservation] {
      var out: [Double] = []
      for o in obs {
        let b = o.boundingBox
        out.append(contentsOf: [
          Double(b.minX), Double(1.0 - b.maxY), Double(b.width), Double(b.height),
          Double(o.labels.first?.confidence ?? 0), 0,
        ])
      }
      result(out)
      return
    }
    // ② 原始输出张量:自己解码 + NMS
    guard let fv = req.results?.first as? VNCoreMLFeatureValueObservation,
      let arr = fv.featureValue.multiArrayValue
    else {
      result([])
      return
    }
    var flat: [Double] = []
    for b in decodeYolo(arr, threshold: thr) {
      flat.append(contentsOf: b)
    }
    result(flat)
  }

  /// 解码 Ultralytics 导出的原始输出。
  /// 布局两种都支持:[1, 4+nc, N](通道优先,官方导出)与 [1, N, 4+nc]。
  /// 坐标是**模型输入像素**下的 cx,cy,w,h,这里按输入尺寸归一化。
  private func decodeYolo(_ arr: MLMultiArray, threshold: Double) -> [[Double]] {
    let shape = arr.shape.map { $0.intValue }
    guard shape.count == 3 else { return [] }
    let s1 = shape[1], s2 = shape[2]
    let channelMajor = s1 < s2
    let ch = channelMajor ? s1 : s2
    let n = channelMajor ? s2 : s1
    guard ch >= 5, n > 0 else { return [] }
    let stride1 = arr.strides[1].intValue
    let stride2 = arr.strides[2].intValue
    let inW = Double(yoloInputW), inH = Double(yoloInputH)
    var cands: [[Double]] = []
    if arr.dataType == .double {
      let p = arr.dataPointer.bindMemory(to: Double.self, capacity: arr.count)
      for i in 0..<n {
        func val(_ c: Int) -> Double {
          let idx = channelMajor ? (c * stride1 + i * stride2) : (i * stride1 + c * stride2)
          return idx >= 0 && idx < arr.count ? p[idx] : 0
        }
        var best = 0.0
        var bestCls = 0
        for c in 4..<ch {
          let s = val(c)
          if s > best {
            best = s
            bestCls = c - 4
          }
        }
        if best < threshold { continue }
        let cx = val(0) / inW
        let cy = val(1) / inH
        let bw = val(2) / inW
        let bh = val(3) / inH
        if bw <= 0 || bh <= 0 { continue }
        cands.append([cx - bw / 2, cy - bh / 2, bw, bh, best, Double(bestCls)])
      }
    } else {
      let p = arr.dataPointer.bindMemory(to: Float.self, capacity: arr.count)
      for i in 0..<n {
        func val(_ c: Int) -> Double {
          let idx = channelMajor ? (c * stride1 + i * stride2) : (i * stride1 + c * stride2)
          return idx >= 0 && idx < arr.count ? Double(p[idx]) : 0
        }
        var best = 0.0
        var bestCls = 0
        for c in 4..<ch {
          let s = val(c)
          if s > best {
            best = s
            bestCls = c - 4
          }
        }
        if best < threshold { continue }
        let cx = val(0) / inW
        let cy = val(1) / inH
        let bw = val(2) / inW
        let bh = val(3) / inH
        if bw <= 0 || bh <= 0 { continue }
        cands.append([cx - bw / 2, cy - bh / 2, bw, bh, best, Double(bestCls)])
      }
    }
    // NMS(IoU > 0.45 抑制)
    cands.sort { $0[4] > $1[4] }
    var kept: [[Double]] = []
    for c in cands {
      var dup = false
      // NMS 必须**分类别**:bound 与 screen 的框几乎完全重叠(IoU 常 >0.8),
      // 跨类别抑制会把 screen 整个吃掉 —— 表现就是「只识别 bound」。
      for k in kept where k[5] == c[5] && iouNorm(k, c) > 0.5 {
        dup = true
        break
      }
      if !dup { kept.append(c) }
      if kept.count >= 8 { break }
    }
    return kept
  }

  private func iouNorm(_ a: [Double], _ b: [Double]) -> Double {
    let ax1 = a[0], ay1 = a[1], ax2 = a[0] + a[2], ay2 = a[1] + a[3]
    let bx1 = b[0], by1 = b[1], bx2 = b[0] + b[2], by2 = b[1] + b[3]
    let ix = max(0.0, min(ax2, bx2) - max(ax1, bx1))
    let iy = max(0.0, min(ay2, by2) - max(ay1, by1))
    let inter = ix * iy
    let uni = a[2] * a[3] + b[2] * b[3] - inter
    return uni <= 0 ? 0 : inter / uni
  }

  // ─────────────── 录制中实时跟踪(ReplayKit 抓屏)───────────────

  var liveSink: FlutterEventSink?
  private var liveHandler: VNSequenceRequestHandler?
  private var liveRequest: VNTrackObjectRequest?
  /// 预览区域在**整屏**里的归一化位置(0~1);把用户画的框换算到整屏坐标要用它
  private var liveRegion = CGRect(x: 0, y: 0, width: 1, height: 1)
  private var liveLastTick: CFAbsoluteTime = 0
  /// 连续跟丢的帧数;超过阈值就重新捕获
  private var liveLostStreak = 0
  /// 上次主动校正的时刻(每 0.4 秒校正一次,防止慢慢漂走)
  private var liveLastDetect: CFAbsoluteTime = 0
  /// 跟踪器的当前框(跟丢时也用它回传,保证框不消失)
  /// 跟踪器当前框的 Vision 坐标(左下原点)
  private var liveRequestBBox = CGRect(x: 0, y: 0, width: 0.05, height: 0.05)
  /// 目标参考块:跟踪开始时自动从首帧截取,重捕获时用它做特征匹配。
  /// 相比灰度 NCC,特征向量对尺度/光照/轻微旋转更稳,而且**不需要训练**。
  private var liveRef: CGImage?
  /// 参考块的特征向量(只算一次,重捕获时反复比较)
  private var liveRefPrint: VNFeaturePrintObservation?
  /// 上一帧(480 宽),算背景光流用
  private var livePrev: CGImage?

  /// 用稠密光流估计**背景主运动**:取流场里出现最多的那个位移(众数)。
  /// 为什么取众数而不是平均:画面里玩家的手和音符移动快、面积也不小,
  /// 平均会被它们带跑;众数天然对应"占主导的静止背景"。
  /// 返回 (dx, dy, 置信度):位移已按画面尺寸归一化,置信度 = 主峰占比。
  private func dominantFlow(from a: CGImage, to b: CGImage) -> (Double, Double, Double) {
    let req = VNGenerateOpticalFlowRequest(targetedCGImage: b, options: [:])
    req.computationAccuracy = .low
    let h = VNImageRequestHandler(cgImage: a, options: [:])
    guard (try? h.perform([req])) != nil,
      let obs = req.results?.first as? VNPixelBufferObservation
    else { return (0, 0, 0) }
    let buf = obs.pixelBuffer
    CVPixelBufferLockBaseAddress(buf, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(buf, .readOnly) }
    let fw = CVPixelBufferGetWidth(buf)
    let fh = CVPixelBufferGetHeight(buf)
    let stride = CVPixelBufferGetBytesPerRow(buf)
    guard fw > 8, fh > 8, let base = CVPixelBufferGetBaseAddress(buf) else {
      return (0, 0, 0)
    }
    let p = base.assumingMemoryBound(to: Float.self)
    // 量化成 2 像素的桶,统计每个桶的票数
    var bins: [Int: Int] = [:]
    var total = 0
    var y = 0
    while y < fh {
      var x = 0
      while x < fw {
        let o = (y * stride / 4) + x * 2
        let dx = Double(p[o])
        let dy = Double(p[o + 1])
        // 过滤 NaN/异常值
        if dx.isFinite, dy.isFinite, abs(dx) < 400, abs(dy) < 400 {
          let kx = max(-1023, min(1023, Int((dx / 2).rounded())))
          let ky = max(-1023, min(1023, Int((dy / 2).rounded())))
          bins[(kx + 1024) * 4096 + (ky + 1024), default: 0] += 1
          total += 1
        }
        x += 8
      }
      y += 8
    }
    guard total > 0, let best = bins.max(by: { $0.value < $1.value }) else {
      return (0, 0, 0)
    }
    let key = best.key
    let kx = key / 4096 - 1024
    let ky = key % 4096 - 1024
    let conf = Double(best.value) / Double(total)
    return (Double(kx) * 2 / Double(fw), Double(ky) * 2 / Double(fh), conf)
  }

  /// 用户框(相对预览,0~1、左上原点) → Vision 框(相对整屏,0~1、左下原点)
  private func toScreenVision(_ b: CGRect) -> CGRect {
    let sx = liveRegion.minX + b.minX * liveRegion.width
    let syTop = liveRegion.minY + b.minY * liveRegion.height
    let sw = b.width * liveRegion.width
    let sh = b.height * liveRegion.height
    return CGRect(x: sx, y: 1 - (syTop + sh), width: sw, height: sh)
  }

  /// Vision 框(整屏) → 用户框(相对预览,左上原点),Dart 侧直接拿去画
  private func fromScreenVision(_ v: CGRect) -> [String: Any] {
    let x = (v.minX - liveRegion.minX) / max(liveRegion.width, 1e-6)
    let y = (1 - v.maxY - liveRegion.minY) / max(liveRegion.height, 1e-6)
    let w = v.width / max(liveRegion.width, 1e-6)
    let h = v.height / max(liveRegion.height, 1e-6)
    return ["x": x, "y": y, "w": w, "h": h]
  }

  private func handleStartLive(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    let a = call.arguments as? [String: Any] ?? [:]
    // box 允许缺省:纯 YOLO 模式下用户不必画框,只要有 region 就能启动抓屏。
    guard let rm = a["region"] as? [String: Any] else {
      result(FlutterError(code: "bad_args", message: "缺少 region", details: nil))
      return
    }
    let bm = a["box"] as? [String: Any]
    func num(_ m: [String: Any], _ k: String) -> Double {
      (m[k] as? NSNumber)?.doubleValue ?? 0
    }
    liveRegion = CGRect(
      x: num(rm, "x"), y: num(rm, "y"),
      width: num(rm, "w"), height: num(rm, "h"))
    liveHandler = VNSequenceRequestHandler()
    liveLostStreak = 0
    liveLastDetect = 0
    liveRef = nil
    liveRefPrint = nil
    livePrev = nil
    liveRequest = nil
    // 画了框才建跟踪请求;没画框(Pure YOLO 模式)只跑 YOLO + 光流
    if let bmx = bm {
      let userBox = CGRect(
        x: num(bmx, "x"), y: num(bmx, "y"),
        width: num(bmx, "w"), height: num(bmx, "h"))
      if userBox.width > 0.005 && userBox.height > 0.005 {
        let req = VNTrackObjectRequest(
          detectedObjectObservation: VNDetectedObjectObservation(
            boundingBox: toScreenVision(userBox)))
        liveRequest = req
        liveRequestBBox = req.inputObservation.boundingBox
      }
    }
    liveLastTick = 0

    let rec = RPScreenRecorder.shared()
    guard rec.isAvailable else {
      result(FlutterError(code: "unavailable", message: "ReplayKit 不可用", details: nil))
      return
    }
    if rec.isRecording {
      result(nil)
      return
    }
    rec.isMicrophoneEnabled = false
    rec.startCapture(
      handler: { [weak self] sample, type, _ in
        guard let self, type == .video,
          let px = CMSampleBufferGetImageBuffer(sample)
        else { return }
        self.tickLive(px)
      },
      completionHandler: { [weak self] err in
        if let e = err {
          DispatchQueue.main.async {
            self?.liveSink?(
              FlutterError(code: "start_failed", message: e.localizedDescription, details: nil))
          }
        }
      })
    result(nil)
  }

  private func handleUpdateLiveBox(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    let a = call.arguments as? [String: Any] ?? [:]
    guard let bm = a["box"] as? [String: Any] else {
      result(nil)
      return
    }
    func num(_ m: [String: Any], _ k: String) -> Double {
      (m[k] as? NSNumber)?.doubleValue ?? 0
    }
    let userBox = CGRect(
      x: num(bm, "x"), y: num(bm, "y"),
      width: num(bm, "w"), height: num(bm, "h"))
    let req = VNTrackObjectRequest(
      detectedObjectObservation: VNDetectedObjectObservation(
        boundingBox: toScreenVision(userBox)))
    liveRequest = req
    liveRequestBBox = req.inputObservation.boundingBox
    liveLostStreak = 0
    liveRef = nil
    liveRefPrint = nil
    livePrev = nil
    result(nil)
  }

  private func stopLive() {
    guard RPScreenRecorder.shared().isRecording else { return }
    RPScreenRecorder.shared().stopCapture { _ in }
  }

  /// 每帧回调:逐帧跟踪 + 周期性重新捕获,并把当前框**每帧**回传。
  ///   * 跟踪器每帧跑一次(便宜),框由它驱动 → 框不会"闪一下就没"
  ///   * 跟丢或到时间点,就用"文字区域检测"在附近重新捕获并重置跟踪器
  ///   * 画面先缩到 480 宽再跟踪:整帧 1170×2532 直接跟踪跟不上 60fps,
  ///     而框的位置根本不需要那个分辨率(归一化坐标不受缩放影响)
  private func tickLive(_ px: CVPixelBuffer) {
    let now = CFAbsoluteTimeGetCurrent()
    guard let cg = downscaled(px, targetW: 480) else { return }

    var box = liveRequestBBox
    var conf = 0.0
    var trackingRan = false

    // ── ① 手画框的 Vision 跟踪(没有画框时整段跳过,YOLO 仍可独立工作)──
    // 【已关闭】用户反馈发热严重:视觉跟踪 + 背景光流是最大的两处负载
    // (60fps 抓屏下每帧 10~20ms),而实际收益不达预期。改成只跑 YOLO。
    // 保留开关常量,想恢复只改这一处。
    if kLiveVisionOn, let req = liveRequest, let handler = liveHandler {
      trackingRan = true
      do {
        try handler.perform([req], on: cg)
      } catch {
        trackingRan = false
      }
      if trackingRan {
        box = req.inputObservation.boundingBox
        if let obs = req.results?.first as? VNDetectedObjectObservation {
          conf = Double(obs.confidence)
          if conf > 0.25 {
            req.inputObservation = obs
            box = obs.boundingBox
            liveLostStreak = 0
          } else {
            liveLostStreak += 1
          }
        }

        // 首帧:把目标块存下来当"参考"(只做一次,重捕获都拿它比特征)
        if liveRef == nil, box.width > 0.01, box.height > 0.01 {
          let W = CGFloat(cg.width), H = CGFloat(cg.height)
          let pxR = CGRect(
            x: box.minX * W, y: (1 - box.maxY) * H,
            width: box.width * W, height: box.height * H
          ).integral
          if pxR.width > 12, pxR.height > 12, let ref = cg.cropping(to: pxR) {
            liveRef = ref
            liveRefPrint = featurePrint(ref)
          }
        }

        // 重新捕获:连续跟丢,或每隔 0.4 秒主动校正一次(防止慢慢漂走)
        if liveLostStreak >= 3 || now - liveLastDetect > 0.4 {
          liveLastDetect = now
          if let nb = reacquire(near: box, in: cg) {
            let fresh = VNTrackObjectRequest(
              detectedObjectObservation: VNDetectedObjectObservation(boundingBox: nb))
            liveRequest = fresh
            box = nb
            liveLostStreak = 0
          }
        }
      }
    }

    var payload = fromScreenVision(box)
    payload["c"] = conf
    // ── 背景光流【已关闭】──
    // 原本每帧(60fps)算一次稠密光流,是最贵的负载之一(10~20ms/帧),
    // 而且只用于诊断、没有参与稳定。用户反馈发烫后停用。
    if kLiveFlowOn, let prev = livePrev {
      let (fx, fy, fc) = dominantFlow(from: prev, to: cg)
      payload["fx"] = fx
      payload["fy"] = fy
      payload["fc"] = fc
    }
    livePrev = cg
    // Must send numbers, not Bool: the Dart side parses every value as num,
    // so a stray bool would throw on the whole stream mapping and the box
    // would stop updating forever.
    // 没有跟踪请求(纯 YOLO 模式)时**必须标记 lost**:否则回传的是
    // liveRequestBBox 的默认占位框(0,0,0.05,0.05,Vision 原点在左下),
    // Dart 会把那个小方块画在画面左下角 —— 之前"框一直困在左下角"就是这个。
    payload["lost"] = (!trackingRan || liveLostStreak > 5) ? 1.0 : 0.0

    // ── ② YOLO:加载了模型就在抓屏帧上跑检测,把框推给 Dart 实时绘制 ──
    // 节流到每 2 帧一次(约 30fps 抓屏 → 15fps 检测),省电且够用;
    // 检测坐标是"相对整屏"的归一化值,Dart 侧再换算到预览控件坐标。
    // 约 7fps(原来 16fps):检测不需要那么快,降频明显减少发热
    if yoloModel != nil, now - yoloLastRun > 0.08 {
      yoloLastRun = now
      // 关键:只把**预览区域**送去检测,而不是整屏。
      // 整屏里机台只占一小块,模型(训练的是"机台占满画面"的构图)很容易
      // 完全检不出东西 —— 这正是"录像前有框、录像时没框"的原因。
      // 裁到区域后喂给模型的就是"相机画面",与录像前的输入一致。
      let src = cropToRegion(cg) ?? cg
      let dets = runYolo(on: src)
      var flat: [Double] = []
      for d in dets {
        // 区域归一化 → 整屏归一化(Dart 侧仍按整屏映射,不用改)
        let bx = liveRegion.minX + d.box.minX * liveRegion.width
        let by = liveRegion.minY + d.box.minY * liveRegion.height
        let bw = d.box.width * liveRegion.width
        let bh = d.box.height * liveRegion.height
        flat.append(contentsOf: [
          Double(bx), Double(by),
          Double(bw), Double(bh),
          d.score, Double(d.cls),
        ])
      }
      payload["ydet"] = flat
    }
    DispatchQueue.main.async { [weak self] in
      self?.liveSink?(payload)
    }
  }

  /// 性能/温度信息:thermal 0=正常 1=偏热 2=热 3=很热;battery 0~100;
  /// charging 充电中=1。iOS 没有公开的电池温度 API,
  /// ProcessInfo.thermalState 是系统给出的、最接近「热不热」的信号。
  private func perfInfo() -> [String: Any] {
    var t = 0
    switch ProcessInfo.processInfo.thermalState {
    case .nominal: t = 0
    case .fair: t = 1
    case .serious: t = 2
    case .critical: t = 3
    @unknown default: t = 0
    }
    UIDevice.current.isBatteryMonitoringEnabled = true
    let lvl = Int((UIDevice.current.batteryLevel * 100).rounded())
    let st = UIDevice.current.batteryState
    let charging = (st == .charging || st == .full) ? 1.0 : 0.0
    return [
      "thermal": t,
      "battery": lvl < 0 ? 0 : lvl,
      "charging": charging,
    ]
  }

  private var yoloLastRun: CFAbsoluteTime = 0

  /// 把 CGImage 转成 ONNX 输入张量:拉伸到 640×640、RGB、/255、NCHW。
  /// 用"拉伸"而不是 letterbox,是为了和 Core ML 路径(.scaleFill)行为一致 ——
  /// 两条后端的框坐标才能用同一套归一化,不会出现"换后端框就偏"的问题。
#if canImport(onnxruntime_objc)
  private func ortInput(from img: CGImage) -> ORTValue? {
    let W = yoloInputW, H = yoloInputH
    let ci = CIImage(cgImage: img)
    let sx = CGFloat(W) / ci.extent.width
    let sy = CGFloat(H) / ci.extent.height
    let scaled = ci.transformed(by: CGAffineTransform(scaleX: sx, y: sy))
    guard let cg = VisionTrackerPlugin.ciContext.createCGImage(scaled, from: scaled.extent)
    else { return nil }
    // 统一成 RGBA8
    let bytesPerRow = W * 4
    var buf = [UInt8](repeating: 0, count: bytesPerRow * H)
    guard let ctx = CGContext(
      data: &buf, width: W, height: H, bitsPerComponent: 8, bytesPerRow: bytesPerRow,
      space: CGColorSpaceCreateDeviceRGB(),
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    else { return nil }
    ctx.draw(cg, in: CGRect(x: 0, y: 0, width: W, height: H))
    // NCHW:三个平面依次是 R/G/B,值域 0~1
    let plane = W * H
    var f = [Float](repeating: 0, count: plane * 3)
    for i in 0..<plane {
      let o = i * 4
      f[i] = Float(buf[o]) / 255.0
      f[plane + i] = Float(buf[o + 1]) / 255.0
      f[plane * 2 + i] = Float(buf[o + 2]) / 255.0
    }
    let data = NSMutableData(bytes: f, length: plane * 3 * MemoryLayout<Float>.size)
    return try? ORTValue(
      tensorData: data, elementType: .float,
      shape: [1, 3, NSNumber(value: W), NSNumber(value: H)])
  }

#endif

  /// 通用 YOLO 解码:输入是**扁平化的 Float 缓冲** + 形状,布局自动判断。
  /// Core ML 与 ONNX 两条后端共用同一套解码,保证结果一致。
  private func decodeYoloRaw(
    _ p: UnsafePointer<Float>, count: Int, shape: [Int], threshold: Double
  ) -> [[Double]] {
    guard shape.count == 3 else { return [] }
    let s1 = shape[1], s2 = shape[2]
    let channelMajor = s1 < s2
    let ch = channelMajor ? s1 : s2
    let n = channelMajor ? s2 : s1
    guard ch >= 5, n > 0 else { return [] }
    let stride1 = channelMajor ? n : ch
    let stride2 = 1
    let inW = Double(yoloInputW), inH = Double(yoloInputH)
    var cands: [[Double]] = []
    for i in 0..<n {
      func val(_ c: Int) -> Double {
        let idx = channelMajor ? (c * stride1 + i * stride2) : (i * stride1 + c * stride2)
        return idx >= 0 && idx < count ? Double(p[idx]) : 0
      }
      var best = 0.0
      var bestCls = 0
      for c in 4..<ch {
        let s = val(c)
        if s > best {
          best = s
          bestCls = c - 4
        }
      }
      if best < threshold { continue }
      let cx = val(0) / inW
      let cy = val(1) / inH
      let bw = val(2) / inW
      let bh = val(3) / inH
      if bw <= 0 || bh <= 0 { continue }
      cands.append([cx - bw / 2, cy - bh / 2, bw, bh, best, Double(bestCls)])
    }
    cands.sort { $0[4] > $1[4] }
    var kept: [[Double]] = []
    for c in cands {
      var dup = false
      // NMS 必须**分类别**:bound 与 screen 的框几乎完全重叠(IoU 常 >0.8),
      // 跨类别抑制会把 screen 整个吃掉 —— 表现就是「只识别 bound」。
      for k in kept where k[5] == c[5] && iouNorm(k, c) > 0.5 {
        dup = true
        break
      }
      if !dup { kept.append(c) }
      if kept.count >= 8 { break }
    }
    return kept
  }

  /// 在抓屏帧(整屏缩略图)上跑 YOLO,返回"相对整屏、左上原点"的归一化框。
  /// 两条后端:ONNX Runtime(.onnx,与安卓共用模型)或 Core ML(.mlmodelc)。
  private func runYolo(on img: CGImage) -> [(box: CGRect, score: Double, cls: Int)] {
    // ① ONNX 路径
#if canImport(onnxruntime_objc)
    if let session = ortSession as? ORTSession {
      guard let input = ortInput(from: img) else { return [] }
      var outputs: [String: ORTValue] = [:]
      do {
        outputs = try session.run(
          withInputs: [ortInputName: input],
          outputNames: Set([ortOutputName]),
          runOptions: nil)
      } catch {
        return []
      }
      guard let out = outputs[ortOutputName] else { return [] }
      let shape = out.shape.map { $0.intValue }
      let data = out.tensorData as Data
      let count = data.count / MemoryLayout<Float>.size
      guard count > 0 else { return [] }
      var out_: [(box: CGRect, score: Double, cls: Int)] = []
      data.withUnsafeBytes { raw in
        guard let p = raw.bindMemory(to: Float.self).baseAddress else { return }
        for d in decodeYoloRaw(p, count: count, shape: shape, threshold: 0.3) {
          out_.append((
            CGRect(x: d[0], y: d[1], width: d[2], height: d[3]), d[4], Int(d[5])))
        }
      }
      return out_
    }
#endif
    // ② Core ML 路径
    guard let vn = yoloModel else { return [] }
    let req = VNCoreMLRequest(model: vn)
    req.imageCropAndScaleOption = .scaleFill
    let handler = VNImageRequestHandler(cgImage: img, options: [:])
    do {
      try handler.perform([req])
    } catch {
      return []
    }
    var out: [(box: CGRect, score: Double, cls: Int)] = []
    if let obs = req.results as? [VNRecognizedObjectObservation] {
      for o in obs {
        let b = o.boundingBox
        out.append((
          CGRect(x: b.minX, y: 1 - b.maxY, width: b.width, height: b.height),
          Double(o.labels.first?.confidence ?? 0), 0))
      }
      return out
    }
    guard let fv = req.results?.first as? VNCoreMLFeatureValueObservation,
      let arr = fv.featureValue.multiArrayValue
    else { return [] }
    // decodeYolo 输出的 y 已经是"左上原点"归一化坐标(直接来自张量)
    for d in decodeYolo(arr, threshold: 0.3) {
      out.append((
        CGRect(x: d[0], y: d[1], width: d[2], height: d[3]), d[4], Int(d[5])))
    }
    return out
  }

  /// 把抓屏帧裁到预览区域(liveRegion,相对整屏的归一化矩形)。
  /// 送给 YOLO 的必须是相机画面而不是整屏 —— 否则机台在整屏里太小,
  /// 模型几乎检不出来,这就是录像中丢框的根因。
  private func cropToRegion(_ img: CGImage) -> CGImage? {
    let W = CGFloat(img.width), H = CGFloat(img.height)
    let r = liveRegion
    guard r.width > 0.05, r.height > 0.05 else { return nil }
    let px = CGRect(
      x: r.minX * W, y: r.minY * H,
      width: r.width * W, height: r.height * H
    ).integral
    guard px.width > 32, px.height > 32 else { return nil }
    return img.cropping(to: px)
  }

  /// 把屏幕帧等比缩到 targetW 宽(保持比例,归一化坐标因此仍然有效)
  private func downscaled(_ px: CVPixelBuffer, targetW: CGFloat) -> CGImage? {
    let ci = CIImage(cvPixelBuffer: px)
    let w = ci.extent.width
    if w <= 0 { return nil }
    let s = min(1.0, targetW / w)
    let out = ci.applyingFilter("CILanczosScaleTransform", parameters: [
      kCIInputScaleKey: s, kCIInputAspectRatioKey: 1.0,
    ])
    return VisionTrackerPlugin.ciContext.createCGImage(out, from: out.extent)
  }

  /// 在上一帧框的附近重新捕获目标。两条互补的手段:
  ///   ① 特征向量匹配(VNGenerateImageFeaturePrintRequest):把首帧的目标块存下来,
  ///      在附近做 3×3 网格搜索,比特征距离。**不需要训练**,抗尺度/光照变化 ——
  ///      这是替代手写 NCC 的关键改进。
  ///   ② 文字区域检测兜底:特征太糊(运动模糊)时,按"离上一帧最近"挑一块文字区域。
  private func reacquire(near box: CGRect, in img: CGImage) -> CGRect? {
    // ① 特征匹配
    if let refPrint = liveRefPrint {
      let W = CGFloat(img.width), H = CGFloat(img.height)
      let bw = box.width, bh = box.height
      // 搜索范围 ±6% 画面(相机运动连续,不需要全画面搜)
      let span = 0.06
      var bestBox: CGRect?
      var bestD = Double.greatestFiniteMagnitude
      for gy in -1...1 {
        for gx in -1...1 {
          let cx = box.midX + CGFloat(gx) * span
          let cy = box.midY + CGFloat(gy) * span
          let r = CGRect(
            x: cx - bw / 2, y: cy - bh / 2, width: bw, height: bh)
          // Vision 坐标(左下原点)→ CGImage 像素(左上原点)
          let px = CGRect(
            x: r.minX * W, y: (1 - r.maxY) * H,
            width: r.width * W, height: r.height * H
          ).integral
          guard px.width > 8, px.height > 8,
            let cand = img.cropping(to: px),
            let candPrint = featurePrint(cand)
          else { continue }
          // computeDistance 的出参是 Float(不是 Double) —— 按 SDK 签名来
          var d: Float = .greatestFiniteMagnitude
          do {
            try refPrint.computeDistance(&d, to: candPrint)
          } catch {
            continue
          }
          if Double(d) < bestD {
            bestD = Double(d)
            bestBox = r
          }
        }
      }
      // 距离阈值:同一目标通常 < 0.6,不同内容明显更大
      if let b = bestBox, bestD < 0.6 {
        return b
      }
    }
    // ② 文字区域兜底
    let req = VNDetectTextRectanglesRequest()
    req.reportCharacterBoxes = false
    let h = VNImageRequestHandler(cgImage: img, orientation: .up, options: [:])
    guard (try? h.perform([req])) != nil, let rs = req.results, !rs.isEmpty else {
      return nil
    }
    var best: CGRect?
    var bestDist = Double.greatestFiniteMagnitude
    for o in rs {
      let b = o.boundingBox
      let dx = Double(b.midX - box.midX)
      let dy = Double(b.midY - box.midY)
      let dd = dx * dx + dy * dy
      if dd < bestDist {
        bestDist = dd
        best = b
      }
    }
    if bestDist > 0.11 { return nil }
    return best
  }

  /// 计算一张图(整图)的特征向量
  private func featurePrint(_ img: CGImage) -> VNFeaturePrintObservation? {
    let req = VNGenerateImageFeaturePrintRequest()
    let h = VNImageRequestHandler(cgImage: img, orientation: .up, options: [:])
    guard (try? h.perform([req])) != nil else { return nil }
    return req.results?.first as? VNFeaturePrintObservation
  }

  /// 旧的纯文字区域重捕获(保留给没有参考块的情况)
  private func redetectText(near box: CGRect, in img: CGImage) -> CGRect? {
    let req = VNDetectTextRectanglesRequest()
    req.reportCharacterBoxes = false
    let h = VNImageRequestHandler(cgImage: img, orientation: .up, options: [:])
    guard (try? h.perform([req])) != nil, let rs = req.results, !rs.isEmpty else {
      return nil
    }
    var best: CGRect?
    var bestD = Double.greatestFiniteMagnitude
    for o in rs {
      let b = o.boundingBox
      let dx = Double(b.midX - box.midX)
      let dy = Double(b.midY - box.midY)
      let d = dx * dx + dy * dy
      if d < bestD {
        bestD = d
        best = b
      }
    }
    if bestD > 0.11 { return nil }
    return best
  }

  // ─────────────── 抓屏可行性探针 ───────────────

  /// 用 ReplayKit 抓一帧屏幕,统计整帧与中心区域的平均亮度。
  /// 目的:验证"相机预览层能不能被 ReplayKit 抓到" —— 某些机型/系统上
  /// 预览层是硬件合成的,抓出来可能是纯黑,那就说明这条路不通。
  private func handleProbeReplay(result: @escaping FlutterResult) {
    let rec = RPScreenRecorder.shared()
    guard rec.isAvailable else {
      result(FlutterError(code: "unavailable", message: "ReplayKit 不可用", details: nil))
      return
    }
    var finished = false
    rec.isMicrophoneEnabled = false
    rec.startCapture { sample, type, _ in
      guard !finished, type == .video,
        let px = CMSampleBufferGetImageBuffer(sample)
      else { return }
      finished = true
      CVPixelBufferLockBaseAddress(px, .readOnly)
      let w = CVPixelBufferGetWidth(px)
      let h = CVPixelBufferGetHeight(px)
      let stride = CVPixelBufferGetBytesPerRow(px)
      var sum = 0.0, cnt = 0.0, csum = 0.0, ccnt = 0.0
      if let base = CVPixelBufferGetBaseAddress(px) {
        let p = base.assumingMemoryBound(to: UInt8.self)
        var y = 0
        while y < h {
          var x = 0
          while x < w {
            let o = y * stride + x * 4
            let b = Double(p[o]), g = Double(p[o + 1]), r = Double(p[o + 2])
            let l = 0.299 * r + 0.587 * g + 0.114 * b
            sum += l
            cnt += 1
            if x > w / 4 && x < w * 3 / 4 && y > h / 4 && y < h * 3 / 4 {
              csum += l
              ccnt += 1
            }
            x += 8
          }
          y += 8
        }
      }
      CVPixelBufferUnlockBaseAddress(px, .readOnly)
      rec.stopCapture { _ in }
      DispatchQueue.main.async {
        result([
          "w": w, "h": h,
          "mean": cnt > 0 ? sum / cnt : 0.0,
          "center": ccnt > 0 ? csum / ccnt : 0.0,
        ])
      }
    } completionHandler: { err in
      if let e = err {
        result(FlutterError(code: "start_failed", message: e.localizedDescription, details: nil))
      }
    }
  }

  // ─────────────── 候选目标检测 ───────────────

  private func handleDetect(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    guard let args = call.arguments as? [String: Any],
      let w = args["w"] as? Int,
      let h = args["h"] as? Int,
      let rot = args["rotation"] as? Int,
      let typed = args["bytes"] as? FlutterStandardTypedData
    else {
      result(FlutterError(code: "bad_args", message: "缺少参数", details: nil))
      return
    }
    DispatchQueue.global(qos: .userInitiated).async {
      let out = self.detect(
        bytes: typed.data, w: w, h: h, rotation: rot,
        textOnly: (args["textOnly"] as? Bool) ?? false)
      DispatchQueue.main.async { result(out) }
    }
  }

  /// CIContext 创建开销大,全局复用一个
  private static let ciContext = CIContext(options: [.useSoftwareRenderer: false])

  /// OCR 前的图像增强:提对比度 + 轻度锐化。
  /// 这是提升文字检出率最有效的一步:低对比度/背光/暗光/轻微运动模糊的文字,
  /// 原图上 Vision 经常整段漏检,增强后就能稳定认出。
  private func enhanceForOCR(_ img: CGImage) -> CGImage? {
    let ci = CIImage(cgImage: img)
    let out =
      ci
      .applyingFilter(
        "CIColorControls",
        parameters: [
          kCIInputContrastKey: 1.45,
          kCIInputBrightnessKey: 0.02,
          kCIInputSaturationKey: 0,
        ]
      )
      .applyingFilter(
        "CISharpenLuminance", parameters: [kCIInputSharpnessKey: 0.5])
    return VisionTrackerPlugin.ciContext.createCGImage(out, from: ci.extent)
  }

  /// 放大 2 倍(用 Lanczos,比直接插值锐利)。只在首轮没找到文字时用。
  private func upscale2x(_ img: CGImage) -> CGImage? {
    let ci = CIImage(cgImage: img)
    let out = ci.applyingFilter(
      "CILanczosScaleTransform",
      parameters: [kCIInputScaleKey: 2.0, kCIInputAspectRatioKey: 1.0])
    return VisionTrackerPlugin.ciContext.createCGImage(out, from: ci.extent)
  }

  /// 旋转圈数 → Vision 图像方向(1 = 顺时针 90°,与转置录制一致)
  private func cgOrientation(_ q: Int) -> CGImagePropertyOrientation {    switch ((q % 4) + 4) % 4 {
    case 1: return .right
    case 2: return .down
    case 3: return .left
    default: return .up
    }
  }

  /// 在单帧灰度图上找"值得锁定的候选目标"。
  /// 用了三种系统检测器,因为它们各自擅长不同目标:
  ///   * VNRecognizeTextRequest —— 文字/数字(用户说的"画框的数字"就是这类)
  ///   * VNGenerateAttentionBasedSaliencyImageRequest —— 人眼会注意到的醒目区域
  ///   * VNDetectRectanglesRequest —— 屏幕/牌子/纸面等矩形物体
  /// 返回扁平数组,每个候选 6 个值:[x, y, w, h, score, kind](归一化、左上原点)。
  /// kind: 0=文字 1=醒目区域 2=矩形
  /// [textOnly] 只跑文字检测:渲染时要按 0.1 秒跑上千次,只跑文字能省掉三分之二耗时。
  private func detect(
    bytes: Data, w: Int, h: Int, rotation: Int, textOnly: Bool = false
  ) -> [Double] {
    guard w > 8, h > 8, bytes.count >= w * h,
      let provider = CGDataProvider(data: bytes as CFData),
      let rawImg = CGImage(
        width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: w,
        space: CGColorSpaceCreateDeviceGray(),
        bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
        provider: provider, decode: nil, shouldInterpolate: false,
        intent: .defaultIntent)
    else { return [] }

    // OCR 前先做图像增强:提对比 + 轻微锐化。
    // 实测这是提升文字检出率最有效的一步 —— 低对比度、背光、暗光、糊字
    // 在原图上 Vision 往往整段漏掉,增强后就能认出来。
    let img = enhanceForOCR(rawImg) ?? rawImg

    // 关键:把旋转交给 Vision(orientation),返回的坐标就自动落在"旋转后"的画面里,
    // 和 App 显示的竖屏预览一致,不需要 Dart 侧再换算。
    let handler = VNImageRequestHandler(
      cgImage: img, orientation: cgOrientation(rotation), options: [:])

    let textReq = VNRecognizeTextRequest()
    textReq.recognitionLevel = .accurate
    // 关掉语言纠错:目标通常是数字,纠错会把"10"往单词上掰,反而降低准确率
    textReq.usesLanguageCorrection = false
    // 限定英文:数字与拉丁字母都在这一套里,避免中英混识分散注意力
    textReq.recognitionLanguages = ["en-US"]
    // 允许很小的字(0.4% 画面高度),但不让噪点参与
    textReq.minimumTextHeight = 0.004

    let salReq = VNGenerateAttentionBasedSaliencyImageRequest()

    let rectReq = VNDetectRectanglesRequest()
    rectReq.maximumObservations = 8
    rectReq.minimumConfidence = 0.55
    rectReq.minimumAspectRatio = 0.2

    do {
      try handler.perform(textOnly ? [textReq] : [textReq, salReq, rectReq])
    } catch {
      return []
    }

    var textObs: [VNRecognizedTextObservation] = textReq.results ?? []
    // 便宜的第一道兜底:完整 OCR 一个字都没认出来时,先用"只找文字区域、
    // 不做识别"的检测器补候选 —— 它比完整 OCR 快 5~10 倍。
    // 对我们"只要框的位置"的用途来说,这一步的召回率常常就够了,不必等到
    // 放大 2 倍那一步(那一步更贵)。
    var textRectFill: [CGRect] = []
    if textObs.isEmpty {
      let rr = VNDetectTextRectanglesRequest()
      rr.reportCharacterBoxes = false
      if (try? handler.perform([rr])) != nil {
        for o in rr.results ?? [] {
          textRectFill.append(o.boundingBox)
        }
      }
    }
    // 第二道兜底:放大 2 倍再 OCR(只在前面都没拿到时付这个代价)
    if textObs.isEmpty, let big = upscale2x(img) {
      let h2 = VNImageRequestHandler(
        cgImage: big, orientation: cgOrientation(rotation), options: [:])
      let r2 = VNRecognizeTextRequest()
      r2.recognitionLevel = .accurate
      r2.usesLanguageCorrection = false
      r2.recognitionLanguages = ["en-US"]
      r2.minimumTextHeight = 0.002
      if (try? h2.perform([r2])) != nil {
        textObs = r2.results ?? []
      }
    }

    var cands: [(CGRect, Double, Int)] = []

    for o in textObs {
      cands.append((o.boundingBox, Double(o.confidence), 0))
    }
    // 文字"区域"检测的结果:没有识别分数,给一个中等可信度,
    // 让它们排在 OCR 命中之后,但比醒目区域/矩形更靠前。
    for bb in textRectFill {
      cands.append((bb, 0.62, 0))
    }
    if let sal = salReq.results?.first as? VNSaliencyImageObservation,
      let objs = sal.salientObjects
    {
      for o in objs {
        cands.append((o.boundingBox, Double(o.confidence) * 0.95, 1))
      }
    }
    for o in rectReq.results ?? [] {
      cands.append((o.boundingBox, Double(o.confidence) * 0.85, 2))
    }

    // Vision 归一化坐标是"原点左下" → 换成"原点左上"
    var norm: [(CGRect, Double, Int)] = []
    for (bb, sc, kind) in cands {
      let x = bb.minX
      let y = 1.0 - bb.maxY
      let r = CGRect(x: x, y: y, width: bb.width, height: bb.height)
      let area = r.width * r.height
      // 太小没意义;太大(超过画面 45%)等于"整幅画面都是目标",
      // 锁它没有任何意义,只会把真正想选的小目标挡住。
      if area < 0.015 || area > 0.45 { continue }
      norm.append((r, sc, kind))
    }
    // 按分数降序,重叠的只留分高的
    norm.sort { $0.1 > $1.1 }
    var kept: [(CGRect, Double, Int)] = []
    for c in norm {
      var dup = false
      for k in kept where iou(k.0, c.0) > 0.4 {
        dup = true
        break
      }
      if !dup { kept.append(c) }
      if kept.count >= 6 { break }
    }

    // 输出顺序:**面积从小到大**。
    // 这样编号 1 永远是最精确的框,用户不必在几个套在一起的大框里猜哪个是哪个。
    kept.sort { ($0.0.width * $0.0.height) < ($1.0.width * $1.0.height) }

    var out: [Double] = []
    for (r, sc, kind) in kept {
      out.append(Double(r.minX))
      out.append(Double(r.minY))
      out.append(Double(r.width))
      out.append(Double(r.height))
      out.append(sc)
      out.append(Double(kind))
    }
    return out
  }

  private func iou(_ a: CGRect, _ b: CGRect) -> Double {
    let inter = a.intersection(b)
    if inter.isNull { return 0 }
    let ia = Double(inter.width * inter.height)
    let ua = Double(a.width * a.height + b.width * b.height) - ia
    return ua <= 0 ? 0 : ia / ua
  }

  // ─────────────── 逐帧跟踪 ───────────────

  private func handleTrack(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    guard let args = call.arguments as? [String: Any],
      let path = args["path"] as? String,
      let w = args["w"] as? Int,
      let h = args["h"] as? Int,
      let frames = args["frames"] as? Int,
      let fps = args["fps"] as? Double,
      let boxX = args["boxX"] as? Double,
      let boxY = args["boxY"] as? Double,
      let boxW = args["boxW"] as? Double,
      let boxH = args["boxH"] as? Double
    else {
      result(FlutterError(code: "bad_args", message: "缺少参数", details: nil))
      return
    }

    // 跟踪放在后台队列:上千帧要跑好几秒,不能占着主线程
    DispatchQueue.global(qos: .userInitiated).async {
      // 锚点:每 5 个一组 [帧序号, x, y, w, h](已是归一化坐标)
      var anchors: [Int: CGRect] = [:]
      if let flat = args["anchors"] as? [Double], flat.count >= 5 {
        var i = 0
        while i + 4 < flat.count {
          let f = Int(flat[i].rounded())
          anchors[f] = CGRect(
            x: flat[i + 1], y: flat[i + 2], width: flat[i + 3], height: flat[i + 4])
          i += 5
        }
      }
      let out = self.track(
        path: path, w: w, h: h, frames: frames, fps: fps,
        box: CGRect(x: boxX, y: boxY, width: boxW, height: boxH),
        anchors: anchors)
      DispatchQueue.main.async { result(out) }
    }
  }

  /// 返回扁平数组,每帧 5 个值:[t, cx, cy, confidence, ok]
  ///
  /// [anchors] 是"重新捕获点":键为帧序号,值为归一化框(左上原点)。
  /// 到了这些帧就用识别出来的新位置把跟踪器重新初始化 —— 长视频里
  /// Vision 跟踪器也会慢慢飘,每 10 秒拉回来一次能显著延长可用时长。
  private func track(
    path: String, w: Int, h: Int, frames: Int, fps: Double, box: CGRect,
    anchors: [Int: CGRect] = [:]
  ) -> [Double] {
    var out: [Double] = []
    guard w > 0, h > 0, frames > 0,
      let data = try? Data(contentsOf: URL(fileURLWithPath: path))
    else { return out }

    let frameBytes = w * h
    let handler = VNSequenceRequestHandler()

    // 首帧观测:像素(左上原点) → Vision 归一化(左下原点)
    var last = VNDetectedObjectObservation(
      boundingBox: CGRect(
        x: box.minX / Double(w),
        y: 1.0 - (box.maxY / Double(h)),
        width: box.width / Double(w),
        height: box.height / Double(h)))

    var lostStreak = 0
    for f in 0..<frames {
      let off = f * frameBytes
      if off + frameBytes > data.count { break }
      guard let img = grayImage(data: data, offset: off, w: w, h: h) else { break }

      // 重新捕获点:用识别出来的新位置重建观测,把跟踪器拉回正确位置
      if let a = anchors[f], f > 0 {
        last = VNDetectedObjectObservation(
          boundingBox: CGRect(
            x: a.minX, y: 1.0 - a.maxY, width: a.width, height: a.height))
        lostStreak = 0
      }

      let req = VNTrackObjectRequest(detectedObjectObservation: last)
      req.trackingLevel = .accurate
      var obs: VNDetectedObjectObservation? = nil
      do {
        try handler.perform([req], on: img)
        if let r = req.results?.first as? VNDetectedObjectObservation {
          obs = r
        }
      } catch {
        obs = nil
      }

      let conf = obs?.confidence ?? 0
      if let o = obs, conf > 0.25 {
        last = o
        lostStreak = 0
        let bb = o.boundingBox
        out.append(Double(f) / fps)
        out.append(bb.midX * Double(w))
        out.append((1.0 - bb.midY) * Double(h))
        out.append(Double(conf))
        out.append(1.0)
      } else {
        // 跟丢:沿用上一次位置并标记不可信,连续跟丢太多就提前结束
        lostStreak += 1
        let bb = last.boundingBox
        out.append(Double(f) / fps)
        out.append(bb.midX * Double(w))
        out.append((1.0 - bb.midY) * Double(h))
        out.append(Double(conf))
        out.append(0.0)
        if lostStreak > 60 { break }
      }
    }
    return out
  }

  /// 从整段灰度数据里切一帧出来构造成 CGImage(8bit 灰度)
  private func grayImage(data: Data, offset: Int, w: Int, h: Int) -> CGImage? {
    let sub = data.subdata(in: offset..<(offset + w * h))
    guard let provider = CGDataProvider(data: sub as CFData) else { return nil }
    return CGImage(
      width: w, height: h,
      bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: w,
      space: CGColorSpaceCreateDeviceGray(),
      bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
      provider: provider, decode: nil, shouldInterpolate: false,
      intent: .defaultIntent)
  }
}

/// 事件通道的 StreamHandler:把 sink 交给插件,让每帧跟踪结果能推给 Dart
public class LiveTrackerStreamHandler: NSObject, FlutterStreamHandler {
  private weak var plugin: VisionTrackerPlugin?
  init(plugin: VisionTrackerPlugin) {
    self.plugin = plugin
  }
  public func onListen(
    withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink
  ) -> FlutterError? {
    plugin?.liveSink = events
    return nil
  }
  public func onCancel(withArguments arguments: Any?) -> FlutterError? {
    plugin?.liveSink = nil
    return nil
  }
}
