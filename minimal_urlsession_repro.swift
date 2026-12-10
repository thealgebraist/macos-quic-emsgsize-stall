import Foundation

guard CommandLine.arguments.count == 2,
      let url = URL(string: CommandLine.arguments[1]),
      url.scheme == "https", url.host != nil else {
    fputs("Usage: minimal_urlsession_repro https://your-ipv6-h3-endpoint.example/body\n", stderr)
    exit(2)
}

let config = URLSessionConfiguration.ephemeral
config.timeoutIntervalForRequest = 15
let session = URLSession(configuration: config)

func post(bytes: Int) {
    let sem = DispatchSemaphore(value: 0)
    var req = URLRequest(url: url)
    req.httpMethod = "POST"
    req.assumesHTTP3Capable = true
    req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
    let body = Data(repeating: 0x41, count: bytes)
    let t0 = Date()
    session.uploadTask(with: req, from: body) { _, resp, err in
        let ms = Int(Date().timeIntervalSince(t0) * 1000)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        let proto = (resp as? HTTPURLResponse)?.value(forHTTPHeaderField: "X-Lab-Protocol") ?? "-"
        let errStr = err.map { "\(($0 as NSError).domain)/\((($0 as NSError).code))" } ?? "none"
        print("bytes=\(bytes) status=\(status) proto=\(proto) elapsed_ms=\(ms) error=\(errStr)")
        sem.signal()
    }.resume()
    sem.wait()
}

post(bytes: 1454)  // Warmup: starts 1280-byte MTU probe
post(bytes: 24000) // Triggers 1300-byte MTU probe -> EMSGSIZE -> HoL stall -> -1005
post(bytes: 1470)  // Follow-up POST (succeeds on fresh connection after stall)
