describe("async functions", () => {
    test("await resumes in Promise-job order and preserves the receiver", () => {
        const trace = [];
        async function increment(value) {
            trace.push("start:" + value);
            const resolved = await Promise.resolve(value);
            trace.push("resume:" + resolved);
            return resolved + 1;
        }
        const promise = increment(4);
        trace.push("after-call");
        return Promise.all([
            promise.then(value => trace.push("result:" + value)),
            (async value => await value * 2)(Promise.resolve(3)).then(value => trace.push("arrow:" + value)),
            (async source => {
                if (await source.ready) return (await source.value).render();
                return "not-ready";
            })({
                ready: Promise.resolve(true),
                value: Promise.resolve({ render() { return "member"; } })
            }).then(value => trace.push("branch:" + value))
        ]).then(() => {
            expect(trace).toEqual([
                "start:4", "after-call", "resume:4", "result:5", "arrow:6", "branch:member"
            ]);
        });
    });

    test("rejections, thenables, and captured assignment references resume correctly", () => {
        const trace = [];
        const target = { value: 1 };
        function reference() { trace.push("reference"); return target; }
        async function rejected() { await Promise.reject("reason"); }
        async function adopted() { return await { then(resolve) { resolve("thenable"); } }; }
        async function add() { reference().value += await Promise.resolve(2); return target.value; }
        return rejected().catch(reason => trace.push("reject:" + reason))
            .then(() => adopted())
            .then(value => trace.push("adopt:" + value))
            .then(() => add())
            .then(value => trace.push("sum:" + value))
            .then(() => {
            expect(trace).toEqual(["reject:reason", "adopt:thenable", "reference", "sum:3"]);
            });
    });

    test("expressions and parameter initialization failures return promises", () => {
        const expression = async function (value) { return await value; };
        async function defaults(value = missing) { return value; }
        return expression(Promise.resolve("expression"))
            .then(value => {
                expect(value).toBe("expression");
                return defaults();
            })
            .then(
                () => { throw new Error("expected rejection"); },
                error => expect(error.name).toBe("ReferenceError")
            );
    });
});
