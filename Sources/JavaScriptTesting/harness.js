// Test names and callbacks cross into Swift. Assertions and exceptions stay in this realm.
(function (register) {
    "use strict";
    const groups = [];
    let assertions;

    function validate(name, body) {
        if (typeof name !== "string" || !name.trim() || typeof body !== "function")
            throw new TypeError("Expected a nonempty name and a function");
    }

    globalThis.describe = function (name, body) {
        validate(name, body);
        groups.push(name);
        try {
            if (body() !== undefined)
                throw new TypeError("describe must register tests synchronously");
        } finally {
            groups.pop();
        }
    };

    globalThis.test = function (name, body) {
        validate(name, body);
        register(groups.concat(name).join(" / "), () => {
            assertions = 0;
            const result = body();
            let pending = false;
            let failed = false;
            let reason;
            if (result !== undefined) {
                if (result === null || typeof result.then !== "function")
                    throw new TypeError("Return a Promise or no value from a test");
                pending = true;
                Promise.resolve(result).then(
                    () => { pending = false; },
                    error => { pending = false; failed = true; reason = error; }
                );
            }

            // The host calls this after a bounded microtask checkpoint.
            return () => {
                if (pending) throw new Error("Test Promise is still pending");
                if (failed) throw reason;
                if (!assertions) throw new Error("Test ran no assertions");
            };
        });
    };

    function format(value) {
        if (Object.is(value, -0)) return "-0";
        if (typeof value === "bigint") return String(value) + "n";
        if (typeof value === "string" || (value !== null && typeof value === "object")) {
            try { return JSON.stringify(value); } catch {}
        }
        return String(value);
    }

    // Structural comparison is deliberately limited to arrays and plain records.
    function equal(left, right) {
        if (Object.is(left, right)) return true;
        if (!left || !right || typeof left !== "object" || typeof right !== "object") return false;
        const prototype = Object.getPrototypeOf(left);
        if (prototype !== Object.getPrototypeOf(right)) return false;
        if (Array.isArray(left)) {
            if (!Array.isArray(right) || left.length !== right.length) return false;
        } else if (prototype !== Object.prototype && prototype !== null) {
            return false;
        }
        const keys = Object.keys(left);
        return keys.length === Object.keys(right).length &&
            keys.every(key => Object.hasOwn(right, key) && equal(left[key], right[key]));
    }

    function matchers(actual, negated) {
        function check(matches, description, received) {
            assertions++;
            if (matches === negated)
                throw new Error("Expected " + (negated ? "not " : "") + description() + ", got " + received());
        }
        return {
            get not() { return matchers(actual, !negated); },
            toBe(expected) {
                check(Object.is(actual, expected), () => format(expected), () => format(actual));
            },
            toEqual(expected) {
                check(equal(actual, expected), () => format(expected), () => format(actual));
            },
            toThrow(type) {
                if (typeof actual !== "function" || (type !== undefined && typeof type !== "function"))
                    throw new TypeError("toThrow requires a function and an optional error constructor");
                let threw = false;
                let reason;
                try { actual(); } catch (error) { threw = true; reason = error; }
                check(threw && (type === undefined || reason instanceof type),
                    () => type === undefined ? "an exception" : type.name,
                    () => threw ? String(reason) : "no exception");
            }
        };
    }

    globalThis.expect = value => matchers(value, false);
})(__registerTest);
