import Foundation
import CommonCrypto

// Same crypto as App/main.m (encrypt) and Widget/RituelWidget.swift (decrypt).
func sha(_ s: String) -> Data {
    let d = Data(s.utf8); var h = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
    d.withUnsafeBytes { p in _ = CC_SHA256(p.baseAddress, CC_LONG(d.count), &h) }; return Data(h)
}
func topic(_ s: String) -> String { "rituel_" + String(sha("topic|" + s).map { String(format: "%02x", $0) }.joined().prefix(28)) }
func crypt(_ op: Int, _ data: Data, _ secret: String, iv: Data) -> Data? {
    let key = sha("key|" + secret); var out = Data(count: data.count + kCCBlockSizeAES128); let cap = out.count; var n = 0
    let st: CCCryptorStatus = out.withUnsafeMutableBytes { o in data.withUnsafeBytes { c in iv.withUnsafeBytes { i in key.withUnsafeBytes { k in
        CCCrypt(CCOperation(op), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionPKCS7Padding), k.baseAddress, kCCKeySizeAES256, i.baseAddress, c.baseAddress, data.count, o.baseAddress, cap, &n) } } } }
    guard st == CCCryptorStatus(kCCSuccess) else { return nil }; out.count = n; return out
}
func poll(_ t: String) -> [String] {
    let sem = DispatchSemaphore(value: 0); var lines: [String] = []
    URLSession.shared.dataTask(with: URL(string: "https://ntfy.sh/\(t)/json?poll=1&since=all")!) { d, r, e in
        print("poll HTTP", (r as? HTTPURLResponse)?.statusCode ?? -1, e?.localizedDescription ?? "")
        let txt = String(data: d ?? Data(), encoding: .utf8) ?? ""
        for l in txt.split(separator: "\n") {
            if let o = try? JSONSerialization.jsonObject(with: Data(l.utf8)) as? [String: Any], (o["event"] as? String) == "message" {
                print("  message len", (o["message"] as? String)?.count ?? 0, "attachment:", o["attachment"] != nil, "time:", o["time"] ?? "")
                if let m = o["message"] as? String { lines.append(m) }
            }
        }
        sem.signal() }.resume()
    sem.wait(); return lines
}
func tryDecrypt(_ msgs: [String], _ secret: String) {
    for m in msgs {
        guard let all = Data(base64Encoded: m), all.count > 16 else { print("  not base64"); continue }
        if let p = crypt(kCCDecrypt, Data(all.dropFirst(16)), secret, iv: Data(all.prefix(16))) {
            print("  DECRYPT OK:", String(data: p, encoding: .utf8)?.prefix(300) ?? "")
        } else { print("  decrypt FAILED") }
    }
}

let args = CommandLine.arguments
if args.count > 1, !args[1].isEmpty {
    let code = args[1].uppercased().filter { $0.isLetter || $0.isNumber }
    let t = topic(code); print("user topic", t)
    tryDecrypt(poll(t), code)
} else {
    let secret = "TESTCODE42"; let t = topic(secret)
    let json = #"{"gen":1,"streak":3,"nextShave":"2026-12-03","days":[{"date":"2026-11-29","kind":"retinol","title":"Rétinol","sub":"20 min après la douche","aza":false,"uv":null}]}"#
    var iv = Data(count: 16); _ = iv.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, 16, $0.baseAddress!) }
    let enc = iv + crypt(kCCEncrypt, Data(json.utf8), secret, iv: iv)!
    var req = URLRequest(url: URL(string: "https://ntfy.sh/\(t)")!); req.httpMethod = "POST"
    req.httpBody = enc.base64EncodedString().data(using: .utf8); req.setValue("text/plain", forHTTPHeaderField: "Content-Type")
    let sem = DispatchSemaphore(value: 0)
    URLSession.shared.dataTask(with: req) { _, r, e in print("POST HTTP", (r as? HTTPURLResponse)?.statusCode ?? -1, e?.localizedDescription ?? ""); sem.signal() }.resume()
    sem.wait(); sleep(2)
    tryDecrypt(poll(t), secret)
}
