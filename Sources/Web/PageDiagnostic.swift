import Foundation
import JavaScript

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

    /// The opt-in breakdown is finite and retains no exception payload.
    enum RuntimeFailure: String {
        case reference = "ReferenceError"
        case type = "TypeError"
        case range = "RangeError"
        case syntax = "SyntaxError"
        case limit = "resource limit"
        case other = "other exception"

        init(_ error: Error) {
            switch error {
            case JSError.reference: self = .reference
            case JSError.type: self = .type
            case JSError.range: self = .range
            case JSError.syntax: self = .syntax
            case JSError.budgetExceeded: self = .limit
            default: self = .other
            }
        }
    }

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
