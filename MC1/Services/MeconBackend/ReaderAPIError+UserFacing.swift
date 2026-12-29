import Foundation
import MECONReaderAPI

/// What the user reads for a Reader API error: a sentence, with the start of the request id as a
/// support reference. Kind, status and codes are for the log (`logDescription`).
extension ReaderAPIError: @retroactive LocalizedError {
  public var errorDescription: String? {
    let sentence = switch self {
    case .timeout, .transport: L10n.Settings.MeconBackend.Failure.connection
    default: L10n.Settings.MeconBackend.Failure.request
    }
    guard let reference = safeRequestID?.prefix(8) else { return sentence }
    return "\(sentence) (ref \(reference))"
  }
}
