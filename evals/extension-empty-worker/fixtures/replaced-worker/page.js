// What the toolbar popup does: asks the worker something, which makes WebKit start it.
chrome.runtime.sendMessage({ ask: "ping" }).catch(() => {});
