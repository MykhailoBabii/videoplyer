//
//  CastHTTPServer.swift
//  Kadr (IINA fork)
//
//  A tiny HTTP/1.1 server that lets a TV (DLNA) or an AirPlay receiver read local files.
//  Supports Range requests and streams the file in chunks, so files of any size
//  (50 GB and more) are served without loading them into memory.
//

import Foundation
import Network

final class CastHTTPServer {

  static let shared = CastHTTPServer()

  private enum Resource {
    case file(URL)
    case directory(URL)
  }

  private let queue = DispatchQueue(label: "kadr.cast.http", qos: .userInitiated)
  private var listener: NWListener?
  private var resources: [String: Resource] = [:]
  private let lock = NSLock()
  private(set) var port: UInt16 = 0
  private var readyCallbacks: [(Bool) -> Void] = []

  private static let chunkSize = 1 << 20  // 1 MiB

  // MARK: - Lifecycle

  /// Starts the server (if needed) and calls `completion` on the main queue.
  func start(_ completion: @escaping (Bool) -> Void) {
    queue.async {
      if self.listener != nil, self.port != 0 {
        DispatchQueue.main.async { completion(true) }
        return
      }
      self.readyCallbacks.append(completion)
      guard self.listener == nil else { return }
      do {
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        let listener = try NWListener(using: params, on: .any)
        listener.newConnectionHandler = { [weak self] conn in self?.handle(conn) }
        listener.stateUpdateHandler = { [weak self] state in
          guard let self = self else { return }
          switch state {
          case .ready:
            self.port = listener.port?.rawValue ?? 0
            NSLog("[Kadr] HTTP server listening on port \(self.port)")
            self.flushReady(true)
          case .failed(let error):
            NSLog("[Kadr] HTTP server failed: \(error)")
            self.listener?.cancel()
            self.listener = nil
            self.port = 0
            self.flushReady(false)
          default:
            break
          }
        }
        self.listener = listener
        listener.start(queue: self.queue)
      } catch {
        NSLog("[Kadr] cannot create HTTP listener: \(error)")
        self.flushReady(false)
      }
    }
  }

  private func flushReady(_ ok: Bool) {
    let callbacks = readyCallbacks
    readyCallbacks.removeAll()
    DispatchQueue.main.async { callbacks.forEach { $0(ok) } }
  }

  // MARK: - Publishing

  /// Publishes a single file. Returns the URL path (e.g. "/f/<token>/movie.mkv").
  func publish(file: URL) -> String {
    let token = UUID().uuidString.lowercased()
    lock.lock(); resources[token] = .file(file); lock.unlock()
    let name = file.lastPathComponent.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "/?#;"))) ?? "media"
    return "/f/\(token)/\(name)"
  }

  /// Publishes all files of a directory (used for HLS output). Returns the base path ("/d/<token>/").
  func publish(directory: URL) -> String {
    let token = UUID().uuidString.lowercased()
    lock.lock(); resources[token] = .directory(directory); lock.unlock()
    return "/d/\(token)/"
  }

  func unpublish(path: String) {
    let parts = path.split(separator: "/")
    guard parts.count >= 2 else { return }
    lock.lock(); resources.removeValue(forKey: String(parts[1])); lock.unlock()
  }

  /// Full URL of a published path, using the LAN address that best matches `peerHost`.
  func url(for path: String, peerHost: String? = nil) -> URL? {
    guard port != 0, let ip = NetworkInfo.localIPv4(matching: peerHost) else { return nil }
    return URL(string: "http://\(ip):\(port)\(path)")
  }

  // MARK: - Connections

  private func handle(_ conn: NWConnection) {
    conn.start(queue: queue)
    receiveHeader(conn, buffer: Data())
  }

  private func receiveHeader(_ conn: NWConnection, buffer: Data) {
    conn.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [weak self] data, _, isComplete, error in
      guard let self = self else { return }
      var buf = buffer
      if let data = data { buf.append(data) }
      if let range = buf.range(of: Data("\r\n\r\n".utf8)) {
        let headerData = buf.subdata(in: buf.startIndex..<range.lowerBound)
        self.respond(conn, header: String(decoding: headerData, as: UTF8.self))
      } else if error != nil || isComplete || buf.count > 64 * 1024 {
        conn.cancel()
      } else {
        self.receiveHeader(conn, buffer: buf)
      }
    }
  }

  private func respond(_ conn: NWConnection, header: String) {
    let lines = header.components(separatedBy: "\r\n")
    let requestLine = lines.first?.split(separator: " ") ?? []
    guard requestLine.count >= 2 else { return sendSimple(conn, status: "400 Bad Request") }
    let method = String(requestLine[0]).uppercased()
    let rawPath = String(requestLine[1])
    var headers: [String: String] = [:]
    for line in lines.dropFirst() {
      guard let idx = line.firstIndex(of: ":") else { continue }
      headers[line[..<idx].trimmingCharacters(in: .whitespaces).lowercased()] =
        line[line.index(after: idx)...].trimmingCharacters(in: .whitespaces)
    }
    guard method == "GET" || method == "HEAD" else {
      return sendSimple(conn, status: "405 Method Not Allowed")
    }
    guard let fileURL = resolve(path: rawPath) else {
      return sendSimple(conn, status: "404 Not Found")
    }

    // Playlists are small and are rewritten so that AVPlayer starts from the beginning.
    if fileURL.pathExtension.lowercased() == "m3u8" {
      return sendPlaylist(conn, url: fileURL, headOnly: method == "HEAD")
    }
    sendFile(conn, url: fileURL, rangeHeader: headers["range"], headOnly: method == "HEAD")
  }

  private func resolve(path rawPath: String) -> URL? {
    let pathOnly = rawPath.split(separator: "?", maxSplits: 1).first.map(String.init) ?? rawPath
    let parts = pathOnly.split(separator: "/").map { String($0).removingPercentEncoding ?? String($0) }
    guard parts.count >= 2 else { return nil }
    lock.lock(); let res = resources[parts[1]]; lock.unlock()
    switch res {
    case .file(let url)?:
      return url
    case .directory(let dir)?:
      guard parts.count == 3 else { return nil }
      let name = parts[2]
      // No path traversal: only plain file names inside the directory.
      guard !name.contains("/"), !name.hasPrefix(".") else { return nil }
      let url = dir.appendingPathComponent(name)
      return FileManager.default.fileExists(atPath: url.path) ? url : nil
    case nil:
      return nil
    }
  }

  // MARK: - Responses

  private func sendSimple(_ conn: NWConnection, status: String) {
    let head = "HTTP/1.1 \(status)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
    conn.send(content: Data(head.utf8), completion: .contentProcessed { _ in conn.cancel() })
  }

  private func sendPlaylist(_ conn: NWConnection, url: URL, headOnly: Bool) {
    guard var text = try? String(contentsOf: url, encoding: .utf8) else {
      return sendSimple(conn, status: "404 Not Found")
    }
    if !text.contains("#EXT-X-START") {
      text = text.replacingOccurrences(of: "#EXTM3U\n", with: "#EXTM3U\n#EXT-X-START:TIME-OFFSET=0,PRECISE=YES\n")
    }
    let body = Data(text.utf8)
    let head = "HTTP/1.1 200 OK\r\n" +
      "Content-Type: application/vnd.apple.mpegurl\r\n" +
      "Content-Length: \(body.count)\r\n" +
      "Cache-Control: no-cache\r\n" +
      "Connection: close\r\n\r\n"
    var out = Data(head.utf8)
    if !headOnly { out.append(body) }
    conn.send(content: out, completion: .contentProcessed { _ in conn.cancel() })
  }

  private func sendFile(_ conn: NWConnection, url: URL, rangeHeader: String?, headOnly: Bool) {
    guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
          let sizeNum = attrs[.size] as? NSNumber,
          let handle = try? FileHandle(forReadingFrom: url) else {
      return sendSimple(conn, status: "404 Not Found")
    }
    let size = sizeNum.int64Value
    var start: Int64 = 0
    var end: Int64 = max(size - 1, 0)
    var partial = false

    if let range = rangeHeader, range.lowercased().hasPrefix("bytes=") {
      let spec = range.dropFirst(6).split(separator: ",").first.map(String.init) ?? ""
      let bounds = spec.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false).map {
        $0.trimmingCharacters(in: .whitespaces)
      }
      if bounds.count == 2 {
        if bounds[0].isEmpty, let suffix = Int64(bounds[1]) {
          start = max(size - suffix, 0)
        } else if let s = Int64(bounds[0]) {
          start = s
          if let e = Int64(bounds[1]) { end = min(e, size - 1) }
        }
        partial = true
      }
      if start >= size || start > end {
        try? handle.close()
        let head = "HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */\(size)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
        conn.send(content: Data(head.utf8), completion: .contentProcessed { _ in conn.cancel() })
        return
      }
    }

    let length = size == 0 ? 0 : end - start + 1
    var head = partial ? "HTTP/1.1 206 Partial Content\r\n" : "HTTP/1.1 200 OK\r\n"
    head += "Content-Type: \(Self.mimeType(for: url))\r\n"
    head += "Content-Length: \(length)\r\n"
    head += "Accept-Ranges: bytes\r\n"
    if partial { head += "Content-Range: bytes \(start)-\(end)/\(size)\r\n" }
    // DLNA headers: many TVs (Philips, Samsung, LG) need them to allow seeking.
    head += "transferMode.dlna.org: Streaming\r\n"
    head += "contentFeatures.dlna.org: \(Self.dlnaContentFeatures)\r\n"
    head += "Connection: close\r\n\r\n"

    conn.send(content: Data(head.utf8), completion: .contentProcessed { [weak self] error in
      guard error == nil, !headOnly, length > 0, let self = self else {
        try? handle.close()
        conn.cancel()
        return
      }
      do {
        try handle.seek(toOffset: UInt64(start))
      } catch {
        try? handle.close()
        conn.cancel()
        return
      }
      self.pump(conn, handle: handle, remaining: length)
    })
  }

  /// Sends the file chunk by chunk; the next chunk is read only after the previous one was
  /// handed to the network stack, so memory use stays constant.
  private func pump(_ conn: NWConnection, handle: FileHandle, remaining: Int64) {
    if remaining <= 0 {
      try? handle.close()
      conn.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in conn.cancel() })
      return
    }
    let toRead = Int(min(Int64(Self.chunkSize), remaining))
    let data: Data
    do {
      data = try handle.read(upToCount: toRead) ?? Data()
    } catch {
      data = Data()
    }
    if data.isEmpty {
      try? handle.close()
      conn.cancel()
      return
    }
    conn.send(content: data, completion: .contentProcessed { [weak self] error in
      guard error == nil, let self = self else {
        try? handle.close()
        conn.cancel()
        return
      }
      self.pump(conn, handle: handle, remaining: remaining - Int64(data.count))
    })
  }

  // MARK: - Helpers

  static let dlnaContentFeatures = "DLNA.ORG_OP=01;DLNA.ORG_CI=0;DLNA.ORG_FLAGS=01700000000000000000000000000000"

  static func mimeType(for url: URL) -> String {
    switch url.pathExtension.lowercased() {
    case "mp4", "m4v": return "video/mp4"
    case "mov": return "video/quicktime"
    case "mkv": return "video/x-matroska"
    case "webm": return "video/webm"
    case "avi": return "video/x-msvideo"
    case "ts", "m2ts", "mts": return "video/mp2t"
    case "mpg", "mpeg": return "video/mpeg"
    case "wmv": return "video/x-ms-wmv"
    case "flv": return "video/x-flv"
    case "3gp": return "video/3gpp"
    case "m3u8": return "application/vnd.apple.mpegurl"
    case "m4s": return "video/iso.segment"
    case "srt": return "application/x-subrip"
    case "vtt": return "text/vtt"
    case "mp3": return "audio/mpeg"
    case "m4a", "aac": return "audio/mp4"
    case "flac": return "audio/flac"
    default: return "application/octet-stream"
    }
  }
}

// MARK: - Local network info

enum NetworkInfo {
  /// Returns the Mac's IPv4 address on the local network. If `peerHost` is given (the TV's IP),
  /// prefers an interface in the same subnet.
  static func localIPv4(matching peerHost: String? = nil) -> String? {
    var candidates: [(name: String, ip: String, mask: String)] = []
    var ifaddr: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return nil }
    defer { freeifaddrs(ifaddr) }
    var ptr: UnsafeMutablePointer<ifaddrs>? = first
    while let cur = ptr {
      defer { ptr = cur.pointee.ifa_next }
      let flags = Int32(cur.pointee.ifa_flags)
      guard (flags & IFF_UP) != 0, (flags & IFF_LOOPBACK) == 0,
            let addr = cur.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) else { continue }
      let name = String(cString: cur.pointee.ifa_name)
      guard let ip = ipString(addr) else { continue }
      if ip.hasPrefix("169.254.") { continue }
      let mask = cur.pointee.ifa_netmask.flatMap { ipString($0) } ?? "255.255.255.0"
      candidates.append((name, ip, mask))
    }
    if let peer = peerHost, let peerVal = ipValue(peer) {
      for c in candidates {
        if let ipv = ipValue(c.ip), let m = ipValue(c.mask), (ipv & m) == (peerVal & m) {
          return c.ip
        }
      }
    }
    // Prefer Wi-Fi / Ethernet (en*) interfaces.
    if let en = candidates.first(where: { $0.name.hasPrefix("en") }) { return en.ip }
    return candidates.first?.ip
  }

  private static func ipString(_ addr: UnsafeMutablePointer<sockaddr>) -> String? {
    var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
    let res = getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST)
    return res == 0 ? String(cString: host) : nil
  }

  private static func ipValue(_ s: String) -> UInt32? {
    let parts = s.split(separator: ".").compactMap { UInt32($0) }
    guard parts.count == 4, parts.allSatisfy({ $0 < 256 }) else { return nil }
    return (parts[0] << 24) | (parts[1] << 16) | (parts[2] << 8) | parts[3]
  }
}
