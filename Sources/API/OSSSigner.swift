import Foundation
import CryptoKit

/// Builds presigned GET URLs for Alibaba Cloud OSS using STS credentials
/// (OSS "V1" query-string signing: HMAC-SHA1 over a StringToSign).
///
/// Detail that matters for gdxp-issued tokens: `security-token` is treated as
/// an OSS sub-resource, so it must appear (NOT percent-encoded) in the
/// canonical resource that gets signed, and again (percent-encoded) in the
/// query string.
enum OSSSigner {

    static func presignedGet(bucket: String,
                             endpoint: String,
                             key: String,
                             token: OSSToken,
                             expiresIn: TimeInterval = 300,
                             now: Date = Date()) -> URL? {
        let host = endpoint
            .replacingOccurrences(of: "https://", with: "")
            .replacingOccurrences(of: "http://", with: "")
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !bucket.isEmpty, !host.isEmpty, !key.isEmpty else { return nil }

        let expires = Int(now.timeIntervalSince1970) + Int(expiresIn)
        let canonicalResource = "/\(bucket)/\(key)?security-token=\(token.securityToken)"
        let stringToSign = "GET\n\n\n\(expires)\n\(canonicalResource)"

        let mac = HMAC<Insecure.SHA1>.authenticationCode(
            for: Data(stringToSign.utf8),
            using: SymmetricKey(data: Data(token.accessKeySecret.utf8))
        )
        let signature = Data(mac).base64EncodedString()

        let encodedKey = key
            .split(separator: "/", omittingEmptySubsequences: false)
            .map { strictEncode(String($0)) }
            .joined(separator: "/")

        let query = [
            ("OSSAccessKeyId", token.accessKeyId),
            ("Expires", String(expires)),
            ("Signature", signature),
            ("security-token", token.securityToken),
        ]
        .map { "\($0.0)=\(strictEncode($0.1))" }
        .joined(separator: "&")

        return URL(string: "https://\(bucket).\(host)/\(encodedKey)?\(query)")
    }

    /// RFC 3986 unreserved characters only; everything else is %-escaped.
    static func strictEncode(_ s: String) -> String {
        let allowed = CharacterSet(charactersIn:
            "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
    }
}
