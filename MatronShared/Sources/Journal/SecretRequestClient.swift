import Foundation
import MatronModels

/// Talks to the box that asked for a secret: reads the request and posts
/// the value back to the same link the browser form uses, as JSON.
///
/// The value goes from this device to that box only. It never passes
/// through the journal, and nothing here logs, caches or keeps it: the
/// session is ephemeral (no cache, no cookies), a failure never carries the
/// request body, and the body is built and sent in one call.
public struct SecretRequestClient: Sendable {
    let session: URLSession

    /// An ephemeral session with no cache, no cookie store and no
    /// credential store, so nothing about the request is written to disk.
    public static func makeSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = 30
        return URLSession(configuration: config)
    }

    public init(session: URLSession = SecretRequestClient.makeSession()) {
        self.session = session
    }

    /// Reads the request: its label, whether the value is multi-line, and
    /// the token to post back. Throws `.answered` when it was already
    /// answered, before the user types anything.
    public func details(for link: SecretRequestLink) async throws -> SecretRequestDetails {
        var request = URLRequest(url: link.url)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await send(request)
        guard response.statusCode == 200 else { throw Self.error(status: response.statusCode, data: data) }
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let token = json["token"] as? String, !token.isEmpty,
              let label = json["label"] as? String
        else {
            // An old bridge that answers the link with its HTML form.
            throw SecretRequestError.failed("This box can't take secrets from the app yet. Open the request in the browser instead.")
        }
        let context = (json["context"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let expiresAt = (json["expires_at"] as? Double).map { Date(timeIntervalSince1970: $0 / 1000) }
        return SecretRequestDetails(label: label, multiline: json["multiline"] as? Bool ?? false,
                                    context: context, expiresAt: expiresAt, token: token)
    }

    /// Posts the value. Returns when the box has written it for the agent.
    public func submit(_ value: String, details: SecretRequestDetails, to link: SecretRequestLink) async throws {
        var request = URLRequest(url: link.url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["token": details.token, "value": value])
        let (data, response) = try await send(request)
        guard response.statusCode == 200 else { throw Self.error(status: response.statusCode, data: data) }
    }

    private func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request, delegate: RefuseRedirects())
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // The system error names the URL at most, never the body.
            throw SecretRequestError.unreachable
        }
        guard let http = response as? HTTPURLResponse else { throw SecretRequestError.unreachable }
        return (data, http)
    }

    /// Follows no redirect. The box answers both requests itself, and a
    /// redirect could carry the token and the value to another site while
    /// the sheet still names the box the user agreed to send it to.
    final class RefuseRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest) async -> URLRequest? {
            nil
        }
    }

    /// The viewer's JSON error, `{code, error}`, as a `SecretRequestError`.
    static func error(status: Int, data: Data) -> SecretRequestError {
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        switch json?["code"] as? String {
        case "answered": return .answered
        case "expired": return .expired
        case "too_large": return .tooLarge
        case "unreachable": return .unreachable
        default: break
        }
        switch status {
        case 409: return .answered
        case 403, 404, 410: return .expired
        case 413: return .tooLarge
        case 502, 503, 504: return .unreachable
        case 300..<400: return .failed("The box answered with a redirect, so nothing was sent. Open the request in the browser instead.")
        default:
            let reason = (json?["error"] as? String) ?? ""
            return .failed(reason.isEmpty ? "The box answered with an error (HTTP \(status))." : reason)
        }
    }
}
