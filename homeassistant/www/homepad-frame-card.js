/* HomePad photo frame for Home Assistant dashboards (the iPad's version of the reMarkable frame).
 *
 *   type: custom:homepad-frame-card
 *   photos: /local/homepad/<folder>/          # same folder the tablet uses; colour .jpg files listed in index.json
 *   weather: weather.forecast_home
 *   buses: sensor.buses_into_town              # optional
 *   bins: sensor.bins                          # optional
 *   cat_flap: binary_sensor.annexe_cat_door_occupancy   # optional
 *   tap_path: /home-view/home                  # where a tap goes
 *   minutes: 20                                # time per photo
 *
 * Swipe left/right for the next/previous photo. Best in a panel view.
 */
class HomepadFrameCard extends HTMLElement {
  setConfig(config) {
    if (!config.photos) throw new Error("photos is required");
    this._cfg = Object.assign({ minutes: 20, weather: "weather.forecast_home", tap_path: "/" }, config);
    if (!this._cfg.photos.endsWith("/")) this._cfg.photos += "/";
  }

  getCardSize() { return 12; }

  set hass(hass) {
    const first = !this._hass;
    this._hass = hass;
    if (first) this._init();
    this._renderInfo();
  }

  connectedCallback() {
    if (this._hass && !this._timers) this._startTimers();
    if (this._ro && this._frame) this._ro.observe(this._frame);
  }

  disconnectedCallback() {
    if (this._ro) { this._ro.disconnect(); }
    (this._timers || []).forEach(clearInterval);
    this._timers = null;
    if (this._unsubForecast) { this._unsubForecast.then(u => u && u()).catch(() => {}); this._unsubForecast = null; }
  }

  _init() {
    const root = this.attachShadow({ mode: "open" });
    root.innerHTML = `
      <style>
        :host { display: block; }
        .frame { position: relative; overflow: hidden; background: #fff; color: #111; user-select: none;
                 -webkit-user-select: none; touch-action: pan-y; cursor: pointer;
                 height: calc(100vh - var(--header-height, 56px) - env(safe-area-inset-top) - 8px); min-height: 480px;
                 font-family: var(--paper-font-body1_-_font-family, -apple-system, "Helvetica Neue", sans-serif); }
        .photo { position: absolute; left: 0; width: 100%; height: auto; top: 0;
                 opacity: 0; transition: opacity 0.8s ease; pointer-events: none; }
        .photo.on { opacity: 1; }
        .band { position: absolute; left: 3.4%; right: 3.4%; bottom: calc(var(--band) * 0.12); height: calc(var(--band) * 0.82);
                display: grid; grid-template-columns: minmax(0,21fr) minmax(0,28fr) minmax(0,21fr) minmax(0,22fr);
                column-gap: 3%; pointer-events: none; font-size: calc(var(--band) * 0.1); }
        .head { font-size: 0.78em; font-weight: 700; letter-spacing: 0.14em; text-transform: uppercase;
                display: flex; justify-content: space-between; align-items: center; height: 1.6em; white-space: nowrap; }
        .head > span:first-child { display: inline-flex; align-items: center; }
        .head .aside { letter-spacing: 0.02em; text-transform: none; font-weight: 600; }
        .head .muted { font-weight: 400; color: #555; }
        .clock { font-size: 4.6em; font-weight: 800; letter-spacing: -0.03em; line-height: 0.86; }
        .date { font-family: "EB Garamond", Georgia, "Times New Roman", serif; font-style: italic;
                font-size: 1.35em; margin-top: 0.3em; white-space: nowrap; }
        .bins { font-size: 0.95em; margin-top: 0.3em; }
        svg { display: block; width: 100%; overflow: visible; }
        .chart { height: calc(100% - 1.9em); margin-top: 0.3em; }
        .rows { margin-top: 0.5em; display: grid; row-gap: 0.45em; font-size: 1.25em; }
        .row { display: grid; grid-template-columns: 2.4em 1fr auto; align-items: center; column-gap: 0.6em; white-space: nowrap; }
        .badge { background: #111; color: #fff; border-radius: 0.3em; text-align: center; font-weight: 700; padding: 0.06em 0; }
        .time { font-weight: 700; font-variant-numeric: tabular-nums; }
        .mins { font-variant-numeric: tabular-nums; }
        .none { color: #666; font-size: 0.85em; }
        .spacer { }
        .busicon { width: 1.5em; height: 1.3em; margin-right: 0.5em; vertical-align: -0.2em; }
        .portrait .band { grid-template-columns: minmax(0,1fr) minmax(0,1fr); grid-template-rows: 1fr 1fr;
                          row-gap: 5%; column-gap: 7%; font-size: calc(var(--band) * 0.045); bottom: calc(var(--band) * 0.06);
                          height: calc(var(--band) * 0.86); }
        .count { position: absolute; top: 12px; right: 16px; background: rgba(255,255,255,0.75); border-radius: 12px;
                 padding: 2px 10px; font-size: 13px; color: #333; opacity: 0; transition: opacity 0.4s; pointer-events: none; }
        .count.on { opacity: 1; }
      </style>
      <div class="frame">
        <img class="photo" id="p0"><img class="photo" id="p1">
        <div class="count" id="count"></div>
        <div class="band">
          <div><div class="clock" id="clock"></div><div class="date" id="date"></div><div class="bins" id="bins"></div></div>
          <div><div class="head"><span>Next 12 hours</span><span class="aside" id="wnow"></span></div>
               <svg class="chart" id="weather" ></svg></div>
          <div id="busbox"><div class="head"><span><svg class="busicon" viewBox="0 0 30 26"><path d="M4 0h22a4 4 0 0 1 4 4v16H0V4a4 4 0 0 1 4-4z"/><rect x="3" y="3" width="11" height="8" fill="#fff"/><rect x="16" y="3" width="11" height="8" fill="#fff"/><rect x="3" y="14" width="3" height="3" fill="#fff"/><rect x="24" y="14" width="3" height="3" fill="#fff"/><rect x="3" y="20" width="6" height="6"/><rect x="21" y="20" width="6" height="6"/></svg>Next buses</span></div>
               <div class="rows" id="buses"></div></div>
          <div id="flapbox"><div class="head"><span>Cat flap</span><span class="aside muted" id="visits"></span></div>
               <svg class="chart" id="flap" ></svg></div>
        </div>
      </div>`;
    this._el = id => root.getElementById(id);
    this._imgs = [this._el("p0"), this._el("p1")];
    this._front = 0;
    this._photos = [];
    this._idx = -1;
    this._hourly = [];
    this._flap = [];
    if (!this._cfg.buses) this._el("busbox").style.visibility = "hidden";
    if (!this._cfg.cat_flap) this._el("flapbox").style.visibility = "hidden";
    this._frame = root.querySelector(".frame");
    this._wireGestures(this._frame);
    this._ro = new ResizeObserver(() => this._layout());
    this._ro.observe(this._frame);
    this._startTimers();
  }

  _startTimers() {
    this._timers = [
      setInterval(() => this._renderInfo(), 15000),
      setInterval(() => this._step(1), this._cfg.minutes * 60000),
      setInterval(() => this._loadFlap(), 10 * 60000),
      setInterval(() => this._loadIndex(), 30 * 60000),
    ];
    this._loadIndex(true);
    this._loadFlap();
    this._subscribeForecast();
  }

  // the photo is 4:3 with its bottom 20 % already faded to white: put that white part under the band,
  // cropping a little off the top when the screen is wider than 4:3
  _layout() {
    const W = this._frame.clientWidth, H = this._frame.clientHeight;
    if (!W || !H) return;
    const portrait = H > W * 1.1;
    if (portrait !== this._portrait) {
      this._portrait = portrait;
      this._frame.classList.toggle("portrait", portrait);
      if (this._entries && this._entries.length) this._show(this._idx);
    }
    // landscape photo: 4:3, white from 80 %; portrait photo: 3:4, white from 74 %. Portrait screens stack the info
    // in two rows. Go by the photo actually loaded (a portrait screen falls back to the landscape photo if needed).
    const img = this._curImg;
    const tall = img && img.naturalWidth ? img.naturalHeight > img.naturalWidth : portrait;
    const imgH = tall ? W * 4 / 3 : W * 0.75;
    const white = tall ? 0.74 : 0.80;
    const band = portrait ? Math.max(320, Math.min(H * 0.37, 470)) : Math.max(150, Math.min(H * 0.24, 260));
    let top = Math.min(0, (H - band) - white * imgH);
    if (top + imgH < H - band) top = H - band - imgH;   // never leave a gap above the band
    this._frame.style.setProperty("--band", band + "px");
    this._imgs.forEach(i => { i.style.top = top + "px"; });
    this._drawWeather(); this._drawFlap();
  }

  // ---------- photos ----------
  async _loadIndex(first) {
    try {
      const r = await fetch(this._cfg.photos + "index.json?t=" + Date.now(), { cache: "no-store" });
      const d = await r.json();
      this._entries = (d.photos || []).filter(p => p.jpg);
      const list = this._entries.map(p => p.jpg);
      if (!list.length) return;
      const current = this._photos[this._idx];
      this._photos = list;
      this._idx = current ? Math.max(0, list.indexOf(current)) : Math.floor(Math.random() * list.length);
      if (first || !current) this._show(this._idx);
    } catch (e) { /* try again later */ }
  }

  _show(i) {
    if (!this._photos.length) return;
    this._idx = (i + this._photos.length) % this._photos.length;
    const back = this._imgs[1 - this._front];
    const url = this._url(this._idx);
    back.onload = () => {
      this._curImg = back;
      this._layout();
      back.classList.add("on");
      this._imgs[this._front].classList.remove("on");
      this._front = 1 - this._front;
    };
    back.src = url;
    // preload the next one
    const n = new Image(); n.src = this._url(this._idx + 1);
  }

  // portrait screens get the portrait crop when the Pi has made one
  _url(i) {
    const e = this._entries[(i + this._entries.length) % this._entries.length];
    return this._cfg.photos + (this._portrait && e.jpgp ? e.jpgp : e.jpg);
  }

  _step(d) {
    this._show(this._idx + d);
    const c = this._el("count");
    c.textContent = (this._idx + 1) + " / " + this._photos.length;
    c.classList.add("on");
    clearTimeout(this._countT);
    this._countT = setTimeout(() => c.classList.remove("on"), 1500);
  }

  _wireGestures(el) {
    let sx = 0, sy = 0, down = false;
    el.addEventListener("pointerdown", e => { down = true; sx = e.clientX; sy = e.clientY; });
    el.addEventListener("pointerup", e => {
      if (!down) return; down = false;
      const dx = e.clientX - sx, dy = e.clientY - sy;
      if (Math.abs(dx) > 50 && Math.abs(dx) > 1.5 * Math.abs(dy)) {
        this._step(dx < 0 ? 1 : -1);
        this._restartAdvance();
      } else if (Math.abs(dx) < 12 && Math.abs(dy) < 12) {
        this._navigate(this._cfg.tap_path);
      }
    });
    el.addEventListener("pointercancel", () => { down = false; });
  }

  _restartAdvance() {
    if (!this._timers) return;
    clearInterval(this._timers[1]);
    this._timers[1] = setInterval(() => this._step(1), this._cfg.minutes * 60000);
  }

  _navigate(path) {
    history.pushState(null, "", path);
    window.dispatchEvent(new CustomEvent("location-changed", { detail: { replace: false } }));
  }

  // ---------- data ----------
  _subscribeForecast() {
    if (!this._hass || !this._cfg.weather || this._unsubForecast) return;
    try {
      this._unsubForecast = this._hass.connection.subscribeMessage(msg => {
        this._hourly = msg.forecast || [];
        this._drawWeather();
      }, { type: "weather/subscribe_forecast", forecast_type: "hourly", entity_id: this._cfg.weather });
    } catch (e) {}
  }

  async _loadFlap() {
    if (!this._hass || !this._cfg.cat_flap) return;
    const start = new Date(Date.now() - 24 * 3600e3);
    try {
      const r = await this._hass.callApi("GET", `history/period/${start.toISOString()}?filter_entity_id=${this._cfg.cat_flap}&minimal_response&no_attributes`);
      const t0 = start.getTime(), ticks = [];
      ((r && r[0]) || []).forEach(s => {
        if (s.state !== "on") return;
        const t = new Date(s.last_changed || s.lu * 1000).getTime();
        if (t >= t0) ticks.push((t - t0) / (24 * 3600e3));
      });
      this._flap = ticks;
      this._drawFlap();
    } catch (e) {}
  }

  // ---------- drawing ----------
  _renderInfo() {
    if (!this._el || !this._hass) return;
    const h = this._hass, now = new Date();
    const hhmm = d => d.toLocaleTimeString("en-GB", { hour: "2-digit", minute: "2-digit" });
    this._el("clock").textContent = hhmm(now);
    this._el("date").textContent = now.toLocaleDateString("en-GB", { weekday: "long", day: "numeric", month: "long" });

    // bins: today, or tonight for tomorrow
    let bins = "";
    const b = this._cfg.bins && h.states[this._cfg.bins];
    if (b) {
      const key = d => d.toISOString().slice(0, 10);
      const local = d => new Date(d.getTime() - d.getTimezoneOffset() * 60000);
      const today = key(local(now)), tomorrow = key(local(new Date(now.getTime() + 864e5)));
      if (b.attributes[today]) bins = `<b>Bins today</b>: ${b.attributes[today]}`;
      else if (b.attributes[tomorrow] && now.getHours() >= 12) bins = `<b>Bins out tonight</b>: ${b.attributes[tomorrow]}`;
    }
    this._el("bins").innerHTML = bins.toLowerCase().replace(/<b>(.)/, (m, c) => "<b>" + c.toUpperCase());

    // buses
    const bs = this._cfg.buses && h.states[this._cfg.buses];
    if (bs) {
      const rows = [];
      (bs.attributes.departures || []).forEach(d => {
        const t = d.expected || d.sched; if (!t) return;
        const [H, M] = t.split(":").map(Number);
        let mins = H * 60 + M - (now.getHours() * 60 + now.getMinutes());
        if (mins < -720) mins += 1440;
        if (mins >= 0 && rows.length < 3) rows.push({ line: d.line, time: t, mins });
      });
      this._el("buses").innerHTML = rows.length ? rows.map(r =>
        `<div class="row"><span class="badge">${r.line}</span><span class="time">${r.time}</span><span class="mins">${r.mins <= 0 ? "due" : r.mins + " min"}</span></div>`).join("")
        : `<div class="none">No buses soon</div>`;
    }
    this._drawWeather();
    if (now.getSeconds() < 15) this._drawFlap();
  }

  _drawWeather() {
    if (!this._el || !this._hass) return;
    const w = this._hass.states[this._cfg.weather];
    const now = Date.now();
    const hs = (this._hourly || []).filter(x => new Date(x.datetime).getTime() > now - 3600e3).slice(0, 12);
    let total = 0; hs.forEach(x => total += x.precipitation || 0);
    const cond = w ? String(w.state).replace(/-/g, " ").replace("partlycloudy", "partly cloudy").replace(/_/g, " ") : "";
    const nowTxt = w ? `${Math.round(w.attributes.temperature)}° ${cond}  ·  ` : "";
    this._el("wnow").textContent = hs.length ? nowTxt + (total < 0.2 ? "dry" : total < 1 ? "a little rain" : Math.round(total) + " mm rain") : nowTxt.replace(/  ·  $/, "");
    const svg = this._el("weather");
    if (hs.length < 2) { svg.innerHTML = ""; return; }
    const W = svg.clientWidth || 520, H = svg.clientHeight || 150;
    svg.setAttribute("viewBox", `0 0 ${W} ${H}`);
    const top = H * 0.2, bottom = H - H / 6.5, mid = top + (bottom - top) * 0.6;
    let lo = Infinity, hi = -Infinity, rainMax = 1;
    hs.forEach(x => { lo = Math.min(lo, x.temperature); hi = Math.max(hi, x.temperature); rainMax = Math.max(rainMax, x.precipitation || 0); });
    if (hi - lo < 4) { const m = (hi + lo) / 2; lo = m - 2; hi = m + 2; }
    const step = W / hs.length, ty = t => top + (mid - top) * (1 - (t - lo) / (hi - lo));
    let out = "";
    hs.forEach((x, i) => {
      const mm = x.precipitation || 0; if (mm <= 0) return;
      const bh = Math.max(5, (bottom - mid) * mm / rainMax);
      out += `<rect x="${i * step + 6}" y="${bottom - bh}" width="${step - 12}" height="${bh}" fill="#4a7fb5"/>`;
    });
    out += `<rect x="0" y="${bottom}" width="${W}" height="2" fill="#111"/>`;
    out += `<polyline fill="none" stroke="#111" stroke-width="4" stroke-linejoin="round" points="${hs.map((x, i) => `${i * step + step / 2},${ty(x.temperature)}`).join(" ")}"/>`;
    let iHi = 0, iLo = 0;
    hs.forEach((x, i) => { if (x.temperature > hs[iHi].temperature) iHi = i; if (x.temperature < hs[iLo].temperature) iLo = i; });
    const cx = i => Math.min(W - 18, Math.max(18, i * step + step / 2));
    const lab = (x, y, t, a = "middle", wt = 700, sz = Math.round(H / 7)) => `<text x="${x}" y="${y}" text-anchor="${a}" font-size="${sz}" font-weight="${wt}" fill="#111">${t}</text>`;
    out += lab(cx(iHi), ty(hs[iHi].temperature) - 9, Math.round(hs[iHi].temperature) + "°");
    if (iLo !== iHi) out += lab(cx(iLo), Math.min(bottom - 6, ty(hs[iLo].temperature) + 26), Math.round(hs[iLo].temperature) + "°");
    for (let i = 0; i < hs.length; i += 3) {
      const t = new Date(hs[i].datetime).toLocaleTimeString("en-GB", { hour: "2-digit", minute: "2-digit" });
      out += lab(i === 0 ? 0 : i * step + step / 2, H - 4, t, i === 0 ? "start" : "middle", 400, Math.round(H / 9));
    }
    svg.innerHTML = out;
  }

  _drawFlap() {
    if (!this._el || !this._cfg.cat_flap) return;
    const svg = this._el("flap"), W = svg.clientWidth || 400, H = svg.clientHeight || 150, top = 4, base = H - H / 6.5;
    svg.setAttribute("viewBox", `0 0 ${W} ${H}`);
    const t0 = Date.now() - 24 * 3600e3;
    let out = "";
    for (let k = 0; k < 96; k++) {
      const hr = new Date(t0 + k * 15 * 60000).getHours();
      if (hr >= 18 || hr < 7) out += `<rect x="${k / 96 * W}" y="${top}" width="${W / 96 + 0.6}" height="${base - top}" fill="#e6e6e6"/>`;
    }
    out += `<rect x="0" y="${base}" width="${W}" height="2" fill="#111"/>`;
    this._flap.forEach(f => out += `<rect x="${Math.round(f * (W - 4))}" y="${top + 6}" width="4" height="${base - top - 6}" fill="#111"/>`);
    for (let hh = 0; hh < 24; hh++) {
      const d = new Date(t0 + hh * 3600e3); d.setMinutes(0, 0, 0); const t = d.getTime() + 3600e3;
      if (new Date(t).getHours() % 6) continue;
      const x = (t - t0) / (24 * 3600e3) * W; if (x < 24 || x > W - 56) continue;
      out += `<rect x="${x - 1}" y="${base}" width="2" height="7" fill="#111"/><text x="${x}" y="${H - 4}" text-anchor="middle" font-size="${Math.round(H / 9)}" fill="#111">${new Date(t).toLocaleTimeString("en-GB", { hour: "2-digit", minute: "2-digit" })}</text>`;
    }
    out += `<text x="${W}" y="${H - 4}" text-anchor="end" font-size="${Math.round(H / 9)}" fill="#111">now</text>`;
    svg.innerHTML = out;
    this._el("visits").textContent = this._flap.length ? this._flap.length + " visits" : "";
  }
}

customElements.define("homepad-frame-card", HomepadFrameCard);
window.customCards = window.customCards || [];
window.customCards.push({ type: "homepad-frame-card", name: "HomePad photo frame", description: "Photos from the HomePad album with clock, weather, buses and cat flap." });
