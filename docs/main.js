// An empty link shows "Coming soon".
const LINKS = { mac: 'https://github.com/andriitishchenko/FormGridViewer/releases/latest', ios: '' };

for (const a of document.querySelectorAll('[data-link]')) {
  const url = LINKS[a.dataset.link];
  if (!url) continue;
  a.href = url;
  a.textContent = a.dataset.label;
  a.classList.remove('off');
}

const $ = id => document.getElementById(id);
const rad = d => d * Math.PI / 180;

// The movement: [second, squat 0..1, height above the floor, arm swing in degrees]
const KEYS = [[0, 0, 0, 8], [.35, .1, 0, -25], [1, 1, 0, 55], [1.2, .95, 0, 30], [1.45, 0, .06, 165], [1.65, 0, .3, 175],
  [1.87, .1, .02, 140], [2.1, .55, 0, 70], [2.5, 0, 0, 8]];
const LENGTH = 2.5, CYCLE = 6;

function sample(t) {
  if (t <= 0 || t >= LENGTH) return KEYS[0].slice(1);
  const i = KEYS.findIndex(k => k[0] > t), a = KEYS[i - 1], b = KEYS[i];
  const u = (t - a[0]) / (b[0] - a[0]), s = u * u * (3 - 2 * u);
  return a.slice(1).map((v, n) => v + (b[n + 1] - v) * s);
}

// Joints as [right, up, forward], in metres.
function pose(t) {
  const [squat, up, swing] = sample(t);
  const shin = rad(3 + 32 * squat), thigh = rad(3 + 82 * squat), torso = rad(2 + 38 * squat), arm = rad(swing);
  const p = {};
  for (const [n, s] of [['L', -1], ['R', 1]]) {
    const toe = Math.min(up * 3, .7);
    p['ankle' + n] = [s * .15, .08 + up, 0];
    p['toe' + n] = [s * .19, .03 + up - toe * .12, .2 - toe * .05];
    p['knee' + n] = [s * (.15 + .1 * squat), .08 + up + .45 * Math.cos(shin), .45 * Math.sin(shin)];
    p['hip' + n] = [s * .11, p['knee' + n][1] + .45 * Math.cos(thigh), p['knee' + n][2] - .45 * Math.sin(thigh)];
    p['shoulder' + n] = [s * .2, p['hip' + n][1] + .5 * Math.cos(torso), p['hip' + n][2] + .5 * Math.sin(torso)];
    const [x, y, z] = p['shoulder' + n], fore = arm + rad(18);
    p['elbow' + n] = [x + s * .05, y - .29 * Math.cos(arm), z + .29 * Math.sin(arm)];
    p['hand' + n] = [x + s * .04, p['elbow' + n][1] - .27 * Math.cos(fore), p['elbow' + n][2] + .27 * Math.sin(fore)];
  }
  const [, y, z] = p.shoulderL;
  p.neck = [0, y + .02, z];
  p.head = [0, y + .24 * Math.cos(torso / 2), z + .24 * Math.sin(torso / 2)];
  p.pelvis = [0, p.hipL[1], p.hipL[2]];
  p.knee = 180 - (shin + thigh) * 180 / Math.PI;
  return p;
}

const TILE = { body: '#0a2027', far: '#5d7f88', shirt: '#ff7a1f', farShirt: '#d9631a', floor: '#9fc0c5' };
const LIVE = { body: '#fff0e0', far: '#e3b996', shirt: '#ff7a1f', farShirt: '#d9631a', floor: '#d95a14' };

function draw(svg, p, yaw, c, extra = '') {
  const cos = Math.cos(rad(yaw)), sin = Math.sin(rad(yaw));
  const at = ([x, y, z]) => [x * cos + z * sin, -y, z * cos - x * sin];
  const f = n => n.toFixed(3);
  const limb = (names, width, colour) => {
    const pts = names.map(n => at(p[n]));
    return { depth: pts.reduce((s, q) => s + q[2], 0) / pts.length,
      svg: `<polyline points="${pts.map(q => f(q[0]) + ',' + f(q[1])).join(' ')}" fill="none" stroke="${colour}" stroke-width="${width}" stroke-linecap="round" stroke-linejoin="round"/>` };
  };
  const parts = [];
  for (const n of ['L', 'R']) {
    const far = at(p['shoulder' + n])[2] < at(p.neck)[2] - .1, body = far ? c.far : c.body;
    parts.push(limb(['hip' + n, 'knee' + n, 'ankle' + n], .125, body), limb(['ankle' + n, 'toe' + n], .085, body),
      limb(['shoulder' + n, 'elbow' + n, 'hand' + n], .085, body));
  }
  const ring = ['shoulderL', 'shoulderR', 'hipR', 'hipL'].map(n => at(p[n]));
  parts.push({ depth: at(p.neck)[2] / 2 + at(p.pelvis)[2] / 2,
    svg: `<polygon points="${ring.map(q => f(q[0]) + ',' + f(q[1])).join(' ')}" fill="${c.shirt}" stroke="${c.shirt}" stroke-width=".17" stroke-linejoin="round"/>` });
  const h = at(p.head);
  parts.push({ depth: h[2], svg: `<ellipse cx="${f(h[0])}" cy="${f(h[1])}" rx=".105" ry=".13" fill="${c.body}"/>` });
  parts.sort((a, b) => a.depth - b.depth);
  const shade = 1 - Math.min(p.ankleL[1] - .08, .3) * 1.6;
  svg.innerHTML = (c === TILE ? `<rect x="-2" y="0" width="4" height="1" fill="${c.floor}"/>` : '') +
    `<ellipse cx="0" cy=".04" rx="${f(.42 * shade)}" ry="${f(.045 * shade)}" fill="${c === TILE ? '#7ea6ad' : c.floor}"/>` +
    parts.map(q => q.svg).join('') + extra;
}

// Hero: the figure is live, the screen is late by the chosen delay.
let clock = 1, last = 0, running = !matchMedia('(prefers-reduced-motion: reduce)').matches, visible = true;
const phase = t => ((t % CYCLE) + CYCLE) % CYCLE;

function hero() {
  const late = pose(phase(clock - Number($('delay').value)));
  draw($('live'), pose(phase(clock)), 215, LIVE);
  draw($('tile-side'), late, 90, TILE);
  draw($('tile-front'), late, 0, TILE);
  draw($('tile-back'), late, 180, TILE);
}
function tick(now) {
  if (!running || !visible) { last = 0; return; }
  if (last) clock += Math.min((now - last) / 1000, .1);
  last = now;
  hero();
  requestAnimationFrame(tick);
}
function setRunning(on) {
  running = on;
  $('play').textContent = on ? 'Pause' : 'Play';
  if (on) { last = 0; requestAnimationFrame(tick); }
}
$('delay').addEventListener('input', e => { $('delay-out').value = e.target.value + ' s'; hero(); });
$('play').addEventListener('click', () => setRunning(!running));
new IntersectionObserver(([e]) => {
  const back = e.isIntersecting && !visible;
  visible = e.isIntersecting;
  if (back && running) { last = 0; requestAnimationFrame(tick); }
}).observe(document.querySelector('.scene'));
$('delay-out').value = $('delay').value + ' s';
hero();
setRunning(running);

// Analysis: 60 frames a second, one slider for both angles.
function review() {
  const n = Number($('frame').value), p = pose(n / 60);
  const q = k => [p[k][2], -p[k][1]];
  const [hx, hy] = q('hipR'), [kx, ky] = q('kneeR'), [ax, ay] = q('ankleR');
  const r = .24, unit = (x, y) => { const d = Math.hypot(x - kx, y - ky); return [kx + (x - kx) / d * r, ky + (y - ky) / d * r]; };
  const [x1, y1] = unit(hx, hy), [x2, y2] = unit(ax, ay);
  const sweep = (x1 - kx) * (y2 - ky) - (y1 - ky) * (x2 - kx) > 0 ? 1 : 0;
  const angle = `<path d="M${kx} ${ky}L${x1} ${y1}A${r} ${r} 0 0 ${sweep} ${x2} ${y2}Z" fill="#ff8a2b" fill-opacity=".75"/>` +
    `<path d="M${hx} ${hy}L${kx} ${ky}L${ax} ${ay}" fill="none" stroke="#e8501a" stroke-width=".026"/>` +
    [[hx, hy], [kx, ky], [ax, ay]].map(([x, y]) => `<circle cx="${x}" cy="${y}" r=".042" fill="#fff" stroke="#e8501a" stroke-width=".022"/>`).join('');
  draw($('rev-side'), p, 90, TILE, angle);
  draw($('rev-front'), p, 0, TILE, '<path d="M0 -2.45V.2" stroke="#ff8a2b" stroke-width=".014"/>');
  $('knee').value = Math.round(p.knee) + '°';
  $('frame-out').value = `Frame ${n}`;
}
const step = d => { $('frame').value = Number($('frame').value) + d; review(); };
$('frame').addEventListener('input', review);
$('prev').addEventListener('click', () => step(-1));
$('next').addEventListener('click', () => step(1));
review();
