// Answers each page with the tab the browser says sent the message, and the one in front.
chrome.runtime.onMessage.addListener((message, sender, answer) => {
  if (!message || message.ask !== "who") return false;
  const current = chrome.tabs.query({ active: true, currentWindow: true });
  Promise.all([current, chrome.tabs.query({ active: true })]).then(([active, everyWindow]) => {
    answer({
      activeAnywhere: everyWindow.map((tab) => tab.url),
      senderURL: sender.url ?? null,
      senderTabURL: sender.tab?.url ?? null,
      senderTabID: sender.tab?.id ?? null,
      senderTabActive: sender.tab?.active ?? null,
      activeURL: active[0]?.url ?? null,
      activeID: active[0]?.id ?? null,
    });
  });
  return true;
});
