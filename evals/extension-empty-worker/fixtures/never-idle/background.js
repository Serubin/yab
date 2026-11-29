// Busy past Pane's 20 s wait for a former host, with no yield, so its process can't leave sooner.
const until = Date.now() + 28000;
while (Date.now() < until) {}

chrome.runtime.onConnect.addListener(() => {});
chrome.runtime.onMessage.addListener((message, sender, reply) => {
  reply({ ok: true });
});
