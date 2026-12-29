// Draws app/Madeira/store-art: node store-art.js <simple-icons folder> <Bebas Neue woff2> <out folder>
// Needs playwright. Logos: Simple Icons 16.41.0; everything else is drawn here.
const { chromium } = require('playwright'); const fs = require('fs'), path = require('path');
const [icons, font, out] = process.argv.slice(2);
const stores = [ // file, Simple Icons name, tile color, logo color, logo size in the circle, name (null: icon only), icon too
  ['battle-net', 'battledotnet', '#0074e0', '#fff', .70, 'BATTLE.NET', false],
  ['steam', 'steam', '#1b2838', '#fff', .74, 'STEAM', true],
  ['epic', 'epicgames', '#2a2a2a', '#fff', .60, 'EPIC GAMES', true],
  ['gog', 'gogdotcom', '#86328a', '#fff', .56, 'GOG GALAXY', true],
  ['itch', 'itchdotio', '#fa5c5c', '#fff', .60, 'ITCH.IO', true],
  ['ea', 'ea', '#ff4747', '#fff', .68, 'EA APP', true],
  ['ubisoft', 'ubisoft', '#0a5fd8', '#fff', .64, 'UBISOFT CONNECT', false],
  ['rockstar', 'rockstargames', '#fcaf17', '#000', .60, 'ROCKSTAR GAMES', false],
];
(async () => {
  const browser = await chromium.launch(); const page = await browser.newPage({ viewport: { width: 600, height: 900 } });
  const face = 'data:font/woff2;base64,' + fs.readFileSync(font).toString('base64');
  fs.mkdirSync(out, { recursive: true });
  for (const [file, icon, tile, ink, size, name, tiled] of stores) {
    const d = fs.readFileSync(path.join(icons, icon + '.svg'), 'utf8').match(/ d="([^"]+)"/)[1];
    const logo = (cx, cy, side) => `<path transform="translate(${cx - side / 2} ${cy - side / 2}) scale(${side / 24})" fill="${ink}" d="${d}"/>`;
    await page.setContent(`<style>@font-face{font-family:B;src:url(${face})}body{margin:0;background:#060b14}svg{display:block}</style>
<svg width="600" height="900" xmlns="http://www.w3.org/2000/svg"><defs>
<linearGradient id="g" x1="0" y1="0" x2="1" y2="1"><stop offset="0" stop-color="#0c1626"/><stop offset="1" stop-color="#04070d"/></linearGradient>
<radialGradient id="r" cx=".5" cy=".37" r=".6"><stop offset="0" stop-color="${tile}" stop-opacity=".45"/><stop offset="1" stop-color="${tile}" stop-opacity="0"/></radialGradient></defs>
<rect width="600" height="900" fill="url(#g)"/><rect width="600" height="900" fill="url(#r)"/>
<g fill="#fff"><path opacity=".035" d="M0 610L300 330L600 560V900H0z"/><path opacity=".03" d="M300 330L0 0H600z"/><path opacity=".03" d="M300 330L600 560V0z"/></g>
<g stroke="#fff" stroke-opacity=".10"><path d="M0 610L300 330L600 560M300 330L270 900M300 330L600 40" fill="none"/></g>
<circle cx="300" cy="330" r="212" fill="${tile}" stroke="#fff" stroke-width="3"/>${logo(300, 330, 424 * size)}
<text x="300" y="700" text-anchor="middle" font-family="B" font-size="120" fill="#fff" id="t">${name}</text></svg>`);
    await page.evaluate(async () => { await document.fonts.load('120px B'); const t = document.getElementById('t'), w = t.getBBox().width; if (w > 480) t.setAttribute('font-size', 120 * 480 / w); });
    await page.screenshot({ path: path.join(out, file + '-cover.jpg'), type: 'jpeg', quality: 90 });
    if (tiled) {
      await page.setContent(`<style>body{margin:0}</style><svg width="256" height="256" style="display:block"><rect width="256" height="256" fill="${tile}"/>${logo(128, 128, 256 * (size > .7 ? .72 : .64))}</svg>`);
      await page.screenshot({ path: path.join(out, file + '-icon.png'), clip: { x: 0, y: 0, width: 256, height: 256 } });
    }
  }
  await browser.close();
})();
