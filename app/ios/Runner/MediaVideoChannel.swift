import AVFoundation
import Flutter
import UIKit

/// The shared Flutter attachment viewer owns the controls and materialization.
final class IOSMediaVideoChannel: NSObject {
  private let methods: FlutterMethodChannel
  private let textures: any FlutterTextureRegistry
  private var current: (id: Int64, clip: IOSAttachmentPlayer)?
  private let posters = DispatchQueue(label: "dsh.attachment.poster", qos: .utility)

  init(messenger: any FlutterBinaryMessenger, textures: any FlutterTextureRegistry) {
    self.textures = textures
    methods = FlutterMethodChannel(name: "dsh/media_video", binaryMessenger: messenger)
    super.init()
    methods.setMethodCallHandler { [weak self] call, result in
      guard let self else { return result(FlutterMethodNotImplemented) }
      self.handle(call, result)
    }
    NotificationCenter.default.addObserver(self, selector: #selector(pause),
      name: UIApplication.willResignActiveNotification, object: nil)
  }

  deinit {
    NotificationCenter.default.removeObserver(self)
    let active = current, registry = textures
    IOSAudioMainThreadCleanup {
      if let active { active.clip.close(); registry.unregisterTexture(active.id) }
    }.perform()
  }

  @objc private func pause() { current?.clip.pause() }

  private func close(_ id: Int64) {
    guard let active = current, active.id == id else { return }
    current = nil
    active.clip.close()
    textures.unregisterTexture(active.id)
  }

  private func handle(_ call: FlutterMethodCall, _ result: @escaping FlutterResult) {
    let args = arguments(call)
    let id = (args["texture"] as? NSNumber)?.int64Value ?? -1
    switch call.method {
    case "open", "poster":
      guard let url = IOSAttachmentPlayer.file(args["path"] as? String) else {
        return call.method == "poster" ? result(nil) : result(attachmentError("invalid"))
      }
      if call.method == "poster" {
        posters.async {
          let data = IOSAttachmentPlayer.poster(url)
          DispatchQueue.main.async { result(data.map { FlutterStandardTypedData(bytes: $0) }) }
        }
      } else {
        if let old = current { close(old.id) }
        let clip = IOSAttachmentPlayer(url: url, audioOnly: args["audio"] as? Bool == true)
        let id = textures.register(clip)
        current = (id, clip)
        clip.frameReady = { [weak self] in self?.textures.textureFrameAvailable(id) }
        clip.prepare { [weak self] info, error in
          if let info { return result(info.merging(["texture": id]) { _, new in new }) }
          self?.close(id)
          result(attachmentError(error ?? "unsupported"))
        }
      }
    case "close":
      close(id); result(nil)
    case "play", "pause", "seek", "state", "speed":
      guard let active = current, active.id == id, active.clip.isReady else {
        return result(attachmentError("closed"))
      }
      let clip = active.clip
      guard clip.player.currentItem?.status != .failed else {
        close(id); return result(attachmentError("playback"))
      }
      switch call.method {
      case "play":
        guard UIApplication.shared.applicationState == .active else { return result(attachmentError("background")) }
        // An unavailable lease leaves the viewer paused, ready for an explicit tap.
        try? clip.play(userInitiated: args["userInitiated"] as? Bool == true)
        result(nil)
      case "pause": clip.pause(); result(nil)
      case "seek":
        clip.seek((args["positionMs"] as? NSNumber)?.int64Value ?? 0) { result(nil) }
      case "speed": clip.speed((args["speed"] as? NSNumber)?.doubleValue ?? 1); result(nil)
      default: result(clip.state)
      }
    default: result(FlutterMethodNotImplemented)
    }
  }
}

private func attachmentError(_ code: String) -> FlutterError {
  FlutterError(code: code, message: nil, details: nil)
}

/// UIKit / AVPlayer lifecycle lives on main. The engine only reads the last
/// retained buffer on its raster thread. No network URLs or playlist inputs.
final class IOSAttachmentPlayer: NSObject, FlutterTexture {
  static func file(_ path: String?) -> URL? {
    guard let path, path.hasPrefix("/"), !path.contains("\0") else { return nil }
    let url = URL(fileURLWithPath: path).resolvingSymlinksInPath()
    let home = URL(fileURLWithPath: NSHomeDirectory()).resolvingSymlinksInPath().path
    guard url.path.hasPrefix(home + "/"), let values = try? url.resourceValues(forKeys: [.isRegularFileKey]),
      values.isRegularFile == true, !["m3u", "m3u8", "pls"].contains(url.pathExtension.lowercased())
    else { return nil }
    return url
  }

  private static func asset(_ url: URL) -> AVURLAsset {
    AVURLAsset(url: url, options: [AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue])
  }

  static func poster(_ url: URL) -> Data? {
    let generator = AVAssetImageGenerator(asset: asset(url))
    generator.appliesPreferredTrackTransform = true
    generator.maximumSize = CGSize(width: 480, height: 480)
    guard let frame = try? generator.copyCGImage(at: .zero, actualTime: nil) else { return nil }
    return UIImage(cgImage: frame).jpegData(compressionQuality: 0.8)
  }

  let player = AVPlayer()
  var frameReady: (() -> Void)?
  private let asset: AVURLAsset
  private let audioOnly: Bool
  private let coordinator: IOSAudioSessionCoordinator
  private let openingEnvironment: UUID
  private let audio: IOSAudioSessionLease
  private var audible = false
  private var requestedRate: Float = 1
  private var statusWatch: NSKeyValueObservation?
  private var output: AVPlayerItemVideoOutput?
  private var link: CADisplayLink?
  private let lock = NSLock()
  private var lastFrame: CVPixelBuffer?
  private var reply: (([String: Any]?, String?) -> Void)?
  private(set) var isReady = false
  private var ended = false
  private var disposed = false
  private var duration: Int64 = 0

  init(url: URL, audioOnly: Bool, coordinator: IOSAudioSessionCoordinator = .shared) {
    self.coordinator = coordinator
    openingEnvironment = coordinator.environmentGeneration
    audio = IOSAudioSessionLease(role: .nativeMedia, coordinator: coordinator)
    self.asset = Self.asset(url)
    self.audioOnly = audioOnly
    super.init()
    audio.onRevoked = { [weak self] _ in self?.pause() }
  }

  static func ms(_ time: CMTime) -> Int64 {
    let s = time.seconds
    guard s.isFinite, s >= 0, s < Double(Int64.max) / 1000 else { return 0 }
    return Int64((s * 1000).rounded())
  }

  func prepare(_ completion: @escaping ([String: Any]?, String?) -> Void) {
    reply = completion
    DispatchQueue.main.asyncAfter(deadline: .now() + 20) { [weak self] in self?.finish(nil, "timeout") }
    let keys = ["playable", "tracks", "duration"] + (audioOnly ? ["commonMetadata"] : [])
    asset.loadValuesAsynchronously(forKeys: keys) { [weak self] in
      DispatchQueue.main.async { self?.configure() }
    }
  }

  private func finish(_ info: [String: Any]?, _ error: String?) {
    let callback = reply; reply = nil
    callback?(info, error)
  }

  private func configure() {
    guard !disposed, reply != nil else { return }
    let video = asset.tracks(withMediaType: .video).first
    audible = !asset.tracks(withMediaType: .audio).isEmpty
    guard asset.isPlayable, audioOnly ? audible : video != nil else { return finish(nil, "unsupported") }
    let item = AVPlayerItem(asset: asset)
    duration = Self.ms(asset.duration)
    var size = CGSize.zero
    if !audioOnly, let video {
      size = video.naturalSize.applying(video.preferredTransform)
      guard abs(size.width) >= 1, abs(size.height) >= 1 else { return finish(nil, "unsupported") }
      if !video.preferredTransform.isIdentity { item.videoComposition = AVVideoComposition(propertiesOf: asset) }
      let out = AVPlayerItemVideoOutput(pixelBufferAttributes: [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
      ])
      item.add(out); output = out
    }
    var info: [String: Any] = ["width": Int(abs(size.width).rounded()), "height": Int(abs(size.height).rounded()),
      "durationMs": duration, "rotation": 0]
    if audioOnly {
      let tags = asset.commonMetadata
      func tag(_ key: AVMetadataIdentifier) -> AVMetadataItem? {
        AVMetadataItem.metadataItems(from: tags, filteredByIdentifier: key).first
      }
      info["title"] = tag(.commonIdentifierTitle)?.stringValue
      info["artist"] = tag(.commonIdentifierArtist)?.stringValue
      if let art = tag(.commonIdentifierArtwork)?.dataValue, !art.isEmpty, art.count <= 8 * 1024 * 1024 {
        info["artwork"] = FlutterStandardTypedData(bytes: art)
      }
    }
    let readyInfo = info
    player.isMuted = !audible
    player.actionAtItemEnd = .pause
    player.replaceCurrentItem(with: item)
    NotificationCenter.default.addObserver(self, selector: #selector(didEnd),
      name: .AVPlayerItemDidPlayToEndTime, object: item)
    NotificationCenter.default.addObserver(self, selector: #selector(didFail),
      name: .AVPlayerItemFailedToPlayToEndTime, object: item)
    statusWatch = item.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
      DispatchQueue.main.async { [weak self] in
        guard let self, !self.disposed else { return }
        switch item.status {
        case .readyToPlay: self.isReady = true; self.finish(readyInfo, nil)
        case .failed: self.pause(); self.finish(nil, "unsupported")
        default: break
        }
      }
    }
  }

  func play(userInitiated: Bool = false) throws {
    guard isReady, !disposed else { return }
    if audible, !audio.isValid {
      // Headphones can disconnect while AVPlayer is still preparing, before
      // there is a lease to revoke. Only a new tap may use the new route.
      if userInitiated { coordinator.retry(userInitiated: true) }
      else if coordinator.environmentGeneration != openingEnvironment { return }
      audio.release()
      audio.setOutputStop { [player] in player.pause() }
      try audio.acquire()
    }
    if ended { player.seek(to: .zero); ended = false }
    if output != nil, link == nil {
      let display = CADisplayLink(target: self, selector: #selector(frame))
      display.add(to: .main, forMode: .common)
      link = display
    }
    link?.isPaused = false
    player.playImmediately(atRate: requestedRate)
  }

  func pause() { player.pause(); link?.isPaused = true; audio.release() }
  func speed(_ value: Double) {
    requestedRate = Float(min(4, max(0.25, value.isFinite ? value : 1)))
    if player.rate != 0 { player.rate = requestedRate }
  }

  func seek(_ position: Int64, done: @escaping () -> Void) {
    ended = false
    let target = CMTime(value: min(duration, max(0, position)), timescale: 1000)
    player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
      DispatchQueue.main.async { self?.frame(); done() }
    }
  }

  var state: [String: Any] {
    ["positionMs": Self.ms(player.currentTime()), "durationMs": duration, "playing": player.timeControlStatus == .playing]
  }

  @objc private func didEnd() {
    DispatchQueue.main.async { [weak self] in self?.ended = true; self?.pause() }
  }
  @objc private func didFail() {
    DispatchQueue.main.async { [weak self] in self?.isReady = false; self?.pause(); self?.finish(nil, "playback") }
  }
  @objc private func frame() {
    guard !disposed, let out = output else { return }
    let t = out.itemTime(forHostTime: CACurrentMediaTime())
    guard out.hasNewPixelBuffer(forItemTime: t), let buffer = out.copyPixelBuffer(forItemTime: t, itemTimeForDisplay: nil)
    else { return }
    lock.lock(); lastFrame = buffer; lock.unlock()
    frameReady?()
  }

  func copyPixelBuffer() -> Unmanaged<CVPixelBuffer>? {
    lock.lock(); defer { lock.unlock() }
    return lastFrame.map { Unmanaged.passRetained($0) }
  }

  func close() {
    guard !disposed else { return }
    disposed = true; isReady = false
    pause(); link?.invalidate(); link = nil
    NotificationCenter.default.removeObserver(self)
    statusWatch?.invalidate(); statusWatch = nil
    asset.cancelLoading()
    player.replaceCurrentItem(with: nil); output = nil
    lock.lock(); lastFrame = nil; lock.unlock()
    finish(nil, "closed")
  }
}
