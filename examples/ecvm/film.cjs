const { outline } = require("./outline.cjs");
// Playwright to Enchant scenario.film. Capture the real page after layout,
// with a projected pointer, scroll waypoints and a visibility assertion.
const fs = require("node:fs");
function storyboard(page, folder) {
  fs.mkdirSync(folder, { recursive: true });
  const book = {};
  let shots, id;
  const find = (target) =>
    typeof target === "string" ? page.locator(target) : target;
  async function setup() {
    await page.addStyleTag({
      content: `
      [data-film]{outline:2px solid #00ac91!important;outline-offset:3px;box-shadow:0 0 0 7px #00ac911c}
      #pointer {pointer-events:none;position:fixed;z-index:999999;filter:drop-shadow(0 2px 3px #0009)}
    `,
    });
    await page.evaluate(() => {
      const p = document.createElement("div");
      p.id = "pointer";
      p.innerHTML =
        '<svg width="38" height="40" viewBox="0 0 38 40"><circle cx="14" cy="14" r="12" fill="#58ffc744" stroke="#88ffd7"/><path d="M14 14 L33 25 L24 26 L20 35 Z" fill="white" stroke="#131925" stroke-width="1.5"/></svg>';
      document.body.append(p);
    });
  }
  function scene(name) {
    console.log("Capture", name);
    shots = book[name] = [];
    id = name;
  }
  async function snap(at) {
    if (!shots.length) await outline(page, id);
    if (shots.length && at <= shots.at(-1).at) throw Error(id + " cue order");
    const source = folder + "/" + id + "-" + shots.length + ".png";
    await page.screenshot({ path: source, animations: "disabled" });
    shots.push({ at, source });
  }
  async function focus(target, at, mode = "show") {
    const node = find(target);
    await node.waitFor({ state: "visible" });
    const [start, end] = await node.evaluate((el, mode) => {
      document
        .querySelectorAll("[data-film]")
        .forEach((n) => n.removeAttribute("data-film"));
      document.querySelector("#pointer").hidden = true;
      const r = el.getBoundingClientRect();
      const dy =
        mode === "top"
          ? -scrollY
          : mode === "center" || r.top < 12 || r.bottom > innerHeight - 12
            ? r.top - (innerHeight - r.height) / 2
            : 0;
      return [
        scrollY,
        Math.max(
          0,
          Math.min(
            document.documentElement.scrollHeight - innerHeight,
            scrollY + dy,
          ),
        ),
      ];
    }, mode);
    if (Math.abs(end - start) > 8) {
      const prev = shots.at(-1)?.at ?? -1;
      const from = Math.max(0, prev + 0.025, at - 0.45);
      if (from < at - 0.16) {
        for (let i = 0; i < 9; i++) {
          await page.evaluate(
            (y) => scrollTo(0, y),
            start + ((end - start) * (1 - Math.cos((Math.PI * i) / 9))) / 2,
          );
          await snap(from + ((at - from) * i) / 9);
        }
      }
    }
    await page.evaluate((y) => scrollTo(0, y), end);
    await node.evaluate((el) => {
      const r = el.getBoundingClientRect();
      if (
        r.top < 0 ||
        r.bottom > innerHeight + 1 ||
        r.left < 0 ||
        r.right > innerWidth + 1
      )
        throw Error("Clipped shot " + el.tagName + " " + JSON.stringify(r));
      if (
        el.clientWidth &&
        (el.scrollWidth > el.clientWidth + 2 ||
          el.scrollHeight > el.clientHeight + 2)
      )
        throw Error("Content overflows " + el.tagName + " " + el.id);
      el.setAttribute("data-film", "");
      const cursor = document.querySelector("#pointer");
      cursor.hidden = false;
      cursor.style.left = r.right - 20 + "px";
      cursor.style.top = r.bottom - 20 + "px";
    });
    await snap(at);
  }
  function save() {
    for (const [name, frames] of Object.entries(book)) {
      if (frames[0].at !== 0 || frames.at(-1).at > 0.91)
        throw Error(name + " needs a starting frame and reading time");
    }
    fs.writeFileSync(folder + "/shots.json", JSON.stringify(book, null, 2));
  }
  return { setup, scene, focus, snap, save };
}
module.exports = { storyboard };
