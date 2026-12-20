//
//  AirPlayCastController.swift
//  Kadr (IINA fork)
//
//  Streams the current file to an AirPlay receiver (Apple TV or an AirPlay 2 smart TV).
//  mpv cannot send video over AirPlay, so the file is played by AVPlayer, which supports
//  real AirPlay video streaming ("external playback"). Files that AVFoundation cannot
//  open (MKV, AVI, …) are remuxed to HLS on the fly by HLSRemuxSession.
//

import AVFoundation
import AVKit
import Cocoa

final class AirPlayCastController: NSWindowController, NSWindowDelegate {

  private let sourceURL: URL
  private let title: String
  private weak var mpvPlayer: PlayerCore?
  private let initialPosition: Double
  private let forceAAC: Bool
  private let compatibilityMode: Bool

  private let avPlayer = AVPlayer()
  private let playerView = AVPlayerView()
  private let routePicker = AVRoutePickerView()
  private let statusLabel = NSTextField(labelWithString: "")
  private let audioPopup = NSPopUpButton()
  private let subtitlePopup = NSPopUpButton()
  private let backButton = NSButton()
  private let jumpField = NSTextField()
  private let jumpButton = NSButton()

  private var remux: HLSRemuxSession?
  private var probe: KadrMediaProbe?
  private var directPublishedPath: String?
  private var timeObserver: Any?
  private var statusObservation: NSKeyValueObservation?
  private var externalObservation: NSKeyValueObservation?
  private var isRestartingRemux = false

  /// Called when the window closes, with the position (seconds in the source file).
  var onFinish: ((Double?) -> Void)?

  init(url: URL, title: String, player: PlayerCore?, position: Double, forceAAC: Bool, compatibilityMode: Bool) {
    self.sourceURL = url
    self.title = title
    self.mpvPlayer = player
    self.initialPosition = position
    self.forceAAC = forceAAC
    self.compatibilityMode = compatibilityMode
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 720, height: 470),
                          styleMask: [.titled, .closable, .resizable, .miniaturizable],
                          backing: .buffered, defer: false)
    window.title = "AirPlay — \(title)"
    window.minSize = NSSize(width: 560, height: 360)
    super.init(window: window)
    window.delegate = self
    window.isReleasedWhenClosed = false
    buildUI()
    window.center()
  }

  required init?(coder: NSCoder) { fatalError("not supported") }

  // MARK: - UI

  private func buildUI() {
    guard let content = window?.contentView else { return }

    playerView.player = avPlayer
    playerView.controlsStyle = .floating
    playerView.showsFullScreenToggleButton = true
    playerView.translatesAutoresizingMaskIntoConstraints = false

    avPlayer.allowsExternalPlayback = true

    routePicker.player = avPlayer
    routePicker.isRoutePickerButtonBordered = false
    routePicker.toolTip = "Обрати телевізор AirPlay"
    routePicker.translatesAutoresizingMaskIntoConstraints = false

    statusLabel.lineBreakMode = .byTruncatingTail
    statusLabel.textColor = .secondaryLabelColor
    statusLabel.font = .systemFont(ofSize: 12)
    statusLabel.translatesAutoresizingMaskIntoConstraints = false
    statusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

    audioPopup.target = self
    audioPopup.action = #selector(audioChanged(_:))
    audioPopup.toolTip = "Аудіодоріжка"
    subtitlePopup.target = self
    subtitlePopup.action = #selector(subtitleChanged(_:))
    subtitlePopup.toolTip = "Субтитри"
    subtitlePopup.isHidden = true

    backButton.title = "Повернути на Mac"
    backButton.bezelStyle = .rounded
    backButton.target = self
    backButton.action = #selector(returnToMac(_:))

    let routeLabel = NSTextField(labelWithString: "Телевізор:")
    // Jump to any position of a remuxed (MKV …) stream: restarts the stream from that point.
    jumpField.placeholderString = "гг:хх:сс"
    jumpField.toolTip = "Перейти до моменту фільму"
    jumpField.widthAnchor.constraint(equalToConstant: 72).isActive = true
    jumpField.target = self
    jumpField.action = #selector(jump(_:))
    jumpButton.title = "Перейти"
    jumpButton.bezelStyle = .rounded
    jumpButton.target = self
    jumpButton.action = #selector(jump(_:))
    jumpField.isHidden = true
    jumpButton.isHidden = true

    let bar = NSStackView(views: [routeLabel, routePicker, audioPopup, subtitlePopup, statusLabel, jumpField, jumpButton, backButton])
    bar.orientation = .horizontal
    bar.spacing = 10
    bar.edgeInsets = NSEdgeInsets(top: 8, left: 12, bottom: 8, right: 12)
    bar.translatesAutoresizingMaskIntoConstraints = false
    bar.setHuggingPriority(.defaultLow, for: .horizontal)

    content.addSubview(playerView)
    content.addSubview(bar)
    NSLayoutConstraint.activate([
      playerView.topAnchor.constraint(equalTo: content.topAnchor),
      playerView.leadingAnchor.constraint(equalTo: content.leadingAnchor),
      playerView.trailingAnchor.constraint(equalTo: content.trailingAnchor),
      playerView.bottomAnchor.constraint(equalTo: bar.topAnchor),
      bar.leadingAnchor.constraint(equalTo: content.leadingAnchor),
      bar.trailingAnchor.constraint(equalTo: content.trailingAnchor),
      bar.bottomAnchor.constraint(equalTo: content.bottomAnchor),
      bar.heightAnchor.constraint(equalToConstant: 44),
      routePicker.widthAnchor.constraint(equalToConstant: 30),
      routePicker.heightAnchor.constraint(equalToConstant: 30),
    ])

    externalObservation = avPlayer.observe(\.isExternalPlaybackActive, options: [.new]) { [weak self] player, _ in
      DispatchQueue.main.async { self?.updateExternalStatus(player.isExternalPlaybackActive) }
    }
  }

  private func setStatus(_ text: String) {
    statusLabel.stringValue = text
  }

  private func updateExternalStatus(_ active: Bool) {
    setStatus(active ? "Відтворюється на телевізорі через AirPlay" : "Натисніть значок AirPlay і оберіть телевізор")
  }

  // MARK: - Start

  func start() {
    showWindow(nil)
    window?.makeKeyAndOrderFront(nil)
    setStatus("Перевіряю формат файлу…")

    let asset = AVURLAsset(url: sourceURL)
    asset.loadValuesAsynchronously(forKeys: ["playable"]) { [weak self] in
      DispatchQueue.main.async {
        guard let self = self else { return }
        var error: NSError?
        let playable = asset.statusOfValue(forKey: "playable", error: &error) == .loaded && asset.isPlayable
        let ext = self.sourceURL.pathExtension.lowercased()
        let nativeContainer = ["mp4", "m4v", "mov"].contains(ext)
        if playable && nativeContainer {
          self.startDirect(asset: asset)
        } else {
          self.startRemux(at: self.initialPosition, audioIndex: -1)
        }
      }
    }
  }

  /// MP4 / MOV that AVFoundation plays itself.
  private func startDirect(asset: AVURLAsset) {
    if compatibilityMode {
      // Serve through our HTTP server; some TVs handle a URL better than a pushed stream.
      CastHTTPServer.shared.start { [weak self] ok in
        guard let self = self else { return }
        let path = CastHTTPServer.shared.publish(file: self.sourceURL)
        guard ok, let url = CastHTTPServer.shared.url(for: path) else {
          self.setStatus("Не вдалося запустити локальний сервер")
          return
        }
        self.directPublishedPath = path
        self.play(item: AVPlayerItem(url: url), seekTo: self.initialPosition, offset: 0)
      }
    } else {
      play(item: AVPlayerItem(asset: asset), seekTo: initialPosition, offset: 0)
    }
    loadMediaSelection(for: asset)
  }

  private func startRemux(at position: Double, audioIndex: Int32) {
    remux?.stop()
    setStatus("Готую потік для AirPlay (без перекодування відео)…")
    if probe == nil {
      let url = sourceURL
      DispatchQueue.global(qos: .userInitiated).async { [weak self] in
        let probe = KadrRemuxer.probeFile(url.path)
        DispatchQueue.main.async {
          guard let self = self else { return }
          self.probe = probe
          self.fillAudioPopupFromProbe()
          if let probe = probe, !probe.videoIsAirPlayCompatible {
            self.setStatus("Відео у форматі \(probe.videoCodecName) AirPlay не приймає. Спробуйте DLNA або AirPlay-дисплей.")
            return
          }
          self.launchRemux(at: position, audioIndex: audioIndex)
        }
      }
    } else {
      launchRemux(at: position, audioIndex: audioIndex)
    }
  }

  @objc private func jump(_ sender: Any?) {
    let parts = jumpField.stringValue.split(separator: ":").map { Double($0.trimmingCharacters(in: .whitespaces)) ?? 0 }
    guard !parts.isEmpty else { return }
    let seconds = parts.reduce(0) { $0 * 60 + $1 }
    if let duration = probe?.duration, duration > 0, seconds >= duration { return }
    let now = avPlayer.currentTime().seconds
    if let remux = remux, now.isFinite,
       remux.canSeek(to: seconds - remux.startOffset, currentPosition: now) {
      avPlayer.seek(to: CMTime(seconds: seconds - remux.startOffset, preferredTimescale: 600))
      return
    }
    let index = Int32(audioPopup.selectedItem?.tag ?? -1)
    startRemux(at: seconds, audioIndex: audioPopup.isHidden ? -1 : index)
  }

  private func launchRemux(at position: Double, audioIndex: Int32) {
    jumpField.isHidden = false
    jumpButton.isHidden = false
    let session = HLSRemuxSession(source: sourceURL, startTime: position, audioStreamIndex: audioIndex, forceAAC: forceAAC)
    remux = session
    isRestartingRemux = true
    session.start { [weak self, weak session] result in
      guard let self = self, let session = session, session === self.remux else { return }
      self.isRestartingRemux = false
      switch result {
      case .success(let url):
        let offset = session.startOffset
        self.play(item: AVPlayerItem(url: url), seekTo: max(0, position - offset), offset: offset)
      case .failure(let error):
        self.setStatus(error.localizedDescription)
      }
    }
  }

  private var timeOffset: Double = 0

  private func play(item: AVPlayerItem, seekTo: Double, offset: Double) {
    timeOffset = offset
    statusObservation = item.observe(\.status, options: [.new]) { [weak self] item, _ in
      DispatchQueue.main.async {
        guard let self = self else { return }
        switch item.status {
        case .readyToPlay:
          if seekTo > 0.5 {
            self.avPlayer.seek(to: CMTime(seconds: seekTo, preferredTimescale: 600),
                               toleranceBefore: .zero, toleranceAfter: .zero)
          }
          self.avPlayer.play()
          self.updateExternalStatus(self.avPlayer.isExternalPlaybackActive)
          self.statusObservation = nil
        case .failed:
          self.setStatus("Помилка відтворення: \(item.error?.localizedDescription ?? "невідома")")
        default:
          break
        }
      }
    }
    avPlayer.replaceCurrentItem(with: item)
    installTimeObserver()
  }

  private func installTimeObserver() {
    if let obs = timeObserver { avPlayer.removeTimeObserver(obs) }
    timeObserver = avPlayer.addPeriodicTimeObserver(forInterval: CMTime(seconds: 1, preferredTimescale: 10),
                                                    queue: .main) { [weak self] time in
      guard let self = self, let remux = self.remux, !self.isRestartingRemux else { return }
      let t = time.seconds
      guard t.isFinite else { return }
      remux.update(playbackPosition: t)
    }
  }

  /// Current position in the source file.
  var currentSourcePosition: Double? {
    let t = avPlayer.currentTime().seconds
    return t.isFinite ? t + timeOffset : nil
  }

  // MARK: - Tracks

  private func fillAudioPopupFromProbe() {
    audioPopup.removeAllItems()
    guard let streams = probe?.audioStreams, !streams.isEmpty else {
      audioPopup.isHidden = true
      return
    }
    for s in streams {
      var parts: [String] = []
      if let lang = s.language { parts.append(lang) }
      if let t = s.title { parts.append(t) }
      parts.append("\(s.codecName) \(s.channels)ch")
      audioPopup.addItem(withTitle: parts.joined(separator: " · "))
      audioPopup.lastItem?.tag = Int(s.streamIndex)
    }
    // Preselect the track that is active in mpv, if we know it.
    if let ffIndex = mpvPlayer.flatMap({ Self.currentAudioFFIndex(of: $0) }),
       let idx = streams.firstIndex(where: { Int($0.streamIndex) == ffIndex }) {
      audioPopup.selectItem(at: idx)
    }
    audioPopup.isHidden = false
  }

  private static func currentAudioFFIndex(of player: PlayerCore) -> Int? {
    let aid = player.mpv.getInt("aid")
    guard aid > 0 else { return nil }
    let count = player.mpv.getInt("track-list/count")
    for i in 0..<count where player.mpv.getString("track-list/\(i)/type") == "audio" &&
      player.mpv.getInt("track-list/\(i)/id") == aid {
      let ff = player.mpv.getInt("track-list/\(i)/ff-index")
      return ff >= 0 ? ff : nil
    }
    return nil
  }

  private var audioOptions: [AVMediaSelectionOption] = []
  private var subtitleOptions: [AVMediaSelectionOption] = []

  private func loadMediaSelection(for asset: AVURLAsset) {
    asset.loadValuesAsynchronously(forKeys: ["availableMediaCharacteristicsWithMediaSelectionOptions"]) { [weak self] in
      DispatchQueue.main.async {
        guard let self = self else { return }
        self.audioPopup.removeAllItems()
        if let group = asset.mediaSelectionGroup(forMediaCharacteristic: .audible), group.options.count > 1 {
          self.audioOptions = group.options
          group.options.forEach { self.audioPopup.addItem(withTitle: $0.displayName) }
          self.audioPopup.isHidden = false
        } else {
          self.audioPopup.isHidden = true
        }
        self.subtitlePopup.removeAllItems()
        if let group = asset.mediaSelectionGroup(forMediaCharacteristic: .legible), !group.options.isEmpty {
          self.subtitleOptions = group.options
          self.subtitlePopup.addItem(withTitle: "Без субтитрів")
          group.options.forEach { self.subtitlePopup.addItem(withTitle: $0.displayName) }
          self.subtitlePopup.isHidden = false
        }
      }
    }
  }

  @objc private func audioChanged(_ sender: NSPopUpButton) {
    if remux != nil {
      // Remuxed stream: restart from the current position with the new track.
      let pos = currentSourcePosition ?? initialPosition
      let index = Int32(sender.selectedItem?.tag ?? -1)
      startRemux(at: pos, audioIndex: index)
      return
    }
    guard let item = avPlayer.currentItem,
          let group = item.asset.mediaSelectionGroup(forMediaCharacteristic: .audible),
          sender.indexOfSelectedItem >= 0, sender.indexOfSelectedItem < audioOptions.count else { return }
    item.select(audioOptions[sender.indexOfSelectedItem], in: group)
  }

  @objc private func subtitleChanged(_ sender: NSPopUpButton) {
    guard let item = avPlayer.currentItem,
          let group = item.asset.mediaSelectionGroup(forMediaCharacteristic: .legible) else { return }
    let i = sender.indexOfSelectedItem - 1
    item.select(i >= 0 && i < subtitleOptions.count ? subtitleOptions[i] : nil, in: group)
  }

  // MARK: - Finish

  @objc private func returnToMac(_ sender: Any?) {
    window?.close()
  }

  func windowWillClose(_ notification: Notification) {
    let position = currentSourcePosition
    avPlayer.pause()
    if let obs = timeObserver { avPlayer.removeTimeObserver(obs); timeObserver = nil }
    avPlayer.replaceCurrentItem(with: nil)
    remux?.stop()
    remux = nil
    if let path = directPublishedPath { CastHTTPServer.shared.unpublish(path: path) }
    onFinish?(position)
  }
}
