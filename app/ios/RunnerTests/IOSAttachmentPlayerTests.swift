import AVFoundation
import CoreVideo
import Foundation
import XCTest
@testable import Runner

@MainActor
final class IOSAttachmentPlayerTests: XCTestCase {
  private func fixture() throws -> URL {
    try XCTUnwrap(Bundle(for: Self.self).url(forResource: "attachment-fixture", withExtension: "mp4"))
  }

  private func prepared(_ clip: IOSAttachmentPlayer) async -> ([String: Any]?, String?) {
    await withCheckedContinuation { continuation in
      clip.prepare { info, error in continuation.resume(returning: (info, error)) }
    }
  }

  // The bundled, silent, 48x32 blue fixture has five frames over one second.
  func testVideoDisplaysLocalClipAndSeeksWithoutStartingPausedPlayer() async throws {
    let src = try fixture()
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).mp4")
    try FileManager.default.copyItem(at: src, to: url)
    defer { try? FileManager.default.removeItem(at: url) }
    XCTAssertNotNil(IOSAttachmentPlayer.file(url.path))
    let clip = IOSAttachmentPlayer(url: url, audioOnly: false)
    defer { clip.close() }
    let (info, error) = await prepared(clip)
    XCTAssertNil(error)
    XCTAssertEqual(info?["width"] as? Int, 48)
    XCTAssertEqual(info?["height"] as? Int, 32)
    XCTAssertEqual(info?["durationMs"] as? Int64, 1000)
    XCTAssertEqual(clip.state["playing"] as? Bool, false)
    XCTAssertNotNil(IOSAttachmentPlayer.poster(url))
    // A reported playback rate alone does not prove Flutter has a frame.
    let frame = expectation(description: "AVPlayer produced a texture frame")
    clip.frameReady = { [weak clip] in
      clip?.frameReady = nil
      frame.fulfill()
    }
    try clip.play()
    await fulfillment(of: [frame], timeout: 10)
    clip.pause()
    let image = try XCTUnwrap(clip.copyPixelBuffer()).takeRetainedValue()
    XCTAssertEqual(CVPixelBufferGetWidth(image), 48)
    XCTAssertEqual(CVPixelBufferGetHeight(image), 32)
    await withCheckedContinuation { continuation in clip.seek(600) { continuation.resume() } }
    XCTAssertEqual(clip.state["positionMs"] as? Int64, 600)
    clip.speed(2)
    XCTAssertEqual(clip.player.rate, 0)
    try clip.play()
    XCTAssertEqual(clip.player.rate, 2)
    clip.pause()
    XCTAssertEqual(clip.player.rate, 0)
    clip.close()
    XCTAssertFalse(clip.isReady)
    XCTAssertNil(clip.copyPixelBuffer())
  }

  func testAudioWithoutPictureAndVideoWithoutAudio() async throws {
    // Generate an actual 8 kHz mono PCM WAVE file with a 100 ms silent sample.
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).wav")
    var bytes = Data()
    func ascii(_ s: String) { bytes.append(contentsOf: s.utf8) }
    func little<T: FixedWidthInteger>(_ v: T) {
      var value = v.littleEndian
      withUnsafeBytes(of: &value) { bytes.append(contentsOf: $0) }
    }
    ascii("RIFF"); little(UInt32(1636)); ascii("WAVEfmt "); little(UInt32(16))
    little(UInt16(1)); little(UInt16(1)); little(UInt32(8000)); little(UInt32(16000))
    little(UInt16(2)); little(UInt16(16)); ascii("data"); little(UInt32(1600)); bytes.append(Data(count: 1600))
    try bytes.write(to: url)
    defer { try? FileManager.default.removeItem(at: url) }
    let backend = AudioCoordinatorRecordingBackend()
    let coordinator = IOSAudioSessionCoordinator(session: backend)
    let clip = IOSAttachmentPlayer(url: url, audioOnly: true, coordinator: coordinator)
    defer { clip.close() }
    let (info, error) = await prepared(clip)
    XCTAssertNil(error); XCTAssertEqual(info?["width"] as? Int, 0)
    XCTAssertEqual(info?["height"] as? Int, 0); XCTAssertEqual(info?["durationMs"] as? Int64, 100)
    // A route loss before the first play cannot revoke a not-yet-held lease.
    coordinator.routeLost()
    try clip.play()
    XCTAssertTrue(backend.activations.isEmpty)
    XCTAssertEqual(clip.player.rate, 0)
    try clip.play(userInitiated: true)
    XCTAssertEqual(backend.activations, [true])
    clip.pause()
    XCTAssertEqual(backend.activations, [true, false])

    let notVideo = IOSAttachmentPlayer(url: url, audioOnly: false)
    defer { notVideo.close() }
    let (_, noVideo) = await prepared(notVideo)
    XCTAssertEqual(noVideo, "unsupported")
    let silentVideo = IOSAttachmentPlayer(url: try fixture(), audioOnly: true)
    defer { silentVideo.close() }
    let (_, noAudio) = await prepared(silentVideo)
    XCTAssertEqual(noAudio, "unsupported")
  }

  func testCancelPendingAndRejectNonlocalOrPlaylist() throws {
    let url = try fixture()
    let clip = IOSAttachmentPlayer(url: url, audioOnly: false)
    var receipts: [String?] = []
    clip.prepare { _, error in receipts.append(error) }
    clip.close(); clip.close()
    XCTAssertEqual(receipts, ["closed"])
    XCTAssertNil(IOSAttachmentPlayer.file("https://example.invalid/video.mp4"))
    XCTAssertNil(IOSAttachmentPlayer.file("relative.mov"))
    XCTAssertNil(IOSAttachmentPlayer.file(FileManager.default.temporaryDirectory.path))
    let playlist = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).m3u8")
    try Data("#EXTM3U".utf8).write(to: playlist)
    defer { try? FileManager.default.removeItem(at: playlist) }
    XCTAssertNil(IOSAttachmentPlayer.file(playlist.path))
  }
}
