// Busy-waits before adding listeners: the shim's report comes after a host page closed at ~13 s.
const until = Date.now() + 15000;
while (Date.now() < until) {}

chrome.runtime.onConnect.addListener(() => {});
chrome.runtime.onMessage.addListener((message, sender, reply) => {
  reply({ ok: true });
});
