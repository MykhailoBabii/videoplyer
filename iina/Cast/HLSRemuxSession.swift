//
//  HLSRemuxSession.swift
//  Kadr (IINA fork)
//
//  Runs a KadrRemuxer into a temporary directory, publishes that directory on the
//  local HTTP server and keeps disk usage bounded while the TV is playing.
//

import Foundation

final class HLSRemuxSession {

  let sourceURL: URL
  let audioStreamIndex: Int32
  let forceAAC: Bool

  private let remuxer: KadrRemuxer
  private let directory: URL
  private var publishedPath: String?
  private var timer: Timer?
  private var readyCallback: ((Result<URL, Error>) -> Void)?

  /// Seconds of media to prepare ahead of the current playback position.
  private let lookAhead: Double = 240
  /// Seconds of already played media kept on disk (for short seeks backwards).
  private let keepBehind: Double = 120

  /// Position in the source file where the HLS stream starts.
  var startOffset: Double { remuxer.actualStartTime }
  /// Media duration available so far, relative to `startOffset`.
  var producedSeconds: Double { remuxer.producedSeconds }
  var isFinished: Bool { remuxer.finished }
  var errorMessage: String? { remuxer.errorMessage }

  struct RemuxError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
  }

  init(source: URL, startTime: Double, audioStreamIndex: Int32, forceAAC: Bool) {
    self.sourceURL = source
    self.audioStreamIndex = audioStreamIndex
    self.forceAAC = forceAAC
    directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("kadr-hls", isDirectory: true)
      .appendingPathComponent(UUID().uuidString, isDirectory: true)
    try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    remuxer = KadrRemuxer(inputPath: source.path,
                          outputDirectory: directory.path,
                          startTime: startTime,
                          audioStreamIndex: audioStreamIndex,
                          forceAACAudio: forceAAC)
    remuxer.allowedProducedSeconds = lookAhead
  }

  deinit {
    stop()
  }

  /// Starts remuxing; `completion` is called on the main queue with the playlist URL once
  /// the first segments exist.
  func start(completion: @escaping (Result<URL, Error>) -> Void) {
    readyCallback = completion
    CastHTTPServer.shared.start { [weak self] ok in
      guard let self = self else { return }
      guard ok else {
        self.finish(.failure(RemuxError(message: "Не вдалося запустити локальний сервер.")))
        return
      }
      self.publishedPath = CastHTTPServer.shared.publish(directory: self.directory)
      self.remuxer.start()
      self.timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
        self?.checkReady()
      }
    }
  }

  private func checkReady() {
    guard readyCallback != nil else { return }
    if let err = remuxer.errorMessage {
      finish(.failure(RemuxError(message: err)))
      return
    }
    let playlist = directory.appendingPathComponent(remuxer.playlistName)
    guard let text = try? String(contentsOf: playlist, encoding: .utf8) else {
      if remuxer.finished { finish(.failure(RemuxError(message: "Не вдалося підготувати потік."))) }
      return
    }
    let segments = text.components(separatedBy: "\n").filter { $0.hasSuffix(".m4s") }.count
    guard segments >= 2 || remuxer.finished else { return }
    guard let path = publishedPath,
          let url = CastHTTPServer.shared.url(for: path + remuxer.playlistName) else {
      finish(.failure(RemuxError(message: "Не знайдено адресу Mac у локальній мережі. Перевірте Wi-Fi.")))
      return
    }
    finish(.success(url))
  }

  private func finish(_ result: Result<URL, Error>) {
    let cb = readyCallback
    readyCallback = nil
    if case .failure = result { timer?.invalidate(); timer = nil }
    cb?(result)
  }

  /// Must be called regularly with the playback position relative to `startOffset`.
  func update(playbackPosition: Double) {
    remuxer.allowedProducedSeconds = playbackPosition + lookAhead
    cleanUp(before: playbackPosition - keepBehind)
  }

  /// Whether the given position (relative to `startOffset`) is still available on disk.
  func canSeek(to relative: Double, currentPosition: Double) -> Bool {
    guard relative >= max(0, currentPosition - keepBehind + 10) else { return false }
    return relative <= producedSeconds - 2 || (remuxer.finished && relative <= producedSeconds)
  }

  private var deletedUpTo = 0

  /// Deletes segments that ended before `time` (relative seconds).
  private func cleanUp(before time: Double) {
    guard time > 0 else { return }
    let playlist = directory.appendingPathComponent(remuxer.playlistName)
    guard let text = try? String(contentsOf: playlist, encoding: .utf8) else { return }
    var t = 0.0
    var duration = 0.0
    var index = 0
    for line in text.components(separatedBy: "\n") {
      if line.hasPrefix("#EXTINF:") {
        duration = Double(line.dropFirst(8).split(separator: ",").first ?? "0") ?? 0
      } else if line.hasSuffix(".m4s") {
        t += duration
        if t < time, index >= deletedUpTo {
          try? FileManager.default.removeItem(at: directory.appendingPathComponent(line))
          deletedUpTo = index + 1
        }
        index += 1
      }
    }
  }

  func stop() {
    timer?.invalidate()
    timer = nil
    remuxer.cancel()
    if let path = publishedPath {
      CastHTTPServer.shared.unpublish(path: path)
      publishedPath = nil
    }
    let dir = directory
    let remuxer = self.remuxer
    // Delete the files once the remuxer thread has stopped writing.
    DispatchQueue.global(qos: .utility).async {
      var waited = 0
      while !remuxer.finished && waited < 100 {
        usleep(100_000)
        waited += 1
      }
      try? FileManager.default.removeItem(at: dir)
    }
  }

  /// Removes leftovers from previous runs (e.g. after a crash).
  static func cleanUpTemporaryFiles() {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("kadr-hls", isDirectory: true)
    try? FileManager.default.removeItem(at: root)
  }
}
