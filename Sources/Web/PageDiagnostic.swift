import Foundation

/// A bounded, document-safe explanation for why a page did not fully progress.
/// Cases deliberately carry no URLs, source text, cookies, or parser messages.
public enum PageDiagnostic: String, Sendable, Equatable, Hashable, CaseIterable {
    case unsupportedScript
    case scriptSyntaxFailure
    case scriptResourceLimit
    case scriptRuntimeFailure
    case scriptPolicyRejected
    case navigationPolicyRejected
    case resourceLoadFailure

    public var summary: String {
        switch self {
        case .unsupportedScript: "Unsupported script"
        case .scriptSyntaxFailure: "Script syntax failure"
        case .scriptResourceLimit: "Script resource limit reached"
        case .scriptRuntimeFailure: "Script runtime failure"
        case .scriptPolicyRejected: "Script blocked by policy"
        case .navigationPolicyRejected: "Navigation blocked by policy"
        case .resourceLoadFailure: "Resource load failure"
        }
    }
}
