const { chromium } = require("playwright"),
  cp = require("node:child_process");
(async () => {
  const browser = await chromium.launch({
    executablePath: cp.execSync("which chromium").toString().trim(),
  });
  const page = await browser.newPage();
  try {
    await page.goto(process.env.SESSION);
    await page.waitForFunction(
      () => document.querySelector("#name").textContent === "Orbit",
    );
    for (let i = -1; i < 100; i++) {
      const result = await page.evaluate(async (warmup) => {
        const t = performance.now();
        $("#launch").click();
        await new Promise((resolve, reject) => {
          const observer = new MutationObserver(() => {
            if (
              !selected ||
              !current() ||
              !["ready", "failed"].includes(current().state)
            )
              return;
            observer.disconnect();
            clearTimeout(timeout);
            requestAnimationFrame(() => requestAnimationFrame(resolve));
          });
          const timeout = setTimeout(
            () => reject(Error("launch timeout")),
            warmup ? 300000 : 12000,
          );
          observer.observe($("#output"), { childList: true });
        });
        const r = current();
        if (
          (!warmup && !r.cached) ||
          r.exit !== 0 ||
          !$("#output").innerText.includes("ripgrep")
        )
          throw Error(JSON.stringify(r));
        const ms = performance.now() - t;
        await $("#kill").onclick();
        return [r.id, ms, r.ms, r.events];
      }, i === -1);
      if (i >= 0) console.log(JSON.stringify(result));
    }
  } finally {
    await browser.close();
  }
})().catch((e) => {
  console.error(e.message);
  process.exitCode = 1;
});
