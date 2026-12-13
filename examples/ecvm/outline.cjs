// Chapter boundaries reference the first scene in each section.
const chapters = [
  ["launch", "Launch a VM", "Nix packages and startup time"],
  ["service", "Services", "Restart and preview Orbit"],
  ["desktop", "Wayland", "Drive a terminal and calculator"],
  ["terminal", "Review edits", "Inspect changes and compare copies"],
  ["workers", "Parallel work", "Run three workers and clean up"],
];
const order = require("./scenes.json").map((row) => row[0]);

async function outline(page, scene) {
  const index = chapters.findLastIndex(
    ([start]) => order.indexOf(scene) >= order.indexOf(start),
  );
  await page.evaluate(
    ({ index, chapters }) => {
      let rail = document.querySelector("#outline");
      if (!rail) {
        document.body.style.marginLeft = "278px";
        rail = document.createElement("div");
        rail.id = "outline";
        rail.innerHTML = `<style>
        #outline{position:fixed;inset:0 auto 0 0;width:278px;background:#131d30;color:white;display:flex;flex-direction:column;justify-content:center;padding:28px;z-index:80000}
        #outline .kicker{color:#99e4d1;font-size:15px;font-weight:650;letter-spacing:3px;margin-bottom:26px}
        #outline article{display:grid;grid-template-columns:38px 1fr;align-items:center;padding:20px 8px;color:#a9b6ce;font-weight:520;font-size:19px;border-top:1px solid #30405b}
        #outline b{font:16px monospace;color:#91a2c1}
        #outline article.active{color:#a4ffe4;border-color:#68d7ba;background:#203c49}
        #outline .active b{color:#a4ffe4}
        #outline .intro, #outline em{display:none}
        #outline.cover{width:100%;display:grid;grid-template-columns:1fr 1fr;align-items:center;padding:0 8%;background:radial-gradient(ellipse at 0 120%,#29496c,transparent 65%),#131d30}
        #outline.cover .intro{display:block;font-weight:650;font-size:92px;line-height:1.07;letter-spacing:-4px}
        #outline.cover .intro strong{color:#9df2d6;font-weight:inherit}
        #outline.cover article{font-size:29px;color:white;grid-template-columns:70px 1fr}
        #outline.cover b{font-size:23px;color:#99e4d1}
        #outline.cover em{display:block;grid-column:2;font:400 20px system-ui;color:#b9c5db}
      </style>
      <div class="intro"><strong>ECVM</strong><br>Workspaces</div>
      <div><div class="kicker">WALKTHROUGH</div>${chapters.map(([, title, info], i) => `<article><b>0${i + 1}</b>${title}<em>${info}</em></article>`).join("")}</div>`;
        document.body.append(rail);
      }
      rail.classList.toggle("cover", index < 0);
      rail
        .querySelectorAll("article")
        .forEach((el, i) => el.classList.toggle("active", i === index));
      if (index < 0) document.querySelector("#pointer").hidden = true;
    },
    { index, chapters },
  );
}
module.exports = { outline };
