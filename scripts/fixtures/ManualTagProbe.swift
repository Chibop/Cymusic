import Foundation

// Intercept only this process's three catalog/artwork hosts. All parsing, pacing,
// matching, image validation and the coordinated audio write use production code.
final class Fixture: URLProtocol {
  static var mode = "", seen: [(String, TimeInterval)] = [], jpeg = Data()
  static let art = "https://a.mzstatic.com/image/100x100.jpg"
  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
  override func stopLoading() {}
  override func startLoading() {
    let url = request.url!, host = url.host!
    Self.seen.append((url.absoluteString, ProcessInfo.processInfo.systemUptime))
    var status = 200, data = Data(), mime = "application/json"
    switch host {
    case "itunes.apple.com":
      if Self.mode == "catalog429" { status = 429 }
      else if Self.mode == "catalog500" { status = 500 }
      else { data = Data(#"{"results":[{"kind":"song","trackId":7,"trackName":"Song","artistName":"Band","collectionName":"Album","artworkUrl100":"https://a.mzstatic.com/image/100x100.jpg"}]}"#.utf8) }
    case "a.mzstatic.com":
      if Self.mode == "art429" { status = 429 }
      else { client?.urlProtocol(self, didFailWithError: URLError(Self.mode == "transport" ? .cannotLoadFromNetwork : .badServerResponse)); return }
    case "c.y.qq.com":
      if Self.mode == "qq429" { status = 429; break }
      let mids = ["wrong", "transport"].contains(Self.mode) ? ["wrong"] : ["wrong", "right"]
      data = try! JSONSerialization.data(withJSONObject: ["code":0,"data":["song":["itemlist":mids.map { ["mid":$0] }]]])
    case "u.y.qq.com":
      if Self.mode == "detail429" { status = 429; break }
      var details: [String:Any] = ["code":0]
      for (i, mid) in ["wrong", "right"].enumerated() {
        let track: [String:Any] = ["mid":mid,"title":"Song","singer":[["name":"Band"]],
          "album":["name":i == 0 ? "Album (Deluxe)" : "Album", "mid":i == 0 ? "Wrong" : "Right"]]
        details["track\(i)"] = ["code":0,"data":["track_info":track]]
      }
      data = try! JSONSerialization.data(withJSONObject:details)
    case "y.gtimg.cn":
      precondition(url.path.contains("Right")); mime = "image/jpeg"; data = Self.jpeg
      if Self.mode == "qqArt429" { status = 429 }
    default: fatalError("Unexpected host \(host)")
    }
    let response = HTTPURLResponse(url:url,statusCode:status,httpVersion:"HTTP/1.1",headerFields:["Content-Type":mime,"Retry-After":"120"])!
    client?.urlProtocol(self,didReceive:response,cacheStoragePolicy:.notAllowed)
    client?.urlProtocol(self,didLoad:data); client?.urlProtocolDidFinishLoading(self)
  }
}

@main struct Probe {
  @MainActor static func main() async throws {
    if CommandLine.arguments.contains("--live") {
      let client = ManualTagMatch()
      let rows = try await client.catalog("QQ") { try await PoolCatalog.scrapeQQ("夜曲 周杰伦") }
      guard let song = rows.first(where: { $0.title == "夜曲" && $0.artist == "周杰伦" }) else { fatalError("Live search returned no matching track") }
      let jpeg = try await client.artwork(song)
      precondition(jpeg.starts(with:[255,216]))
      print("PASS live QQ · \(song.title) · \(song.album ?? "") · \(jpeg.count) JPEG bytes"); return
    }
    URLProtocol.registerClass(Fixture.self)
    let audio = URL(fileURLWithPath: CommandLine.arguments[1]); Fixture.jpeg = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[2]))
    let original = try Data(contentsOf:audio)
    for mode in ["catalog429","art429","qq429","detail429","qqArt429","wrong","transport","catalog500","success"] {
      Fixture.mode = mode; Fixture.seen = []
      let client = ManualTagMatch(gate:ScrapeGate(spacing:0.045))
      do {
        let rows = try await client.search("Band Song")
        if mode == "catalog500" { precondition(rows.last?.platform == "tx"); continue }
        let chosen = rows[0]; precondition(chosen.id == "7")
        let changed = try await client.write(chosen, local:nil) { audio }
        precondition(changed && mode == "success")
      } catch {
        let text = error.localizedDescription
        if mode.contains("429") {
          precondition(text.contains("HTTP 429") && text.contains("120"), text)
          let expected = ["catalog429":1,"art429":2,"qq429":4,"detail429":5,"qqArt429":6][mode]!
          precondition(Fixture.seen.count == expected, "\(mode) \(Fixture.seen)")
          do { _ = try await client.search("again"); fatalError("cooldown bypassed") } catch { precondition(error.localizedDescription.contains("429")) }
          precondition(Fixture.seen.count == expected)
        } else {
          precondition(["wrong","transport"].contains(mode),text)
          precondition(text.contains("下载封面") && text.contains(mode == "transport" ? "NSURLErrorDomain -2000" : "NSURLErrorDomain -1011") && !text.contains("HTTP"),text)
          precondition(Fixture.seen.allSatisfy { !$0.0.contains("y.gtimg.cn/") })
        }
        let unchanged = try Data(contentsOf:audio); precondition(unchanged == original)
      }
      for (a,b) in zip(Fixture.seen, Fixture.seen.dropFirst()) { precondition(b.1-a.1 >= 0.035) }
      print("PASS \(mode) \(Fixture.seen.count) requests")
    }
    for (domain,code,expected) in [("MusicKitErrorDomain",-2000,"MusicKitErrorDomain -2000"),(NSCocoaErrorDomain,NSFileWriteNoPermissionError,"权限不足")] {
      let text = ScrapeFailure(stage:"检查",cause:NSError(domain:domain,code:code)).localizedDescription
      precondition(text.contains(expected) && !text.contains("无法从网络加载"))
    }
    let response = HTTPURLResponse(url:audio,statusCode:429,httpVersion:nil,headerFields:["Retry-After":"Wed, 21 Oct 2099 07:28:00 GMT"])!
    precondition((ScrapeHTTPFailure(response:response).retryAfter ?? 0) > 120)
    let expiry = ScrapeGate(spacing: 0)
    let short = HTTPURLResponse(url:audio,statusCode:429,httpVersion:nil,headerFields:["Retry-After":"1"])!
    do { try await expiry.check(short); fatalError("expected limit") } catch {}
    do { try await expiry.pace(); fatalError("early retry") } catch {}
    try await Task.sleep(nanoseconds:1_050_000_000); try await expiry.pace()
    for status in [401,403,503] {
      let http = HTTPURLResponse(url:audio,statusCode:status,httpVersion:nil,headerFields:nil)!
      do { try await expiry.check(http); fatalError("expected HTTP failure") }
      catch { let text = ScrapeFailure(stage:"目录",cause:error).localizedDescription
        precondition(text.contains("HTTP \(status)") && !text.contains("限流")) }
    }
    print("PASS domain-specific errors, actual HTTP statuses, HTTP-date Retry-After and cooldown expiry")
  }
}
