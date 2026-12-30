(() => {
    const driver = window.test_driver_internal;
    if (!driver) return;
    driver.in_automation = true;
    const queue = [];

    function enqueue(element, action) {
        if (window !== window.top || element.ownerDocument !== document) {
            return Promise.reject(new Error("Frame input is unsupported"));
        }
        return new Promise((resolve, reject) => {
            queue.push({element, action, resolve, reject});
        });
    }

    driver.click = (element, {x, y}) => enqueue(element, {click: {x, y}});
    driver.send_keys = (element, text) => {
        // A standalone WebDriver ArrowDown is supported only for select controls.
        const arrowDown = text === "\uE015";
        if (!arrowDown && (typeof text !== "string" || /[\x00-\x1f\x7f-\x9f\ue000-\ue05d]/.test(text))) {
            return Promise.reject(new Error("Unsupported key sequence"));
        }
        return enqueue(element, {keys: {text, arrowDown}});
    };

    driver.inputTarget = () => queue[0].element;
    driver.pendingAction = () => {
        if (!queue.length) return null;
        const {action, element} = queue[0];
        if (!element.isConnected || element.ownerDocument !== document) {
            queue.shift().reject(new Error("stale element reference"));
            return false;
        }
        // Recheck for obstruction on dispatch and after hover handlers have run.
        if (action.click) {
            const {x, y} = action.click;
            if (!element.contains(document.elementFromPoint(x, y))) {
                queue.shift().reject(new Error("element click intercepted error"));
                return false;
            }
            action.click.scroll = window.scrollY;
        }
        return JSON.stringify(action);
    };
    driver.finishAction = () => queue.shift().resolve();
    driver.rejectInput = () => queue.shift().reject(new Error("invalid keyboard target"));
})();
