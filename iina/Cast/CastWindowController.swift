//
//  CastWindowController.swift
//  Kadr (IINA fork)
//
//  "Транслювати на ТВ" panel: AirPlay, DLNA/UPnP and AirPlay-display modes.
//

import Cocoa

final class CastController: NSObject {

  static let shared = CastController()

  private var windowController: CastWindowController?

  @objc func showCastWindow(_ sender: Any?) {
    if windowController == nil {
      windowController = CastWindowController()
    }
    windowController?.refreshCurrentMedia()
    windowController?.showWindow(nil)
    windowController?.window?.makeKeyAndOrderFront(nil)
  }
}

final class CastWindowController: NSWindowController, NSWindowDelegate {

  // MARK: State

  private weak var player: PlayerCore?
  private var mediaURL: URL?

  private let discovery = SSDPDiscovery()
  private var renderers: [DLNARenderer] = []
  private var dlna: DLNAController?
  private var dlnaPublishedPath: String?
  private var dlnaTimer: Timer?
  private var dlnaDuration: Double = 0
  private var isSearching = false
  private var airPlay: AirPlayCastController?

  // MARK: UI

  private let fileLabel = NSTextField(labelWithString: "")
  private let airPlayButton = NSButton()
  private let forceAACCheckbox = NSButton(checkboxWithTitle: "Перетворювати звук в AAC (якщо ТВ не відтворює звук)", target: nil, action: nil)
  private let compatCheckbox = NSButton(checkboxWithTitle: "Режим сумісності для MP4: віддавати файл через HTTP", target: nil, action: nil)

  private let rendererPopup = NSPopUpButton()
  private let searchButton = NSButton()
  private let searchSpinner = NSProgressIndicator()
  private let dlnaCastButton = NSButton()
  private let dlnaPauseButton = NSButton()
  private let dlnaStopButton = NSButton()
  private let dlnaSlider = NSSlider()
  private let dlnaTimeLabel = NSTextField(labelWithString: "--:--")
  private let volumeSlider = NSSlider()
  private let dlnaStatus = NSTextField(wrappingLabelWithString: "")

  private let displayPopup = NSPopUpButton()
  private let displayButton = NSButton()

  private static let forceAACKey = "kadrCastForceAAC"
  private static let compatKey = "kadrCastCompatibilityMode"
  private static let lastRendererKey = "kadrCastLastRenderer"

  init() {
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 600),
                          styleMask: [.titled, .closable, .miniaturizable],
                          backing: .buffered, defer: false)
    window.title = "Транслювати на ТВ"
    super.init(window: window)
    window.delegate = self
    window.isReleasedWhenClosed = false
    HLSRemuxSession.cleanUpTemporaryFiles()
    buildUI()
    window.center()
    NotificationCenter.default.addObserver(self, selector: #selector(screensChanged),
                                           name: NSApplication.didChangeScreenParametersNotification, object: nil)
  }

  required init?(coder: NSCoder) { fatalError("not supported") }

  // MARK: - Layout

  private func sectionTitle(_ text: String) -> NSTextField {
    let label = NSTextField(labelWithString: text)
    label.font = .boldSystemFont(ofSize: 14)
    return label
  }

  private func note(_ text: String) -> NSTextField {
    let label = NSTextField(wrappingLabelWithString: text)
    label.font = .systemFont(ofSize: 11)
    label.textColor = .secondaryLabelColor
    label.preferredMaxLayoutWidth = 520
    return label
  }

  private func row(_ views: [NSView]) -> NSStackView {
    let s = NSStackView(views: views)
    s.orientation = .horizontal
    s.spacing = 8
    s.alignment = .centerY
    return s
  }

  private func separator() -> NSBox {
    let box = NSBox()
    box.boxType = .separator
    return box
  }

  private func buildUI() {
    guard let content = window?.contentView else { return }
    let defaults = UserDefaults.standard

    fileLabel.lineBreakMode = .byTruncatingMiddle
    fileLabel.font = .systemFont(ofSize: 12, weight: .medium)

    // AirPlay
    airPlayButton.title = "Транслювати через AirPlay"
    airPlayButton.bezelStyle = .rounded
    airPlayButton.keyEquivalent = "\r"
    airPlayButton.target = self
    airPlayButton.action = #selector(startAirPlay(_:))
    forceAACCheckbox.state = defaults.bool(forKey: Self.forceAACKey) ? .on : .off
    forceAACCheckbox.target = self
    forceAACCheckbox.action = #selector(optionChanged(_:))
    compatCheckbox.state = defaults.bool(forKey: Self.compatKey) ? .on : .off
    compatCheckbox.target = self
    compatCheckbox.action = #selector(optionChanged(_:))

    // DLNA
    rendererPopup.addItem(withTitle: "Шукаю телевізори…")
    rendererPopup.isEnabled = false
    rendererPopup.setContentHuggingPriority(.defaultLow, for: .horizontal)
    searchButton.title = "Оновити"
    searchButton.bezelStyle = .rounded
    searchButton.target = self
    searchButton.action = #selector(search(_:))
    searchSpinner.style = .spinning
    searchSpinner.controlSize = .small
    searchSpinner.isDisplayedWhenStopped = false

    dlnaCastButton.title = "Транслювати через DLNA"
    dlnaCastButton.bezelStyle = .rounded
    dlnaCastButton.target = self
    dlnaCastButton.action = #selector(startDLNA(_:))
    dlnaPauseButton.title = "Пауза"
    dlnaPauseButton.bezelStyle = .rounded
    dlnaPauseButton.target = self
    dlnaPauseButton.action = #selector(dlnaTogglePause(_:))
    dlnaStopButton.title = "Стоп"
    dlnaStopButton.bezelStyle = .rounded
    dlnaStopButton.target = self
    dlnaStopButton.action = #selector(dlnaStop(_:))
    dlnaSlider.minValue = 0
    dlnaSlider.maxValue = 1
    dlnaSlider.target = self
    dlnaSlider.action = #selector(dlnaSeek(_:))
    dlnaSlider.isContinuous = false
    dlnaSlider.setContentHuggingPriority(.defaultLow, for: .horizontal)
    dlnaTimeLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
    volumeSlider.minValue = 0
    volumeSlider.maxValue = 100
    volumeSlider.integerValue = 30
    volumeSlider.isContinuous = false
    volumeSlider.target = self
    volumeSlider.action = #selector(dlnaVolume(_:))
    volumeSlider.widthAnchor.constraint(equalToConstant: 110).isActive = true
    dlnaStatus.font = .systemFont(ofSize: 11)
    dlnaStatus.textColor = .secondaryLabelColor
    dlnaStatus.preferredMaxLayoutWidth = 520
    setDLNAControlsEnabled(false)

    // Display
    displayButton.title = "Перенести плеєр на цей екран"
    displayButton.bezelStyle = .rounded
    displayButton.target = self
    displayButton.action = #selector(moveToDisplay(_:))
    displayPopup.setContentHuggingPriority(.defaultLow, for: .horizontal)

    let stack = NSStackView(views: [
      fileLabel,
      separator(),
      sectionTitle("AirPlay"),
      note("Справжня трансляція відео на Apple TV або телевізор з AirPlay 2. MP4/MOV передаються як є, "
           + "MKV/AVI/TS на льоту перепаковуються без втрати якості (відео H.264 або HEVC). "
           + "Субтитри mpv у цьому режимі не показуються — для них використовуйте AirPlay-дисплей."),
      airPlayButton,
      forceAACCheckbox,
      compatCheckbox,
      separator(),
      sectionTitle("DLNA / UPnP"),
      note("Телевізор сам відкриває файл з Mac через локальну мережу. Підходить для Philips (Titan OS, Saphi, "
           + "Android TV), Samsung, LG, Sony. Формат має підтримувати сам телевізор; MKV з HEVC зазвичай працює."),
      row([rendererPopup, searchSpinner, searchButton]),
      row([dlnaCastButton, dlnaPauseButton, dlnaStopButton]),
      row([dlnaSlider, dlnaTimeLabel]),
      row([NSTextField(labelWithString: "Гучність ТВ:"), volumeSlider]),
      dlnaStatus,
      separator(),
      sectionTitle("AirPlay-дисплей (працює з будь-якими файлами і субтитрами)"),
      note("Пункт керування → Дублювання екрана → оберіть телевізор → «Використовувати як окремий дисплей». "
           + "Потім перенесіть плеєр на цей екран — все, що показує Kadr (субтитри, фільтри, будь-який кодек), "
           + "буде на ТВ. Якість залежить від Wi-Fi."),
      row([displayPopup, displayButton]),
    ])
    stack.orientation = .vertical
    stack.alignment = .leading
    stack.spacing = 10
    stack.edgeInsets = NSEdgeInsets(top: 16, left: 20, bottom: 16, right: 20)
    stack.translatesAutoresizingMaskIntoConstraints = false
    content.addSubview(stack)
    NSLayoutConstraint.activate([
      stack.topAnchor.constraint(equalTo: content.topAnchor),
      stack.leadingAnchor.constraint(equalTo: content.leadingAnchor),
      stack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
      stack.bottomAnchor.constraint(lessThanOrEqualTo: content.bottomAnchor),
      stack.widthAnchor.constraint(equalToConstant: 560),
    ])
    for view in stack.arrangedSubviews where view is NSBox || view is NSStackView {
      view.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -40).isActive = true
    }
    fileLabel.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -40).isActive = true

    screensChanged()
    search(nil)
  }

  // MARK: - Current media

  func refreshCurrentMedia() {
    let p = PlayerCore.lastActive
    player = p
    if let url = p.info.currentURL, url.isFileURL {
      mediaURL = url
      fileLabel.stringValue = "Файл: \(url.lastPathComponent)"
      airPlayButton.isEnabled = true
    } else if let url = p.info.currentURL {
      mediaURL = nil
      fileLabel.stringValue = "Мережеве відео (\(url.host ?? "URL")): трансляція доступна лише через AirPlay-дисплей"
      airPlayButton.isEnabled = false
    } else {
      mediaURL = nil
      fileLabel.stringValue = "Спочатку відкрийте відеофайл у плеєрі"
      airPlayButton.isEnabled = false
    }
    updateDLNAButtons()
  }

  private var currentPosition: Double {
    player?.info.videoPosition?.second ?? 0
  }

  @objc private func optionChanged(_ sender: Any?) {
    UserDefaults.standard.set(forceAACCheckbox.state == .on, forKey: Self.forceAACKey)
    UserDefaults.standard.set(compatCheckbox.state == .on, forKey: Self.compatKey)
  }

  // MARK: - AirPlay

  @objc private func startAirPlay(_ sender: Any?) {
    refreshCurrentMedia()
    guard let url = mediaURL else { return }
    airPlay?.close()
    let position = currentPosition
    player?.pause()
    let controller = AirPlayCastController(url: url,
                                           title: url.deletingPathExtension().lastPathComponent,
                                           player: player,
                                           position: position,
                                           forceAAC: forceAACCheckbox.state == .on,
                                           compatibilityMode: compatCheckbox.state == .on)
    controller.onFinish = { [weak self] pos in
      guard let self = self else { return }
      if let pos = pos, let player = self.player, player.info.currentURL == url {
        player.seek(absoluteSecond: pos)
      }
      self.airPlay = nil
    }
    airPlay = controller
    controller.start()
  }

  // MARK: - DLNA discovery

  @objc private func search(_ sender: Any?) {
    guard !isSearching else { return }
    isSearching = true
    searchSpinner.startAnimation(nil)
    searchButton.isEnabled = false
    let previous = selectedRenderer
    renderers.removeAll()
    rebuildRendererPopup(selecting: previous?.location)
    discovery.search(duration: 5, found: { [weak self] renderer in
      guard let self = self, !self.renderers.contains(renderer) else { return }
      self.renderers.append(renderer)
      let last = UserDefaults.standard.string(forKey: Self.lastRendererKey)
      self.rebuildRendererPopup(selecting: previous?.location ?? last.flatMap { URL(string: $0) })
    }, finished: { [weak self] in
      guard let self = self else { return }
      self.isSearching = false
      self.searchSpinner.stopAnimation(nil)
      self.searchButton.isEnabled = true
      self.rebuildRendererPopup(selecting: self.selectedRenderer?.location)
      if self.renderers.isEmpty {
        self.dlnaStatus.stringValue = "Телевізорів DLNA не знайдено. Переконайтеся, що ТВ увімкнений і в тій самій мережі, "
          + "а Kadr має доступ до локальної мережі (Системні параметри → Приватність і безпека → Локальна мережа)."
      }
    })
  }

  private var selectedRenderer: DLNARenderer? {
    let i = rendererPopup.indexOfSelectedItem
    return renderers.indices.contains(i) ? renderers[i] : nil
  }

  private func rebuildRendererPopup(selecting location: URL?) {
    rendererPopup.removeAllItems()
    if renderers.isEmpty {
      rendererPopup.addItem(withTitle: isSearching ? "Шукаю телевізори…" : "Нічого не знайдено")
      rendererPopup.isEnabled = false
    } else {
      renderers.forEach { rendererPopup.addItem(withTitle: $0.displayName) }
      rendererPopup.isEnabled = true
      if let loc = location, let i = renderers.firstIndex(where: { $0.location == loc }) {
        rendererPopup.selectItem(at: i)
      } else if let i = renderers.firstIndex(where: { $0.manufacturer.lowercased().contains("philips") }) {
        rendererPopup.selectItem(at: i)
      }
    }
    updateDLNAButtons()
  }

  // MARK: - DLNA playback

  private func updateDLNAButtons() {
    dlnaCastButton.isEnabled = mediaURL != nil && selectedRenderer != nil
  }

  private func setDLNAControlsEnabled(_ enabled: Bool) {
    [dlnaPauseButton, dlnaStopButton, dlnaSlider, volumeSlider].forEach { ($0 as NSControl).isEnabled = enabled }
  }

  @objc private func startDLNA(_ sender: Any?) {
    refreshCurrentMedia()
    guard let url = mediaURL, let renderer = selectedRenderer else { return }
    UserDefaults.standard.set(renderer.location.absoluteString, forKey: Self.lastRendererKey)
    stopDLNASession(sendStop: dlna != nil && dlna?.renderer != renderer)

    let startPosition = currentPosition
    player?.pause()
    dlnaStatus.stringValue = "Підключаюся до \(renderer.friendlyName)…"
    CastHTTPServer.shared.start { [weak self] ok in
      guard let self = self else { return }
      let path = CastHTTPServer.shared.publish(file: url)
      guard ok, let mediaHTTP = CastHTTPServer.shared.url(for: path, peerHost: renderer.host) else {
        self.dlnaStatus.stringValue = "Не вдалося запустити локальний сервер або визначити IP-адресу Mac."
        return
      }
      self.dlnaPublishedPath = path
      let controller = DLNAController(renderer: renderer)
      self.dlna = controller
      let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value
      controller.play(mediaURL: mediaHTTP,
                      title: url.deletingPathExtension().lastPathComponent,
                      mimeType: CastHTTPServer.mimeType(for: url),
                      size: size) { [weak self] error in
        guard let self = self else { return }
        if let error = error {
          self.dlnaStatus.stringValue = "Телевізор відхилив запит: \(error.localizedDescription). "
            + "Можливо, ТВ не підтримує цей формат — спробуйте AirPlay або AirPlay-дисплей."
          return
        }
        self.dlnaStatus.stringValue = "Відтворюється на \(renderer.friendlyName)"
        self.dlnaPauseButton.title = "Пауза"
        self.setDLNAControlsEnabled(true)
        self.startDLNAPolling()
        if startPosition > 5 {
          // TVs accept Seek only once playback has really started.
          DispatchQueue.main.asyncAfter(deadline: .now() + 3) { controller.seek(to: startPosition) }
        }
      }
    }
  }

  private func startDLNAPolling() {
    dlnaTimer?.invalidate()
    dlnaTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
      guard let self = self, let dlna = self.dlna else { return }
      dlna.positionInfo { info in
        guard let info = info else { return }
        if info.duration > 0 {
          self.dlnaDuration = info.duration
          self.dlnaSlider.maxValue = info.duration
        }
        if self.dlnaSlider.window?.currentEvent?.type != .leftMouseDragged {
          self.dlnaSlider.doubleValue = info.position
        }
        self.dlnaTimeLabel.stringValue = "\(DLNAController.hms(info.position)) / \(DLNAController.hms(self.dlnaDuration))"
      }
    }
  }

  @objc private func dlnaTogglePause(_ sender: Any?) {
    guard let dlna = dlna else { return }
    dlna.transportState { [weak self] state in
      if state == "PLAYING" {
        dlna.pause()
        self?.dlnaPauseButton.title = "Продовжити"
      } else {
        dlna.resume()
        self?.dlnaPauseButton.title = "Пауза"
      }
    }
  }

  @objc private func dlnaStop(_ sender: Any?) {
    let lastPosition = dlnaSlider.doubleValue
    stopDLNASession(sendStop: true)
    dlnaStatus.stringValue = "Трансляцію зупинено"
    if lastPosition > 0 { player?.seek(absoluteSecond: lastPosition) }
  }

  @objc private func dlnaSeek(_ sender: NSSlider) {
    dlna?.seek(to: sender.doubleValue)
  }

  @objc private func dlnaVolume(_ sender: NSSlider) {
    dlna?.setVolume(sender.integerValue)
  }

  private func stopDLNASession(sendStop: Bool) {
    dlnaTimer?.invalidate()
    dlnaTimer = nil
    if sendStop { dlna?.stop() }
    dlna = nil
    if let path = dlnaPublishedPath {
      // Give the TV a moment to finish its last request.
      DispatchQueue.main.asyncAfter(deadline: .now() + 2) { CastHTTPServer.shared.unpublish(path: path) }
      dlnaPublishedPath = nil
    }
    setDLNAControlsEnabled(false)
  }

  // MARK: - AirPlay display

  @objc private func screensChanged() {
    displayPopup.removeAllItems()
    let screens = NSScreen.screens
    for (i, screen) in screens.enumerated() {
      let size = screen.frame.size
      displayPopup.addItem(withTitle: "\(screen.localizedName) — \(Int(size.width))×\(Int(size.height))")
      displayPopup.lastItem?.tag = i
    }
    if screens.count > 1 { displayPopup.selectItem(at: screens.count - 1) }
    displayButton.isEnabled = screens.count > 1
  }

  @objc private func moveToDisplay(_ sender: Any?) {
    let screens = NSScreen.screens
    let i = displayPopup.selectedItem?.tag ?? -1
    let player = self.player ?? PlayerCore.lastActive
    guard screens.indices.contains(i), let window = player.mainWindow.window else { return }
    let target = screens[i]
    if player.mainWindow.fsState.isFullscreen {
      player.mainWindow.toggleWindowFullScreen()
      DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self.moveToDisplay(sender) }
      return
    }
    let size = window.frame.size
    let origin = NSPoint(x: target.visibleFrame.midX - size.width / 2, y: target.visibleFrame.midY - size.height / 2)
    window.setFrameOrigin(origin)
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
      player.mainWindow.toggleWindowFullScreen()
    }
  }

  // MARK: - Window

  func windowWillClose(_ notification: Notification) {
    // DLNA playback keeps running on the TV; the panel can be reopened to control it.
    discovery.cancel()
  }
}
