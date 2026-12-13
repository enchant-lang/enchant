const { chromium } = require("playwright");
const { storyboard } = require("./film.cjs");
const { execSync } = require("node:child_process");
(async () => {
  const browser = await chromium.launch({
    executablePath: execSync("which chromium").toString().trim(),
  });
  try {
    const page = await browser.newPage({
      viewport: { width: 1792, height: 800 },
      deviceScaleFactor: 1.5,
    });
    page.setDefaultTimeout(15000);
    const { setup, scene, focus, snap, save } = storyboard(
      page,
      "recordings/shots",
    );
    const button = (name) =>
      page.getByRole("button", { name, exact: true }).first();
    const tab = (name) => button(name).click();
    const output = async (text) =>
      page.waitForFunction(
        (t) => document.querySelector("#output").innerText.includes(t),
        text,
      );
    const ready = async (n) =>
      page.waitForFunction(
        (n) => {
          const v = [...document.querySelectorAll("#machines small")];
          return (
            v.length === n && v.every((x) => x.innerText.includes("ready"))
          );
        },
        n,
        { timeout: 300000 },
      );
    const errors = [];
    page.on("pageerror", (e) => errors.push(e.message));
    async function preview(expected, when) {
      await tab("preview");
      await page.locator("iframe").waitFor({ state: "visible" });
      await page.locator("iframe").scrollIntoViewIfNeeded();
      const frame = page.frameLocator("iframe");
      const target = frame.getByText(expected, { exact: false }).first();
      await target.waitFor({ state: "attached" });
      await page.waitForTimeout(250);
      // Wait for the sandboxed frame to lay out after the srcdoc navigation.
      await target.evaluate((el) => el.getBoundingClientRect());
      await page.screenshot();
      await target.waitFor();
      const body = frame.locator("body");
      if (
        !(await body.evaluate(
          (el) =>
            el.scrollHeight <= innerHeight && el.scrollWidth <= innerWidth,
        ))
      )
        throw Error("Preview content clipped");
      await focus("iframe", when, "center");
      return body.innerText();
    }
    await page.goto(process.env.SESSION);
    await page.waitForFunction(
      () => document.querySelector("#name").innerText === "Orbit",
    );
    await setup();
    scene("intro");
    await snap(0);
    scene("launch");
    await focus("#packages", 0);
    await page.fill("#packages", "jq ripgrep galculator");
    await focus("#packages", 0.15);
    await page.selectOption("#mode", "labwc");
    await focus("#mode", 0.38);
    await focus("#launch", 0.64);
    await page.click("#launch");
    await ready(1);
    await output("ripgrep");
    await focus("#detail", 0.84);
    scene("tools");
    await focus("#detail", 0);
    await focus("#output", 0.22, "center");
    scene("timeline");
    await focus(button("Timeline"), 0);
    await tab("Timeline");
    await output("ecinit/main");
    await focus("#output", 0.25, "center");
    scene("service");
    await focus(button("Services"), 0);
    await tab("Services");
    await button("restart").waitFor();
    await focus("#services", 0.17, "center");
    const web = page.locator(".service").filter({ hasText: "web" });
    const old = await web.innerText();
    await focus(button("restart"), 0.43);
    await tab("restart");
    await page.waitForFunction(
      (old) =>
        [...document.querySelectorAll(".service")].some(
          (el) =>
            el.innerText.includes("web") &&
            el.innerText.includes("running") &&
            el.innerText !== old,
        ),
      old,
    );
    await focus(web, 0.65);
    scene("preview");
    await focus(button("preview"), 0);
    await preview("Version 1", 0.32);
    scene("desktop");
    await snap(0);
    await focus(button("Desktop"), 0.14);
    await tab("Desktop");
    const screen = page.locator("#screen");
    const canvas = screen.locator("canvas");
    await page.waitForFunction(
      () => document.querySelector("#live").textContent.includes("Live"),
      null,
      { timeout: 90000 },
    );
    await page.waitForFunction(
      () => document.querySelector("#screen canvas").width === 1280,
    );
    await page.waitForTimeout(1200);
    await focus("#screen", 0.48, "center");
    scene("drive");
    await snap(0);
    for (const [i, part] of [
      "echo ",
      "hello ",
      "orbit ",
      "> ",
      "note.txt",
    ].entries()) {
      const typed = await page.evaluate(
        (part) => api("exec", { cmd: `wtype -d 32 '${part}'` }),
        part,
      );
      if (typed.exit) throw Error(typed.output);
      await page.waitForTimeout(170);
      await snap(0.18 + i * 0.11);
    }
    const result = await page.evaluate(() =>
      api("exec", { cmd: "wtype -k Return; sleep .3; cat note.txt" }),
    );
    if (result.output.trim() !== "hello orbit")
      throw Error(JSON.stringify(result));
    await snap(0.74);
    scene("app");
    await focus("#app", 0);
    await page.fill("#app", "galculator");
    await focus("#app", 0.13);
    await focus(button("Open app"), 0.23);
    await tab("Open app");
    await page.waitForFunction(() => {
      const el = document.querySelector("#screen canvas");
      return el.getContext("2d").getImageData(840, 230, 1, 1).data[0] > 180;
    });
    await page.waitForTimeout(400);
    await focus("#screen", 0.56, "center");
    scene("calculate");
    await snap(0);
    const bounds = await canvas.boundingBox();
    for (const [x, y, at] of [
      [836, 334, 0.13],
      [1038, 373, 0.24],
      [969, 373, 0.35],
      [1104, 433, 0.48],
    ]) {
      const left = bounds.x + (x * bounds.width) / 1280,
        top = bounds.y + (y * bounds.height) / 720;
      await page.evaluate(
        ([x, y]) => {
          const cursor = document.querySelector("#pointer");
          cursor.style.left = x - 14 + "px";
          cursor.style.top = y - 14 + "px";
        },
        [left, top],
      );
      await page.mouse.click(left, top, { delay: 75 });
      await page.waitForTimeout(300);
      await snap(at);
    }
    await page.evaluate(
      () => (document.querySelector("#pointer").hidden = true),
    );
    await snap(0.68);
    scene("terminal");
    await focus(button("Terminal"), 0);
    await tab("Terminal");
    await page.fill("#cmd", "cat note.txt; echo");
    await focus("#cmd", 0.24);
    await tab("Run");
    await output("hello orbit");
    await focus("#output", 0.49, "center");
    scene("diff");
    await focus(button("Changes"), 0);
    await tab("Changes");
    await output("+hello orbit");
    await focus("#output", 0.25, "center");
    scene("update");
    await focus(button("Services"), 0);
    await tab("Services");
    await focus(button("preview"), 0.2);
    await preview("hello orbit", 0.44);
    scene("sibling");
    await snap(0);
    await focus("#fork", 0.15);
    await page.click("#fork");
    await ready(2);
    await focus("#machines", 0.33);
    await tab("Services");
    await focus(button("preview"), 0.49);
    if ((await preview("Version 1", 0.68)).includes("hello orbit"))
      throw Error("Sibling inherited note");
    scene("workers");
    await snap(0);
    await focus("#task", 0.17, "top");
    await page.selectOption("#mode", "ecwm");
    await page.fill("#packages", "jq ripgrep");
    await page.fill(
      "#task",
      'echo "agent $ECVM_INDEX" > agent.txt; cat agent.txt',
    );
    await focus("#task", 0.27);
    await page.selectOption("#count", "3");
    await focus("#count", 0.53);
    await focus("#launch", 0.71);
    await page.click("#launch");
    await ready(5);
    scene("outputs");
    await focus("#machines", 0, "center");
    for (let i = 1; i <= 3; i++) {
      const vm = page.locator("#machines button").nth(i + 1);
      await focus(vm, 0.04 + (i - 1) * 0.3);
      await vm.click();
      await output("agent " + i);
      await focus("#output", 0.15 + (i - 1) * 0.3);
    }
    scene("patch");
    await focus(button("Changes"), 0);
    await tab("Changes");
    await output("+agent 3");
    await focus("#output", 0.25, "center");
    scene("cleanup");
    await focus("#kill", 0);
    for (let i = 0; i < 5; i++) {
      await focus("#kill", 0.05 + 0.15 * i);
      await page.click("#kill");
      await ready(4 - i);
      if (i < 4) {
        await page.locator("#machines button").last().click();
        await focus("#machines", 0.125 + 0.15 * i);
      }
    }
    await focus("#empty", 0.84, "center");
    if (errors.length || (await page.innerText("#message")))
      throw Error(errors.join(",") + (await page.innerText("#message")));
    save();
  } finally {
    await browser.close();
  }
})().catch((e) => {
  console.error(e);
  process.exitCode = 1;
});
