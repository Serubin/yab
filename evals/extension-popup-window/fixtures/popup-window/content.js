// run.py's way to the worker: it raises this event, the worker calls action.openPopup().
document.addEventListener("popup-window-open", () => chrome.runtime.sendMessage({ ask: "open-popup" }));
