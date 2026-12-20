//
//  DLNA.swift
//  Kadr (IINA fork)
//
//  Discovery (SSDP) and control (UPnP AVTransport / RenderingControl) of DLNA media
//  renderers: smart TVs from Philips, Samsung, LG, Sony, as well as Kodi, VLC, etc.
//

import Foundation

// MARK: - Renderer model

final class DLNARenderer: Equatable {
  let location: URL
  let friendlyName: String
  let manufacturer: String
  let modelName: String
  let avTransportURL: URL
  let avTransportType: String
  let renderingControlURL: URL?
  let renderingControlType: String?

  var host: String? { location.host }
  var displayName: String {
    let model = [manufacturer, modelName].filter { !$0.isEmpty }.joined(separator: " ")
    return model.isEmpty || friendlyName.contains(modelName) ? friendlyName : "\(friendlyName) (\(model))"
  }

  init(location: URL, friendlyName: String, manufacturer: String, modelName: String,
       avTransportURL: URL, avTransportType: String,
       renderingControlURL: URL?, renderingControlType: String?) {
    self.location = location
    self.friendlyName = friendlyName
    self.manufacturer = manufacturer
    self.modelName = modelName
    self.avTransportURL = avTransportURL
    self.avTransportType = avTransportType
    self.renderingControlURL = renderingControlURL
    self.renderingControlType = renderingControlType
  }

  static func == (lhs: DLNARenderer, rhs: DLNARenderer) -> Bool {
    lhs.location == rhs.location
  }
}

// MARK: - SSDP discovery

final class SSDPDiscovery {

  private let queue = DispatchQueue(label: "kadr.cast.ssdp", qos: .userInitiated)
  private var cancelled = false

  /// Searches the local network for `duration` seconds. `found` is called on the main queue
  /// for every renderer, `finished` once at the end.
  func search(duration: TimeInterval = 5,
              found: @escaping (DLNARenderer) -> Void,
              finished: @escaping () -> Void) {
    cancelled = false
    queue.async {
      let locations = self.collectLocations(duration: duration)
      let group = DispatchGroup()
      for loc in locations {
        group.enter()
        DLNADescriptionLoader.load(location: loc) { renderer in
          if let r = renderer { DispatchQueue.main.async { found(r) } }
          group.leave()
        }
      }
      group.notify(queue: .main) { finished() }
    }
  }

  func cancel() { cancelled = true }

  private func collectLocations(duration: TimeInterval) -> [URL] {
    let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
    guard fd >= 0 else { return [] }
    defer { close(fd) }

    var yes: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
    var ttl: UInt8 = 4
    setsockopt(fd, IPPROTO_IP, IP_MULTICAST_TTL, &ttl, socklen_t(MemoryLayout<UInt8>.size))
    var timeout = timeval(tv_sec: 0, tv_usec: 300_000)
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

    var local = sockaddr_in()
    local.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    local.sin_family = sa_family_t(AF_INET)
    local.sin_port = 0
    local.sin_addr.s_addr = INADDR_ANY
    _ = withUnsafePointer(to: &local) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
      }
    }

    var dest = sockaddr_in()
    dest.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    dest.sin_family = sa_family_t(AF_INET)
    dest.sin_port = in_port_t(UInt16(1900).bigEndian)
    dest.sin_addr.s_addr = inet_addr("239.255.255.250")

    let targets = [
      "urn:schemas-upnp-org:device:MediaRenderer:1",
      "urn:schemas-upnp-org:service:AVTransport:1",
    ]
    func sendSearch() {
      for st in targets {
        let msg = "M-SEARCH * HTTP/1.1\r\n" +
          "HOST: 239.255.255.250:1900\r\n" +
          "MAN: \"ssdp:discover\"\r\n" +
          "MX: 2\r\n" +
          "ST: \(st)\r\n" +
          "USER-AGENT: macOS/1.0 UPnP/1.1 Kadr/1.0\r\n\r\n"
        let bytes = Array(msg.utf8)
        _ = withUnsafePointer(to: &dest) {
          $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            sendto(fd, bytes, bytes.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
          }
        }
      }
    }

    var locations: [URL] = []
    let deadline = Date().addingTimeInterval(duration)
    var lastSend = Date.distantPast
    var buffer = [UInt8](repeating: 0, count: 8192)
    while Date() < deadline, !cancelled {
      if Date().timeIntervalSince(lastSend) > 1.5 {
        sendSearch()
        lastSend = Date()
      }
      let n = recv(fd, &buffer, buffer.count, 0)
      guard n > 0 else { continue }
      let text = String(decoding: buffer[0..<n], as: UTF8.self)
      for line in text.components(separatedBy: "\r\n") {
        let lower = line.lowercased()
        if lower.hasPrefix("location:") {
          let value = line.dropFirst("location:".count).trimmingCharacters(in: .whitespaces)
          if let url = URL(string: value), !locations.contains(url) {
            locations.append(url)
          }
        }
      }
    }
    return locations
  }
}

// MARK: - Device description

enum DLNADescriptionLoader {

  static func load(location: URL, completion: @escaping (DLNARenderer?) -> Void) {
    var request = URLRequest(url: location, timeoutInterval: 4)
    request.setValue("Kadr/1.0 UPnP/1.1", forHTTPHeaderField: "User-Agent")
    URLSession.shared.dataTask(with: request) { data, _, _ in
      guard let data = data else { return completion(nil) }
      let parser = DescriptionParser()
      let xml = XMLParser(data: data)
      xml.delegate = parser
      xml.shouldProcessNamespaces = true
      guard xml.parse() else { return completion(nil) }
      let base = parser.urlBase.flatMap { URL(string: $0) } ?? location
      guard let av = parser.services.first(where: { $0.type.contains(":AVTransport:") }),
            let avURL = URL(string: av.controlURL, relativeTo: base)?.absoluteURL else {
        return completion(nil)
      }
      let rc = parser.services.first(where: { $0.type.contains(":RenderingControl:") })
      completion(DLNARenderer(location: location,
                              friendlyName: parser.friendlyName.isEmpty ? (location.host ?? "TV") : parser.friendlyName,
                              manufacturer: parser.manufacturer,
                              modelName: parser.modelName,
                              avTransportURL: avURL,
                              avTransportType: av.type,
                              renderingControlURL: rc.flatMap { URL(string: $0.controlURL, relativeTo: base)?.absoluteURL },
                              renderingControlType: rc?.type))
    }.resume()
  }

  private final class DescriptionParser: NSObject, XMLParserDelegate {
    struct Service { var type = ""; var controlURL = "" }
    var friendlyName = ""
    var manufacturer = ""
    var modelName = ""
    var urlBase: String?
    var services: [Service] = []

    private var text = ""
    private var current: Service?
    private var deviceDepth = 0

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                qualifiedName: String?, attributes: [String: String] = [:]) {
      text = ""
      if name == "device" { deviceDepth += 1 }
      if name == "service" { current = Service() }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
      text += string
    }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
      let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
      switch name {
      case "friendlyName" where deviceDepth == 1 && friendlyName.isEmpty: friendlyName = value
      case "manufacturer" where deviceDepth == 1 && manufacturer.isEmpty: manufacturer = value
      case "modelName" where deviceDepth == 1 && modelName.isEmpty: modelName = value
      case "URLBase": urlBase = value
      case "serviceType": current?.type = value
      case "controlURL": current?.controlURL = value
      case "service":
        if let s = current { services.append(s) }
        current = nil
      case "device": deviceDepth -= 1
      default: break
      }
      text = ""
    }
  }
}

// MARK: - Control

struct DLNAPositionInfo {
  var position: TimeInterval
  var duration: TimeInterval
}

final class DLNAController {

  let renderer: DLNARenderer

  init(renderer: DLNARenderer) {
    self.renderer = renderer
  }

  /// Loads a media URL into the renderer and starts playback.
  func play(mediaURL: URL, title: String, mimeType: String, size: Int64?,
            completion: @escaping (Error?) -> Void) {
    let metadata = Self.didl(url: mediaURL, title: title, mime: mimeType, size: size)
    setURI(mediaURL, metadata: metadata) { error in
      if error == nil {
        self.sendPlay(completion)
        return
      }
      // Some renderers reject metadata they don't like: retry without it.
      self.setURI(mediaURL, metadata: "") { error2 in
        if let error2 = error2 { return completion(error2) }
        self.sendPlay(completion)
      }
    }
  }

  private func setURI(_ url: URL, metadata: String, completion: @escaping (Error?) -> Void) {
    action("SetAVTransportURI", args: [
      ("InstanceID", "0"),
      ("CurrentURI", url.absoluteString),
      ("CurrentURIMetaData", metadata),
    ]) { _, error in completion(error) }
  }

  private func sendPlay(_ completion: @escaping (Error?) -> Void) {
    action("Play", args: [("InstanceID", "0"), ("Speed", "1")]) { _, error in completion(error) }
  }

  func resume(_ completion: ((Error?) -> Void)? = nil) {
    sendPlay { completion?($0) }
  }

  func pause(_ completion: ((Error?) -> Void)? = nil) {
    action("Pause", args: [("InstanceID", "0")]) { _, e in completion?(e) }
  }

  func stop(_ completion: ((Error?) -> Void)? = nil) {
    action("Stop", args: [("InstanceID", "0")]) { _, e in completion?(e) }
  }

  func seek(to seconds: TimeInterval, _ completion: ((Error?) -> Void)? = nil) {
    action("Seek", args: [("InstanceID", "0"), ("Unit", "REL_TIME"), ("Target", Self.hms(seconds))]) { _, e in
      completion?(e)
    }
  }

  func positionInfo(_ completion: @escaping (DLNAPositionInfo?) -> Void) {
    action("GetPositionInfo", args: [("InstanceID", "0")]) { body, _ in
      guard let body = body,
            let rel = Self.tag("RelTime", in: body),
            let dur = Self.tag("TrackDuration", in: body) else { return completion(nil) }
      completion(DLNAPositionInfo(position: Self.seconds(rel), duration: Self.seconds(dur)))
    }
  }

  /// "PLAYING", "PAUSED_PLAYBACK", "STOPPED", "TRANSITIONING", "NO_MEDIA_PRESENT"
  func transportState(_ completion: @escaping (String?) -> Void) {
    action("GetTransportInfo", args: [("InstanceID", "0")]) { body, _ in
      completion(body.flatMap { Self.tag("CurrentTransportState", in: $0) })
    }
  }

  func setVolume(_ volume: Int, _ completion: ((Error?) -> Void)? = nil) {
    guard let url = renderer.renderingControlURL, let type = renderer.renderingControlType else {
      completion?(nil)
      return
    }
    Self.soap(url: url, serviceType: type, action: "SetVolume",
              args: [("InstanceID", "0"), ("Channel", "Master"), ("DesiredVolume", String(max(0, min(100, volume))))]) { _, e in
      completion?(e)
    }
  }

  // MARK: SOAP

  private func action(_ name: String, args: [(String, String)], completion: @escaping (String?, Error?) -> Void) {
    Self.soap(url: renderer.avTransportURL, serviceType: renderer.avTransportType, action: name, args: args, completion: completion)
  }

  struct SOAPError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
  }

  static func soap(url: URL, serviceType: String, action: String, args: [(String, String)],
                   completion: @escaping (String?, Error?) -> Void) {
    let argXML = args.map { "<\($0.0)>\(xmlEscape($0.1))</\($0.0)>" }.joined()
    let body = """
    <?xml version="1.0" encoding="utf-8"?>
    <s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/">
    <s:Body><u:\(action) xmlns:u="\(serviceType)">\(argXML)</u:\(action)></s:Body>
    </s:Envelope>
    """
    var req = URLRequest(url: url, timeoutInterval: 8)
    req.httpMethod = "POST"
    req.setValue("text/xml; charset=\"utf-8\"", forHTTPHeaderField: "Content-Type")
    req.setValue("\"\(serviceType)#\(action)\"", forHTTPHeaderField: "SOAPACTION")
    req.httpBody = Data(body.utf8)
    URLSession.shared.dataTask(with: req) { data, response, error in
      let text = data.map { String(decoding: $0, as: UTF8.self) }
      if let error = error { return DispatchQueue.main.async { completion(nil, error) } }
      let status = (response as? HTTPURLResponse)?.statusCode ?? 0
      if status != 200 {
        let desc = text.flatMap { tag("errorDescription", in: $0) } ?? "HTTP \(status)"
        let code = text.flatMap { tag("errorCode", in: $0) }.map { " (\($0))" } ?? ""
        return DispatchQueue.main.async {
          completion(text, SOAPError(message: "\(action): \(desc)\(code)"))
        }
      }
      DispatchQueue.main.async { completion(text, nil) }
    }.resume()
  }

  // MARK: Helpers

  static func didl(url: URL, title: String, mime: String, size: Int64?) -> String {
    let sizeAttr = size.map { " size=\"\($0)\"" } ?? ""
    return "<DIDL-Lite xmlns=\"urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/\" " +
      "xmlns:dc=\"http://purl.org/dc/elements/1.1/\" " +
      "xmlns:upnp=\"urn:schemas-upnp-org:metadata-1-0/upnp/\">" +
      "<item id=\"kadr-1\" parentID=\"0\" restricted=\"1\">" +
      "<dc:title>\(xmlEscape(title))</dc:title>" +
      "<upnp:class>object.item.videoItem.movie</upnp:class>" +
      "<res protocolInfo=\"http-get:*:\(mime):\(CastHTTPServer.dlnaContentFeatures)\"\(sizeAttr)>" +
      "\(xmlEscape(url.absoluteString))</res>" +
      "</item></DIDL-Lite>"
  }

  static func xmlEscape(_ s: String) -> String {
    s.replacingOccurrences(of: "&", with: "&amp;")
      .replacingOccurrences(of: "<", with: "&lt;")
      .replacingOccurrences(of: ">", with: "&gt;")
      .replacingOccurrences(of: "\"", with: "&quot;")
      .replacingOccurrences(of: "'", with: "&apos;")
  }

  static func tag(_ name: String, in xml: String) -> String? {
    // Matches <Name>, <u:Name>, <s:Name> …
    let pattern = "<(?:[A-Za-z0-9_]+:)?\(name)(?:\\s[^>]*)?>([\\s\\S]*?)</(?:[A-Za-z0-9_]+:)?\(name)>"
    guard let re = try? NSRegularExpression(pattern: pattern),
          let m = re.firstMatch(in: xml, range: NSRange(xml.startIndex..., in: xml)),
          let r = Range(m.range(at: 1), in: xml) else { return nil }
    return String(xml[r])
  }

  static func hms(_ t: TimeInterval) -> String {
    let total = max(0, Int(t))
    return String(format: "%02d:%02d:%02d", total / 3600, (total % 3600) / 60, total % 60)
  }

  static func seconds(_ hms: String) -> TimeInterval {
    // "H:MM:SS" or "H:MM:SS.mmm"; "NOT_IMPLEMENTED" -> 0
    let parts = hms.split(separator: ":").map { Double($0) ?? 0 }
    guard parts.count == 3 else { return 0 }
    return parts[0] * 3600 + parts[1] * 60 + parts[2]
  }
}
