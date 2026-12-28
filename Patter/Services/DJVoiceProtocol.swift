import Foundation
import AVFoundation

protocol DJVoiceProtocol: AnyObject, Sendable {
    /// Renders `script` to a local .caf file and returns its URL.
    func renderToFile(script: String, voiceIdentifier: String) async throws -> URL
    /// Renders `script` with a delivery tone hint. Providers without tone
    /// control ignore it.
    func renderToFile(script: String, voiceIdentifier: String, tone: CaramelTone) async throws -> URL
}

extension DJVoiceProtocol {
    func renderToFile(script: String, voiceIdentifier: String, tone: CaramelTone) async throws -> URL {
        try await renderToFile(script: script, voiceIdentifier: voiceIdentifier)
    }
}
