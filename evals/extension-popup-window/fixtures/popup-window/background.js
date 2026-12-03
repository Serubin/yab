chrome.runtime.onMessage.addListener((message) => {
  if (message?.ask === "open-popup") chrome.action.openPopup();
});
