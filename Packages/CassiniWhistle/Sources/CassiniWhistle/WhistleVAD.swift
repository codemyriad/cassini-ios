import CWhistleDSP
import CryptoKit
import Foundation
import CassiniNotebook

/// D11.1 model with the application's existing, pinned iOS CPU runtime. One inference task owns this instance.
/// The ONNX runtime differs from desktop; exact whole-pipeline fixture parity is required for the internal path.
public final class WhistleVAD {
    public static let modelSHA256 = "f6f4407b41e05e277e7f5cfd9b9ae957b1dfe763c6076a934734c0b448e09b31"
    private let detector: OpaquePointer
    private var filter = SpeechInputFilter()
    public init(model: URL) throws {
        let bytes = try Data(contentsOf: model, options: .mappedIfSafe)
        guard bytes.count < 10_000_000,
              SHA256.hash(data: bytes).map({ String(format: "%02x", $0) }).joined() == Self.modelSHA256 else {
            throw WhistleError.integrity
        }
        let environment = try WhistlePrivacy.applyRequiredEnvironment()
        var error = [CChar](repeating: 0, count: 2048)
        let created = try WhistlePrivacy.enter(environment: environment) {
            model.path.withCString { cassini_vad_create($0, &error, error.count) }
        }
        guard let created else { throw WhistleError.unavailable }
        detector = created
    }
    public struct State: Codable, Sendable {
        fileprivate let filter: SpeechInputFilter
        fileprivate let recurrent: [Float]
    }

    public var state: State {
        var values = [Float](repeating: 0, count: Int(CASSINI_VAD_STATE_FLOATS))
        cassini_vad_save(detector, &values)
        return State(filter: filter, recurrent: values)
    }

    public func restore(_ state: State) throws {
        guard state.filter.valid, state.recurrent.count == Int(CASSINI_VAD_STATE_FLOATS),
              state.recurrent.allSatisfy(\.isFinite) else { throw WhistleError.invalidInput }
        cassini_vad_restore(detector, state.recurrent)
        filter = state.filter
    }

    public func probability(_ frame: [Float]) throws -> Float {
        guard frame.count == 512 else { throw WhistleError.invalidInput }
        let input = filter(frame)
        var probability: Float = 0
        var error = [CChar](repeating: 0, count: 2048)
        let result = input.withUnsafeBufferPointer {
            cassini_vad_probability(detector, $0.baseAddress, &probability, &error, error.count)
        }
        guard result == 1, probability.isFinite, (0...1).contains(probability) else { throw WhistleError.nativeFailure }
        return probability
    }
    deinit { cassini_vad_destroy(detector) }
}
