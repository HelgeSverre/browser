# ECMAScript research report

## Overview

🟢 The JavaScript language engine is governed by the living
[ECMA-262 specification](https://tc39.es/ecma262/). Its source repository
publishes the draft and the prose, grammars, tables, and abstract algorithms
that define required behaviour. It is not a schema whose algorithms can safely
be translated mechanically into a production interpreter. The generated
language parser and hand-reviewed semantic operations therefore need separate
provenance and tests.

🟢 [Test262](https://github.com/tc39/test262) is the official implementation
conformance suite. It covers ECMA-262 and also tracks ECMA-402 and ECMA-404.
The first engine milestone should use a small pinned subset locally and grow to
the full suite in release validation. The suite is an external test input, not
a shipped dependency.

## Glossary

| Specification term | Swift-engine representation | Meaning |
| --- | --- | --- |
| ECMAScript language value | `JSValue` | `undefined`, `null`, Boolean, Number, BigInt, String, Symbol, or object |
| completion record | `Completion<Value>` | normal, throw, return, break, or continue result of an operation |
| realm | `JSRealm` | intrinsics and global object associated with one execution environment |
| execution context | `ExecutionContext` | lexical, variable, and private environments plus current realm |
| environment record | `EnvironmentRecord` | identifier binding storage and outer reference |
| internal method | protocol or actor-isolated method | semantics such as `[[Get]]`, `[[Set]]`, and `[[Call]]` |
| host-defined | `BrowserHost` interface | browser-provided DOM bindings, jobs, clocks, networking, and console |

## Proposed data model

🟢 The specification separates language values, object internal methods,
execution contexts, realms, and host-defined behaviour. This maps cleanly to
Swift modules while keeping the browser DOM out of the VM core.

```mermaid
classDiagram
  class JSValue
  class JSObject
  class PropertyDescriptor
  class JSRealm
  class ExecutionContext
  class EnvironmentRecord
  class BrowserHost
  JSValue --> JSObject : object case
  JSObject --> PropertyDescriptor : properties
  JSRealm --> JSObject : intrinsics/global
  ExecutionContext --> JSRealm : realm
  ExecutionContext --> EnvironmentRecord : lexical environment
  BrowserHost --> JSRealm : creates and exposes bindings
```

`JSCore` owns parsing, bytecode or AST evaluation, values, objects, garbage
collection, and job queues. `WebIDLBindings` owns conversion and wrapping of
DOM interfaces. `BrowserHost` defines only the callbacks the VM needs. DOM,
CSS, layout, and Metal never import the interpreter implementation directly.

## Bootstrap workflow

🟢 A deterministic initial pipeline should be:

1. Maintain a grammar source with an explicit ECMA-262 clause and revision
   reference for each parser production.
2. Generate Swift parser declarations only after code review of the grammar
   transformation. Commit generated output and test its reproducibility.
3. Implement abstract operations as small Swift functions whose doc comments
   cite the source clause. Model abrupt completion explicitly rather than
   throwing arbitrary Swift errors across VM boundaries.
4. Use an in-tree Test262 adapter that reads front matter, injects only the
   requested harness files, and reports feature and mode metadata.
5. Keep host integration behind `BrowserHost`, then add Web IDL conversion and
   browser task sources after the core language semantics pass their tests.

## Strengths and limitations

🟢 The specification provides precise observable semantics, grammar, and
completion handling. Test262 provides the appropriate conformance oracle.
Neither provides a browser host, Web IDL bindings, garbage collector design,
or a performance strategy. Those belong to our documented design decisions.

🟡 Full Test262 execution requires a harness adapter and a feature-exclusion
ledger. Early tests will intentionally exclude modules, async jobs, regexp,
BigInt, Proxy, Intl, and host-bound APIs until each feature has an issue,
implementation, and pass target. Exclusions must be explicit and shrink over
time.

🔴 The exact minimal ES feature set used after hydration on helgesver.re is
unknown until a Chrome trace is captured. Its build output may change, so the
rendering milestone must pin a page fixture or capture timestamp as well as a
reference screenshot.

## Sources

- [ECMA-262 current draft](https://tc39.es/ecma262/)
- [ECMA-262 source repository](https://github.com/tc39/ecma262)
- [Test262 official repository](https://github.com/tc39/test262)
- [ECMA Technical Report 104](https://ecma-international.org/publications-and-standards/standards/ecma-tr-104/)

