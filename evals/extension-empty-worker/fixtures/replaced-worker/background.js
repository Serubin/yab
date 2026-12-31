// Listens at once, so the shim's report comes 4 s in; then busy for 90 s from the fifth second, so this
// worker's process stays up with no page, and takes seconds to end once its last client leaves.
chrome.runtime.onConnect.addListener(() => {});
chrome.runtime.onMessage.addListener((message, sender, reply) => {
  reply({ ok: true });
});
setTimeout(() => {
  const until = Date.now() + 90000;
  while (Date.now() < until) {}
}, 5000);
