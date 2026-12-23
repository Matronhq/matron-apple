import Foundation
import MatronModels

/// Talks to the viewer of a secret shared on a View card: reads the
/// share's details from the card's link, then sends the signed View tap
/// and gets the value back.
///
/// The value comes from the box to this device only, never through the
/// journal, and nothing here logs, caches or keeps it: the session is the
/// ephemeral, no-redirect one `SecretRequestClient` uses, and a failure
/// never carries the response body.
public struct SecretViewClient: Sendable {
    let session: URLSession

    public init(session: URLSession = SecretRequestClient.makeSession()) {
        self.session = session
    }

    /// Reads the share: its label, the token to send back, and whether it
    /// waits for a signed tap.
    public func details(for link: SecretViewLink) async throws -> SecretViewDetails {
        var request = URLRequest(url: link.url)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await send(request)
        guard response.statusCode == 200 else { throw Self.error(status: response.statusCode, data: data) }
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let token = json["token"] as? String, !token.isEmpty,
              let label = json["label"] as? String
        else {
            // An old viewer that answers the link with its HTML page.
            throw SecretViewError.failed("This box can't show secrets in the app yet. Ask the agent to share it again.")
        }
        let expiresAt = (json["expires_at"] as? Double).map { Date(timeIntervalSince1970: $0 / 1000) }
        return SecretViewDetails(label: label, token: token,
                                 approvalRequired: json["approval_required"] as? Bool ?? false,
                                 oneTime: json["one_time"] as? Bool ?? true, expiresAt: expiresAt)
    }

    /// Sends the signed View tap with the token, and returns the value.
    public func reveal(details: SecretViewDetails, approval: SignedApproval, from link: SecretViewLink) async throws -> SecretViewValue {
        guard let url = link.revealURL else { throw SecretViewError.failed("This card's link isn't one the app can open.") }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "token": details.token,
            "approval": approval.json,
        ])
        let (data, response) = try await send(request)
        guard response.statusCode == 200 else { throw Self.error(status: response.statusCode, data: data) }
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let content = json["content"] as? String
        else { throw SecretViewError.failed("The box answered, but not with the secret. Try again.") }
        let label = (json["label"] as? String) ?? details.label
        let filename = (json["filename"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        return SecretViewValue(label: label, content: content, filename: filename)
    }

    private func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request, delegate: SecretRequestClient.RefuseRedirects())
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw SecretViewError.unreachable
        }
        guard let http = response as? HTTPURLResponse else { throw SecretViewError.unreachable }
        return (data, http)
    }

    /// The viewer's JSON error, `{code, error}`, as a `SecretViewError`.
    static func error(status: Int, data: Data) -> SecretViewError {
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        switch json?["code"] as? String {
        case "approval_refused": return .approvalRefused
        case "viewed": return .viewed
        case "expired", "invalid_token": return .expired
        case "unreachable": return .unreachable
        case "approval_required":
            return .failed("The box wants a Face ID approval this app didn't send. Update the Matron app and try again.")
        default: break
        }
        switch status {
        case 403, 404: return .viewed
        case 410: return .expired
        case 502, 503, 504: return .unreachable
        case 300..<400: return .failed("The box answered with a redirect, so nothing was sent.")
        default:
            let reason = (json?["error"] as? String) ?? ""
            return .failed(reason.isEmpty ? "The box answered with an error (HTTP \(status))." : reason)
        }
    }
}
