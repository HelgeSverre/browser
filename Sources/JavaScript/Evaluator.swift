import Foundation

final class JSEvaluator {
  private unowned let context: JSContext
  private var stepsRemaining: Int
  private var callDepth = 0
  private var statementDepth = 0
  private var expressionDepth = 0

  init(context: JSContext, stepsRemaining: Int) {
    self.context = context
    self.stepsRemaining = stepsRemaining
  }

  func evaluate(_ statement: JSStatement, in scope: JSScope) throws -> JSValue {
    do { return try execute(statement, in: scope) } catch let signal as JSSignal {
      switch signal {
      case .returned(let value): return value
      case .thrown(let value): throw JSError.host("uncaught JavaScript throw: \(value.description)")
      case .broken, .continued: throw JSError.syntax("loop control outside a loop")
      }
    }
  }

  private func step() throws {
    guard stepsRemaining > 0 else { throw JSError.budgetExceeded("maximumSteps reached") }
    stepsRemaining -= 1
  }

  private func execute(_ statement: JSStatement, in scope: JSScope) throws -> JSValue {
    try step()
    guard statementDepth < 128 else { throw JSError.range("statement nesting is too deep") }
    statementDepth += 1
    defer { statementDepth -= 1 }
    switch statement {
    case .empty: return .undefined
    case .expression(let expression): return try evaluate(expression, in: scope)
    case .block(let statements):
      var value: JSValue = .undefined
      for statement in statements { value = try execute(statement, in: scope) }
      return value
    case .variable(let name, let initializer):
      let value = try initializer.map { try evaluate($0, in: scope) } ?? .undefined
      scope.define(name, value: value)
      return .undefined
    case .function(let name, let parameters, let body):
      scope.define(
        name,
        value: .object(
          JSObject(callable: .user(parameters: parameters, body: body, closure: scope))))
      return .undefined
    case .return(let expression):
      throw JSSignal.returned(try expression.map { try evaluate($0, in: scope) } ?? .undefined)
    case .if(let condition, let thenBranch, let elseBranch):
      return try JSConversions.truthy(evaluate(condition, in: scope))
        ? execute(thenBranch, in: scope)
        : (try elseBranch.map { try execute($0, in: scope) } ?? .undefined)
    case .while(let condition, let body):
      var value: JSValue = .undefined
      while try JSConversions.truthy(evaluate(condition, in: scope)) {
        do { value = try execute(body, in: scope) } catch let signal as JSSignal {
          switch signal {
          case .broken: return value
          case .continued: continue
          case .returned, .thrown: throw signal
          }
        }
      }
      return value
    case .for(let initializer, let condition, let increment, let body):
      if let initializer { _ = try execute(initializer, in: scope) }
      var value: JSValue = .undefined
      while try condition.map({ try JSConversions.truthy(evaluate($0, in: scope)) }) ?? true {
        do { value = try execute(body, in: scope) } catch let signal as JSSignal {
          switch signal {
          case .broken: return value
          case .continued: break
          case .returned, .thrown: throw signal
          }
        }
        if let increment { _ = try evaluate(increment, in: scope) }
      }
      return value
    case .break: throw JSSignal.broken
    case .continue: throw JSSignal.continued
    case .throw(let expression): throw JSSignal.thrown(try evaluate(expression, in: scope))
    }
  }

  private func evaluate(_ expression: JSExpression, in scope: JSScope) throws -> JSValue {
    try step()
    guard expressionDepth < 128 else { throw JSError.range("expression nesting is too deep") }
    expressionDepth += 1
    defer { expressionDepth -= 1 }
    switch expression {
    case .literal(let value): return value
    case .identifier(let name):
      guard let value = scope.get(name) else { throw JSError.reference("'\(name)' is not defined") }
      return value
    case .array(let expressions):
      return .object(JSObject(elements: try expressions.map { try evaluate($0, in: scope) }))
    case .object(let entries):
      let object = JSObject()
      for (name, expression) in entries { object.set(name, try evaluate(expression, in: scope)) }
      return .object(object)
    case .function(let parameters, let body):
      return .object(JSObject(callable: .user(parameters: parameters, body: body, closure: scope)))
    case .unary(let operation, let expression):
      let value = try evaluate(expression, in: scope)
      switch operation {
      case "!": return .boolean(!JSConversions.truthy(value))
      case "-": return .number(-JSConversions.number(value))
      case "+": return .number(JSConversions.number(value))
      case "void": return .undefined
      case "typeof": return .string(typeName(of: value))
      default: throw JSError.syntax("unsupported unary operator '\(operation)'")
      }
    case .binary(let left, let operation, let right):
      let leftValue = try evaluate(left, in: scope)
      if operation == "&&" {
        return JSConversions.truthy(leftValue) ? try evaluate(right, in: scope) : leftValue
      }
      if operation == "||" {
        return JSConversions.truthy(leftValue) ? leftValue : try evaluate(right, in: scope)
      }
      return try binary(leftValue, operation, try evaluate(right, in: scope))
    case .assignment(let target, let operation, let expression):
      let assigned = try evaluate(expression, in: scope)
      let value: JSValue
      if operation == "=" {
        value = assigned
      } else {
        let existing = try referenceValue(target, in: scope)
        value = try binary(existing, String(operation.dropLast()), assigned)
      }
      try assign(target, value: value, in: scope)
      return value
    case .member(let object, let key):
      let objectValue = try evaluate(object, in: scope)
      guard case .object(let object) = objectValue else {
        throw JSError.type("cannot read a property of \(objectValue.description)")
      }
      return object.get(propertyKey(try evaluate(key, in: scope))) ?? .undefined
    case .call(let callee, let arguments):
      let function = try evaluate(callee, in: scope)
      let values = try arguments.map { try evaluate($0, in: scope) }
      return try call(function, arguments: values)
    }
  }

  private func binary(_ left: JSValue, _ operation: String, _ right: JSValue) throws -> JSValue {
    switch operation {
    case "+":
      if case .string = left { return .string(left.description + right.description) }
      if case .string = right { return .string(left.description + right.description) }
      return .number(JSConversions.number(left) + JSConversions.number(right))
    case "-": return .number(JSConversions.number(left) - JSConversions.number(right))
    case "*": return .number(JSConversions.number(left) * JSConversions.number(right))
    case "/": return .number(JSConversions.number(left) / JSConversions.number(right))
    case "%":
      return .number(
        JSConversions.number(left).truncatingRemainder(dividingBy: JSConversions.number(right)))
    case "==": return .boolean(JSConversions.equal(left, right, strict: false))
    case "!=": return .boolean(!JSConversions.equal(left, right, strict: false))
    case "===": return .boolean(JSConversions.equal(left, right, strict: true))
    case "!==": return .boolean(!JSConversions.equal(left, right, strict: true))
    case "<": return .boolean(JSConversions.number(left) < JSConversions.number(right))
    case "<=": return .boolean(JSConversions.number(left) <= JSConversions.number(right))
    case ">": return .boolean(JSConversions.number(left) > JSConversions.number(right))
    case ">=": return .boolean(JSConversions.number(left) >= JSConversions.number(right))
    default: throw JSError.syntax("unsupported binary operator '\(operation)'")
    }
  }

  private func typeName(of value: JSValue) -> String {
    switch value {
    case .undefined: "undefined"
    case .null: "object"
    case .boolean: "boolean"
    case .number: "number"
    case .string: "string"
    case .object(let object): object.callable == nil ? "object" : "function"
    }
  }

  private func referenceValue(_ target: JSExpression, in scope: JSScope) throws -> JSValue {
    switch target {
    case .identifier(let name):
      guard let value = scope.get(name) else { throw JSError.reference("'\(name)' is not defined") }
      return value
    case .member: return try evaluate(target, in: scope)
    default: throw JSError.reference("invalid assignment target")
    }
  }

  private func assign(_ target: JSExpression, value: JSValue, in scope: JSScope) throws {
    switch target {
    case .identifier(let name):
      guard scope.assign(name, value: value) else {
        throw JSError.reference("'\(name)' is not defined")
      }
    case .member(let targetObject, let targetKey):
      guard case .object(let object) = try evaluate(targetObject, in: scope) else {
        throw JSError.type("cannot assign a property of a primitive")
      }
      object.set(propertyKey(try evaluate(targetKey, in: scope)), value)
    default: throw JSError.reference("invalid assignment target")
    }
  }

  private func propertyKey(_ value: JSValue) -> String { value.description }

  private func call(_ value: JSValue, arguments: [JSValue]) throws -> JSValue {
    guard case .object(let object) = value, let callable = object.callable else {
      throw JSError.type("value is not callable")
    }
    switch callable {
    case .native(let function): return try function(arguments)
    case .host(let name): return try context.callHost(name, arguments: arguments)
    case .user(let parameters, let body, let closure):
      guard callDepth < context.limits.maximumCallDepth else {
        throw JSError.range("maximumCallDepth reached")
      }
      callDepth += 1
      defer { callDepth -= 1 }
      let functionScope = JSScope(parent: closure)
      for (index, parameter) in parameters.enumerated() {
        functionScope.define(
          parameter, value: index < arguments.count ? arguments[index] : .undefined)
      }
      functionScope.define("arguments", value: .object(JSObject(elements: arguments)))
      do { return try execute(body, in: functionScope) } catch let signal as JSSignal {
        if case .returned(let result) = signal { return result }
        if case .thrown = signal { throw signal }
        throw JSError.syntax("loop control escaped a function")
      }
    }
  }
}

enum JSSignal: Error, @unchecked Sendable {
  case returned(JSValue)
  case broken
  case continued
  case thrown(JSValue)
}
