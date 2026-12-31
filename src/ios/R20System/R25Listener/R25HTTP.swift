import Foundation

enum R25HTTP {
    static let headerLimit = 16 * 1024
    static let bodyLimit = 2 * 1024 * 1024
    static let delimiter = Data([13, 10, 13, 10])

    struct Rejection: Error {
        let status: Int
        let extra: String
        init(_ status: Int, extra: String = "") { self.status = status; self.extra = extra }
    }

    struct Request {
        let path: String
        let length: Int
    }

    static func validSecret(_ bytes: [UInt8]) -> Bool {
        (32...128).contains(bytes.count) && bytes.allSatisfy {
            (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95
        }
    }

    private static func tokenMatches(_ value: String, _ secret: [UInt8]) -> Bool {
        let bytes = Array(value.utf8)
        guard bytes.count <= 128 else { return false }
        var difference = secret.count ^ bytes.count
        for i in 0..<128 {
            difference |= Int((i < secret.count ? secret[i] : 0) ^ (i < bytes.count ? bytes[i] : 0))
        }
        return difference == 0
    }

    static func parse(_ head: Data, secret: [UInt8], authorities: Set<String>) throws -> Request {
        guard head.count <= headerLimit else { throw Rejection(431) }
        guard head.allSatisfy({ $0 == 9 || $0 == 13 || $0 == 10 || (32...126).contains($0) }) else { throw Rejection(400) }
        let lines = String(decoding: head, as: UTF8.self).components(separatedBy: "\r\n")
        let fields = lines[0].split(separator: " ", omittingEmptySubsequences: false)
        guard fields.count == 3, !fields[0].isEmpty, fields[0].utf8.allSatisfy({ (65...90).contains($0) }),
              !fields[1].isEmpty, fields[2] == "HTTP/1.1" else { throw Rejection(400) }
        let path = String(fields[1])
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { throw Rejection(400) }
            let name = line[..<colon].lowercased()
            guard !name.isEmpty, name.utf8.allSatisfy({
                (97...122).contains($0) || (48...57).contains($0) || "!#$%&'*+-.^_`|~".utf8.contains($0)
            }), headers[name] == nil else { throw Rejection(400) }
            let value = line[line.index(after: colon)...].trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
            guard value.utf8.allSatisfy({ $0 == 9 || (32...126).contains($0) }) else { throw Rejection(400) }
            headers[name] = value
        }
        guard let host = headers["host"], authorities.contains(host.lowercased()),
              headers["transfer-encoding"] == nil, headers["upgrade"] == nil else { throw Rejection(400) }
        guard headers["expect"] == nil else { throw Rejection(417) }

        let candidate: String?
        switch (headers["authorization"], headers["x-api-key"]) {
        case (let authorization?, nil):
            let parts = authorization.split(separator: " ", omittingEmptySubsequences: false)
            candidate = parts.count == 2 && parts[0].lowercased() == "bearer" ? String(parts[1]) : nil
        case (nil, let key?): candidate = key
        default: candidate = nil
        }
        guard let candidate, tokenMatches(candidate, secret) else {
            throw Rejection(401, extra: "WWW-Authenticate: Bearer\r\n")
        }

        let method: String
        switch path {
        case "/v1/models": method = "GET"
        case "/v1/chat/completions", "/v1/messages", "/v1/responses": method = "POST"
        default: throw Rejection(404)
        }
        guard fields[0] == method else { throw Rejection(405, extra: "Allow: \(method)\r\n") }
        var length = 0
        if let declared = headers["content-length"] {
            guard !declared.isEmpty, declared.utf8.allSatisfy({ (48...57).contains($0) }) else { throw Rejection(400) }
            guard let parsed = Int(declared), parsed <= bodyLimit else { throw Rejection(413) }
            length = parsed
        } else if method == "POST" {
            throw Rejection(411)
        }
        guard method != "GET" || length == 0 else { throw Rejection(400) }
        return Request(path: path, length: length)
    }

    static func reason(_ status: Int) -> String {
        switch status {
        case 200: return "OK"
        case 204: return "No Content"
        case 400: return "Bad Request"
        case 401: return "Unauthorized"
        case 404: return "Not Found"
        case 405: return "Method Not Allowed"
        case 408: return "Request Timeout"
        case 411: return "Length Required"
        case 413: return "Content Too Large"
        case 417: return "Expectation Failed"
        case 429: return "Too Many Requests"
        case 431: return "Request Header Fields Too Large"
        case 500: return "Internal Server Error"
        case 503: return "Service Unavailable"
        default: return ""
        }
    }

    static func empty(_ status: Int, extra: String = "") -> Data {
        Data("HTTP/1.1 \(status) \(reason(status))\r\nConnection: close\r\nCache-Control: no-store\r\nContent-Length: 0\r\n\(extra)\r\n".utf8)
    }

    static func chunk(_ data: Data) -> Data {
        var wire = Data("\(String(data.count, radix: 16))\r\n".utf8)
        wire.append(data)
        wire.append(contentsOf: [13, 10])
        return wire
    }
}
