// Draws sizes.svg from results/summary.tsv. usage: node chart.js
const fs = require('fs'), path = require('path');
const [head, ...lines] = fs.readFileSync(path.join(__dirname, 'results/summary.tsv'), 'utf8').trim().split('\n').map(l => l.split('\t'));
const rows = lines.map(l => Object.fromEntries(head.map((h, i) => [h, l[i]])));
const LABEL = { kohakutou: 'Kohakutou', truby: 'traveling-ruby', ocran: 'Ocran', tebako1: 'Tebako v1', tebako2: 'Tebako v2', kompo: 'Kompo', cosmo: 'CosmoRuby', rubytranspiler: 'rubytranspiler' };
// Tools with no working broker keep only the client's bar. ruby-packer is left out, as neither of its apps works.
const tools = rows.filter(r => LABEL[r.name]).sort((a, b) => a.client_gz_mb - b.client_gz_mb);
const esc = s => String(s).replace(/&/g, '&amp;').replace(/</g, '&lt;');
const style = `
  .bg{fill:#fcfcfb}.t1{fill:#0b0b0b}.t2{fill:#52514e}.grid{stroke:#e4e3de}.base{stroke:#a9a8a2}
  .s0{fill:#2a78d6}.s1{fill:#eb6834}
  @media (prefers-color-scheme:dark){
    .bg{fill:#1a1a19}.t1{fill:#f0efec}.t2{fill:#c3c2b7}.grid{stroke:#34332f}.base{stroke:#6d6c66}
    .s0{fill:#3987e5}.s1{fill:#d95926}
  }
  text{font:12px -apple-system,BlinkMacSystemFont,"Segoe UI",Roboto,Helvetica,Arial,sans-serif}
  .v{paint-order:stroke;stroke:#fcfcfb;stroke-width:3px;stroke-linejoin:round}
  @media (prefers-color-scheme:dark){.v{stroke:#1a1a19}}
  .title{font-size:16px;font-weight:600}.head{font-size:13px;font-weight:600}`;
const bar = (x, y, w, h, cls, tip) => {
  const r = Math.min(4, w, h / 2);
  return `<path class="${cls}" d="M${x} ${y}h${(w - r).toFixed(1)}a${r} ${r} 0 0 1 ${r} ${r}v${h - 2 * r}a${r} ${r} 0 0 1 -${r} ${r}h-${(w - r).toFixed(1)}z"><title>${esc(tip)}</title></path>`;
};
const W = 860, left = 112, panel = 330, gap = 50, h = 13, g = 2, group = 2 * h + g + 16, top = 112, bottom = top + group * tools.length - 8;
const PANELS = [
  { head: 'Download, gzipped', unit: 'MiB', max: 100, step: 25, a: 'broker_gz_mb', b: 'client_gz_mb' },
  { head: 'Time to start', unit: 'ms', max: 2500, step: 500, a: 'restart_ms', b: 'client_ms' },
];
let body = `<text class="t1 title" x="24" y="34">Ruby packagers on the same two apps</text><text class="t2" x="24" y="54">Linux arm64. A missing broker bar means that tool has no working broker binary.</text>`;
[['Broker', 's0'], ['Client', 's1']].forEach(([n, c], i) => {
  const x = 24 + i * 80;
  body += `<rect class="${c}" x="${x}" y="70" width="12" height="12" rx="3"/><text class="t2" x="${x + 17}" y="80">${n}</text>`;
});
PANELS.forEach((p, c) => {
  const x = left + c * (panel + gap), scale = panel / p.max;
  body += `<text class="t1 head" x="${x}" y="${top - 12}">${p.head}</text>`;
  for (let v = 0; v <= p.max; v += p.step) {
    body += `<line class="${v ? 'grid' : 'base'}" x1="${x + v * scale}" x2="${x + v * scale}" y1="${top - 4}" y2="${bottom}"/><text class="t2" x="${x + v * scale}" y="${bottom + 16}" text-anchor="middle">${v}${v === p.max ? ' ' + p.unit : ''}</text>`;
  }
  tools.forEach((t, i) => {
    const y0 = top + i * group;
    if (c === 0) body += `<text class="t1" x="${left - 12}" y="${y0 + 18}" text-anchor="end">${LABEL[t.name]}</text>`;
    [[p.a, 's0', 'broker'], [p.b, 's1', 'client']].forEach(([k, cls, app], j) => {
      // A broker that can't start has a size but no time, and its size isn't a real download option.
      if (app === 'broker' && t.broker !== 'ok') return;
      const v = Number(t[k]), y = y0 + j * (h + g), w = Math.max(1, v * scale);
      body += bar(x, y, w, h, cls, `${LABEL[t.name]} ${app}: ${v} ${p.unit}`) + `<text class="t2 v" x="${x + w + 5}" y="${y + 11}">${p.unit === 'ms' ? Math.round(v) : v.toFixed(1)}</text>`;
    });
  });
});
fs.writeFileSync(path.join(__dirname, 'sizes.svg'),
  `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 ${W} ${bottom + 34}" width="${W}" height="${bottom + 34}" role="img" aria-label="Download size and start time for each packager's broker and client. The table below has the same numbers."><style>${style}</style><rect class="bg" width="${W}" height="${bottom + 34}" rx="8"/>${body}</svg>\n`);
