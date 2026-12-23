import Foundation

/// How the sign-in screens print an authenticator setup key.
public enum TwoFactorSecretFormat {
    /// "JBSW Y3DP …": easier to read off the screen and type elsewhere.
    public static func grouped(_ secret: String) -> String {
        stride(from: 0, to: secret.count, by: 4).map { start -> String in
            let from = secret.index(secret.startIndex, offsetBy: start)
            let to = secret.index(from, offsetBy: 4, limitedBy: secret.endIndex) ?? secret.endIndex
            return String(secret[from..<to])
        }.joined(separator: " ")
    }

    /// The link "Open in authenticator" opens: the setup's `otpauth:` URI,
    /// or nil when the journal sent anything else.
    public static func authenticatorURL(_ uri: String) -> URL? {
        guard let url = URL(string: uri), url.scheme?.lowercased() == "otpauth" else { return nil }
        return url
    }
}
