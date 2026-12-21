setup({output: false, explicit_timeout: true});
add_completion_callback(function(tests, harness) {
    var passed = 0;
    for (var i = 0; i < tests.length; i++) {
        if (tests[i].status === 0) passed++;
    }
    document.title = "WPT_RESULT:" + JSON.stringify({
        status: harness.status === 2 ? "TIMEOUT" :
            harness.status !== 0 || !tests.length ? "ERROR" :
            passed === tests.length ? "PASS" : "FAIL",
        passed: passed,
        total: tests.length
    });
});
