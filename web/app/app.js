// Spokd web app (web/CONTRACT.md): the page of `spokd hub`. Plain JS, no framework, no build step.
// · Reads GET /api/state every 2 s while the tab is visible (5 s after an error); writes with POST /api/stop|run|retry|pause|priority
//   (Content-Type: application/json, X-Spokd: 1). Slow actions (run, retry) answer 202 and report through state.action.
// · Every text goes in with textContent; SVG with createElementNS. No innerHTML with data, no inline style (CSP): only classes and
//   el.style.setProperty for custom properties.
// · The DOM is built once and updated in place (keyed lists), so focus, scroll and form input survive each refresh.
// · Mock mode: /?mock=1, or the file opened from disk: a sample state in the exact shape of /api/state (§ 5.1), five scenarios,
//   no request at all; controls change the sample and say "mock".
"use strict";
(() => {
  const POLL_MS = 2000;      // refresh while visible
  const BACKOFF_MS = 5000;   // after an error
  const ACTION_POLL_MS = 1000; // while a run or retry is queued or running
  const FETCH_TIMEOUT_MS = 4000;
  const QUEUE_SHOWN = 8;     // job rows in the waiting column (the rest are counted)
  const FAILS_SHOWN = 30;
  const IDLE_ALERT_S = 6;    // a spoke idle while work waits is reported after this long (the hub's own settle is 5 s)
  const ID_RE = /^[A-Za-z0-9_.][A-Za-z0-9_.-]*$/; // hub_id_ok: letters, digits, - _ ., not starting with -
  const MOCK = location.protocol === "file:" || new URLSearchParams(location.search).get("mock") === "1";
  const reduceMotion = matchMedia("(prefers-reduced-motion: reduce)");
  const wide = matchMedia("(min-width: 1181px)");

  // ───────────────────────── DOM helpers ─────────────────────────
  const $ = (id) => document.getElementById(id);
  const SVG_NS = "http://www.w3.org/2000/svg";

  /* h(tag, props, ...kids): props.class / .text / .on{event} / any attribute; kids are nodes or strings (text nodes). */
  function h(tag, props, ...kids) {
    const el = document.createElement(tag);
    if (props) for (const [k, v] of Object.entries(props)) {
      if (v == null || v === false) continue;
      if (k === "class") el.className = v;
      else if (k === "text") el.textContent = v;
      else if (k.startsWith("on")) el.addEventListener(k.slice(2), v);
      else el.setAttribute(k, v === true ? "" : String(v));
    }
    for (const c of kids) if (c != null && c !== false) el.append(c.nodeType ? c : document.createTextNode(String(c)));
    return el;
  }
  function s(tag, attrs) {
    const el = document.createElementNS(SVG_NS, tag);
    for (const [k, v] of Object.entries(attrs || {})) el.setAttribute(k, String(v));
    return el;
  }
  const setText = (el, t) => { t = t == null ? "" : String(t); if (el.textContent !== t) el.textContent = t; };
  function setAttr(el, k, v) {
    if (v == null || v === false) { if (el.hasAttribute(k)) el.removeAttribute(k); return; }
    v = v === true ? "" : String(v);
    if (el.getAttribute(k) !== v) el.setAttribute(k, v);
  }
  const cls = (el, c, on) => el.classList.toggle(c, !!on);
  const setVar = (el, name, v) => { v = String(v); if (el.style.getPropertyValue(name) !== v) el.style.setProperty(name, v); };

  /* keyed(parent, items, key, make, update): the parent's children follow items; an element is created once per key and kept,
     so a focused button inside it stays focused. Only elements out of place are moved. */
  function keyed(parent, items, key, make, update) {
    const old = parent._k || new Map(), next = new Map();
    items.forEach((it, i) => {
      const k = key(it, i);
      let el = old.get(k);
      if (!el || next.has(k)) el = make(it, i);
      update(el, it, i);
      next.set(k, el);
      const at = parent.children[i];
      if (at !== el) parent.insertBefore(el, at || null);
    });
    for (const [k, el] of old) if (next.get(k) !== el) el.remove();
    while (parent.children.length > items.length) parent.lastElementChild.remove();
    parent._k = next;
  }

  // icons (16 × 16, currentColor), built with createElementNS
  const ICONS = {
    ok: [["path", { d: "M3.5 8.5l3 3 6-7", fill: "none", stroke: "currentColor", "stroke-width": 2, "stroke-linecap": "round", "stroke-linejoin": "round" }]],
    warn: [["path", { d: "M8 2.2l6.2 11H1.8z", fill: "none", stroke: "currentColor", "stroke-width": 1.6, "stroke-linejoin": "round" }], ["path", { d: "M8 6.5v3", stroke: "currentColor", "stroke-width": 1.6, "stroke-linecap": "round" }], ["circle", { cx: 8, cy: 11.4, r: 0.9, fill: "currentColor" }]],
    bad: [["circle", { cx: 8, cy: 8, r: 6.2, fill: "none", stroke: "currentColor", "stroke-width": 1.6 }], ["path", { d: "M5.8 5.8l4.4 4.4M10.2 5.8l-4.4 4.4", stroke: "currentColor", "stroke-width": 1.6, "stroke-linecap": "round" }]],
    info: [["circle", { cx: 8, cy: 8, r: 6.2, fill: "none", stroke: "currentColor", "stroke-width": 1.6 }], ["path", { d: "M8 7.2v4", stroke: "currentColor", "stroke-width": 1.6, "stroke-linecap": "round" }], ["circle", { cx: 8, cy: 4.9, r: 0.9, fill: "currentColor" }]],
    idle: [["circle", { cx: 8, cy: 8, r: 5.6, fill: "none", stroke: "currentColor", "stroke-width": 1.6, "stroke-dasharray": "2.4 2.2" }]],
    off: [["path", { d: "M3.5 12.5l9-9", stroke: "currentColor", "stroke-width": 1.6, "stroke-linecap": "round" }], ["circle", { cx: 8, cy: 8, r: 5.6, fill: "none", stroke: "currentColor", "stroke-width": 1.5 }]],
    pause: [["rect", { x: 4, y: 3.5, width: 2.6, height: 9, rx: 1, fill: "currentColor" }], ["rect", { x: 9.4, y: 3.5, width: 2.6, height: 9, rx: 1, fill: "currentColor" }]],
    play: [["path", { d: "M5 3.5l7 4.5-7 4.5z", fill: "currentColor" }]],
    stop: [["rect", { x: 4, y: 4, width: 8, height: 8, rx: 1.5, fill: "currentColor" }]],
    retry: [["path", { d: "M13 8a5 5 0 11-1.5-3.6M13 2.5v3h-3", fill: "none", stroke: "currentColor", "stroke-width": 1.6, "stroke-linecap": "round", "stroke-linejoin": "round" }]],
    up: [["path", { d: "M8 13V3M4 7l4-4 4 4", fill: "none", stroke: "currentColor", "stroke-width": 1.6, "stroke-linecap": "round", "stroke-linejoin": "round" }]],
    down: [["path", { d: "M8 3v10M4 9l4 4 4-4", fill: "none", stroke: "currentColor", "stroke-width": 1.6, "stroke-linecap": "round", "stroke-linejoin": "round" }]],
    first: [["path", { d: "M3 13V3M7 8l6-5v10z", fill: "none", stroke: "currentColor", "stroke-width": 1.6, "stroke-linejoin": "round", "stroke-linecap": "round" }]],
    arrow: [["path", { d: "M3 8h10M9 4l4 4-4 4", fill: "none", stroke: "currentColor", "stroke-width": 1.6, "stroke-linecap": "round", "stroke-linejoin": "round" }]],
    hub: [["circle", { cx: 8, cy: 8, r: 2.4, fill: "currentColor" }], ["circle", { cx: 8, cy: 8, r: 5.8, fill: "none", stroke: "currentColor", "stroke-width": 1.4 }]],
    flame: [["path", { d: "M8 1.5c.5 2.4 3.8 3.9 3.8 7.4A3.8 3.8 0 018 12.7a3.8 3.8 0 01-3.8-3.8c0-1.6.8-2.4 1.5-3.3.2 1.3.8 2 1.6 2.3C7 5.8 7.3 3.6 8 1.5z", fill: "currentColor" }]],
    mem: [["rect", { x: 1.5, y: 4.5, width: 13, height: 7, rx: 1.5, fill: "none", stroke: "currentColor", "stroke-width": 1.5 }], ["path", { d: "M4.5 7v2M7 7v2M9.5 7v2M12 7v2", stroke: "currentColor", "stroke-width": 1.3, "stroke-linecap": "round" }]],
    fan: [["circle", { cx: 8, cy: 8, r: 1.4, fill: "currentColor" }], ["path", { d: "M8 6.6C8 4 9 2 10.6 2.6S11 6 8 6.6zM9.4 8c2.6 0 4.6 1 4 2.6S10 11 9.4 8zM8 9.4c0 2.6-1 4.6-2.6 4S5 10 8 9.4zM6.6 8C4 8 2 7 2.6 5.4S6 5 6.6 8z", fill: "currentColor" }]],
    nofan: [["path", { d: "M2.5 13.5l11-11", stroke: "currentColor", "stroke-width": 1.5, "stroke-linecap": "round" }], ["circle", { cx: 8, cy: 8, r: 5.5, fill: "none", stroke: "currentColor", "stroke-width": 1.4, "stroke-dasharray": "2 2" }]],
    page: [["path", { d: "M4 1.8h5l3 3v9.4H4z", fill: "none", stroke: "currentColor", "stroke-width": 1.5, "stroke-linejoin": "round" }], ["path", { d: "M6 8h4M6 10.5h4", stroke: "currentColor", "stroke-width": 1.4, "stroke-linecap": "round" }]],
    inbox: [["path", { d: "M2 9.5l1.8-5.5h8.4L14 9.5V13H2z", fill: "none", stroke: "currentColor", "stroke-width": 1.5, "stroke-linejoin": "round" }], ["path", { d: "M2 9.5h3.5l1 1.5h3l1-1.5H14", fill: "none", stroke: "currentColor", "stroke-width": 1.5, "stroke-linejoin": "round" }]],
    plug: [["path", { d: "M5.5 2v3M10.5 2v3M4 5h8v2.5a4 4 0 01-8 0zM8 11.5V14", fill: "none", stroke: "currentColor", "stroke-width": 1.5, "stroke-linecap": "round", "stroke-linejoin": "round" }]],
  };
  function icon(name, extra) {
    const svg = s("svg", { class: "ic" + (extra ? " " + extra : ""), viewBox: "0 0 16 16", "aria-hidden": "true", focusable: "false" });
    for (const [t, a] of ICONS[name] || []) svg.append(s(t, a));
    svg.dataset.icon = name;
    return svg;
  }
  /* setIcon(holder, name): replaces the holder's first svg only when the icon changes. */
  function setIcon(holder, name) {
    const cur = holder.querySelector(":scope > svg.ic");
    if (cur && cur.dataset.icon === name) return;
    const n = icon(name);
    if (cur) cur.replaceWith(n); else holder.prepend(n);
  }
  const TONE_ICON = { ok: "ok", warn: "warn", bad: "bad", info: "info", accent: "hub", off: "off", idle: "idle" };
  /* tag: icon + word + tone (never colour alone). */
  function tag(tone, word, iconName, small) {
    const el = h("span", { class: "tag" + (small ? " small" : "") }, h("span", { class: "t" }));
    setTag(el, tone, word, iconName);
    return el;
  }
  function setTag(el, tone, word, iconName) {
    setAttr(el, "data-tone", tone);
    setIcon(el, iconName || TONE_ICON[tone] || "idle");
    setText(el.querySelector(".t"), word);
  }
  function btn(label, iconName, cl, props) {
    const b = h("button", Object.assign({ type: "button", class: "btn " + (cl || "") }, props || {}));
    if (iconName) b.append(icon(iconName));
    b.append(h("span", { class: "bl", text: label }));
    return b;
  }
  const setBtnLabel = (b, t) => setText(b.querySelector(".bl"), t);

  // ───────────────────────── formats ─────────────────────────
  const fmtMb = (mb) => (mb >= 1024 ? `${(mb / 1024).toFixed(mb >= 10240 ? 0 : 1)} GB` : `${Math.round(mb)} MB`);
  function fmtDur(sec) {
    sec = Math.max(0, Math.round(sec));
    if (sec < 60) return `${sec} s`;
    if (sec < 3600) { const m = Math.floor(sec / 60), r = sec % 60; return r && m < 10 ? `${m} min ${r} s` : `${m} min`; }
    const hh = Math.floor(sec / 3600), m = Math.floor((sec % 3600) / 60);
    return m ? `${hh} h ${m} min` : `${hh} h`;
  }
  const pad = (n) => String(n).padStart(2, "0");
  function fmtClock(t) { const d = new Date(t * 1000); return `${pad(d.getHours())}:${pad(d.getMinutes())}:${pad(d.getSeconds())}`; }
  const plural = (n, one, many) => `${n} ${n === 1 ? one : many || one + "s"}`;
  const PRESSURE = { 0: "unknown", 1: "normal", 2: "warn", 4: "critical" };
  const THERMAL = ["nominal", "moderate", "heavy", "critical"];
  const thermalName = (t) => THERMAL[Math.min(t, 3)] || "unknown";
  // the label of a Mac (spokd.json "labels", else its name): shown only; the name stays the key of every control
  const lab = (name) => (app.labels && app.labels.get(name)) || name;
  const pctOf = (j) => (j.usual_s > 0 ? Math.round((j.seconds / j.usual_s) * 100) : null);

  // ───────────────────────── derived view of a state ─────────────────────────
  /* rank order of the Macs (balance_rank, then name), the scheduler's pick for the next job, and the Mac status words. */
  const byRank = (macs) => [...macs].sort((a, b) => a.rank - b.rank || a.name.localeCompare(b.name));
  const mayTake = (m) => m.connected && !m.paused && m.places > 0 && m.free_places > 0 && m.held === "";
  function pickNext(st) {
    const order = byRank(st.macs);
    const win = order.find(mayTake);
    if (win) return { mac: win.name, stall: false };
    // a run never stalls: when no Mac runs anything, the first by rank with a free place takes one (balance_choose)
    if (st.run.stopped || st.macs.some((m) => m.running.length > 0)) return null;
    const idle = order.find((m) => m.connected && !m.paused && m.free_places > 0);
    return idle ? { mac: idle.name, stall: true } : null;
  }
  function macStatus(st, m) {
    if (!m.connected) return { tone: "off", word: "Away", icon: "off", why: `Away since ${m.away_since || "?"}: its ${plural(m.places, "place")} take no job.` };
    if (m.paused) return { tone: "info", word: "Paused", icon: "pause", why: m.running.length ? "Takes no new job; the running ones finish." : "Takes no new job." };
    if (m.places === 0) return { tone: "accent", word: "Scheduler", icon: "hub", why: "0 places: it gives work and takes none." };
    if (m.held && m.held !== "paused") return { tone: "warn", word: "Held", icon: "pause", why: m.held };
    const n = m.running.length;
    if (n > 0 && m.free_places === 0) return { tone: "ok", word: "Full", icon: "ok", why: `${n} of ${m.places} places busy.` };
    if (n > 0) return { tone: "ok", word: "Working", icon: "ok", why: `${n} of ${m.places} places busy; may take more.` };
    if (st.queue_total > 0) return { tone: "warn", word: "Idle", icon: "idle", why: "Nothing runs here while work waits." };
    return { tone: "off", word: "Free", icon: "idle", why: `${plural(m.places, "place")} free.` };
  }
  const runActive = (st) => st.run.left > 0 || st.run.running > 0;

  // ───────────────────────── app state ─────────────────────────
  const app = {
    st: null,            // last good state
    okAt: 0,             // client time of the last good answer (ms)
    errAt: 0, err: "",   // last error
    timer: 0, inflight: false,
    first: true,
    idleSince: new Map(),     // alert key -> state.now first seen
    wasReady: new Set(),      // Macs whose page service was ready once
    prioDraft: null,          // local priority edit (array) or null
    pendingSeq: 0,            // a 202 we wait to see finish
    seenSeq: -1,
    seenJobs: new Set(),
  };

  // ───────────────────────── network ─────────────────────────
  async function getState() {
    const ctl = new AbortController();
    const t = setTimeout(() => ctl.abort(), FETCH_TIMEOUT_MS);
    try {
      const r = await fetch("/api/state", { cache: "no-store", credentials: "same-origin", signal: ctl.signal, headers: { Accept: "application/json" } });
      if (!r.ok) throw new Error(`the hub answered ${r.status}`);
      const d = await r.json();
      if (!d || !d.run || !Array.isArray(d.macs) || !Array.isArray(d.queue)) throw new Error("unexpected answer from /api/state");
      return d;
    } catch (e) {
      throw new Error(e.name === "AbortError" ? "no answer within 4 s" : e.message === "Failed to fetch" || e.name === "TypeError" ? "the hub does not answer" : e.message);
    } finally { clearTimeout(t); }
  }
  async function post(path, body) {
    if (MOCK) return Mock.post(path, body);
    let r;
    try {
      r = await fetch(path, { method: "POST", cache: "no-store", credentials: "same-origin",
        headers: { "Content-Type": "application/json", "X-Spokd": "1", Accept: "application/json" }, body: JSON.stringify(body || {}) });
    } catch { throw new Error("The hub does not answer."); }
    let d = null;
    try { d = await r.json(); } catch { /* not JSON */ }
    if (!r.ok || !d || d.error) throw new Error((d && d.error) || `The hub answered ${r.status}.`);
    return d;
  }

  function schedule(ms) {
    clearTimeout(app.timer);
    if (document.visibilityState !== "visible") return;
    app.timer = setTimeout(poll, ms);
  }
  async function poll() {
    if (app.inflight) return;
    app.inflight = true;
    try {
      const st = MOCK ? Mock.state() : await getState();
      app.st = st; app.okAt = Date.now(); app.err = "";
      app.labels = new Map(st.macs.map((m) => [m.name, m.label || m.name]));
      render();
      schedule(busyAction(st) ? ACTION_POLL_MS : POLL_MS); // follow a slow action closely
    } catch (e) {
      app.err = e.message; app.errAt = Date.now();
      render();
      schedule(BACKOFF_MS);
    } finally { app.inflight = false; }
  }
  const refreshSoon = () => { clearTimeout(app.timer); setTimeout(poll, MOCK ? 50 : 150); };
  document.addEventListener("visibilitychange", () => {
    if (document.visibilityState === "visible") poll();
    else { clearTimeout(app.timer); paintLive(); }
  });

  // ───────────────────────── render ─────────────────────────
  function render() {
    const active = document.activeElement;
    paintLive();
    paintBanner();
    const st = app.st;
    if (st) {
      paintTop(st);
      paintHero(st);
      paintAlerts(st);
      const next = pickNext(st);
      paintQueue(st);
      paintSched(st, next);
      paintMacs(st, next);
      paintFails(st);
      paintControls(st);
      paintFoot(st);
      requestAnimationFrame(() => drawLinks(st, next));
      app.seenJobs = new Set(st.macs.flatMap((m) => m.running.map((j) => j.id)));
      app.first = false;
      // the top-to-bottom layout (down.js) adds to what was just painted
      if (window.SpokdDown) window.SpokdDown.paint(st, next, { lab, byRank, macStatus, fmtDur, fmtMb, thermalName, PRESSURE, runtimes: MOCK ? Mock.runtimes : null });
    }
    cls($("main"), "stale", !!app.err && !!st);
    cls(document.body, "nostate", !st);
    if (!st) {
      setText($("story"), app.err ? "The hub does not answer" : "Connecting to the hub");
      setText($("story-sub"), app.err ? "This page fills in by itself as soon as the hub answers." : "");
    }
    // a moved element loses focus in some browsers: give it back without scrolling
    if (active && active !== document.body && active.isConnected && document.activeElement !== active) active.focus({ preventScroll: true });
  }

  function paintLive() {
    const chip = $("live"), t = $("live-text");
    if (app.err) { setAttr(chip, "data-state", "offline"); setText(t, "Hub unreachable"); return; }
    if (!app.st) { setAttr(chip, "data-state", "wait"); setText(t, "Connecting"); return; }
    if (document.visibilityState !== "visible") { setAttr(chip, "data-state", "paused"); setText(t, "Paused"); return; }
    setAttr(chip, "data-state", "live");
    setText(t, MOCK ? "Live · mock" : "Live");
  }
  function paintBanner() {
    const b = $("banner");
    if (!app.err) { b.hidden = true; return; }
    b.hidden = false;
    if (!b.firstChild) b.append(icon("plug"), h("b", { class: "bt" }), h("span", { class: "muted bs" }));
    setText(b.querySelector(".bt"), `Hub unreachable: ${app.err}.`);
    setText(b.querySelector(".bs"), app.okAt
      ? `Showing the state of ${fmtClock(app.okAt / 1000)}. Trying again every ${BACKOFF_MS / 1000} s.`
      : `Is \`spokd hub\` running with "web_port" set? Trying again every ${BACKOFF_MS / 1000} s.`);
  }

  function paintTop(st) {
    const chip = $("run-chip");
    if (!chip._b) { chip.textContent = ""; chip._i = h("span", { class: "ri" }); chip._b = h("span"); chip.append(chip._i, chip._b); }
    const r = st.run;
    let txt;
    if (r.stopped) { setIcon(chip._i, "stop"); txt = `Stopped · ${r.left} waiting`; }
    else if (runActive(st)) { setIcon(chip._i, "play"); txt = `${r.kinds.join(", ") || "run"} · ${r.done} done · ${r.failed} failed · ${r.left} left`; }
    else { setIcon(chip._i, "idle"); txt = `No run · ${r.done} done${r.failed ? ` · ${r.failed} failed` : ""}`; }
    setText(chip._b, txt);
    setAttr(chip, "aria-label", `Run: ${txt}`);
    $("stop-btn").disabled = r.stopped || (!runActive(st) && !st.macs.some((m) => m.running.length));
  }

  function paintHero(st) {
    const r = st.run, h1 = $("story"), sub = $("story-sub");
    const conn = st.macs.filter((m) => m.connected);
    const places = conn.reduce((a, m) => a + m.places, 0);
    const busy = st.macs.reduce((a, m) => a + m.running.length, 0);
    const next = pickNext(st);
    const parts = [];
    if (r.stopped) {
      parts.push("Stopped. ", h("em", { text: plural(r.left, "job") }), " wait for the next run.");
      setText(sub, "Every program was stopped; nothing is lost. A new run (or a retry) continues them.");
    } else if (!runActive(st)) {
      const ready = conn.filter((m) => m.places > 0 && !m.paused).length;
      parts.push("Nothing runs. ", h("em", { text: plural(ready, "Mac") }), ` ready, ${plural(places, "place")}.`);
      setText(sub, r.done || r.failed ? `Last run: ${r.done} done, ${r.failed} failed.` : "Start a run below, or with spokd run.");
    } else {
      parts.push(`${r.kinds.join(", ") || "Run"}: `, h("em", { text: `${busy} of ${places}` }), " places busy, ");
      if (next) parts.push("next job goes to ", h("em", { text: lab(next.mac) }), ".");
      else if (st.queue_total) parts.push("the next job waits: no Mac may take it now.");
      else parts.push("nothing else waits.");
      const order = byRank(st.macs).map((m) => lab(m.name)).join(" → ");
      setText(sub, `${r.done} done, ${r.failed} failed, ${r.left} left · running for ${fmtDur(st.now - r.since)} · priority ${order}`);
    }
    // the headline is rebuilt only when its words change (it is not focusable)
    const sig = parts.map((p) => (typeof p === "string" ? p : `<${p.textContent}>`)).join("");
    if (h1._sig !== sig) { h1.textContent = ""; h1.append(...parts); h1._sig = sig; }

    const stats = [
      ["done", r.done, "Done"], ["running", r.running, "Running"], ["waiting", r.waiting, "Waiting"],
      ["held", r.held, "Held"], ["failed", r.failed, "Failed"],
    ];
    keyed($("stats"), stats, (x) => x[0], (x) => h("a", { class: "stat", href: `/jobs?state=${x[0]}`, target: "_blank", rel: "noopener" }, h("b", { class: "num" }, h("span", { class: "v" })), h("span", { class: "l" })),
      (el, [k, v, l]) => {
        const bad = k === "failed" && v > 0;
        cls(el, "bad", bad);
        const b = el.querySelector("b");
        const ic = b.querySelector("svg");
        if (bad && !ic) b.prepend(icon("bad")); else if (!bad && ic) ic.remove();
        setText(b.querySelector(".v"), v);
        setText(el.querySelector(".l"), l);
      });
    paintTrend(st);
  }

  /* trend: the last 10 minutes of the run (history.run): running as an area, waiting as a dashed line. */
  function paintTrend(st) {
    const box = $("trend"), pts = st.history.run;
    if (pts.length < 2) { box.hidden = true; return; }
    box.hidden = false;
    if (!box._svg) {
      box._svg = s("svg", { viewBox: "0 0 220 32", preserveAspectRatio: "none", role: "img" });
      box._area = s("path", { class: "spark-area" }); box._run = s("path", { class: "spark-run" }); box._wait = s("path", { class: "spark-wait" });
      box._svg.append(box._area, box._wait, box._run);
      box.append(box._svg, h("span", { class: "key" }, h("i"), "running"), h("span", { class: "key" }, h("i", { class: "w" }), "waiting"));
    }
    const t0 = pts[0][0], t1 = pts[pts.length - 1][0] || t0 + 1;
    const max = Math.max(1, ...pts.map((p) => Math.max(p[1], p[3])));
    const x = (t) => ((t - t0) / Math.max(1, t1 - t0)) * 220, y = (v) => 31 - (v / max) * 29;
    const line = (i) => pts.map((p, k) => `${k ? "L" : "M"}${x(p[0]).toFixed(1)},${y(p[i]).toFixed(1)}`).join("");
    setAttr(box._run, "d", line(3));
    setAttr(box._wait, "d", line(1));
    setAttr(box._area, "d", `${line(3)}L${x(t1).toFixed(1)},32L0,32Z`);
    const last = pts[pts.length - 1];
    setAttr(box._svg, "aria-label", `Last ${fmtDur(t1 - t0)}: running ${last[3]}, waiting ${last[1]}, done ${last[4]}.`);
  }

  // ── alerts ──
  function computeAlerts(st) {
    const out = [];
    const spokes = st.macs.filter((m) => !m.is_hub);
    const anyReady = spokes.some((m) => m.serve.state === "ready");
    for (const m of st.macs) if (m.serve.state === "ready") app.wasReady.add(m.name);
    const seen = (key) => {
      if (!app.idleSince.has(key)) app.idleSince.set(key, app.first ? -Infinity : st.now);
      return st.now - app.idleSince.get(key) >= IDLE_ALERT_S;
    };
    const live = new Set();
    for (const m of st.macs) {
      if (!m.connected) {
        out.push({ key: "away-" + m.name, tone: "warn", icon: "off", lvl: "Mac away", title: `${lab(m.name)} is away since ${m.away_since || "?"}`,
          text: `Its ${plural(m.places, "place")} are out of the run; its jobs went back to the queue. It comes back by itself when it reconnects.`, mac: m.name });
        continue;
      }
      const hotFan = m.fan ? m.thermal >= 2 : m.thermal >= 1;
      if (m.thermal >= 3 || hotFan) {
        out.push({ key: "hot-" + m.name, tone: m.thermal >= 3 ? "bad" : "warn", icon: "flame", lvl: m.thermal >= 3 ? "Thermal critical" : "Thermal",
          title: `${lab(m.name)} is hot: thermal ${m.thermal} (${thermalName(m.thermal)})`,
          text: m.places === 0 ? "It takes no job anyway: 0 places. Heat does not change the queue." : m.fan ? "It takes no new job until it cools down (held from thermal 2)." : "No fan: it takes no new job from thermal 1 until it cools down.",
          mac: m.name, pause: m.places > 0 });
      }
      if (m.pressure >= 4) {
        out.push({ key: "mem-" + m.name, tone: "bad", icon: "mem", lvl: "Memory pressure", title: `${lab(m.name)}: memory pressure critical`,
          text: `${fmtMb(m.mem_free_mb)} free of ${fmtMb(m.mem_total_mb)}. It takes no new job until the pressure drops.`, mac: m.name, pause: m.places > 0 });
      }
      if (!hotFan && m.thermal < 3 && m.pressure < 4 && !m.is_hub && m.places > 0 && !m.paused && m.running.length === 0 && m.holding.length === 0 && st.queue_total > 0 && !st.run.stopped) {
        const key = "idle-" + m.name;
        live.add(key);
        if (seen(key)) out.push({ key, tone: "warn", icon: "idle", lvl: "Spoke idle", title: `${lab(m.name)} is idle while ${plural(st.queue_total, "job")} wait`,
          text: m.held ? `The hub holds it: ${m.held}.` : `${plural(m.free_places, "free place")}, no hold reported. If it lasts, check the spoke.`, mac: m.name });
      }
      if (!m.is_hub && m.serve.state !== "ready" && (app.wasReady.has(m.name) || anyReady)) {
        const starting = m.serve.state === "starting";
        out.push({ key: "serve-" + m.name, tone: starting ? "info" : "bad", icon: "page", lvl: "Page service",
          title: starting ? `${lab(m.name)} page service is starting` : `${lab(m.name)} page service is down`,
          text: starting ? "Connected, no page link ready yet. Pages go to the other spokes meanwhile." : "It gets no page request; the relay sends them to the other spokes or the hub.", mac: m.name });
      }
    }
    for (const k of [...app.idleSince.keys()]) if (!live.has(k)) app.idleSince.delete(k);
    if (st.queue_total > 0 && !st.run.stopped && !st.macs.some((m) => m.connected && !m.paused && m.places > 0)) {
      out.unshift({ key: "nobody", tone: "bad", icon: "bad", lvl: "Work blocked", title: `No Mac may take work: ${plural(st.queue_total, "job")} wait`,
        text: "Every Mac with places is paused or away. Resume one to continue." });
    }
    if (st.run.stopped) out.push({ key: "stopped", tone: "info", icon: "stop", lvl: "Stopped", title: "The run is stopped",
      text: `${plural(st.run.left, "job")} wait. A new run or a retry continues them.`, run: true });
    if (st.action && st.action.state === "error" && st.action.seq > (app.dismissed || 0)) {
      out.push({ key: "action", tone: "bad", icon: "bad", lvl: `${st.action.what} failed`, title: st.action.message || "The action failed", text: `At ${fmtClock(st.action.ended || st.action.started)}.`, dismiss: st.action.seq });
    }
    const order = { bad: 0, warn: 1, info: 2 };
    return out.sort((a, b) => order[a.tone] - order[b.tone]);
  }
  function paintAlerts(st) {
    const list = computeAlerts(st);
    const macBy = new Map(st.macs.map((m) => [m.name, m]));
    keyed($("alerts"), list, (a) => a.key,
      () => h("article", { class: app.first ? "alert" : "alert enter" }, h("span", { class: "lvl" }), h("h3", null, h("span", { class: "tt" })), h("p"), h("div", { class: "acts" })),
      (el, a) => {
        setAttr(el, "data-tone", a.tone);
        setText(el.querySelector(".lvl"), a.lvl);
        const h3 = el.querySelector("h3");
        setIcon(h3, a.icon);
        setText(h3.querySelector(".tt"), a.title);
        setText(el.querySelector("p"), a.text);
        const acts = [];
        if (a.mac) acts.push({ k: "show", label: `Show ${lab(a.mac)}`, icon: "arrow", cl: "sm ghost", go: () => focusMac(a.mac) });
        if (a.pause && macBy.get(a.mac)) {
          const p = macBy.get(a.mac).paused;
          acts.push({ k: "pause", label: p ? `Resume ${lab(a.mac)}` : `Pause ${lab(a.mac)}`, icon: p ? "play" : "pause", cl: "sm", go: () => setPaused(a.mac, !p) });
        }
        if (a.run) acts.push({ k: "run", label: "Go to Run", icon: "play", cl: "sm", go: () => focusRun() });
        if (a.dismiss) acts.push({ k: "dismiss", label: "Dismiss", icon: "ok", cl: "sm ghost", go: () => { app.dismissed = a.dismiss; render(); } });
        keyed(el.querySelector(".acts"), acts, (x) => x.k, (x) => { const b = btn(x.label, x.icon, x.cl); b.addEventListener("click", () => b._go()); return b; },
          (b, x) => { b._go = x.go; setBtnLabel(b, x.label); setIcon(b, x.icon); });
      });
  }

  // ── 1. queue ──
  function paintQueue(st) {
    const box = $("queue");
    setText($("q-count"), st.queue_total ? plural(st.queue_total, "job") : "empty");
    if (!box._lanes) {
      box._empty = h("div", { class: "empty" }, icon("inbox"), h("b", { class: "et" }), h("span", { class: "es" }));
      box._firstT = h("div", { class: "lane" }, icon("first"), h("span"));
      box._firstL = h("div", { class: "jobs" });
      box._restT = h("div", { class: "lane" }, icon("down"), h("span"));
      box._restL = h("div", { class: "jobs" });
      box._more = h("div", { class: "more" });
      box._lanes = true;
      box.append(box._empty, box._firstT, box._firstL, box._restT, box._restL, box._more);
    }
    const q = st.queue, shown = q.slice(0, QUEUE_SHOWN);
    box._empty.hidden = q.length > 0;
    if (!q.length) {
      setText(box._empty.querySelector(".et"), st.run.stopped ? "Stopped" : "Nothing waits");
      setText(box._empty.querySelector(".es"), st.run.stopped ? "Jobs wait for the next run." : runActive(st) ? "Every job is given; the Macs finish them." : "Start a run from the Run panel.");
    }
    const firsts = shown.filter((j) => j.first), rest = shown.filter((j) => !j.first);
    const allFirst = q.filter((j) => j.first).length;
    box._firstT.hidden = box._firstL.hidden = !firsts.length;
    setText(box._firstT.querySelector("span"), `Ahead of the queue (--first) · ${allFirst}${st.queue_total > q.length ? "+" : ""}`);
    box._restT.hidden = box._restL.hidden = !rest.length;
    setText(box._restT.querySelector("span"), "Then the longest first, unknown first");
    const head = q[0];
    const job = (j) => h("div", { class: "job" }, h("span", { class: "id" }), h("span", { class: "tg" }), h("span", { class: "meta" }), h("span", { class: "why" }));
    const upd = (el, j) => {
      const isNext = j === head;
      cls(el, "next", isNext);
      setText(el.querySelector(".id"), j.id);
      setAttr(el.querySelector(".id"), "title", j.id);
      const tg = el.querySelector(".tg");
      const want = isNext ? "next" : j.hub_only ? "hub only" : "";
      if (tg._w !== want) {
        tg.textContent = "";
        if (isNext) tg.append(h("span", { class: "mk", text: "Next" }));
        else if (j.hub_only) tg.append(tag("warn", "hub only", "hub", true));
        tg._w = want;
      }
      setText(el.querySelector(".meta"), `${j.kind} · ${j.usual_s ? `usually ${fmtDur(j.usual_s)}` : "new: time unknown"} · ${j.peak_mb ? `peak ${fmtMb(j.peak_mb)}` : "1 GB (not measured)"}`);
      const why = el.querySelector(".why");
      why.hidden = !j.why;
      setText(why, j.why ? `failed on a spoke: ${j.why}` : "");
    };
    keyed(box._firstL, firsts, (j) => j.id, job, upd);
    keyed(box._restL, rest, (j) => j.id, job, upd);
    const more = st.queue_total - shown.length;
    box._more.hidden = more <= 0;
    setText(box._more, `+ ${plural(more, "more job")}`);
  }

  // ── 2. scheduler: the walk of the next job down the priority list ──
  function paintSched(st, next) {
    const box = $("sched");
    if (!box._walk) {
      box._who = h("div", { class: "who" }, h("b", { text: "hub" }), tag("accent", "scheduler", "hub"));
      box._now = h("div", { class: "job-now" }, h("span", { class: "lbl", text: "Next job" }), h("span", { class: "mono" }), h("span", { class: "sub" }));
      box._walk = h("ol", { class: "walk", "aria-label": "Macs in priority order" });
      box._verdict = h("div", { class: "verdict", role: "status" }, icon("arrow"), h("span"));
      box.append(box._who, box._now, box._walk, box._verdict);
    }
    const head = st.queue[0];
    const hubName = (st.macs.find((m) => m.is_hub) || { name: "hub" }).name;
    setText(box._who.querySelector("b"), lab(hubName));
    setText($("sched-title"), `${lab(hubName)} decides`);
    setText(box._now.querySelector(".lbl"), head ? "Next job" : "No job waits");
    setText(box._now.querySelector(".mono"), head ? head.id : "—");
    setText(box._now.querySelector(".sub"), head
      ? `${head.kind} · needs ${head.peak_mb ? `${fmtMb(head.peak_mb)} (last peak)` : "1 GB (never measured)"}${head.hub_only ? " · hub only" : ""}`
      : "The walk below says who would take one.");
    const order = byRank(st.macs);
    keyed(box._walk, order, (m) => m.name,
      () => h("li", null, h("span", { class: "dot" }), h("div", null, h("div", { class: "row" }, h("b"), h("span")), h("div", { class: "say" }, tag("off", "")))),
      (li, m, i) => {
        const win = next && next.mac === m.name;
        let state, tone, word, ic;
        if (win) { state = "win"; tone = "accent"; word = !head ? "would take the next one" : next.stall ? "takes it: an idle Mac may always take one" : "takes it: free place, no hold"; ic = "ok"; }
        else if (!m.connected) { state = "off"; tone = "off"; word = `away since ${m.away_since || "?"}`; ic = "off"; }
        else if (m.paused) { state = "off"; tone = "info"; word = "paused"; ic = "pause"; }
        else if (m.places === 0) { state = "off"; tone = "off"; word = "0 places: takes none"; ic = "hub"; }
        else if (m.held) { state = "held"; tone = "warn"; word = m.held; ic = "pause"; }
        else if (m.free_places <= 0) { state = ""; tone = "off"; word = "no free place"; ic = "idle"; }
        else { state = ""; tone = "ok"; word = head ? "may take one" : "would take one"; ic = "ok"; }
        li.className = state;
        const dot = li.querySelector(".dot");
        const dotWant = state === "win" ? "i:ok" : state === "held" ? "i:pause" : state === "off" ? "i:off" : `n:${i + 1}`;
        if (dot._w !== dotWant) { dot.textContent = ""; dot.append(dotWant.startsWith("i:") ? icon(dotWant.slice(2)) : String(i + 1)); dot._w = dotWant; }
        setText(li.querySelector(".row b"), lab(m.name));
        setText(li.querySelector(".row span"), `priority ${i + 1}${m.places ? ` · ${m.free_places} of ${m.places} free` : ""}`);
        setTag(li.querySelector(".tag"), tone, word, ic);
      });
    let v;
    if (next && head) v = [`Goes to `, h("b", { text: lab(next.mac) }), next.stall ? ": nothing runs, so the first free Mac takes it." : "."];
    else if (head) v = [st.run.stopped ? "Stopped: nothing is given until the next run." : "Waits: no Mac may take it now. It goes as soon as a place frees or a hold ends."];
    else v = [runActive(st) ? "Nothing waits; the Macs finish what they hold." : "Idle."];
    const span = box._verdict.querySelector("span");
    const sig = v.map((x) => (typeof x === "string" ? x : `<${x.textContent}>`)).join("");
    if (span._sig !== sig) { span.textContent = ""; span.append(...v); span._sig = sig; }
  }

  // ── 3. Mac cards ──
  function makeMac(m) {
    const el = h("article", { class: "card mac", tabindex: "-1" });
    el._name = h("b"); el._meta = h("span");
    el._tags = h("div", { class: "tags" });
    el._status = tag("off", ""); el._rank = tag("off", "", "up", true);
    el._tags.append(el._rank, el._status);
    el._why = h("p", { class: "why" });
    el._slots = h("div", { class: "slots", role: "img" });
    el._runs = h("ul", { class: "runs", "aria-label": "Jobs on this Mac" });
    const g = (label) => { const lb = h("b"); const d = h("div", { class: "g" }, h("div", { class: "gl" }, h("span", { text: label }), lb)); d._b = lb; return d; };
    el._gLoad = g("Load / cores"); el._mLoad = h("div", { class: "meter" }, h("i")); el._gLoad.append(el._mLoad);
    el._gMem = g("Memory free"); el._mMem = h("div", { class: "meter" }, h("i")); el._gMem.append(el._mMem);
    el._gTh = g("Thermal"); el._pips = h("div", { class: "pips", "aria-hidden": "true" }, h("i"), h("i"), h("i")); el._gTh.append(el._pips);
    el._gauges = h("div", { class: "gauges" }, el._gLoad, el._gMem, el._gTh);
    el._body = h("div", { class: "mac-body" }, el._slots, el._runs, el._gauges);
    el._facts = h("div", { class: "facts" });
    el._fan = h("span", { class: "fact" }, h("span", { class: "x" }));
    el._press = h("span", { class: "fact" }, icon("mem"), h("span", { class: "x" }));
    el._gap = h("span", { class: "fact num" });
    el._serve = h("span", { class: "fact" }, icon("page"), h("span", { class: "x", text: "pages" }), tag("off", "", null, true));
    el._spark = s("svg", { class: "mac-spark", viewBox: "0 0 72 20", preserveAspectRatio: "none", role: "img" });
    el._sparkP = s("path", { class: "spark-run" }); el._spark.append(el._sparkP);
    el._facts.append(el._fan, el._press, el._gap, el._serve, el._spark);
    el._pause = btn("Pause", "pause", "sm", { "aria-pressed": "false" });
    el._pause.addEventListener("click", () => { const p = el._pause.getAttribute("aria-pressed") === "true"; setPaused(el.dataset.mac, !p); });
    el.append(
      h("div", { class: "mac-h" }, h("div", { class: "nm" }, el._name, el._meta), el._tags),
      el._why, el._body, h("div", { class: "mac-f" }, el._facts, el._pause));
    el.dataset.mac = m.name;
    return el;
  }
  function updateMac(el, m, st, next) {
    const status = macStatus(st, m);
    cls(el, "away", !m.connected);
    cls(el, "next", !!next && next.mac === m.name && st.queue_total > 0);
    setAttr(el, "aria-label", `${lab(m.name)}: ${status.word}. ${status.why}`);
    if (el._name.firstChild == null || el._name.firstChild.textContent !== lab(m.name)) { el._name.textContent = lab(m.name); }
    setText(el._meta, [m.is_hub ? "hub" : "spoke", m.cores ? `${m.cores} cores` : "", m.mem_total_mb ? fmtMb(m.mem_total_mb) : "", `${plural(m.places, "place")}`].filter(Boolean).join(" · "));
    setTag(el._status, status.tone, status.word, status.icon);
    setTag(el._rank, "off", `#${m.rank + 1}`, "up");
    setAttr(el._rank, "title", "Priority rank (lower goes first)");
    setText(el._why, status.why);
    cls(el._why, "held", status.tone === "warn");

    // places: running jobs first (progress ring, ~NN % or new), then held-behind jobs, then empty slots
    const slots = [];
    m.running.forEach((j) => slots.push({ k: "r:" + j.id, j, kind: "run" }));
    m.holding.forEach((id) => slots.push({ k: "h:" + id, id, kind: "hold" }));
    for (let i = slots.length; i < m.places; i++) slots.push({ k: "e:" + i, kind: "empty" });
    keyed(el._slots, slots, (x) => x.k, (x) => {
      const d = h("div", { class: "slot" }, h("span", { class: "k" }));
      if (x.kind === "run" && !app.first && !app.seenJobs.has(x.j.id) && !reduceMotion.matches) d.classList.add("enter");
      return d;
    }, (d, x) => {
      const k = d.querySelector(".k");
      if (x.kind === "run") {
        const p = pctOf(x.j);
        d.className = "slot on" + (p == null ? " new" : "") + (d.classList.contains("enter") ? " enter" : "");
        setVar(d, "--p", p == null ? 0 : Math.min(1, p / 100).toFixed(3));
        setText(k, p == null ? "new" : Math.min(p, 999));
        setAttr(d, "title", `${x.j.id} · ${fmtDur(x.j.seconds)} · ${p == null ? "new" : `~${p} %`}`);
      } else if (x.kind === "hold") {
        d.className = "slot hold"; setText(k, "next"); setAttr(d, "title", `${x.id}: given, starts when a place frees`);
      } else { d.className = "slot"; setText(k, ""); setAttr(d, "title", "free place"); }
    });
    setAttr(el._slots, "aria-label", `${m.running.length} of ${m.places} places busy${m.holding.length ? `, ${m.holding.length} held behind` : ""}`);
    el._slots.hidden = m.places === 0;

    const rows = [...m.running.map((j) => ({ k: "r:" + j.id, j })), ...m.holding.map((id) => ({ k: "h:" + id, id }))];
    keyed(el._runs, rows, (x) => x.k, () => h("li", { class: "run" }, h("span", { class: "id" }), h("span", { class: "tm" }), h("span", { class: "ln" })), (li, x) => {
      if (x.j) {
        const p = pctOf(x.j);
        setText(li.querySelector(".id"), x.j.id);
        setAttr(li.querySelector(".id"), "title", `${x.j.id} (${x.j.kind || "?"})`);
        setText(li.querySelector(".tm"), `${fmtDur(x.j.seconds)} · ${p == null ? "new" : `~${p} %`}${x.j.mb ? ` · ${fmtMb(x.j.mb)}` : ""}`);
        setText(li.querySelector(".ln"), x.j.line || "…");
        cls(li, "holding", false);
      } else {
        setText(li.querySelector(".id"), x.id);
        setText(li.querySelector(".tm"), "held behind");
        setText(li.querySelector(".ln"), "given, starts when a place frees");
        cls(li, "holding", true);
      }
    });

    // gauges (numbers always shown next to the bar)
    const cores = m.cores || 1;
    const lp = Math.min(1, m.load / cores);
    setText(el._gLoad._b, m.connected ? `${m.load.toFixed(1)} / ${m.cores || "?"}` : "—");
    setAttr(el._mLoad, "data-tone", m.cores && m.load > m.cores ? "bad" : lp > 0.85 ? "warn" : null);
    setVar(el._mLoad.firstChild, "width", `${(m.connected ? lp : 0) * 100}%`);
    const mp = m.mem_total_mb ? 1 - m.mem_free_mb / m.mem_total_mb : 0;
    setText(el._gMem._b, m.mem_total_mb ? `${fmtMb(m.mem_free_mb)} · ${PRESSURE[m.pressure] || "?"}` : "—");
    setAttr(el._mMem, "data-tone", m.pressure >= 4 ? "bad" : m.pressure >= 2 ? "warn" : null);
    setVar(el._mMem.firstChild, "width", `${Math.max(0, Math.min(1, mp)) * 100}%`);
    setText(el._gTh._b, m.connected ? `${m.thermal} ${thermalName(m.thermal)}` : "—");
    const hot = m.fan ? m.thermal >= 2 : m.thermal >= 1;
    setAttr(el._pips, "data-tone", m.thermal >= 3 ? "bad" : hot ? "warn" : null);
    [...el._pips.children].forEach((p, i) => cls(p, "on", m.connected && m.thermal >= i + 1));
    el._gauges.hidden = !m.connected;

    setIcon(el._fan, m.fan ? "fan" : "nofan");
    setText(el._fan.querySelector(".x"), m.fan ? "fan" : "no fan");
    setText(el._press.querySelector(".x"), `pressure ${PRESSURE[m.pressure] || "?"}`);
    el._press.hidden = !m.connected;
    setText(el._gap, m.connected && !m.is_hub ? `gap ${m.gap_s.toFixed(1)} s` : "");
    el._gap.hidden = !m.connected || m.is_hub;
    el._serve.hidden = m.is_hub;
    const sv = m.serve;
    setTag(el._serve.querySelector(".tag"), sv.state === "ready" ? "ok" : sv.state === "starting" ? "info" : "off",
      sv.state === "ready" ? `ready · ${sv.ready_links} links${sv.busy ? ` · ${sv.busy} busy` : ""}` : sv.state === "starting" ? "starting" : "none");
    // load sparkline (history.macs)
    const hist = (st.history.macs && st.history.macs[m.name]) || [];
    el._spark.style.display = hist.length > 1 ? "" : "none";
    if (hist.length > 1) {
      const t0 = hist[0][0], t1 = hist[hist.length - 1][0], max = Math.max(cores, ...hist.map((p) => p[1]));
      setAttr(el._sparkP, "d", hist.map((p, i) => `${i ? "L" : "M"}${(((p[0] - t0) / Math.max(1, t1 - t0)) * 72).toFixed(1)},${(19 - (p[1] / max) * 18).toFixed(1)}`).join(""));
      setAttr(el._spark, "aria-label", `Load over the last ${fmtDur(t1 - t0)}: now ${hist[hist.length - 1][1].toFixed(1)}`);
    }
    el._pause.hidden = m.places === 0;
    setAttr(el._pause, "aria-pressed", m.paused ? "true" : "false");
    setBtnLabel(el._pause, m.paused ? "Resume" : "Pause");
    setIcon(el._pause, m.paused ? "play" : "pause");
    setAttr(el._pause, "aria-label", `${m.paused ? "Resume" : "Pause"} ${lab(m.name)}`);
    el.dataset.mac = m.name;
  }
  function paintMacs(st, next) {
    const conn = st.macs.filter((m) => m.connected);
    const busy = st.macs.reduce((a, m) => a + m.running.length, 0);
    setText($("cap"), `${busy} / ${conn.reduce((a, m) => a + m.places, 0)} places busy · ${conn.length} of ${plural(st.macs.length, "Mac")} here`);
    keyed($("macs"), st.macs, (m) => m.name, makeMac, (el, m) => updateMac(el, m, st, next));
  }
  function focusMac(name) {
    const el = [...$("macs").children].find((c) => c.dataset.mac === name);
    if (!el) return;
    el.scrollIntoView({ behavior: reduceMotion.matches ? "auto" : "smooth", block: "center" });
    el.focus({ preventScroll: true });
  }

  /* links: curves queue → hub → each Mac (wide screens only). Purple and moving for a Mac that works or takes the next job,
     amber and still for a held one, grey for away / paused / no places. Paths are kept and their d updated. */
  function drawLinks(st, next) {
    const svg = $("links");
    if (!wide.matches) return;
    const stage = $("stage").getBoundingClientRect();
    const q = $("queue").getBoundingClientRect(), a = $("sched").getBoundingClientRect();
    if (!q.width || !a.width) return;
    const X = (v) => (v - stage.left).toFixed(1), Y = (v) => (v - stage.top).toFixed(1);
    const items = [{ k: "q", d: (() => { const x0 = q.right, y0 = q.top + 44, x1 = a.left, y1 = a.top + 60; return `M${X(x0)},${Y(y0)} C${X(x0 + 24)},${Y(y0)} ${X(x1 - 24)},${Y(y1)} ${X(x1)},${Y(y1)}`; })(),
      c: st.queue_total && !st.run.stopped ? "" : "quiet" }];
    const x0 = a.right, y0 = a.top + 60;
    for (const card of $("macs").children) {
      const r = card.getBoundingClientRect(), m = st.macs.find((x) => x.name === card.dataset.mac);
      if (!m) continue;
      const x1 = r.left, y1 = r.top + 28;
      const c = !m.connected || m.paused || m.places === 0 ? "off" : m.held && m.held !== "paused" ? "held" : m.running.length || (next && next.mac === m.name) ? "" : "quiet";
      items.push({ k: m.name, d: `M${X(x0)},${Y(y0)} C${X(x0 + 32)},${Y(y0)} ${X(x1 - 32)},${Y(y1)} ${X(x1)},${Y(y1)}`, c, end: [X(x1), Y(y1)] });
    }
    keyed(svg, items, (x) => x.k, () => { const g = s("g"); g.append(s("path", { class: "base" }), s("path", { class: "flow" }), s("circle", { class: "end", r: 3 })); return g; },
      (g, x) => {
        const [b, f, e] = g.children;
        setAttr(b, "d", x.d); setAttr(f, "d", x.d); setAttr(f, "class", `flow ${x.c}`.trim());
        if (x.end) { setAttr(e, "cx", x.end[0]); setAttr(e, "cy", x.end[1]); setAttr(e, "class", x.c === "" ? "end on" : "end"); e.style.display = ""; }
        else e.style.display = "none";
      });
  }
  window.addEventListener("resize", () => { if (app.st) drawLinks(app.st, pickNext(app.st)); });

  // ── failures ──
  function paintFails(st) {
    const jobs = st.failures.filter((f) => f.stage === "job");
    setText($("fails-note"), st.failures.length
      ? `${plural(jobs.length, "job")} failed in this run${st.failures.length > jobs.length ? `, ${st.failures.length - jobs.length} after-step failed` : ""}. A retry gives a job one more try (an after-step is not retried: its job is done).`
      : "No failure in this run.");
    const all = $("retry-all");
    all.disabled = !jobs.length || busyAction(st);
    setBtnLabel(all, jobs.length > 1 ? `Retry all ${jobs.length}` : "Retry");
    setAttr(all, "aria-label", jobs.length ? `Retry ${plural(jobs.length, "failed job")}` : "Retry: nothing to retry");
    const shown = st.failures.slice(0, FAILS_SHOWN);
    keyed($("fails"), shown, (f) => `${f.stage}:${f.id}`, (f) => {
      const li = h("li", { class: "fail" }, h("div", { class: "head" }, tag("bad", ""), h("span", { class: "id" }), h("span", { class: "meta" })), h("span", { class: "act" }), h("div", { class: "why" }));
      const b = btn("Retry", "retry", "sm ghost");
      b.addEventListener("click", () => retry([li._id]));
      li.querySelector(".act").append(b);
      li._btn = b;
      return li;
    }, (li, f) => {
      li._id = f.id;
      cls(li, "after", f.stage === "after");
      setTag(li.querySelector(".tag"), f.stage === "job" ? "bad" : "warn", f.stage === "job" ? "failed" : "after-step", f.stage === "job" ? "bad" : "warn");
      setText(li.querySelector(".id"), f.id);
      setText(li.querySelector(".meta"), `${f.kind || "after"} · on ${f.mac}`);
      setText(li.querySelector(".why"), f.why || "no reason given");
      li._btn.hidden = f.stage !== "job";
      li._btn.disabled = busyAction(st);
      setAttr(li._btn, "aria-label", `Retry ${f.id}`);
    });
  }
  $("retry-all").addEventListener("click", () => retry([]));

  // ── controls ──
  const busyAction = (st) => !!st.action && (st.action.state === "queued" || st.action.state === "running");
  function paintControls(st) {
    // kinds (the select keeps the user's choice)
    const sel = $("kind");
    const names = st.kinds.map((k) => k.name);
    if (sel._sig !== names.join("|")) {
      const keep = sel.value;
      sel.textContent = "";
      for (const n of names) sel.append(h("option", { value: n, text: n }));
      if (names.includes(keep)) sel.value = keep;
      else if (names.includes(st.run.kinds[0])) sel.value = st.run.kinds[0]; // first fill: the current run's kind
      sel._sig = names.join("|");
      if (!names.length) sel.append(h("option", { value: "", text: "no kind in spokd.json" }));
    }
    paintIdsHint(st);
    const busy = busyAction(st);
    $("run-btn").disabled = busy || !names.length;
    setBtnLabel($("run-btn"), busy ? "Working…" : "Run");

    // last slow action
    const line = $("action");
    const a = st.action;
    if (!line._t) { line._t = tag("off", ""); line._m = h("span"); line.append(line._t, line._m); }
    if (!a) { line.hidden = true; }
    else {
      line.hidden = false;
      const tone = { queued: "info", running: "accent", ok: "ok", error: "bad" }[a.state] || "off";
      setTag(line._t, tone, `${a.what} · ${a.state}`, a.state === "ok" ? "ok" : a.state === "error" ? "bad" : a.state === "running" ? "play" : "idle");
      const when = a.ended ? `ended ${fmtClock(a.ended)}` : `since ${fmtClock(a.started)}`;
      setText(line._m, `${a.message ? a.message + " · " : ""}${when}`);
      const sp = line.querySelector(".spin");
      if (busyAction(st) && !sp) line.prepend(h("span", { class: "spin", "aria-hidden": "true" }));
      else if (!busyAction(st) && sp) sp.remove();
      // toast when the action we started ends
      if (a.seq !== app.seenSeq && (a.state === "ok" || a.state === "error")) {
        if (app.pendingSeq && a.seq >= app.pendingSeq) { toast(a.state === "ok" ? "ok" : "bad", `${a.what}: ${a.message || a.state}`, MOCK ? "mock" : ""); app.pendingSeq = 0; }
        app.seenSeq = a.seq;
      }
    }
    paintPrio(st);
    const note = $("mem-note");
    if (!note.firstChild) note.append(icon("info"), h("span"));
    setText(note.querySelector("span"), st.memory_only_note);
  }
  function paintIdsHint(st) {
    const k = st.kinds.find((x) => x.name === $("kind").value);
    setText($("ids-hint"), k && k.has_list ? "· optional: empty = the kind's whole list" : "· required for this kind");
  }

  function parseIds(text) { return text.split(/[\s,]+/).map((x) => x.trim()).filter(Boolean); }
  function checkIds(ids) {
    if (ids.length > 1000) return "At most 1000 ids.";
    const bad = ids.find((id) => id.length > 128 || !ID_RE.test(id));
    return bad ? `"${bad.slice(0, 40)}" is not a valid id (letters, digits, - _ . ; not starting with -).` : "";
  }
  $("kind").addEventListener("change", () => { if (app.st) paintIdsHint(app.st); });
  $("ids").addEventListener("input", () => { setAttr($("ids"), "aria-invalid", null); formMsg(""); });
  function formMsg(t, bad) { const p = $("run-msg"); setText(p, t); cls(p, "bad", !!bad); }
  $("run-form").addEventListener("submit", async (e) => {
    e.preventDefault();
    const st = app.st;
    if (!st) return;
    const kind = $("kind").value, ids = parseIds($("ids").value), first = $("first").checked;
    const k = st.kinds.find((x) => x.name === kind);
    if (!k) { formMsg("Choose a kind.", true); return; }
    const err = checkIds(ids) || (!ids.length && !k.has_list ? `The kind ${kind} has no list: give at least one id.` : "");
    if (err) { setAttr($("ids"), "aria-invalid", "true"); formMsg(err, true); $("ids").focus(); return; }
    try {
      const body = { kind, first };
      if (ids.length) body.ids = ids;
      const d = await post("/api/run", body);
      app.pendingSeq = d.seq || 0;
      formMsg(`Sent: ${ids.length ? plural(ids.length, "id") : "the whole list"} of ${kind}${first ? ", first" : ""}. The hub builds, then adds the jobs.${MOCK ? " (mock)" : ""}`);
      $("ids").value = "";
      refreshSoon();
    } catch (x) { formMsg(x.message, true); }
  });
  async function retry(ids) {
    try {
      const d = await post("/api/retry", ids.length ? { ids } : {});
      app.pendingSeq = d.seq || 0;
      toast("info", ids.length ? `Retry ${ids[0]} sent` : "Retry of every failed job sent", MOCK ? "mock" : "When nothing else runs, this starts a new run: the counts start at 0.");
      refreshSoon();
    } catch (x) { toast("bad", x.message); }
  }
  async function setPaused(mac, paused) {
    try {
      await post("/api/pause", { mac, paused });
      toast("ok", paused ? `${lab(mac)} paused: it takes no new job` : `${lab(mac)} resumed`, MOCK ? "mock" : "Kept in memory only: a hub restart resets it.");
      refreshSoon();
    } catch (x) { toast("bad", x.message); }
  }

  // priority editor: a local draft until saved; the poll never overwrites a draft
  function prioNames(st) {
    const base = app.prioDraft || byRank(st.macs).map((m) => m.name);
    const extra = st.priority.filter((n) => !base.includes(n));
    return [...base, ...extra];
  }
  function paintPrio(st) {
    const names = prioNames(st);
    const live = byRank(st.macs).map((m) => m.name);
    const macBy = new Map(st.macs.map((m) => [m.name, m]));
    keyed($("prio"), names, (n) => n, (n) => {
      const li = h("li", null, h("span", { class: "n" }), h("span", { class: "who" }, h("span", { class: "nm" }), h("span", { class: "tg" })), h("span", { class: "mv" }));
      const up = btn("", "up", "sm ghost icon"), dn = btn("", "down", "sm ghost icon");
      up.addEventListener("click", () => movePrio(li._n, -1)); dn.addEventListener("click", () => movePrio(li._n, +1));
      li.querySelector(".mv").append(up, dn);
      li._up = up; li._dn = dn;
      return li;
    }, (li, n, i) => {
      li._n = n;
      setText(li.querySelector(".n"), i + 1);
      setText(li.querySelector(".nm"), lab(n));
      const m = macBy.get(n);
      const tg = li.querySelector(".tg");
      const want = !m ? "unknown" : !m.connected ? "away" : m.paused ? "paused" : m.is_hub ? "hub" : "";
      if (tg._w !== want) { tg.textContent = ""; if (want) tg.append(tag(want === "paused" ? "info" : want === "hub" ? "accent" : "off", want, null, true)); tg._w = want; }
      cls(li, "moved", !!app.prioDraft && live[i] !== n);
      li._up.disabled = i === 0; li._dn.disabled = i === names.length - 1;
      setAttr(li._up, "aria-label", `Move ${lab(n)} up`); setAttr(li._dn, "aria-label", `Move ${lab(n)} down`);
    });
    const dirty = !!app.prioDraft && app.prioDraft.join() !== live.join();
    $("prio-save").disabled = !dirty;
    $("prio-undo").disabled = !app.prioDraft;
    $("prio-config").disabled = st.priority.join() === st.priority_config.join() && !app.prioDraft;
  }
  function movePrio(n, d) {
    const st = app.st; if (!st) return;
    const arr = prioNames(st).slice(), i = arr.indexOf(n), j = i + d;
    if (i < 0 || j < 0 || j >= arr.length) return;
    [arr[i], arr[j]] = [arr[j], arr[i]];
    app.prioDraft = arr;
    paintPrio(st);
    // keep the keyboard on the moved row's same button
    const li = [...$("prio").children].find((x) => x._n === n);
    if (li) { const b = d < 0 ? li._up : li._dn; (b.disabled ? (d < 0 ? li._dn : li._up) : b).focus(); }
  }
  async function savePrio(list) {
    try {
      const d = await post("/api/priority", { priority: list });
      app.prioDraft = null;
      toast("ok", `Priority: ${(d.priority || list).map(lab).join(" → ") || "spokes by name, then the hub"}`, MOCK ? "mock" : "Kept in memory only: a hub restart returns to spokd.json.");
      refreshSoon();
    } catch (x) { toast("bad", x.message); }
  }
  $("prio-save").addEventListener("click", () => { if (app.prioDraft) savePrio(app.prioDraft); });
  $("prio-undo").addEventListener("click", () => { app.prioDraft = null; if (app.st) paintPrio(app.st); });
  $("prio-config").addEventListener("click", () => { if (app.st) savePrio(app.st.priority_config.slice()); });

  // stop: confirm first (native dialog: focus trap and Escape for free)
  const dlg = $("confirm-stop");
  $("stop-btn").append(icon("stop"), h("span", { class: "bl", text: "Stop" }));
  $("stop-btn").setAttribute("aria-haspopup", "dialog");
  $("stop-btn").addEventListener("click", () => { dlg.returnValue = ""; dlg.showModal(); $("cs-cancel").focus(); });
  dlg.addEventListener("close", async () => {
    $("stop-btn").focus();
    if (dlg.returnValue !== "stop") return;
    try { await post("/api/stop", {}); toast("ok", "Stopped: every program on every Mac", MOCK ? "mock" : "The jobs wait; the next run continues them."); refreshSoon(); }
    catch (x) { toast("bad", x.message); }
  });
  $("run-jump").append(icon("play"), h("span", { class: "bl", text: "Run" }));
  $("run-jump").addEventListener("click", focusRun);
  function focusRun() {
    $("controls").scrollIntoView({ behavior: reduceMotion.matches ? "auto" : "smooth", block: "start" });
    $("kind").focus({ preventScroll: true });
  }
  $("run-btn").append(icon("play"), h("span", { class: "bl", text: "Run" }));
  $("retry-all").append(icon("retry"), h("span", { class: "bl", text: "Retry" }));

  function paintFoot(st) {
    const f = $("foot");
    if (!f._a) { f._a = h("span"); f._b = h("span"); f.append(f._a, f._b); }
    setText(f._a, `Hub up since ${fmtClock(st.hub_started)} · ${fmtDur(st.now - st.hub_started)} · web v${st.web_version}`);
    setText(f._b, `Updated ${fmtClock(st.now)} · every ${POLL_MS / 1000} s while this tab is open`);
  }

  function toast(tone, msg, small) {
    const host = $("toasts");
    const t = h("div", { class: "toast", "data-tone": tone }, icon(tone === "ok" ? "ok" : tone === "bad" ? "bad" : "info"), h("div", null, h("span", { text: msg }), small ? h("small", { text: small }) : null));
    host.append(t);
    while (host.children.length > 3) host.firstElementChild.remove();
    setTimeout(() => { t.classList.add("out"); setTimeout(() => t.remove(), 260); }, tone === "bad" ? 8000 : 5000);
  }

  // top bar: translucent once the page scrolls under it
  const top = $("top");
  window.addEventListener("scroll", () => cls(top, "scrolled", window.scrollY > 4), { passive: true });

  // ───────────────────────── Mock (exact /api/state shape, § 5.1) ─────────────────────────
  const Mock = (() => {
    if (!MOCK) return null;
    const SCEN = [
      { key: "balanced", label: "Balanced" }, { key: "overloaded", label: "Hub overloaded" }, { key: "away", label: "Mac away" },
      { key: "hot", label: "Hot / paused" }, { key: "idle", label: "Idle" },
    ];
    const IDS = ["scalper-v3", "opening-fade", "volume-spike", "regime-exits", "gap-fill", "harmonic-entry", "noise-area-momentum", "stop-and-reverse",
      "same-half-hour", "day-filter", "orb-15", "vwap-revert", "trend-pullback", "inside-bar", "atr-breakout", "rsi-2", "momentum-12", "pairs-qqq-spy",
      "close-auction", "first-hour-high", "regime-exits-b", "opening-fade-2", "volume-spike-gml5.4", "breadth-gate", "half-day-drift", "late-day-fade",
      "news-gap", "overnight-hold", "sector-rotation", "squeeze-break", "triple-top", "weekly-pivot", "range-expansion", "mean-revert-5m"];
    const LINES = ["loading IWM", "loading 1Min candles", "grid 12 of 48", "writing by-symbol", "scoring settings", "pooling symbols", "week 3 of 6", "replay SPY"];
    let seed = 7;
    const rnd = () => { seed = (seed * 1103515245 + 12345) & 0x7fffffff; return seed / 0x7fffffff; };
    const sim = { finish: new Map(), given: new Map(), hold: new Map(), seq: 0, idn: 0, timers: [] };
    let S = null, scen = "balanced", lastReal = 0;
    const t0 = Math.floor(Date.now() / 1000);
    const MOCK_LABELS = { hub: "M5 16Gb", m1: "M1 8Gb", m2: "M2 16Gb" };

    function mac(name, o) {
      return Object.assign({ name, label: MOCK_LABELS[name] || name, is_hub: false, connected: true, away_since: "", paused: false, rank: 0, places: 6, free_places: 6, cores: 8, load: 0.6,
        mem_free_mb: 9000, mem_total_mb: 16384, pressure: 1, thermal: 0, fan: true, gap_s: 0.1, held: "", running: [], holding: [],
        serve: { state: "ready", ready_links: 4, busy: 0 } }, o);
    }
    const job = (id, usual, o) => Object.assign({ id, kind: "studies", first: false, hub_only: false, usual_s: usual, peak_mb: usual ? Math.round(300 + rnd() * 1400) : 0, why: "" }, o);
    const runJob = (id, seconds, usual, mb) => ({ id, kind: "studies", seconds, usual_s: usual, line: LINES[Math.floor(rnd() * LINES.length)], mb: mb || 0 });

    function build(key) {
      seed = 11; sim.finish.clear(); sim.given.clear(); sim.hold.clear(); sim.idn = 0;
      const now = t0 + 0.4;
      const st = {
        now, hub_started: now - 4572, web_version: 1,
        memory_only_note: "Pause and priority are kept in memory only: a restart of the hub resets them.",
        run: { kinds: ["studies"], stopped: false, since: now - 1320, done: 61, failed: 2, left: 0, waiting: 0, held: 0, running: 0 },
        kinds: [{ name: "growth", has_list: true }, { name: "pick", has_list: false }, { name: "studies", has_list: true }],
        priority: ["m1", "m2", "hub"], priority_config: ["m1", "m2", "hub"],
        queue_total: 0, queue: [],
        macs: [
          mac("hub", { is_hub: true, places: 6, free_places: 6, cores: 10, load: 3.2, mem_free_mb: 9200, mem_total_mb: 32768, serve: { state: "none", ready_links: 0, busy: 0 } }),
          mac("m1", { places: 6, free_places: 6, cores: 8, mem_total_mb: 16384, mem_free_mb: 7400, serve: { state: "ready", ready_links: 4, busy: 1 } }),
          mac("m2", { places: 4, free_places: 4, cores: 8, mem_total_mb: 16384, mem_free_mb: 8800, fan: false, serve: { state: "ready", ready_links: 3, busy: 0 } }),
        ],
        failures: [
          { id: "regime-exits-b", kind: "studies", mac: "hub", stage: "job", why: "no 1Min candles for SQQQ" },
          { id: "gap-fill", kind: "", mac: "hub", stage: "after", why: "survivors-best: exit 1" },
        ],
        action: { seq: 3, what: "run", state: "ok", message: "94 jobs added", started: now - 1322, ended: now - 1320 },
        history: { step_s: 5, run: [], macs: {} },
      };
      sim.seq = 3;
      const M = Object.fromEntries(st.macs.map((m) => [m.name, m]));
      let pool = IDS.slice();
      const take = () => pool.shift() || `job-${++sim.idn}`;
      const fill = (m, n) => { for (let i = 0; i < n; i++) { const u = rnd() < 0.2 ? 0 : 20 + rnd() * 90; m.running.push(runJob(take(), Math.round(rnd() * (u || 40) * 10) / 10, Math.round(u * 10) / 10, u ? Math.round(200 + rnd() * 900) : 0)); } };
      const queue = (n) => { for (let i = 0; i < n; i++) st.queue.push(job(take(), rnd() < 0.25 ? 0 : Math.round((15 + rnd() * 120) * 10) / 10)); };
      st.queue_total = 0;
      if (key === "balanced") {
        fill(M.hub, 3); fill(M.m1, 5); fill(M.m2, 4);
        M.hub.load = 6.4; M.m1.load = 6.9; M.m2.load = 5.6; M.m1.mem_free_mb = 3900; M.m2.mem_free_mb = 5200; M.m1.pressure = 1;
        queue(18); st.queue[0].first = true; st.queue[1].first = true;
        st.queue[4].hub_only = true; st.queue[4].why = "no 1Min candles for SQQQ";
        M.hub.holding = [];
        sim.given.set("m1", now - 2.1);
      } else if (key === "overloaded") {
        fill(M.hub, 6); M.hub.load = 13.6; M.hub.mem_free_mb = 1900; M.hub.pressure = 2;
        sim.hold.set("hub", "cpu: load 13.6 above 10 cores");
        M.m1.serve = { state: "none", ready_links: 0, busy: 0 };
        M.m2.pressure = 4; M.m2.mem_free_mb = 420; M.m2.load = 1.1; sim.hold.set("m2", "memory pressure critical");
        st.priority = ["hub", "m1", "m2"];
        queue(30);
      } else if (key === "away") {
        fill(M.hub, 4); fill(M.m1, 6); M.hub.load = 7.1; M.m1.load = 7.8; M.m1.mem_free_mb = 2100; M.m1.pressure = 2;
        Object.assign(M.m2, { connected: false, away_since: "14:02", free_places: 0, cores: 0, load: 0, mem_free_mb: 0, mem_total_mb: 0, pressure: 0, thermal: 0, gap_s: 0, serve: { state: "none", ready_links: 0, busy: 0 } });
        queue(22);
        st.failures.unshift({ id: "orb-15-b", kind: "studies", mac: "hub", stage: "job", why: "spoke m2 went away during the job; ran again on the hub: exit 2" });
        st.run.failed = 3;
      } else if (key === "hot") {
        fill(M.hub, 4); fill(M.m1, 3); fill(M.m2, 2);
        M.m1.paused = true; M.m1.load = 4.2;
        M.m2.thermal = 1; M.m2.load = 3.4; sim.hold.set("m2", "hot (thermal 1, no fan)");
        M.hub.load = 6.8;
        queue(14);
      } else if (key === "idle") {
        st.run = { kinds: [], stopped: false, since: now - 5400, done: 94, failed: 0, left: 0, waiting: 0, held: 0, running: 0 };
        st.failures = [];
        M.hub.load = 0.8; M.m1.load = 0.3; M.m2.load = 0.2;
        st.action = { seq: 3, what: "run", state: "ok", message: "94 jobs added", started: now - 5402, ended: now - 5400 };
      }
      if (key !== "balanced" && key !== "idle") st.run.since = now - 600;
      S = st; scen = key;
      settle();
      // a synthetic 10-minute history so the trend and sparklines have a shape
      const H = st.history;
      for (let i = 119; i >= 1; i--) {
        const t = Math.floor(now - i * 5), wob = Math.sin(i / 9) * 2;
        H.run.push([t, Math.max(0, st.run.waiting + Math.round(i / 6 + wob)), st.run.held, Math.max(0, st.run.running - Math.round(Math.abs(wob))), Math.max(0, st.run.done - Math.round(i / 2)), st.run.failed]);
        for (const m of st.macs) if (m.connected) (H.macs[m.name] = H.macs[m.name] || []).push([t, Math.max(0, +(m.load + Math.sin(i / 7 + m.cores) * 1.2).toFixed(1)), m.running.length, m.mem_free_mb]);
      }
      sample();
      lastReal = Date.now();
    }

    /* settle: recompute what the hub would report (free places, holds, counts, ranks) after any change. */
    function settle() {
      const st = S;
      const pr = st.priority;
      for (const m of st.macs) {
        const i = pr.indexOf(m.name);
        m.rank = i >= 0 ? i : m.is_hub ? pr.length + 1 : pr.length;
        m.free_places = m.connected ? Math.max(0, m.places - m.running.length - m.holding.length) : 0;
        let held = "";
        if (m.paused) held = "paused";
        else if (sim.hold.has(m.name)) held = sim.hold.get(m.name);
        else if (m.free_places <= 0) held = "";
        else if (sim.given.has(m.name) && st.now - sim.given.get(m.name) < 5) held = `job given ${(st.now - sim.given.get(m.name)).toFixed(1)} s ago`;
        m.held = st.queue_total || st.queue.length ? held : m.paused ? "paused" : "";
      }
      st.queue_total = st.queue.length;
      st.run.waiting = st.queue.length;
      st.run.held = st.macs.reduce((a, m) => a + m.holding.length, 0);
      st.run.running = st.macs.reduce((a, m) => a + m.running.length, 0);
      st.run.left = st.run.waiting + st.run.held + st.run.running;
    }
    function sample() {
      const st = S, H = st.history, t = Math.floor(st.now);
      const last = H.run[H.run.length - 1];
      if (last && t - last[0] < 5) return;
      H.run.push([t, st.run.waiting, st.run.held, st.run.running, st.run.done, st.run.failed]);
      if (H.run.length > 120) H.run.shift();
      for (const m of st.macs) {
        if (!m.connected) continue;
        const a = (H.macs[m.name] = H.macs[m.name] || []);
        a.push([t, m.load, m.running.length, m.mem_free_mb]);
        if (a.length > 120) a.shift();
      }
    }
    /* step(dt): jobs progress and finish, the hub gives waiting jobs by rank (one per Mac per 5 s), loads drift. */
    function step(dt) {
      const st = S;
      st.now += dt;
      if (st.run.stopped) { settle(); return; }
      for (const m of st.macs) {
        if (!m.connected) continue;
        for (const j of m.running) {
          j.seconds = +(j.seconds + dt).toFixed(1);
          if (!sim.finish.has(j.id)) sim.finish.set(j.id, (j.usual_s || 30 + rnd() * 50) * (0.85 + rnd() * 0.3));
          if (rnd() < 0.25) j.line = LINES[Math.floor(rnd() * LINES.length)];
          if (j.usual_s === 0 && !j.mb && j.seconds > 8) j.mb = Math.round(250 + rnd() * 700);
        }
        const before = m.running.length;
        m.running = m.running.filter((j) => j.seconds < sim.finish.get(j.id));
        st.run.done += before - m.running.length;
        while (m.holding.length && m.running.length < m.places) m.running.push(runJob(m.holding.shift(), 0, 0));
        const target = m.running.length * (m.is_hub && scen === "overloaded" ? 2.3 : 1.1) + 0.3;
        m.load = Math.max(0, +(m.load + (target - m.load) * 0.3 + (rnd() - 0.5) * 0.4).toFixed(1));
      }
      settle();
      const order = [...st.macs].sort((a, b) => a.rank - b.rank || a.name.localeCompare(b.name));
      for (const m of order) {
        if (!st.queue.length) break;
        if (!m.connected || m.paused || m.free_places <= 0 || m.held !== "") continue;
        const head = st.queue[0];
        if (head.hub_only && !m.is_hub) continue;
        st.queue.shift();
        m.running.push(runJob(head.id, 0, head.usual_s, 0));
        sim.given.set(m.name, st.now);
        settle();
      }
      sample();
    }
    function state() {
      const nowReal = Date.now();
      const dt = Math.min(10, Math.max(0, (nowReal - lastReal) / 1000));
      lastReal = nowReal;
      if (dt > 0) step(dt);
      return JSON.parse(JSON.stringify(S)); // a fresh copy, as a real answer would be
    }
    function slowAction(what, message, apply) {
      if (S.action && (S.action.state === "queued" || S.action.state === "running")) throw new Error("another action is running");
      const seq = ++sim.seq;
      S.action = { seq, what, state: "queued", message: "", started: S.now, ended: 0 };
      sim.timers.push(setTimeout(() => { if (S.action.seq === seq) S.action.state = "running"; }, 700));
      sim.timers.push(setTimeout(() => {
        if (S.action.seq !== seq) return;
        apply();
        S.action.state = "ok"; S.action.message = message(); S.action.ended = S.now;
        settle();
      }, 2600));
      return { ok: true, seq };
    }
    async function post(path, body) {
      await new Promise((r) => setTimeout(r, 120));
      const st = S;
      if (path === "/api/stop") {
        st.run.stopped = true;
        for (const m of st.macs) { for (const j of m.running) st.queue.unshift(job(j.id, j.usual_s, { kind: j.kind })); m.running = []; }
        settle();
        return { ok: true };
      }
      if (path === "/api/pause") {
        const m = st.macs.find((x) => x.name === body.mac);
        if (!m) throw new Error(`unknown Mac ${body.mac}`);
        m.paused = !!body.paused; settle();
        return { ok: true, paused: m.paused };
      }
      if (path === "/api/priority") {
        const list = body.priority || [];
        if (new Set(list).size !== list.length) throw new Error("a name is listed twice");
        st.priority = list.length ? list.slice() : [...st.macs.filter((m) => !m.is_hub).map((m) => m.name).sort(), "hub"];
        settle();
        return { ok: true, priority: st.priority };
      }
      if (path === "/api/run") {
        const k = st.kinds.find((x) => x.name === body.kind);
        if (!k) throw new Error(`unknown kind ${body.kind}; known: ${st.kinds.map((x) => x.name).join(", ")}`);
        const ids = body.ids || [];
        if (!ids.length && !k.has_list) throw new Error(`kind ${body.kind} has no list: give ids`);
        return slowAction("run", () => `${n} jobs added`, () => {
          const list = ids.length ? ids : Array.from({ length: 12 }, () => `${body.kind}-${++sim.idn}`);
          n = list.length;
          const fresh = list.map((id) => job(id, 0, { kind: body.kind, first: !!body.first }));
          st.queue = body.first ? [...fresh, ...st.queue] : [...st.queue, ...fresh];
          if (st.run.stopped || !runActive(st)) { st.run.since = st.now; if (!runActive(st)) { st.run.done = 0; st.run.failed = 0; st.failures = st.failures.filter((f) => f.stage !== "job"); } }
          st.run.stopped = false;
          if (!st.run.kinds.includes(body.kind)) st.run.kinds.push(body.kind);
          if (scen === "idle") sim.hold.clear();
        });
      }
      if (path === "/api/retry") {
        const failed = st.failures.filter((f) => f.stage === "job");
        const ids = body.ids || [];
        const bad = ids.find((id) => !failed.some((f) => f.id === id));
        if (bad) throw new Error(`${bad} has not failed in this run`);
        const pick = ids.length ? failed.filter((f) => ids.includes(f.id)) : failed;
        if (!pick.length) throw new Error("nothing to retry");
        return slowAction("retry", () => `${pick.length} jobs added`, () => {
          st.failures = st.failures.filter((f) => !pick.includes(f));
          st.run.failed = Math.max(0, st.run.failed - pick.length);
          st.queue.push(...pick.map((f) => job(f.id, 0, { kind: f.kind })));
          st.run.stopped = false;
        });
      }
      throw new Error("not found");
    }
    let n = 0;

    // scenario switcher (mock only): a radio group with arrow keys
    const seg = $("scenarios");
    seg.hidden = false; $("mock-tag").hidden = false;
    const keyFromHash = () => (SCEN.some((x) => x.key === location.hash.slice(1)) ? location.hash.slice(1) : "balanced");
    function paintSeg() {
      keyed(seg, SCEN, (x) => x.key, (x) => { const b = h("button", { type: "button", role: "radio", text: x.label }); b.addEventListener("click", () => choose(x.key)); return b; },
        (b, x) => { setAttr(b, "aria-checked", String(x.key === scen)); b.tabIndex = x.key === scen ? 0 : -1; });
    }
    function choose(key) {
      for (const t of sim.timers) clearTimeout(t);
      sim.timers = [];
      history.replaceState(null, "", `${location.search}#${key}`);
      app.idleSince.clear(); app.wasReady.clear(); app.prioDraft = null; app.first = true; app.pendingSeq = 0;
      build(key); paintSeg(); poll();
    }
    seg.addEventListener("keydown", (e) => {
      if (!["ArrowRight", "ArrowLeft", "Home", "End"].includes(e.key)) return;
      e.preventDefault();
      const i = SCEN.findIndex((x) => x.key === scen);
      const j = e.key === "Home" ? 0 : e.key === "End" ? SCEN.length - 1 : (i + (e.key === "ArrowRight" ? 1 : SCEN.length - 1)) % SCEN.length;
      choose(SCEN[j].key);
      seg.children[j].focus();
    });
    window.addEventListener("hashchange", () => { if (keyFromHash() !== scen) choose(keyFromHash()); });
    build(keyFromHash()); paintSeg();
    // sample run times (seconds, newest last) in the shape of GET /api/runtimes: fake, mock mode only
    function runtimes(kind, mac) {
      const BASE = { studies: [48, 120, 0.22], growth: [20, 90, 0.9], pick: [12, 14, 0.15] }; // median s, count, spread
      const [mid, count, spread] = BASE[kind] || [0, 0, 0];
      const who = ["hub", "m1", "m2"];
      let x = kind.length * 97 + 13;
      const u = () => { x = (x * 1103515245 + 12345) & 0x7fffffff; return (x + 1) / 0x80000001; };
      const all = Array.from({ length: count }, (_, i) => {
        const z = Math.sqrt(-2 * Math.log(u())) * Math.cos(2 * Math.PI * u());
        return { s: Math.round(mid * Math.exp(spread * z) * 10) / 10, mac: who[i % 3] };
      }).filter((p) => !mac || p.mac === mac);
      const end = all[all.length - 1];
      return { kinds: Object.keys(BASE), kind, n: all.length, samples: all.map((p) => p.s).slice(-200),
        last: end ? { id: `${kind}-sample`, mac: end.mac, label: MOCK_LABELS[end.mac], seconds: end.s } : null };
    }
    return { state, post, runtimes };
  })();

  poll();
})();
