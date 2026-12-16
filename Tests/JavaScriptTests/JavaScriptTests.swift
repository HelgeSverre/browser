import Testing

@testable import JavaScript

@Suite("JavaScript interpreter")
struct JavaScriptTests {
    @Test("arithmetic uses JavaScript precedence and coercion")
    func arithmetic() throws {
        let context = JSContext()
        #expect(try context.evaluate("1 + 2 * 3").description == "7")
        #expect(try context.evaluate("'answer=' + 42").description == "answer=42")
        #expect(try context.evaluate("'4' * 2 + true").description == "9")
        #expect(try context.evaluate("10 % 4").description == "2")
    }

    @Test("variables persist in a context and assignments return their value")
    func persistentGlobalScope() throws {
        let context = JSContext()
        #expect(try context.evaluate("let total = 4").description == "undefined")
        #expect(try context.evaluate("total += 6").description == "10")
        #expect(try context.evaluate("total").description == "10")
    }

    @Test("objects, arrays, bracket syntax, and nested values")
    func collections() throws {
        let context = JSContext()
        let result = try context.evaluate(
            "let item = {name: 'Ada', scores: [2, 3]}; item.scores[1] = 5; item.name + ':' + item.scores.length"
        )
        #expect(result.description == "Ada:2")
        #expect(try context.evaluate("item.scores[1]").description == "5")
    }

    @Test("function declarations capture their lexical scope")
    func closures() throws {
        let context = JSContext()
        let result = try context.evaluate(
            "let offset = 3; function plusOffset(value) { return value + offset; } plusOffset(7)")
        #expect(result.description == "10")
    }

    @Test("function expressions and arguments work")
    func functionExpressions() throws {
        let context = JSContext()
        let result = try context.evaluate("let twice = function(value) { return value * 2; }; twice(9)")
        #expect(result.description == "18")
    }

    @Test("if, while, for, break, and continue")
    func controlFlow() throws {
        let context = JSContext()
        let result = try context.evaluate(
            "let sum = 0; for (let i = 0; i < 10; i = i + 1) { if (i === 7) break; if (i % 2 === 0) continue; sum += i; } sum"
        )
        #expect(result.description == "9")
        #expect(try context.evaluate("let i = 0; while (i < 3) { i += 1; } i").description == "3")
    }

    @Test("host functions provide explicit synchronous browser bridges")
    func hostFunction() throws {
        let context = JSContext()
        var received: [String] = []
        context.setHostFunction("record") { values in
            received = values.map(\.description)
            return .number(Double(values.count))
        }
        #expect(try context.evaluate("record('title', 4)").description == "2")
        #expect(received == ["title", "4"])
    }

    @Test("host accessor hooks read and write native state synchronously")
    func hostAccessors() throws {
        let context = JSContext()
        let document = JSObject()
        var title = "Initial"
        document.defineAccessor(
            "title", getter: { .string(title) }, setter: { value in title = value.description })
        context.setGlobal("document", value: .object(document))
        #expect(try context.evaluate("document.title").description == "Initial")
        #expect(try context.evaluate("document.title = 'Updated'").description == "Updated")
        #expect(title == "Updated")
    }

    @Test("undefined identifiers and malformed programs report engine errors")
    func errors() throws {
        let context = JSContext()
        #expect(throws: JSError.self) { try context.evaluate("missingName") }
        #expect(throws: JSError.self) { try context.evaluate("var = 4;") }
        #expect(throws: JSError.self) { try context.evaluate("4()") }
    }

    @Test("step and recursion limits terminate untrusted programs")
    func budgets() throws {
        let limited = JSContext(limits: .init(maximumSteps: 100, maximumCallDepth: 8))
        #expect(throws: JSError.self) { try limited.evaluate("while (true) { }") }
        #expect(throws: JSError.self) {
            try limited.evaluate("function recurse() { return recurse(); } recurse()")
        }
    }

    @Test("large numeric literals, cyclic arrays, and sparse indexes remain safe")
    func safetyEdges() throws {
        let context = JSContext()
        #expect(try context.evaluate("1e308 + 1e308").description == "Infinity")
        #expect(try context.evaluate("9223372036854775808").description == "9223372036854776000")
        #expect(
            try context.evaluate("let a = []; a[1000000000] = a; a[1000000000] === a").description
                == "true")
        #expect(
            try context.evaluate("let b = []; b['9223372036854775807'] = 1; b.length").description
                == "0")
    }

    @Test("parser accepts ordinary nested expressions within its safety limit")
    func practicalParserNesting() throws {
        let context = JSContext()
        func grouped(_ depth: Int) -> String {
            String(repeating: "(", count: depth) + "1" + String(repeating: ")", count: depth)
        }
        #expect(try context.evaluate(grouped(32)).description == "1")
        let calls = String(repeating: "id((", count: 22) + "7" + String(repeating: "))", count: 22)
        #expect(try context.evaluate("function id(value) { return value } " + calls).description == "7")
        #expect(throws: JSError.self) { try context.evaluate(grouped(513)) }
        let operators = String(repeating: "!", count: 256)
        #expect(throws: JSError.self) { try context.evaluate("false && " + operators + "1") }
    }

    @Test("hostile source is bounded before it can exhaust the process")
    func hostileSourceLimits() throws {
        let smallSourceBudget = JSContext(limits: .init(maximumSourceLength: 32))
        #expect(throws: JSError.self) {
            try smallSourceBudget.evaluate("'" + String(repeating: "x", count: 64) + "'")
        }

        let context = JSContext()
        let deepChain = Array(repeating: "1", count: 256).joined(separator: "+")
        #expect(throws: JSError.self) { try context.evaluate(deepChain) }
        #expect(throws: JSError.self) { try context.evaluate("while (true) { }") }
    }

    @Test("Unicode escapes decode scalar and UTF-16 escape sequences")
    func unicodeEscapes() throws {
        let context = JSContext()
        #expect(try context.evaluate("'\\u0041\\u{1F600}'").description == "A😀")
        #expect(try context.evaluate("'\\x41'").description == "A")
        #expect(try context.evaluate("'\\uD83D\\uDED2'").description == "🛒")
        #expect(try context.evaluate("`\\uD83D\\uDED2`").description == "🛒")
    }

    @Test("arrow functions capture lexical bindings and return expressions")
    func arrowFunctions() throws {
        let context = JSContext()
        #expect(
            try context.evaluate("let offset = 4; let add = value => value + offset; add(3)").description
                == "7")
        #expect(try context.evaluate("let sum = (left, right) => left + right; sum(2, 5)").description == "7")
    }

    @Test("templates, conditional expressions, nullish values, and updates")
    func modernExpressions() throws {
        let context = JSContext()
        #expect(try context.evaluate("let name = 'Helge'; `Hello, ${name}!`").description == "Hello, Helge!")
        #expect(try context.evaluate("null?.title ?? (false ? 'no' : 'fallback')").description == "fallback")
        #expect(try context.evaluate("let maybe = null; maybe?.()").description == "undefined")
        #expect(try context.evaluate("let count = 1; count++; ++count; count").description == "3")
    }

    @Test("common string and array APIs preserve independent host bindings")
    func commonCollectionMethods() throws {
        let context = JSContext()
        #expect(
            try context.evaluate("let values = [1, 2]; values.push(3); values.join('-')").description
                == "1-2-3")
        #expect(
            try context.evaluate("let tail = [1, 2, 3]; tail.slice(-2).includes(2)").description == "true"
        )
        #expect(
            try context.evaluate("' A,B,C '.trim().toLowerCase().split(',')[1]").description == "b")
        #expect(try context.evaluate("'hello'.replace('ell', 'ipp')").description == "hippo")
        #expect(
            try context.evaluate("[1, 2, 3].map(value => value * 2).filter(value => value > 2).join(',')")
                .description == "4,6")
        #expect(try context.evaluate("[1, 2, 3].some(value => value === 2)").description == "true")
    }

    @Test("bitwise and shift operators use JavaScript Int32 conversion")
    func bitwiseOperators() throws {
        let context = JSContext()
        #expect(try context.evaluate("5 & 3").description == "1")
        #expect(try context.evaluate("1 << 4 | 3").description == "19")
        #expect(try context.evaluate("~0").description == "-1")
        #expect(try context.evaluate("let value = 8; value &= 3; value").description == "0")
    }

    @Test("template interpolation honors configured maximumTokens")
    func templateInterpolationHonorsMaximumTokens() throws {
        let context = JSContext(limits: JSExecutionLimits(maximumTokens: 4))
        #expect(throws: JSError.budgetExceeded("token count is larger than maximumTokens")) {
            _ = try context.evaluate("`${1 + 2 + 3}`")
        }
    }

    @Test("callbacks retain callable identity and invoke with a receiver")
    func callbacksPreserveIdentityAndReceiver() throws {
        let context = JSContext()
        let function = try context.evaluate(
            "function listener(value) { return this.prefix + ':' + value; } listener")
        let first = try context.callback(from: function)
        let second = try context.callback(from: function)
        let receiver = JSObject()
        receiver["prefix"] = .string("target")

        #expect(first == second)
        #expect(
            try context.invoke(first, this: .object(receiver), arguments: [.number(7)]).description
                == "target:7")

        let arrow = try context.evaluate(
            "({ prefix: 'lexical:', make() { return value => this.prefix + value; } }).make()")
        #expect(
            try context.invoke(try context.callback(from: arrow), this: .object(receiver), arguments: [.number(3)])
                .description == "lexical:3")

        let host = JSObject()
        host.defineHostFunction("answer") { _ in .number(9) }
        context.setGlobal("host", value: .object(host))
        #expect(try context.invoke(try context.callback(from: context.evaluate("host.answer"))).description == "9")

        context.setHostFunction("makeTarget") { _ in
            let target = JSObject()
            target.defineHostFunction("listen") { _ in .number(4) }
            return .object(target)
        }
        let listener = try context.callback(from: context.evaluate("makeTarget().listen"))
        #expect(try context.invoke(listener).description == "4")

        let throwing = try context.callback(
            from: context.evaluate("function fail() { throw new TypeError('listener'); } fail"))
        #expect(throws: JSError.type("listener")) { try context.invoke(throwing) }
    }

    @Test("callbacks stay within their realm and invalidate with the context")
    func callbackRealmAndLifetime() throws {
        let first = JSContext()
        let function = try first.evaluate("value => value + 1")
        let callback = try first.callback(from: function)
        let second = JSContext()

        #expect(throws: JSError.self) { try second.callback(from: function) }
        #expect(throws: JSError.self) { try second.invoke(callback, arguments: [.number(1)]) }
        #expect(throws: JSError.self) { try first.callback(from: .number(1)) }

        let host = JSObject()
        first.setGlobal("host", value: .object(host))
        weak var retainedByListener: JSObject?
        do {
            let payload = JSObject()
            retainedByListener = payload
            host.defineHostFunction("listen") { _ in .object(payload) }
        }
        let listener = try first.callback(from: first.evaluate("host.listen"))
        #expect(retainedByListener != nil)
        first.invalidate()
        #expect(retainedByListener == nil)
        #expect(throws: JSError.self) { try first.invoke(listener) }
        first.invalidate()
        #expect(throws: JSError.self) { try first.invoke(callback, arguments: [.number(1)]) }
        #expect(throws: JSError.self) { try first.evaluate("1") }

        let deferred = JSContext()
        deferred.setHostFunction("dispose") { _ in
            deferred.invalidate()
            #expect(throws: JSError.self) { try deferred.evaluate("1") }
            return .undefined
        }
        let disposer = try deferred.callback(
            from: deferred.evaluate("function listener() { dispose(); return 'finished'; } listener"))
        #expect(try deferred.invoke(disposer).description == "finished")
        #expect(throws: JSError.self) { try deferred.evaluate("1") }
    }

    @Test("nested callback delivery shares the active execution budget")
    func callbackReentrancyIsBounded() throws {
        let context = JSContext(limits: .init(maximumSteps: 16, maximumCallDepth: 8))
        var callback: JSCallback?
        context.setHostFunction("deliver") { _ in
            try context.invoke(try #require(callback))
        }
        callback = try context.callback(from: context.evaluate("function listener() { return deliver(); } listener"))

        #expect(throws: JSError.budgetExceeded("maximumSteps reached")) {
            try context.invoke(try #require(callback))
        }
    }

    @Test("Promise reactions adopt thenables and preserve FIFO order")
    func promiseReactions() throws {
        let context = JSContext()
        _ = try context.evaluate(
            """
            var trace = [];
            new Promise(resolve => resolve({ then(resolve, reject) {
                resolve({ then(resolve) { resolve('thenable'); } });
                reject('late');
            } }))
                .then(value => { trace.push(value); return value + '!'; })
                .finally(() => trace.push('finally'))
                .then(value => trace.push(value));
            Promise.reject('rejection').catch(value => trace.push(value));
            """)

        #expect(try context.evaluate("trace.join(',')").description == "")
        let checkpoint = try context.performMicrotaskCheckpoint()
        #expect(checkpoint.uncaughtErrors == [])
        #expect(checkpoint.pendingJobs == 0)
        let trace = try context.evaluate("trace.join(',')").description
        #expect(trace == "rejection,thenable,finally,thenable!", "got \(trace)")
    }

    @Test("Promise combinators preserve input order and settle through reactions")
    func promiseCombinators() throws {
        let context = JSContext()
        _ = try context.evaluate(
            """
            var trace = [];
            var resolveFirst, resolveSecond;
            var first = new Promise(resolve => resolveFirst = resolve);
            var second = new Promise(resolve => resolveSecond = resolve);
            Promise.all([first, second]).then(values => trace.push('all:' + values.join(',')));
            Promise.all([]).then(values => trace.push('all-empty:' + values.length));
            Promise.all([Promise.reject('blocked')]).catch(reason => trace.push('all-reject:' + reason));
            Promise.allSettled([Promise.resolve('yes'), Promise.reject('no')])
                .then(values => trace.push('settled:' + values[0].status + ':' + values[1].reason));
            Promise.race([Promise.resolve('winner'), Promise.reject('late')])
                .then(value => trace.push('race:' + value), reason => trace.push('race-failure:' + reason));
            Promise.any([Promise.reject('first'), Promise.resolve('any')])
                .then(value => trace.push('any:' + value));
            Promise.any([]).catch(error => trace.push('empty:' + error.name + ':' + error.errors.length));
            var rejectLeft, rejectRight;
            var left = new Promise((resolve, reject) => rejectLeft = reject);
            var right = new Promise((resolve, reject) => rejectRight = reject);
            Promise.any([left, right]).catch(error => trace.push('errors:' + error.errors.join(',')));
            Promise.race([]).then(value => trace.push('race-empty:' + value));
            Promise.all([{ then(resolve) { resolve('adopted'); } }])
                .then(values => trace.push('thenable:' + values[0]));
            var broken = { [Symbol.iterator]() { return { next() { throw 'broken'; } }; } };
            Promise.all(broken).catch(reason => trace.push('broken:' + reason));
            resolveSecond('second');
            resolveFirst('first');
            rejectRight('right');
            rejectLeft('left');
            """)

        #expect(try context.evaluate("trace.length").description == "0")
        _ = try context.performMicrotaskCheckpoint()
        let trace = try context.evaluate("trace.join('|')").description
        #expect(
            trace == "all-empty:0|empty:AggregateError:0|broken:broken|all-reject:blocked|settled:fulfilled:no|race:winner|any:any|all:first,second|errors:left,right|thenable:adopted",
            "got \(trace)")
    }

    @Test("Promise combinators use their receiver's resolving hooks once")
    func promiseCombinatorReceiverHooks() throws {
        let context = JSContext()
        let result = try context.evaluate(
            """
            var trace = [];
            function Receiver(executor) {
                executor(
                    value => trace.push('fulfilled:' + value),
                    reason => trace.push('rejected:' + reason));
            }
            Object.defineProperty(Receiver, 'resolve', {
                get: function() {
                    trace.push('get-resolve');
                    return function(value) { trace.push('resolve:' + value); throw 'resolver'; };
                }
            });
            var iterable = { [Symbol.iterator]() { trace.push('iterate'); return {
                sent: false,
                next() { if (this.sent) return { done: true }; this.sent = true; return { value: 1, done: false }; },
                return() { trace.push('close'); return {}; }
            }; } };
            Promise.all.call(Receiver, iterable);
            try { Promise.all.call({}, []); } catch (error) { trace.push('invalid:' + error.name); }
            trace.join('|');
            """)

        #expect(result.description == "get-resolve|iterate|resolve:1|close|rejected:resolver|invalid:TypeError")
    }

    @Test("race and any preserve native resolving function settlement")
    func promiseCombinatorAdoption() throws {
        let context = JSContext()
        _ = try context.evaluate(
            """
            var trace = [];
            var nested = { then(resolve) { resolve('adopted'); } };
            var source = { then(resolve, reject) { resolve(nested); reject('late'); } };
            Promise.race([source]).then(value => trace.push('race:' + value));
            Promise.any([source, Promise.reject('other')]).then(value => trace.push('any:' + value));
            """)

        _ = try context.performMicrotaskCheckpoint()
        #expect(try context.evaluate("trace.join('|')").description == "race:adopted|any:adopted")
    }

    @Test("AggregateError reads message and options before its iterable")
    func aggregateErrorEvaluationOrder() throws {
        let context = JSContext()
        let result = try context.evaluate(
            """
            var order = [];
            var message = { toString() { order.push('message'); return 'problem'; } };
            var options = {};
            Object.defineProperty(options, 'cause', { get: function() { order.push('cause'); return 'root'; } });
            var errors = { [Symbol.iterator]() { order.push('errors'); return [1][Symbol.iterator](); } };
            var error = new AggregateError(errors, message, options);
            order.join('|') + ':' + error.message + ':' + error.cause + ':' + error.errors[0];
            """)

        #expect(result.description == "message|cause|errors:problem:root:1")
    }

    @Test("Promise combinators bound unending synchronous iterators")
    func promiseCombinatorIteratorBounds() throws {
        let context = JSContext(limits: .init(maximumSteps: 64, maximumQueuedJobs: 2))
        #expect(throws: JSError.budgetExceeded("maximumQueuedJobs reached")) {
            try context.evaluate(
                """
                var closed = 0;
                var unending = { [Symbol.iterator]() { return {
                    next() { return { value: new Promise(function() {}), done: false }; },
                    return() { closed++; return {}; }
                }; } };
                Promise.race(unending);
                """)
        }
        #expect(try context.evaluate("closed").description == "1")
    }

    @Test("host promise settlement waits for a checkpoint and only settles once")
    func hostPromiseSettlement() throws {
        let context = JSContext()
        let promise = try context.makePromise()
        context.setGlobal("pending", value: promise.value)
        _ = try context.evaluate("var trace = ''; pending.then(value => trace = value)")

        try context.resolve(promise, with: .string("first"))
        try context.reject(promise, typeError: "late failure")
        #expect(try context.evaluate("trace").description == "")
        #expect(try context.performMicrotaskCheckpoint().uncaughtErrors == [])
        #expect(try context.evaluate("trace").description == "first")

        let adopted = try context.makePromise()
        context.setGlobal("adopted", value: adopted.value)
        _ = try context.evaluate("adopted.then(value => trace += ':' + value)")
        let thenable = try context.evaluate("({ then(resolve) { resolve('adopted'); } })")
        try context.resolve(adopted, with: thenable)
        try context.reject(adopted, typeError: "late adoption failure")
        _ = try context.performMicrotaskCheckpoint()
        #expect(try context.evaluate("trace").description == "first:adopted")
    }

    @Test("host promise failure and JSON parsing use JavaScript values")
    func hostPromiseFailureAndJSON() throws {
        let context = JSContext()
        let failure = try context.makePromise()
        let parsed = try context.makePromise()
        let invalid = try context.makePromise()
        context.setGlobal("failure", value: failure.value)
        context.setGlobal("parsed", value: parsed.value)
        context.setGlobal("invalid", value: invalid.value)
        _ = try context.evaluate(
            "var trace = ''; failure.catch(error => trace += error.name); parsed.then(value => trace += ':' + value.item); invalid.catch(error => trace += ':' + error.name)")

        try context.reject(failure, typeError: "unavailable")
        try context.resolve(parsed, json: "{\"item\": 7}")
        try context.resolve(invalid, json: "{")
        _ = try context.performMicrotaskCheckpoint()
        #expect(try context.evaluate("trace").description == "TypeError:7:SyntaxError")

        let other = JSContext()
        #expect(throws: JSError.type("host promise belongs to a different context")) {
            try other.resolve(parsed, with: .undefined)
        }
        context.invalidate()
        #expect(throws: JSError.host("context is invalidated")) {
            try context.resolve(parsed, with: .undefined)
        }
    }

    @Test("host microtasks report errors and continue in their shared FIFO")
    func microtaskDelivery() throws {
        let context = JSContext()
        _ = try context.evaluate("var trace = []")
        let failing = try context.callback(
            from: context.evaluate("function failing() { throw new TypeError('job'); } failing"))
        let succeeding = try context.callback(
            from: context.evaluate("function succeeding() { trace.push('after'); } succeeding"))

        try context.enqueueMicrotask(failing)
        try context.enqueueMicrotask(succeeding)
        let checkpoint = try context.performMicrotaskCheckpoint()

        #expect(checkpoint.jobsRun == 2)
        #expect(checkpoint.pendingJobs == 0)
        #expect(checkpoint.uncaughtErrors == [.type("job")])
        #expect(try context.evaluate("trace.join(',')").description == "after")
    }

    @Test("microtask checkpoints retain later work at their execution boundaries")
    func microtaskLimitsAndReentrancy() throws {
        let context = JSContext(
            limits: .init(maximumSteps: 12, maximumQueuedJobs: 2, maximumJobsPerCheckpoint: 2))
        _ = try context.evaluate("var trace = []")
        let busy = try context.callback(from: context.evaluate("function busy() { while (true) {} } busy"))
        let succeeding = try context.callback(
            from: context.evaluate("function succeeding() { trace.push('after'); } succeeding"))
        try context.enqueueMicrotask(busy)
        try context.enqueueMicrotask(succeeding)
        let limited = try context.performMicrotaskCheckpoint()
        #expect(limited.jobsRun == 1)
        #expect(limited.pendingJobs == 1)
        #expect(limited.uncaughtErrors == [.budgetExceeded("maximumSteps reached")])
        #expect(try context.performMicrotaskCheckpoint().pendingJobs == 0)
        #expect(try context.evaluate("trace.join(',')").description == "after")

        try context.enqueueMicrotask(succeeding)
        try context.enqueueMicrotask(succeeding)
        #expect(throws: JSError.budgetExceeded("maximumQueuedJobs reached")) {
            try context.enqueueMicrotask(succeeding)
        }

        _ = try context.performMicrotaskCheckpoint()
        var nested: JSJobCheckpoint?
        context.setHostFunction("reenter") { _ in
            nested = try context.performMicrotaskCheckpoint()
            return .undefined
        }
        let reentering = try context.callback(
            from: context.evaluate("function reentering() { reenter(); } reentering"))
        try context.enqueueMicrotask(reentering)
        try context.enqueueMicrotask(succeeding)
        #expect(try context.performMicrotaskCheckpoint().jobsRun == 2)
        #expect(nested == JSJobCheckpoint(jobsRun: 0, pendingJobs: 1, uncaughtErrors: [], reachedJobLimit: false))

        let fanout = JSContext(limits: .init(maximumSteps: 10_000, maximumQueuedJobs: 2, maximumJobsPerCheckpoint: 10))
        var repeating: JSCallback?
        fanout.setHostFunction("enqueueTwice") { _ in
            let callback = try #require(repeating)
            try fanout.enqueueMicrotask(callback)
            try fanout.enqueueMicrotask(callback)
            return .undefined
        }
        repeating = try fanout.callback(
            from: fanout.evaluate("function repeat() { enqueueTwice(); } repeat"))
        try fanout.enqueueMicrotask(try #require(repeating))
        let overflow = try fanout.performMicrotaskCheckpoint()
        #expect(overflow.uncaughtErrors == [.budgetExceeded("maximumQueuedJobs reached")])
        #expect(overflow.pendingJobs == 2)

        let pending = JSContext(limits: .init(maximumQueuedJobs: 1))
        _ = try pending.evaluate("var release; var pending = new Promise(resolve => release = resolve); pending.then(() => {});")
        #expect(throws: JSError.budgetExceeded("maximumQueuedJobs reached")) {
            try pending.evaluate("pending.then(() => {})")
        }

        let resolvedThenExhausted = JSContext(limits: .init(maximumSteps: 64, maximumQueuedJobs: 4, maximumJobsPerCheckpoint: 4))
        _ = try resolvedThenExhausted.evaluate(
            """
            var result = '';
            new Promise(resolve => resolve({ then(resolve) { resolve('settled'); while (true) {} } }))
                .then(value => { result = value; });
            """)
        let exhausted = try resolvedThenExhausted.performMicrotaskCheckpoint()
        #expect(exhausted.uncaughtErrors == [.budgetExceeded("maximumSteps reached")])
        #expect(exhausted.pendingJobs == 1)
        _ = try resolvedThenExhausted.performMicrotaskCheckpoint()
        #expect(try resolvedThenExhausted.evaluate("result").description == "settled")

        let hardFailure = JSContext()
        hardFailure.setHostFunction("failAfterResolve") { _ in throw JSError.host("bridge") }
        _ = try hardFailure.evaluate(
            """
            var result = '';
            new Promise(resolve => resolve({ then(resolve) { resolve('settled'); failAfterResolve(); } }))
                .then(value => { result = value; });
            """)
        let propagated = try hardFailure.performMicrotaskCheckpoint()
        #expect(propagated.uncaughtErrors == [.host("bridge")])
        #expect(try hardFailure.evaluate("result").description == "settled")
    }

    @Test("invalidating a context discards queued callbacks before releasing its realm")
    func invalidatedContextDiscardsQueuedJobs() throws {
        let context = JSContext()
        weak var payload: JSObject?
        do {
            let object = JSObject()
            payload = object
            context.setGlobal("payload", value: .object(object))
            let callback = try context.callback(
                from: context.evaluate("function retainPayload() { return payload; } retainPayload"))
            try context.enqueueMicrotask(callback)
        }
        context.invalidate()
        #expect(payload == nil)
        #expect(throws: JSError.self) { try context.performMicrotaskCheckpoint() }
    }
}
