// Asks, as a password manager's field menu does, which tab this page is, and leaves the first
// and latest answers in the page for run.py to read.
(() => {
  let first = null;
  const failed = [];
  const keep = (latest) => {
    if (!document.documentElement) return;
    first ??= latest;
    document.documentElement.setAttribute("data-peek-identity", JSON.stringify({ first, latest, failed }));
  };
  let asked = 0;
  const ask = async () => {
    const seq = ++asked;
    try {
      const answer = await chrome.runtime.sendMessage({ ask: "who" });
      if (answer) keep({ seq, contentHref: location.href, ...answer });
    } catch (error) {
      failed.push(String(error));
    }
  };
  ask();
  setInterval(ask, 250);
})();
