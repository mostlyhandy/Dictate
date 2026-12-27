import CryptoKit
import Foundation
import Security

enum ChatGPTProtocol {
    static let issuer = "https://auth.openai.com"
    static let resource = "https://api.openai.com/v1"
    static let scopes = "openid profile email offline_access resource.invoke chatgpt.tokens.use.direct"
    static let tokenURL = URL(string: issuer + "/api/accounts/oauth/token")!

    static func randomValue() throws -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            throw DictateError.message("Could not generate sign-in challenge")
        }
        return base64URL(Data(bytes))
    }

    static func base64URL(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    static func decodeBase64URL(_ value: String) throws -> Data {
        let padded = value.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
            + String(repeating: "=", count: (4 - value.count % 4) % 4)
        guard let data = Data(base64Encoded: padded) else { throw DictateError.message("Invalid ID token encoding") }
        return data
    }

    static func form(_ url: URL = tokenURL, fields: [String: String]) -> URLRequest {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        let body = fields.sorted { $0.key < $1.key }.map {
            $0.key.addingPercentEncoding(withAllowedCharacters: allowed)! + "="
                + $0.value.addingPercentEncoding(withAllowedCharacters: allowed)!
        }.joined(separator: "&")
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(body.utf8)
        return request
    }

    struct Authorization: Sendable {
        let redirectURI: String
        let state: String
        let nonce: String
        let verifier: String
        let clientID: String?

        func url(hostID: String, idToken: String?) -> URL {
            var parts = URLComponents(string: issuer + "/api/accounts/authorize")!
            var fields = ["client_id": clientID ?? "dynamic_agent_client", "ext_agent_host_id": hostID,
                          "response_type": "code", "redirect_uri": redirectURI, "scope": scopes,
                          "resource": resource, "state": state, "nonce": nonce, "code_challenge_method": "S256",
                          "code_challenge": base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))]
            if clientID == nil { fields["agent_name_hint"] = "Dictate" }
            if let idToken { fields["id_token_hint"] = idToken }
            parts.queryItems = fields.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
            return parts.url!
        }

        func exchangeRequest(callback: URL) throws -> (clientID: String, request: URLRequest) {
            guard let parts = URLComponents(url: callback, resolvingAgainstBaseURL: false),
                  parts.scheme == "http", parts.host == "127.0.0.1", parts.path == "/auth/callback",
                  parts.port == URLComponents(string: redirectURI)?.port else {
                throw DictateError.message("Invalid sign-in callback")
            }
            let items = parts.queryItems ?? []
            guard Set(items.map(\.name)).count == items.count else { throw DictateError.message("Duplicate callback fields") }
            let fields = Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.value ?? "") })
            guard fields["state"] == state else { throw DictateError.message("Sign-in state did not match") }
            if fields["error"] != nil { throw DictateError.message("ChatGPT sign-in was declined or failed") }
            let issued = fields["client_id"] ?? clientID
            guard let issued, !issued.isEmpty, issued != "dynamic_agent_client",
                  clientID == nil || issued == clientID,
                  let code = fields["code"], !code.isEmpty else { throw DictateError.message("Incomplete sign-in callback") }
            return (issued, form(fields: ["grant_type": "authorization_code", "client_id": issued,
                                         "code": code, "code_verifier": verifier, "redirect_uri": redirectURI,
                                         "resource": resource]))
        }
    }

    struct Tokens: Codable, Sendable {
        let accessToken: String
        let refreshToken: String
        let idToken: String?
        let scope: String
        let expiresAt: Date

        var canInvoke: Bool { Set(scope.split(separator: " ")).isSuperset(of: ["resource.invoke", "chatgpt.tokens.use.direct"]) }

        static func decode(_ data: Data, previous: Tokens? = nil, now: Date = Date()) throws -> Tokens {
            struct Response: Decodable {
                let access_token: String
                let refresh_token: String
                let id_token: String?
                let token_type: String
                let expires_in: Double
                let scope: String?
            }
            let response = try JSONDecoder().decode(Response.self, from: data)
            guard response.token_type.lowercased() == "bearer", response.expires_in > 0,
                  !response.access_token.isEmpty, !response.refresh_token.isEmpty,
                  let scope = response.scope ?? previous?.scope else {
                throw DictateError.message("Incomplete ChatGPT credentials")
            }
            return Tokens(accessToken: response.access_token, refreshToken: response.refresh_token,
                          idToken: response.id_token ?? previous?.idToken, scope: scope,
                          expiresAt: now.addingTimeInterval(response.expires_in))
        }

        func refresh(clientID: String, now: Date = Date(),
                     send: @Sendable (URLRequest) async throws -> Data) async throws -> Tokens {
            let request = form(fields: ["grant_type": "refresh_token", "client_id": clientID,
                                       "refresh_token": refreshToken, "resource": resource])
            return try await Self.decode(send(request), previous: self, now: now)
        }
    }

    struct Identity: Sendable {
        let subject: String
        let email: String?
    }

    // Verify the signed ID token before accepting its identity. Access tokens stay opaque.
    static func validateIDToken(_ token: String, jwks: Data, clientID: String, nonce: String,
                                now: Date = Date()) throws -> Identity {
        let parts = token.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 3 else { throw DictateError.message("Invalid ID token") }
        let header = try JSONDecoder().decode(JSONValue.self, from: decodeBase64URL(parts[0]))
        let keys = try JSONDecoder().decode(JSONValue.self, from: jwks)
        guard header["alg"].string == "RS256", let kid = header["kid"].string,
              case .array(let entries) = keys["keys"],
              let key = entries.first(where: { $0["kid"].string == kid && $0["kty"].string == "RSA" }),
              let n = key["n"].string, let e = key["e"].string else {
            throw DictateError.message("Unsupported ID token signing key")
        }
        func der(_ tag: UInt8, _ body: Data) -> Data {
            var length = body.count
            var bytes = [UInt8]()
            repeat { bytes.insert(UInt8(length & 255), at: 0); length >>= 8 } while length > 0
            let prefix = body.count < 128 ? [UInt8(body.count)] : [0x80 | UInt8(bytes.count)] + bytes
            return Data([tag] + prefix) + body
        }
        func integer(_ data: Data) -> Data {
            var body = Data(data.drop(while: { $0 == 0 }))
            if body.isEmpty || body[body.startIndex] & 0x80 != 0 { body.insert(0, at: body.startIndex) }
            return der(0x02, body)
        }
        let keyData = try der(0x30, integer(decodeBase64URL(n)) + integer(decodeBase64URL(e)))
        guard let publicKey = SecKeyCreateWithData(keyData as CFData,
            [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPublic] as CFDictionary, nil),
              SecKeyVerifySignature(publicKey, .rsaSignatureMessagePKCS1v15SHA256,
                                    Data((parts[0] + "." + parts[1]).utf8) as CFData,
                                    try decodeBase64URL(parts[2]) as CFData, nil) else {
            throw DictateError.message("Invalid ID token signature")
        }
        struct Claims: Decodable {
            let iss: String
            let sub: String
            let aud: JSONValue
            let exp: Double
            let nonce: String
            let email: String?
            let azp: String?
        }
        let claims = try JSONDecoder().decode(Claims.self, from: decodeBase64URL(parts[1]))
        let audiences: [String]
        if case .array(let values) = claims.aud { audiences = values.compactMap(\.string) }
        else { audiences = claims.aud.string.map { [$0] } ?? [] }
        guard claims.iss == issuer, audiences.contains(clientID), claims.exp > now.timeIntervalSince1970,
              claims.nonce == nonce, !claims.sub.isEmpty,
              (audiences.count <= 1 || claims.azp == clientID),
              (claims.azp == nil || claims.azp == clientID) else {
            throw DictateError.message("ID token identity did not match this sign-in")
        }
        return Identity(subject: claims.sub, email: claims.email)
    }
}

enum ChatGPTResponses {
    static func request(prompt: String, accessToken: String, effort: String = "low") throws -> URLRequest {
        let body: [String: JSONValue] = ["model": .string("gpt-6-luna"),
            "reasoning": .object(["effort": .string(effort)]), "store": .bool(false), "stream": .bool(true),
            "input": .array([.object(["role": .string("user"), "content": .string(prompt)])])]
        var request = URLRequest(url: URL(string: ChatGPTProtocol.resource + "/responses")!)
        request.httpMethod = "POST"
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        request.httpBody = try JSONEncoder().encode(JSONValue.object(body))
        return request
    }

    struct Stream {
        private var data: [String] = []
        private var text = ""
        private(set) var completed = false
        var hasText: Bool { !text.isEmpty }

        mutating func line(_ line: String) throws {
            guard !completed else { return }
            if line.isEmpty {
                guard !data.isEmpty else { return }
                let payload = data.joined(separator: "\n")
                data = []
                guard payload != "[DONE]" else { return }
                let event = try JSONDecoder().decode(JSONValue.self, from: Data(payload.utf8))
                switch event["type"].string {
                case "response.output_text.delta": text += event["delta"].string ?? ""
                case "response.completed":
                    guard event["response"]["status"].string == "completed" else {
                        throw DictateError.message("ChatGPT response did not complete")
                    }
                    // The terminal response is authoritative, including multiple text blocks.
                    if case .array(let output) = event["response"]["output"] {
                        var final: [String] = []
                        for item in output where item["type"].string == "message" && item["role"].string == "assistant" {
                            if case .array(let content) = item["content"] {
                                for part in content where part["type"].string == "output_text" {
                                    if let value = part["text"].string { final.append(value) }
                                }
                            }
                        }
                        // Plan-usage streams (store: false) complete with an empty output list,
                        // so the streamed deltas are the only copy of the text.
                        if !final.isEmpty { text = final.joined(separator: "\n") }
                    }
                    completed = true
                case "response.failed", "response.incomplete", "error":
                    throw DictateError.message("ChatGPT response failed: \(event["response"]["error"]["code"].string ?? event["code"].string ?? event["type"].string ?? "unknown")")
                default: break
                }
            } else if line.hasPrefix("data:") {
                let value = line.dropFirst(5)
                data.append(String(value.hasPrefix(" ") ? value.dropFirst() : value))
            }
        }

        mutating func finish() throws -> String {
            try line("")
            guard completed, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw DictateError.message("ChatGPT stream ended without completed text")
            }
            return text
        }
    }
}
