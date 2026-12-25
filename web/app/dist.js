/* Spokd: run-time distribution widget, one self-contained SVG (ported from mockups/d-vertical-dist.js and -scale.js).
   window.SpokdDist.render(element, runtimes, {title}) ; runtimes = the GET /api/runtimes answer (object or JSON text).
   All looks are SVG attributes (the CSP forbids inline style). Colour along x: dark grey = faster than usual, light grey at the
   mean (median when not normal), neon violet = slower. n < 30 -> "few runs"; Jarque-Bera > 5.99 -> "not normal", median first. */
(function () {
  'use strict';
  const NS = 'http://www.w3.org/2000/svg';
  const INK = '#1D1D1F', INK2 = '#424245', MUTED = '#6E6E73', ZERO = '#E5E5EA';
  const NEON = ['#F45BFF', '#E04EFF', '#C944FF', '#B13CFF', '#9A35FF', '#8A2EFF'];
  const MIN_N = 30, JB_CRIT = 5.99, W = 320, TOP = 64, BASE = 126;
  let seq = 0;

  const fmt = (s) => {
    s = Math.max(0, Math.round(s));
    if (s < 60) return `${s} s`;
    const two = (x) => String(x).padStart(2, '0');
    return s < 3600 ? `${Math.floor(s / 60)}:${two(s % 60)}` : `${Math.floor(s / 3600)}:${two(Math.floor(s / 60) % 60)}:${two(s % 60)}`;
  };
  const clamp = (x, a, b) => Math.min(b, Math.max(a, x));

  /* moments of the samples (seconds); ok = the normal fit may be read */
  function stats(xs) {
    const n = xs.length;
    if (!n) return { n: 0 };
    const mean = xs.reduce((a, x) => a + x, 0) / n;
    let m2 = 0, m3 = 0, m4 = 0;
    for (const x of xs) { const d = x - mean; m2 += d * d; m3 += d * d * d; m4 += d * d * d * d; }
    m2 /= n; m3 /= n; m4 /= n;
    const sd = Math.sqrt(m2 * n / Math.max(1, n - 1));
    const skew = m2 ? m3 / Math.pow(m2, 1.5) : 0, kurt = m2 ? m4 / (m2 * m2) - 3 : 0;
    const jb = (n / 6) * (skew * skew + (kurt * kurt) / 4);
    const sorted = xs.slice().sort((a, b) => a - b);
    const median = n % 2 ? sorted[(n - 1) / 2] : (sorted[n / 2 - 1] + sorted[n / 2]) / 2;
    const few = n < MIN_N, skewed = !few && jb > JB_CRIT;
    return { n, mean, sd, median, skew, kurt, jb, sorted, few, skewed, ok: !few && !skewed };
  }
  /* share of the sample below x (ties count half), 0..100 */
  function pct(st, x) {
    let below = 0, eq = 0;
    for (const v of st.sorted) { if (v < x) below++; else if (v === x) eq++; }
    return Math.round(((below + eq / 2) / st.n) * 100);
  }
  function word(st, x) {
    if (st.ok && st.sd > 0) {
      const z = (x - st.mean) / st.sd;
      return z <= -2 ? 'much faster than usual' : z < -0.5 ? 'faster than usual' : z >= 2 ? 'much slower than usual' : z > 0.5 ? 'slower than usual' : 'about usual';
    }
    const p = pct(st, x);
    return p < 30 ? 'faster than most' : p > 70 ? 'slower than most' : 'about usual';
  }
  function note(st) {
    if (st.few) return `Only ${st.n} run${st.n > 1 ? 's' : ''}: too few to trust a normal fit (n < ${MIN_N}). The curve is a guide, the percentile is rough.`;
    const m = `Jarque-Bera ${st.jb.toFixed(1)}, skew ${st.skew.toFixed(2)}, excess kurtosis ${st.kurt.toFixed(2)}, n = ${st.n}.`;
    return st.skewed ? `Not normal: read the median, not the mean; sigma bands do not hold. ${m}` : `Close to normal. ${m}`;
  }

  function el(parent, name, attrs, text) {
    const e = document.createElementNS(NS, name);
    for (const k in attrs) e.setAttribute(k, String(attrs[k]));
    if (text !== undefined) e.textContent = text;
    parent.appendChild(e);
    return e;
  }
  const txt = (p, x, y, s, a) => el(p, 'text', Object.assign({ x: x.toFixed(1), y, fill: MUTED, 'font-size': 10 }, a), s);
  const line = (p, x1, y1, x2, y2, a) => el(p, 'line', Object.assign({ x1: x1.toFixed(1), y1, x2: x2.toFixed(1), y2, stroke: INK, 'stroke-width': 1 }, a));
  const rect = (p, x, y, w, h, a) => el(p, 'rect', Object.assign({ x: x.toFixed(1), y: y.toFixed(1), width: Math.max(0, w).toFixed(1), height: Math.max(0, h).toFixed(1) }, a));
  /* gradient in user space: x1 dark, x2 neon, the zero grey at fraction c */
  function gradient(defs, x1, x2, c) {
    c = clamp(c, 0.05, 0.95);
    const id = `spd-${++seq}`;
    const g = el(defs, 'linearGradient', { id, gradientUnits: 'userSpaceOnUse', x1: x1.toFixed(1), x2: x2.toFixed(1), y1: 0, y2: 0 });
    [[0, INK], [c, ZERO], ...NEON.map((col, i) => [c + ((1 - c) * (i + 1)) / NEON.length, col])]
      .forEach(([o, col]) => el(g, 'stop', { offset: `${(o * 100).toFixed(1)}%`, 'stop-color': col }));
    return `url(#${id})`;
  }

  function render(element, runtimes, opts) {
    const d = (typeof runtimes === 'string' ? JSON.parse(runtimes) : runtimes) || {};
    const title = (opts && opts.title) || 'Run time';
    const st = stats((d.samples || []).filter((x) => Number.isFinite(x)));
    const last = d.last && Number.isFinite(d.last.seconds) ? d.last : null;
    const H = !st.n ? 58 : last ? 184 : 166;
    const svg = document.createElementNS(NS, 'svg');
    const set = (k, v) => svg.setAttribute(k, v);
    set('viewBox', `0 0 ${W} ${H}`); set('width', '100%'); set('height', String(H)); set('preserveAspectRatio', 'xMinYMin meet');
    set('role', 'img'); set('font-family', 'inherit'); set('overflow', 'visible');
    txt(svg, 0, 12, title, { fill: INK, 'font-size': 13, 'font-weight': 600 });
    element.replaceChildren(svg);
    if (!st.n) {
      set('aria-label', `${title}: no runs yet`);
      txt(svg, 0, 40, 'no runs yet', { 'font-size': 12 });
      return;
    }
    const center = st.ok ? st.mean : st.median;
    const summary = st.ok ? `mean ${fmt(st.mean)}, sigma ${fmt(st.sd)}` : `median ${fmt(st.median)}`;
    set('aria-label', `${title}: ${st.n} runs, ${summary}`);
    el(svg, 'title', {}, note(st));
    txt(svg, W, 12, `n ${st.n}`, { 'text-anchor': 'end', 'font-size': 11 });

    const kpi = txt(svg, 0, 36, fmt(center), { fill: INK, 'font-size': 22, 'font-weight': 600 });
    el(kpi, 'tspan', { dx: 6, fill: MUTED, 'font-size': 12, 'font-weight': 400 }, st.ok ? `± ${fmt(st.sd)}` : 'median');
    const flag = st.few ? 'few runs' : st.skewed ? 'not normal' : '';
    if (flag) {
      const fw = st.few ? 58 : 68;
      rect(svg, W - fw, 23, fw, 17, { rx: 8.5, fill: '#FFF2DF' });
      txt(svg, W - fw / 2, 35, flag, { fill: '#8A4B00', 'text-anchor': 'middle', 'font-weight': 600 });
    }

    // time axis: room for the fitted curve on both sides
    const lo = Math.max(0, Math.min(st.sorted[0], st.mean - 2.6 * st.sd));
    let hi = Math.max(st.sorted[st.n - 1], st.mean + 2.6 * st.sd);
    if (hi <= lo) hi = lo + 1;
    const X = (v) => ((v - lo) / (hi - lo)) * W;
    const K = 18, bw = (hi - lo) / K, count = new Array(K).fill(0);
    for (const v of st.sorted) count[clamp(Math.floor((v - lo) / bw), 0, K - 1)]++;
    const fit = (v) => st.sd > 0 ? st.n * bw * Math.exp(-0.5 * ((v - st.mean) / st.sd) ** 2) / (st.sd * Math.sqrt(2 * Math.PI)) : 0;
    const peak = Math.max(...count, fit(st.mean));
    const Y = (c) => BASE - (c / peak) * (BASE - TOP);

    const q = (p) => st.sorted[clamp(Math.round(p * (st.n - 1)), 0, st.n - 1)];
    let a = st.mean - 2 * st.sd, b = st.mean + 2 * st.sd, z = 0.5;
    if (!st.ok) { a = Math.min(q(0.025), st.median - 1); b = Math.max(q(0.975), st.median + 1); z = (st.median - a) / (b - a); }
    if (b <= a) { a = center - 1; b = center + 1; }
    const defs = el(svg, 'defs', {});
    const paint = gradient(defs, X(a), X(b), z);

    if (st.ok) rect(svg, X(st.mean - st.sd), TOP - 4, X(st.mean + st.sd) - X(st.mean - st.sd), BASE - TOP + 4, { rx: 4, fill: INK, 'fill-opacity': 0.035 });
    count.forEach((c, i) => {
      if (c) rect(svg, X(lo + i * bw) + 1, Y(c), W / K - 2, BASE - Y(c), { rx: 1.5, fill: paint, stroke: INK, 'stroke-opacity': 0.14, 'stroke-width': 0.75 });
    });
    if (st.sd > 0) {
      const pts = [];
      for (let i = 0; i <= 64; i++) { const v = lo + ((hi - lo) * i) / 64; pts.push(`${X(v).toFixed(1)},${Y(fit(v)).toFixed(1)}`); }
      const curve = { points: pts.join(' '), fill: 'none', 'stroke-linejoin': 'round' };
      el(svg, 'polyline', Object.assign({ stroke: INK, 'stroke-opacity': 0.28, 'stroke-width': 3.5 }, curve));
      el(svg, 'polyline', Object.assign({ stroke: paint, 'stroke-width': 2 }, curve));
    }
    if (!st.ok) line(svg, X(st.median), TOP - 4, X(st.median), BASE, { 'stroke-dasharray': '2 2' });
    line(svg, X(st.mean), TOP - 4, X(st.mean), BASE);
    if (last) {
      const x = clamp(X(last.seconds), 3, W - 3);
      line(svg, x, TOP - 2, x, BASE, { 'stroke-width': 1.5 });
      el(svg, 'circle', { cx: x.toFixed(1), cy: TOP - 2, r: 3.5, fill: INK, stroke: '#fff', 'stroke-width': 1.5 });
      txt(svg, clamp(x, 26, W - 26), TOP - 9, fmt(last.seconds), { fill: INK, 'font-weight': 600, 'text-anchor': 'middle' });
    }
    line(svg, 0, BASE + 0.5, W, BASE + 0.5, { stroke: INK, 'stroke-opacity': 0.07 });

    // axis: fixed places, so the labels never collide
    const ax = (x, s, anchor, strong) => txt(svg, x, BASE + 15, s, Object.assign({ 'text-anchor': anchor }, strong ? { fill: INK, 'font-weight': 600 } : {}));
    if (st.ok) {
      ax(0, `−1σ ${fmt(st.mean - st.sd)}`, 'start'); ax(W / 2, `μ ${fmt(st.mean)}`, 'middle', true); ax(W, `+1σ ${fmt(st.mean + st.sd)}`, 'end');
    } else {
      ax(0, fmt(lo), 'start'); ax(W / 2, `median ${fmt(st.median)} · μ ${fmt(st.mean)}`, 'middle', true); ax(W, fmt(hi), 'end');
    }

    // legend: the scale, grey = mean or median
    const leg = gradient(defs, 36, 156, 0.5);
    txt(svg, 0, BASE + 33, 'faster', {});
    rect(svg, 36, BASE + 27, 120, 6, { rx: 3, fill: leg });
    line(svg, 96, BASE + 25, 96, BASE + 35);
    txt(svg, 162, BASE + 33, 'slower', {});
    txt(svg, W, BASE + 33, `grey = ${st.ok ? 'mean' : 'median'}`, { fill: INK2, 'text-anchor': 'end' });

    if (last) {
      const who = String(last.id || ''), on = last.label || last.mac, mac = on ? ` · ${on}` : ''; // label = the Mac's
      const full = `Last ${who}${mac}`;
      el(svg, 'circle', { cx: 3.5, cy: BASE + 49, r: 3.5, fill: INK });
      txt(svg, 12, BASE + 53, full.length > 30 ? `${full.slice(0, 29)}…` : full, { 'font-size': 11 });
      const v = txt(svg, W, BASE + 53, `P${pct(st, last.seconds)}`, { fill: INK, 'font-size': 11, 'font-weight': 600, 'text-anchor': 'end' });
      el(v, 'tspan', { dx: 5, fill: INK2, 'font-weight': 400 }, word(st, last.seconds));
    }
  }

  window.SpokdDist = { render };
})();
