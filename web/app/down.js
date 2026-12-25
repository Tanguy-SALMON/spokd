// Spokd web app: the top-to-bottom ("Down") layout, after web/mockups/d-vertical. app.js paints the page as before and then calls
// SpokdDown.paint(); this file only adds: the Down | Across switch, the Mac context inside "decides", and the run-time widget.
// Across = the page as it was (all rules of down.css are under body.down). Every text goes in with textContent (CSP).
"use strict";
(() => {
  const KEY = "spokd.layout";
  const REFRESH_MS = 15000; // run times are asked again after this long
  const $ = (id) => document.getElementById(id);
  const el = (tag, cl, ...kids) => {
    const e = document.createElement(tag);
    if (cl) e.className = cl;
    e.append(...kids.filter((k) => k != null && k !== ""));
    return e;
  };
  let down = true, sel = null, last = null;
  try { down = localStorage.getItem(KEY) !== "across"; } catch { /* storage refused: stay Down */ }
  const cache = new Map(); // "kind|mac" -> {at, data}
  let ctxBox, distBox, ctxDist;

  function setLayout(v) {
    down = v;
    document.body.classList.toggle("down", down);
    for (const b of $("layout").children) {
      const on = (b.dataset.layout === "down") === down;
      b.setAttribute("aria-checked", String(on));
      b.tabIndex = on ? 0 : -1;
    }
    if (!down) sel = null;
    repaint();
    window.dispatchEvent(new Event("resize")); // app.js redraws the Across links
  }
  function choose(v) {
    try { localStorage.setItem(KEY, v ? "down" : "across"); } catch { /* not remembered */ }
    setLayout(v);
  }
  function select(name) {
    const was = sel;
    sel = sel === name ? null : name;
    repaint();
    if (sel && matchMedia("(max-width: 900px)").matches) $("sched").scrollIntoView({ block: "start" });
    if (!sel && was) { const c = card(was); if (c) c.focus({ preventScroll: true }); }
  }
  const card = (name) => [...$("macs").children].find((c) => c.dataset.mac === name);
  const repaint = () => { if (last) paint(...last); };

  /* draws the widget of one kind (and Mac) into box; the answer is cached, a failed request shows nothing. */
  function dist(box, kind, mac, api) {
    const key = `${kind}|${mac || ""}`;
    let c = cache.get(key);
    if (!c) cache.set(key, (c = { at: 0, data: null }));
    const draw = () => {
      if (box.dataset.key !== key) return;
      box.hidden = !c.data || !window.SpokdDist;
      if (box.hidden) { box.textContent = ""; box._d = null; return; }
      if (box._d === c.data) return;
      box._d = c.data;
      window.SpokdDist.render(box, c.data, { title: `${kind} run times${mac ? ` on ${api.lab(mac)}` : ""}` });
    };
    if (box.dataset.key !== key) { box.dataset.key = key; box._d = null; box.textContent = ""; }
    if (Date.now() - c.at >= REFRESH_MS) {
      c.at = Date.now();
      if (api.runtimes) c.data = api.runtimes(kind, mac);
      else {
        const q = new URLSearchParams(mac ? { kind, mac } : { kind });
        fetch(`/api/runtimes?${q}`, { cache: "no-store", credentials: "same-origin" })
          .then((r) => (r.ok ? r.json() : null))
          .then((d) => { c.data = d && Array.isArray(d.samples) ? d : null; draw(); })
          .catch(() => { c.data = null; draw(); });
      }
    }
    draw();
  }

  const list = (title, rows, none) => el("section", "dw-col", el("h3", "", title),
    el("ul", "", ...(rows.length ? rows : [el("li", "muted", none)])));
  const row = (a, b, tone) => { const li = el("li", tone || "", el("span", "dw-a", a), el("b", "num", b)); li.title = `${a} ${b}`; return li; };

  /* the chosen Mac, only from what /api/state says about it. */
  function paintContext(st, m, api) {
    const status = api.macStatus(st, m);
    const close = el("button", "btn sm ghost", "Close");
    close.type = "button";
    close.dataset.fk = "close";
    close.addEventListener("click", () => select(sel));
    const facts = !m.connected ? [] : [
      row("Load / cores", `${m.load.toFixed(1)} / ${m.cores || "?"}`),
      row("Memory free", m.mem_total_mb ? `${api.fmtMb(m.mem_free_mb)} of ${api.fmtMb(m.mem_total_mb)}` : "unknown"),
      row("Pressure", api.PRESSURE[m.pressure] || "unknown"),
      row("Thermal", `${m.thermal} ${api.thermalName(m.thermal)}${m.fan ? "" : " · no fan"}`),
      row("Places", `${m.free_places} of ${m.places} free`),
    ];
    if (m.connected && !m.is_hub) facts.push(row("Pages", `${m.serve.state}${m.serve.state === "ready" ? ` · ${m.serve.ready_links} links` : ""}`));
    const jobs = m.running.map((j) => row(j.id, `${api.fmtDur(j.seconds)} / ${j.usual_s ? api.fmtDur(j.usual_s) : "new"}`))
      .concat(m.holding.map((id) => row(id, "held behind")));
    const fails = st.failures.filter((f) => f.mac === m.name).slice(0, 5).map((f) => row(f.id, f.why || "no reason given", "bad"));
    const focused = document.activeElement && document.activeElement.dataset.fk === "close";
    ctxBox.textContent = "";
    ctxBox.append(
      el("div", "dw-h", el("b", "", api.lab(m.name)), el("span", "muted", `priority ${api.byRank(st.macs).indexOf(m) + 1} of ${st.macs.length} · ${status.word}`), close),
      el("p", status.tone === "warn" ? "dw-why warn" : "dw-why", status.why),
      el("div", "dw-cols", list("Now", facts, "Not reachable."), list("Jobs", jobs, "No job here."), list("Failures", fails, "None in this run.")));
    if (focused) close.focus({ preventScroll: true });
  }

  function paint(st, next, api) {
    last = [st, next, api];
    const sched = $("sched");
    if (!ctxBox) {
      ctxBox = el("div", "dw-ctx");
      distBox = el("div", "dw-dist");
      ctxDist = el("div", "dw-dist dw-dist-mac");
    }
    if (ctxBox.parentNode !== sched) sched.append(distBox, ctxBox, ctxDist);
    const order = api.byRank(st.macs);
    const m = sel && st.macs.find((x) => x.name === sel);
    if (!m) sel = null;
    $("stage").style.setProperty("--n", String(order.length));
    sched.classList.toggle("sel", !!m);
    ctxBox.hidden = ctxDist.hidden = !m;
    const walk = sched.querySelector(".walk");
    order.forEach((x, i) => {
      const li = walk && walk.children[i];
      if (li) { li.dataset.mac = x.name; li.classList.toggle("sel", sel === x.name); }
      const c = card(x.name);
      if (!c) return;
      c.style.setProperty("--rank", String(i));
      c.style.setProperty("--places", String(Math.max(1, x.places)));
      c.classList.toggle("sel", sel === x.name);
      c.tabIndex = down ? 0 : -1;
      if (down) c.setAttribute("aria-expanded", String(sel === x.name)); else c.removeAttribute("aria-expanded");
    });
    if (!down) { distBox.hidden = true; return; }
    const head = st.queue[0];
    const kind = (head && head.kind) || st.run.kinds[0] || (st.kinds[0] && st.kinds[0].name) || "";
    if (m) {
      distBox.hidden = true;
      paintContext(st, m, api);
      if (kind) dist(ctxDist, kind, m.name, api); else ctxDist.hidden = true;
    } else if (kind) dist(distBox, kind, "", api);
    else distBox.hidden = true;
  }

  $("layout").addEventListener("click", (e) => { const b = e.target.closest("[data-layout]"); if (b) choose(b.dataset.layout === "down"); });
  $("layout").addEventListener("keydown", (e) => {
    if (e.key !== "ArrowLeft" && e.key !== "ArrowRight") return;
    e.preventDefault();
    choose(!down);
    $("layout").querySelector('[aria-checked="true"]').focus();
  });
  // a Mac card or its walk cell selects it; the card's own buttons do not
  $("stage").addEventListener("click", (e) => {
    if (!down || e.target.closest("button, a, input, select, textarea")) return;
    const t = e.target.closest("#macs > [data-mac], .walk li[data-mac]");
    if (t) select(t.dataset.mac);
  });
  document.addEventListener("keydown", (e) => {
    if (!down || document.querySelector("dialog[open]")) return;
    if (e.key === "Escape" && sel) select(sel);
    else if ((e.key === "Enter" || e.key === " ") && e.target.matches("#macs > [data-mac]")) { e.preventDefault(); select(e.target.dataset.mac); }
  });
  window.SpokdDown = { paint };
  setLayout(down);
})();
