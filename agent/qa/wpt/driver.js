(() => {
    const driver = window.test_driver_internal;
    if (!driver) return;
    driver.in_automation = true;
    const queue = [];

    driver.click = (element, {x, y}) => {
        if (window !== window.top || element.ownerDocument !== document) {
            return Promise.reject(new Error("Frame clicks are unsupported"));
        }
        return new Promise((resolve, reject) => {
            queue.push({element, x, y, resolve, reject});
        });
    };

    // A script can remove or cover the element while waiting, including on hover.
    driver.pendingClick = () => {
        if (!queue.length) return null;
        const {element, x, y} = queue[0];
        if (!element.isConnected || !element.contains(document.elementFromPoint(x, y))) {
            queue.shift().reject(new Error("element click intercepted error"));
            return false;
        }
        return JSON.stringify({x, y, scroll: window.scrollY});
    };
    driver.finishClick = () => queue.shift().resolve();
})();
