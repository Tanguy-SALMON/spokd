// Spokd job list (jobs.html). GET /api/jobs every 3 s; rows are keyed by job id and updated in place, so scroll and
// selection survive a refresh. Every value goes in with textContent. ?mock=1: built-in sample, no request.
(() => {
  "use strict";
  const STATES = ["done", "running", "waiting", "held", "failed"];
  const LIMIT = 100, EVERY = 3000, DASH = "\u2013";
  const $ = (id) => document.getElementById(id);
  const url = new URLSearchParams(location.search);
  const mock = url.get("mock") === "1" || location.protocol === "file:";
  const view = {
    state: STATES.includes(url.get("state")) ? url.get("state") : "done",
    q: url.get("q") || "",
    offset: Math.max(0, parseInt(url.get("offset"), 10) || 0),
  };
  const rows = new Map();
  let seq = 0, timer = 0, ctl = null;

  const el = (tag, cls, text) => {
    const e = document.createElement(tag);
    if (cls) e.className = cls;
    if (text != null) e.textContent = text;
    return e;
  };
  const setText = (e, t) => { if (e.textContent !== t) e.textContent = t; };
  const has = (v) => v !== null && v !== undefined && v !== "";
  const dur = (s) => {
    if (!has(s)) return DASH;
    if (s < 60) return `${Math.round(s * 10) / 10} s`;
    const n = Math.round(s), h = Math.floor(n / 3600), m = Math.floor((n % 3600) / 60);
    return h ? `${h} h ${m} min` : `${m} min ${n % 60} s`;
  };
  const when = (t) => has(t) ? new Date(t * 1000).toLocaleString("sv-SE") : DASH;

  function makeRow() {
    const li = el("li", "fail"), head = el("div", "head");
    li._id = el("span", "id");
    li._kind = el("span", "tag");
    li._mac = el("span", "tag");
    head.append(li._id, li._kind, li._mac);
    li._log = el("a", "hdr-link", "log");
    li._log.target = "_blank";
    li._log.rel = "noopener";
    li._meta = el("div", "meta num");
    li._why = el("div", "why");
    const left = el("div");
    left.append(head, li._meta);
    li.append(left, li._log, li._why);
    return li;
  }

  function fill(li, j) {
    setText(li._id, j.id);
    setText(li._kind, `Kind ${has(j.kind) ? j.kind : DASH}`);
    setText(li._mac, `Mac ${has(j.label) ? j.label : has(j.mac) ? j.mac : DASH}`);
    setText(li._meta, `Duration ${dur(j.seconds)} \u00b7 Finished ${when(j.finished)}`);
    li._log.hidden = !j.log;
    if (j.log) {
      li._log.href = `/log.txt?job=${encodeURIComponent(j.id)}`;
      li._log.setAttribute("aria-label", `Log of ${j.id}`);
    }
    // the reason: exact text of the hub; a failed job without one shows a dash
    li._why.hidden = !(has(j.why) || view.state === "failed");
    setText(li._why, has(j.why) ? j.why : DASH);
    li.classList.toggle("after", view.state !== "failed");
  }

  function render(data) {
    const list = $("list"), seen = new Set();
    data.jobs.forEach((j, i) => {
      let li = rows.get(j.id);
      if (!li) { li = makeRow(); rows.set(j.id, li); }
      fill(li, j);
      seen.add(j.id);
      if (list.children[i] !== li) list.insertBefore(li, list.children[i] || null);
    });
    for (const [id, li] of rows) if (!seen.has(id)) { li.remove(); rows.delete(id); }
    const n = data.jobs.length, total = data.total;
    $("empty").hidden = n > 0;
    setText($("empty"), view.q ? `No ${view.state} job matches "${view.q}".` : `No ${view.state} job.`);
    setText($("range"), `${total} ${total === 1 ? "job" : "jobs"}${view.q ? " matching the filter" : ""}`);
    setText($("page"), n ? `${data.offset + 1}${DASH}${data.offset + n} of ${total}` : "");
    $("prev").disabled = view.offset === 0;
    $("next").disabled = view.offset + LIMIT >= total;
  }

  function status(err) {
    const live = $("live"), banner = $("banner");
    live.dataset.state = err ? "offline" : "live";
    setText($("live-text"), err ? "Hub unreachable" : "Live");
    banner.hidden = !err;
    $("main").classList.toggle("stale", !!err);
    if (err) {
      setText(banner, `Hub unreachable: ${err}.${rows.size ? " The list shows the last answer." : ""}`);
      if (!rows.size) setText($("empty"), "No data: the hub does not answer.");
    }
  }

  async function load() {
    clearTimeout(timer);
    if (ctl) ctl.abort();
    const mine = ++seq;
    ctl = new AbortController();
    const abort = ctl, limitTimer = setTimeout(() => abort.abort(), 8000);
    try {
      let data;
      if (mock) data = sample();
      else {
        const p = new URLSearchParams({ state: view.state, limit: LIMIT, offset: view.offset, q: view.q });
        const r = await fetch(`/api/jobs?${p}`, { cache: "no-store", signal: abort.signal });
        if (!r.ok) throw new Error(`HTTP ${r.status}`);
        data = await r.json();
      }
      if (mine !== seq) return;
      // the list shrank under the current page: go back to the last page that exists
      if (!data.jobs.length && view.offset > 0) {
        view.offset = Math.max(0, Math.floor((data.total - 1) / LIMIT) * LIMIT);
        return load();
      }
      status("");
      render(data);
    } catch (e) {
      if (mine !== seq) return;
      status(e.name === "AbortError" ? "no answer in 8 s" : e.message);
    } finally {
      clearTimeout(limitTimer);
    }
    if (mine === seq) timer = setTimeout(load, EVERY);
  }

  function changed() {
    const p = new URLSearchParams({ state: view.state });
    if (view.q) p.set("q", view.q);
    if (view.offset) p.set("offset", view.offset);
    if (mock) p.set("mock", "1");
    history.replaceState(null, "", `?${p}`);
    heading();
    rows.clear();
    $("list").replaceChildren();
    $("empty").hidden = false;
    setText($("empty"), "Loading");
    setText($("range"), "");
    setText($("page"), "");
    $("prev").disabled = $("next").disabled = true;
    load();
  }

  function heading() {
    const name = `${view.state[0].toUpperCase()}${view.state.slice(1)} jobs`;
    setText($("title"), name);
    document.title = `${name} \u00b7 Spokd`;
    for (const b of $("seg").children) {
      const on = b.dataset.state === view.state;
      b.setAttribute("aria-checked", String(on));
      b.tabIndex = on ? 0 : -1;
    }
  }

  function sample() {
    const now = 1798200000;
    const all = Array.from({ length: view.state === "held" ? 0 : 130 }, (_, i) => {
      const done = view.state === "done" || view.state === "failed";
      const placed = done || view.state === "running";
      return {
        id: `mock-${view.state}-${i + 1}`, kind: i % 3 ? "bench" : "study", mac: placed ? "mac-a" : null,
        label: placed ? "Mock Mac" : null, seconds: placed ? 12 + i * 7 : null, finished: done ? now - i * 90 : null,
        why: view.state === "failed" ? "exit status 1: <sample reason>" : null, log: placed,
      };
    });
    const q = view.q.toLowerCase();
    const hit = all.filter((j) => `${j.id} ${j.kind} ${j.label || ""}`.toLowerCase().includes(q));
    return { total: hit.length, offset: view.offset, jobs: hit.slice(view.offset, view.offset + LIMIT) };
  }

  const pick = (s) => { if (s !== view.state) { view.state = s; view.offset = 0; changed(); } };
  for (const s of STATES) {
    const b = el("button", "", s[0].toUpperCase() + s.slice(1));
    b.type = "button";
    b.dataset.state = s;
    b.setAttribute("role", "radio");
    b.addEventListener("click", () => pick(s));
    $("seg").append(b);
  }
  $("seg").addEventListener("keydown", (e) => {
    const step = { ArrowRight: 1, ArrowLeft: -1 }[e.key];
    if (!step) return;
    e.preventDefault();
    const s = STATES[(STATES.indexOf(view.state) + step + STATES.length) % STATES.length];
    pick(s);
    $("seg").children[STATES.indexOf(s)].focus();
  });
  let typing = 0;
  $("q").value = view.q;
  $("q").addEventListener("keydown", (e) => { if (e.key === "Enter") e.preventDefault(); });
  $("q").addEventListener("input", () => {
    clearTimeout(typing);
    typing = setTimeout(() => { view.q = $("q").value.trim(); view.offset = 0; changed(); }, 250);
  });
  const turn = (d) => { view.offset = Math.max(0, view.offset + d * LIMIT); changed(); window.scrollTo(0, 0); };
  $("prev").addEventListener("click", () => turn(-1));
  $("next").addEventListener("click", () => turn(1));
  $("mock-tag").hidden = !mock;
  heading();
  load();
})();
