// HomePad — a Home Assistant control panel for the reMarkable 2 (AppLoad app)
// Settings (address, token, tiles, Today page) live in config.qml next to this app on the
// tablet, so they can be changed over SSH without rebuilding anything.
import QtQuick 2.5

Rectangle {
    id: root
    anchors.fill: parent
    color: "white"

    signal close
    function unloading() { poll.stop(); slowPoll.stop(); cinemaPoll.stop(); feedPoll.stop(); idleTimer.stop(); photoTimer.stop(); }

    // ---------- settings (loaded from the app folder, outside resources.rcc) ----------
    property string appDir: "file:///home/root/xovi/exthome/appload/homepad/"   // the preview script points this elsewhere
    property var cfg: cfgLoader.item
    // the ?t= makes AppLoad → Reload read config.qml afresh: the QML engine caches components by URL, so without it a
    // reload picked up new code but kept the old settings
    readonly property double loadStamp: Date.now()
    Loader { id: cfgLoader; source: root.appDir + "config.qml?t=" + root.loadStamp }

    property var states: ({})          // entity_id -> state object
    property string status: "Connecting…"
    property string lastUpdate: ""
    property var pending: ({})         // entity_id -> optimistic "on"/"off" until HA confirms
    property var pendingBri: ({})      // entity_id -> optimistic brightness %
    property string page: "home"       // "home" | "today" | "lists" | "cinema" | "buses"
    property int turn: 0               // 0 = portrait, 90 / 270 = landscape (rotate button, remembered)
    readonly property bool land: turn === 90 || turn === 270

    property var daily: []             // weather forecasts
    property var hourly: []
    property var events: []            // today's calendar events [{time, summary}]
    // to-do lists (any HA todo entity): cfg.lists = [{ name, entity, kind: "shopping" | "watch" }] (or the older cfg.list)
    readonly property var allLists: cfg ? (cfg.lists ? cfg.lists : (cfg.list ? [cfg.list] : [])) : []
    property int listIdx: 0
    readonly property var curList: allLists.length ? allLists[Math.min(listIdx, allLists.length - 1)] : null
    property var listData: ({})        // entity -> items [{uid, summary}]
    readonly property var listItems: curList && listData[curList.entity] ? listData[curList.entity] : []
    function listByKind(k) { for (var i = 0; i < allLists.length; i++) if (allLists[i].kind === k) return i; return -1; }
    property var ticked: ({})          // uid -> true while HA catches up

    // ---------- Home Assistant API ----------
    function api(method, path, body, cb, fail) {
        if (!cfg) return;
        var x = new XMLHttpRequest();
        x.onreadystatechange = function () {
            if (x.readyState !== XMLHttpRequest.DONE) return;
            if (x.status >= 200 && x.status < 300) { if (cb) cb(x.responseText ? JSON.parse(x.responseText) : null); }
            else {
                root.status = x.status === 401 ? "Token rejected — check config.qml"
                             : x.status === 0 ? "Can't reach Home Assistant" : "Error " + x.status;
                if (fail) fail(x.status);
            }
        };
        x.open(method, cfg.url + path);
        x.setRequestHeader("Authorization", "Bearer " + cfg.token);
        x.setRequestHeader("Content-Type", "application/json");
        x.send(body ? JSON.stringify(body) : null);
    }

    // ---------- connection health ----------
    // A failed /api/states poll marks us offline; we then retry quickly (3 s, 5 s, 10 s, then every 15 s), work out
    // why (tablet Wi-Fi down? router reachable? battery nearly flat?) and show it big in the middle of the screen.
    property bool online: true
    property int fails: 0
    property double lastOkAt: 0
    property string why: ""                // plain-English reason for the offline panel
    property int battery: -1
    property bool charging: false
    readonly property bool showOffline: !online && fails >= 2
    function readFile(path, cb) {
        var x = new XMLHttpRequest();
        x.onreadystatechange = function () { if (x.readyState === XMLHttpRequest.DONE) cb(x.status === 0 || x.status === 200 ? (x.responseText || "").trim() : ""); };
        try { x.open("GET", "file://" + path); x.send(); } catch (e) { cb(""); }
    }
    function readBattery() {
        var bases = ["/sys/class/power_supply/max77818_battery", "/sys/class/power_supply/bq27441-0"];
        (function tryBase(i) {
            if (i >= bases.length) return;
            readFile(bases[i] + "/capacity", function (c) {
                if (c === "") { tryBase(i + 1); return; }
                root.battery = parseInt(c);
                readFile(bases[i] + "/status", function (s) { root.charging = s === "Charging" || s === "Full"; });
            });
        })(0);
    }
    function diagnose() {
        readBattery();
        readFile("/sys/class/net/wlan0/operstate", function (op) {
            if (op !== "" && op !== "up") {
                root.why = root.battery >= 0 && root.battery <= 5 && !root.charging
                    ? "The battery is at " + root.battery + "%, so the tablet has turned Wi-Fi off. Plug it in."
                    : "The tablet isn't connected to Wi-Fi. Swipe down from the top to close HomePad, then check Settings → Wi-Fi.";
                return;
            }
            // Wi-Fi link is up: can we reach the router? (any HTTP answer, even an error page, counts)
            var x = new XMLHttpRequest();
            x.onreadystatechange = function () {
                if (x.readyState !== XMLHttpRequest.DONE) return;
                root.why = x.status === 0
                    ? "The tablet is on Wi-Fi but can't reach the router. It may be reconnecting; this usually sorts itself out."
                    : "Wi-Fi is fine, but Home Assistant isn't answering. It may be restarting, or the network may be having a moment.";
            };
            x.open("GET", (cfg && cfg.routerUrl) ? cfg.routerUrl : "http://192.168.1.1/");
            x.send();
        });
    }
    function wentOffline() {
        fails++;
        if (online && fails >= 1) { online = false; }
        diagnose();
        retry.interval = fails <= 1 ? 3000 : fails === 2 ? 5000 : fails === 3 ? 10000 : 15000;
        retry.restart();
    }
    function backOnline() {
        var was = !online && fails >= 2;
        online = true; fails = 0; why = ""; lastOkAt = Date.now(); retry.stop();
        if (was) { showFlash("Connected again"); refreshToday(); if (page === "lists") refreshList(); if (page === "cinema") enterCinema(); }
    }
    Timer { id: retry; onTriggered: root.refresh() }
    // waking from sleep: the clock timer below fires late; refresh at once rather than at the next poll
    property double lastTick: Date.now()
    Timer {
        interval: 5000; running: true; repeat: true
        onTriggered: { var now = Date.now(); if (now - root.lastTick > 20000) { root.fails = 0; root.refresh(); } root.lastTick = now; }
    }

    function refresh() {
        api("GET", "/api/states", null, function (list) {
            root.backOnline();
            var m = {};
            for (var i = 0; i < list.length; i++) m[list[i].entity_id] = list[i];
            // drop optimistic values that HA has now confirmed
            var p = Object.assign({}, pending);
            for (var id in p) if (m[id] && m[id].state === p[id]) delete p[id];
            pending = p;
            var b = Object.assign({}, pendingBri);
            for (var j in b) { var s = m[j]; if (s && s.attributes && Math.abs(Math.round((s.attributes.brightness || 0) / 2.55) - b[j]) <= 2) delete b[j]; }
            pendingBri = b;
            states = m;
            status = "";
            lastUpdate = Qt.formatTime(new Date(), "hh:mm");
        }, function (code) { if (code === 0) root.wentOffline(); });
    }

    function refreshToday() {
        if (!cfg || !cfg.today) return;
        var w = cfg.today.weather;
        if (w) {
            api("POST", "/api/services/weather/get_forecasts?return_response", { entity_id: w, type: "daily" },
                function (r) { root.daily = r.service_response[w].forecast; });
            api("POST", "/api/services/weather/get_forecasts?return_response", { entity_id: w, type: "hourly" },
                function (r) { root.hourly = r.service_response[w].forecast; });
        }
        var cals = cfg.today.calendars || [];
        var start = new Date(); start.setHours(0, 0, 0, 0);
        var end = new Date(start.getTime() + 24 * 3600 * 1000);
        var found = [], left = cals.length;
        root.events = [];
        for (var i = 0; i < cals.length; i++) (function (cal) {
            api("GET", "/api/calendars/" + cal + "?start=" + start.toISOString() + "&end=" + end.toISOString(), null, function (list) {
                for (var k = 0; k < list.length; k++) {
                    var e = list[k], t = e.start.dateTime ? new Date(e.start.dateTime) : null;
                    found.push({ sort: t ? t.getTime() : 0, time: t ? Qt.formatTime(t, "HH:mm") : "All day", summary: e.summary });
                }
                if (--left === 0) { found.sort(function (a, b) { return a.sort - b.sort; }); root.events = found; }
            });
        })(cals[i]);
    }

    function refreshList(entity) {
        var id = entity || (curList ? curList.entity : "");
        if (!id) return;
        api("POST", "/api/services/todo/get_items?return_response", { entity_id: id, status: ["needs_action"] }, function (r) {
            var items = r.service_response[id].items || [];
            var t = Object.assign({}, root.ticked), uids = {};
            for (var i = 0; i < items.length; i++) uids[items[i].uid] = true;
            for (var u in t) if (t[u].entity === id && !uids[u]) delete t[u];   // forget ticks HA has confirmed
            root.ticked = t;
            var d = Object.assign({}, root.listData); d[id] = items; root.listData = d;
        });
    }
    // handwritten items → Claude (via OpenRouter) → the shopping list
    property bool reading: false
    function addWritten() {
        if (reading || listInk.isEmpty || !curList) return;
        reading = true;
        var L = curList, watch = L.kind === "watch";
        listInk.exportImage(function (img) {
            var x = new XMLHttpRequest();
            x.onreadystatechange = function () {
                if (x.readyState !== XMLHttpRequest.DONE) return;
                root.reading = false;
                if (x.status !== 200) { root.status = x.status === 0 ? "No internet connection" : "Couldn't read that (" + x.status + ")"; return; }
                try {
                    var t = JSON.parse(x.responseText).choices[0].message.content;
                    var items = JSON.parse(t.substring(t.indexOf("["), t.lastIndexOf("]") + 1));
                    for (var i = 0; i < items.length; i++)
                        api("POST", "/api/services/todo/add_item", { entity_id: L.entity, item: items[i] });
                    root.status = items.length ? "Added " + items.join(", ") : "Couldn't find any items";
                    if (items.length) { listInk.clear(); listLater.restart(); if (watch) root.refreshList(L.entity); }
                } catch (e) { root.status = "Couldn't read that"; }
            };
            x.open("POST", (cfg.apiBase || "https://openrouter.ai") + "/api/v1/chat/completions");
            x.setRequestHeader("Authorization", "Bearer " + cfg.openrouterKey);
            x.setRequestHeader("Content-Type", "application/json");
            x.send(JSON.stringify({ model: cfg.model || "anthropic/claude-sonnet-5.5", max_tokens: 400, messages: [{ role: "user", content: [
                { type: "image_url", image_url: { url: img } },
                { type: "text", text: (watch
                    ? "This is a handwritten list of TV series and films we want to watch. Reply with only a JSON array of the titles, each written "
                      + "as its official title with normal capitalisation (e.g. [\"Slow Horses\", \"For All Mankind\", \"Planet Earth III\"]); if a note "
                      + "says 'latest' or 'new' series, use the newest one you know of. Ignore crossed-out words and doodles. Already on the list: "
                    : "This is a handwritten shopping list. Reply with only a JSON array of the items, each as a short capitalised name "
                      + "(e.g. [\"Oat milk\", \"Bin bags\"]). Ignore crossed-out words and doodles. Already on the list: ")
                    + JSON.stringify(root.listItems.map(function (i) { return i.summary; })) + " — leave those out." } ] }] }));
        });
    }
    Timer { id: listLater; interval: 1500; onTriggered: root.refreshList() }

    function tickItem(it, entity) {
        var id = entity || curList.entity;
        var t = Object.assign({}, root.ticked);
        var done = !t[it.uid];
        if (done) t[it.uid] = { entity: id }; else delete t[it.uid];
        root.ticked = t;
        api("POST", "/api/services/todo/update_item", { entity_id: id, item: it.uid, status: done ? "completed" : "needs_action" });
    }

    function stateOf(id) {
        if (pending[id] !== undefined) return pending[id];
        var s = states[id];
        return s ? s.state : "unknown";
    }
    function attr(id, a) { var s = states[id]; return s && s.attributes ? s.attributes[a] : undefined; }
    function isOn(id) { var v = stateOf(id); return v === "on" || v === "playing" || v === "open"; }
    function brightness(id) {          // 0–100
        if (pendingBri[id] !== undefined) return pendingBri[id];
        if (!isOn(id)) return 0;
        var b = attr(id, "brightness");
        return b === undefined || b === null ? 100 : Math.max(1, Math.round(b / 2.55));
    }

    // controls shared by the Rooms page and the Cinema tab:
    // entity = toggle; entities = toggle together (any on → all off); action = script/scene (shown "on" while every
    // state in onWhen matches); scenes = a row of scene buttons (see tapScene)
    function itemOn(m) {
        if (m.onWhen) return Object.keys(m.onWhen).every(function (e) { return stateOf(e) === m.onWhen[e]; });
        if (m.entities) return m.entities.some(function (e) { return isOn(e); });
        return m.entity ? isOn(m.entity) : false;
    }
    function itemTap(m) {
        if (m.action) return tap({ action: m.action, name: m.name });
        if (m.entities) { var on = itemOn(m); return tap({ all_off: on ? m.entities : null, all_on: on ? null : m.entities, name: m.name }); }
        return tap({ entity: m.entity, name: m.name });
    }
    function itemState(m) {
        if (m.entity && stateOf(m.entity) === "unavailable") return "offline";
        if (m.action && !m.onWhen) return m.hint || "";
        var on = itemOn(m);
        if (on && m.entity && m.entity.indexOf("light.") === 0) { var b = brightness(m.entity); if (b > 0 && b < 100) return b + "%"; }
        return on ? (m.onText || "On") : (m.offText || "Off");
    }
    // a room's sensor line: plain text, never a control. kind door → "Window shut/open"; power → "<label> running"
    // (hidden when idle); otherwise "<label> <value>" (label optional)
    function sensorText(x) {
        var v = stateOf(x.entity);
        if (v === "unavailable" || v === "unknown" || v === "") return "";
        if (x.kind === "door") return (x.label || x.name) + (v === "on" ? " open" : " shut");
        if (x.kind === "power") return statusAlert(x) ? (x.label || x.name) + " running" : "";
        if (x.kind === "media") return (x.label || "TV") + " " + statusText(x);
        var t = statusText(x);
        return x.after ? t + " " + x.after : (x.label ? x.label + " " + t : t);
    }
    // summary figures across the top of the Rooms page: [big, small]
    function summaryFig(x) {
        if (x.kind === "lights") {
            var ids = x.entities || [], n = ids.filter(function (e) { return isOn(e); }).length;
            return [n === 0 ? "All off" : n + (n === 1 ? " light" : " lights"), n === 0 ? "lights" : "on"];
        }
        if (x.kind === "doors") {
            var open = (x.entities || []).filter(function (d) { return stateOf(d.entity) === "on"; });
            return open.length ? [open[0].name, open.length > 1 ? "and " + (open.length - 1) + " more open" : "is open"] : ["Shut", "doors & windows"];
        }
        if (x.kind === "bins") {
            var bd = binDays(); if (!bd.length) return ["—", "bins"];
            var d = bd[0].days;
            return [d === 0 ? "Today" : d === 1 ? "Tonight" : Qt.formatDate(bd[0].date, "dddd"), "bins: " + bd[0].what];
        }
        if (x.kind === "weather") {
            var w = x.entity || (cfg.today && cfg.today.weather);
            if (!w || !states[w]) return ["—", "outside"];
            return [Math.round(attr(w, "temperature")) + "°", "outside, " + shortCondition(stateOf(w))];
        }
        return [statusText(x), x.name || ""];
    }
    property bool menuOpen: false

    // sparklines: last 24 h of each room sensor marked spark: true, ~48 points each
    property var sparks: ({})
    function refreshSparks() {
        if (!cfg || !cfg.rooms) return;
        var ids = [];
        cfg.rooms.forEach(function (r) { (r.sensors || []).forEach(function (x) { if (x.spark && ids.indexOf(x.entity) < 0) ids.push(x.entity); }); });
        if (!ids.length) return;
        var t0 = Date.now() - 24 * 3600 * 1000;
        api("GET", "/api/history/period/" + new Date(t0).toISOString() + "?filter_entity_id=" + ids.join(",") + "&minimal_response&no_attributes", null, function (r) {
            var out = {};
            (r || []).forEach(function (rows) {
                if (!rows.length) return;
                var id = rows[0].entity_id, buckets = [];
                for (var i = 0; i < rows.length; i++) {
                    var v = Number(rows[i].state); if (isNaN(v)) continue;
                    var b = Math.min(47, Math.floor((new Date(rows[i].last_changed).getTime() - t0) / (1800 * 1000)));
                    if (b < 0) b = 0;
                    buckets[b] = v;            // last value in each half hour
                }
                var pts = [], last = null;
                for (var k = 0; k < 48; k++) { if (buckets[k] !== undefined) last = buckets[k]; if (last !== null) pts.push(last); }
                out[id] = pts;
            });
            root.sparks = out;
        });
    }
    Timer { interval: 15 * 60000; running: !!(cfg && cfg.rooms); repeat: true; triggeredOnStart: true; onTriggered: root.refreshSparks() }

    // scene tiles: { name, scenes: [{name, scene} | {name, off: true}], lights: [...], select: input_select, script }
    property var sceneChosen: ({})          // name → scene tapped just now, until the select catches up
    function activeScene(t) {
        var anyOn = (t.lights || []).some(function (e) { return isOn(e); });
        if (!anyOn) return "";
        var cur = sceneChosen[t.name] || (t.select ? stateOf(t.select) : "");
        for (var i = 0; i < t.scenes.length; i++) if (t.scenes[i].scene && t.scenes[i].scene === cur) return t.scenes[i].name;
        return "";
    }
    function sceneOn(t, s) {
        if (s.off) return !(t.lights || []).some(function (e) { return isOn(e); });
        return activeScene(t) === s.name;
    }
    function tapScene(t, s) {
        var c = Object.assign({}, sceneChosen), p = Object.assign({}, pending);
        if (s.off) {
            api("POST", "/api/services/homeassistant/turn_off", { entity_id: t.lights });
            for (var i = 0; i < t.lights.length; i++) p[t.lights[i]] = "off";
        } else {
            api("POST", "/api/services/script/turn_on", { entity_id: t.script || "script.kitchen_scene", variables: { scene: s.scene } });
            c[t.name] = s.scene; if (t.lights.length) p[t.lights[0]] = "on";
        }
        sceneChosen = c; pending = p; soon.restart();
        sceneClear.restart();
    }
    Timer { id: sceneClear; interval: 8000; onTriggered: root.sceneChosen = ({}) }

    function tap(t) {
        if (t.action) {                                    // run a script / scene / button
            var dom = t.action.split(".")[0];
            var svc = (dom === "button") ? "press" : "turn_on";
            api("POST", "/api/services/" + dom + "/" + svc, { entity_id: t.action });
            showFlash("Done · " + t.name);
            return;
        }
        if (t.all_on) {
            api("POST", "/api/services/homeassistant/turn_on", { entity_id: t.all_on });
            var p2 = Object.assign({}, pending); for (var j = 0; j < t.all_on.length; j++) p2[t.all_on[j]] = "on"; pending = p2;
            soon.restart(); return;
        }
        if (t.all_off) {
            api("POST", "/api/services/homeassistant/turn_off", { entity_id: t.all_off });
            var p = Object.assign({}, pending); for (var i = 0; i < t.all_off.length; i++) p[t.all_off[i]] = "off"; pending = p;
            soon.restart(); return;
        }
        var on = isOn(t.entity);
        api("POST", "/api/services/homeassistant/" + (on ? "turn_off" : "turn_on"), { entity_id: t.entity });
        var q = Object.assign({}, pending); q[t.entity] = on ? "off" : "on"; pending = q;
        var b = Object.assign({}, pendingBri); delete b[t.entity]; pendingBri = b;
        soon.restart();
    }

    function setBrightness(id, pct) {
        api("POST", "/api/services/light/turn_on", { entity_id: id, brightness_pct: pct });
        var q = Object.assign({}, pending); q[id] = "on"; pending = q;
        var b = Object.assign({}, pendingBri); b[id] = pct; pendingBri = b;
        soon.restart();
    }

    function showFlash(txt) { flash.text = txt; flash.visible = true; flashTimer.restart(); }

    Timer { id: poll; interval: (cfg && cfg.refreshSeconds ? cfg.refreshSeconds : 20) * 1000; repeat: true; running: !!cfg; triggeredOnStart: true; onTriggered: { refresh(); if (root.page === "lists") refreshList(); } }
    Timer { id: slowPoll; interval: 30 * 60 * 1000; repeat: true; running: !!cfg; triggeredOnStart: true; onTriggered: refreshToday() }
    Timer { id: soon; interval: 1500; onTriggered: refresh() }
    Timer { id: flashTimer; interval: 2500; onTriggered: flash.visible = false }

    Component.onCompleted: {
        // mornings open on the Today page
        var h = new Date().getHours();
        page = (h >= 4 && h < 10) ? "today" : "home";
        // remembered orientation
        var x = new XMLHttpRequest();
        x.onreadystatechange = function () {
            if (x.readyState === XMLHttpRequest.DONE && x.responseText) {
                try { var t = JSON.parse(x.responseText).turn; if (t === 0 || t === 90 || t === 270) root.turn = t; } catch (e) {}
            }
        };
        x.open("GET", root.appDir + "state.json"); x.send();
    }
    function rotate() {
        turn = turn === 0 ? 90 : turn === 90 ? 270 : 0;
        var x = new XMLHttpRequest();
        x.open("PUT", root.appDir + "state.json"); x.send(JSON.stringify({ turn: turn }));
    }

    // ---------- Cinema room ----------
    // The Fire TV is driven by HA scripts (default script.cinema_feed / cinema_now / cinema_open / cinema_key, renameable
    // with cfg.cinema.scripts) that run ADB
    // commands; their output lands in the player's adb_response attribute, so those reads go through one queue.
    readonly property var cin: cfg && cfg.cinema ? cfg.cinema : null
    function cinScript(k) { return (cin && cin.scripts && cin.scripts[k]) ? cin.scripts[k].replace(/^script\./, "") : "cinema_" + k; }

    // ---------- bins ----------
    // cfg.bins = { entity: "sensor.bins" (Waste Collection Schedule, details "upcoming": attributes "YYYY-MM-DD": "A, B"),
    //   names: { council container name: short name }, weekly: [containers collected every week] }. The council only gives
    // each container's next date, so `weekly` ones are added to the later dates too.
    readonly property var binsCfg: cfg && cfg.bins ? cfg.bins : null
    function binDays() {        // [{ date, days, what }] soonest first
        if (!binsCfg || !states[binsCfg.entity]) return [];
        var a = states[binsCfg.entity].attributes || {}, names = binsCfg.names || {}, weekly = binsCfg.weekly || [];
        var keys = Object.keys(a).filter(function (k) { return /^\d{4}-\d{2}-\d{2}$/.test(k); }).sort();
        var n = clock.now, t0 = new Date(n.getFullYear(), n.getMonth(), n.getDate()), out = [];
        for (var i = 0; i < keys.length; i++) {
            var p = keys[i].split("-"), d = new Date(Number(p[0]), Number(p[1]) - 1, Number(p[2]));
            var days = Math.round((d - t0) / 86400000);
            if (days < 0) continue;
            var raw = String(a[keys[i]]).split(", ");
            if (out.length) for (var w = 0; w < weekly.length; w++) if (raw.indexOf(weekly[w]) < 0) raw.push(weekly[w]);
            var what = [];
            for (var j = 0; j < raw.length; j++) { var nm = names[raw[j]] || raw[j]; if (what.indexOf(nm) < 0) what.push(nm); }
            out.push({ date: d, days: days, what: what.join(", ") });
        }
        return out;
    }
    function binWhen(b) { return b.days === 0 ? "today" : b.days === 1 ? "tomorrow" : Qt.formatDate(b.date, "ddd d MMM"); }

    // ---------- buses ----------
    // cfg.buses = { name, entity: "sensor.buses_into_town", label, walkMinutes } — the sensor is filled every minute by
    // Home Assistant (packages/buses.yaml, from bustimes.org), so the tablet never talks to bustimes itself.
    readonly property var bus: cfg && cfg.buses ? cfg.buses : null
    function busMinutes(hhmm) {
        if (!hhmm) return 9999;
        var p = hhmm.split(":"), n = clock.now;
        var d = (Number(p[0]) * 60 + Number(p[1])) - (n.getHours() * 60 + n.getMinutes());
        if (d < -120) d += 1440;
        return d;
    }
    function busRows() {
        if (!bus || !states[bus.entity]) return [];
        var deps = states[bus.entity].attributes.departures || [], out = [];
        for (var i = 0; i < deps.length && out.length < 10; i++) {
            var r = deps[i], m = busMinutes(r.expected || r.sched);
            if (m < -1) continue;                                           // already gone
            out.push({ line: r.line, dest: r.dest, live: !!r.expected, mins: m, time: r.expected || r.sched, sched: r.sched,
                       late: r.expected && r.expected !== r.sched ? busMinutes(r.expected) - busMinutes(r.sched) : 0 });
        }
        return out;
    }
    property var shelf: []              // [{name, items:[{title, sub, desc, app, pkg, uri, cmp, ok, cw}]}]
    property string shelfTime: ""
    property bool shelfLoading: false
    property double shelfAt: 0
    property var tvNow: ({ awake: false, pkg: "", app: "", state: "", title: "" })
    property var posters: ({})          // title -> image URL ("" = none found)
    property var adbQueue: []
    property bool adbBusy: false
    readonly property var appNames: ({
        "com.netflix.ninja": "Netflix", "uk.co.bbc.iplayer": "BBC iPlayer", "com.channel4.ondemand": "Channel 4",
        "air.ITVMobilePlayer": "ITVX", "com.disney.disneyplus": "Disney+", "com.bskyb.nowtv.beta": "NOW",
        "com.apple.atve.amazon.appletv": "Apple TV", "uk.co.uktv.dave": "U", "com.amazon.avod": "Prime Video",
        "com.amazon.avod.thirdpartyclient": "Prime Video", "com.amazon.firetv.youtube": "YouTube",
        "tv.twitch.android.viewer": "Twitch", "com.amazon.tv.launcher": "Home screen", "com.amazon.tahoe": "Amazon Kids" })
    function appName(pkg) { return appNames[pkg] || pkg; }

    function adbRun(script, cb) { var q = adbQueue.slice(); q.push({ script: script, cb: cb }); adbQueue = q; pumpAdb(); }
    function pumpAdb() {
        if (adbBusy || adbQueue.length === 0 || !cin) return;
        var q = adbQueue.slice(), job = q.shift(); adbQueue = q; adbBusy = true;
        function done(txt) { root.adbBusy = false; if (job.cb) job.cb(txt); root.pumpAdb(); }
        api("POST", "/api/services/script/" + job.script, {}, function () {
            api("GET", "/api/states/" + cin.player, null, function (s) {
                done(s && s.attributes && s.attributes.adb_response ? s.attributes.adb_response : "");
            }, function () { done(""); });
        }, function () { done(""); });
    }

    function parseFeed(txt) {
        var at = txt.indexOf("\n@@"), links = {}, recs = [], cur = null, i, l;
        if (at < 0) return [];
        var tail = txt.substring(at + 3).split("\n");
        for (i = 0; i < tail.length; i++) {
            l = tail[i]; if (l.indexOf("H ") !== 0) continue;
            var a = l.split(" "); links[a[1]] = { uri: a[2] || "-", cmp: a[3] || "-" };
        }
        var head = txt.substring(0, at).split("\n");
        for (i = 0; i < head.length; i++) {
            l = head[i]; var k = l.substring(0, 2), v = l.substring(2);
            if (k === "R ") { var p = v.split(" "); cur = { pkg: p[0], group: p[1] || "-" }; recs.push(cur); }
            else if (!cur) continue;
            else if (k === "I ") cur.hash = v;
            else if (k === "T ") cur.title = v;
            else if (k === "X ") cur.text = v;
            else if (k === "C ") cur.id = v;
        }
        var order = (cin && cin.apps) ? cin.apps : ["com.netflix.ninja", "uk.co.bbc.iplayer", "com.channel4.ondemand"];
        var per = (cin && cin.perApp) ? cin.perApp : 6;
        var cw = [], byApp = {}, seen = {};
        for (i = 0; i < recs.length; i++) {
            var r = recs[i]; if (r.pkg === "-" || !r.title) continue;
            var ln = links[r.hash], uri = ln && ln.uri !== "-" ? ln.uri : (r.pkg === "com.netflix.ninja" && r.id ? "netflix://title/" + r.id : "");
            if (!uri) continue;
            var text = r.text || "", it = { pkg: r.pkg, app: appName(r.pkg), uri: uri, cmp: ln && ln.cmp !== "-" ? ln.cmp : "",
                                            ok: r.pkg === "com.netflix.ninja", cw: r.group === "continueWatching" };
            if (it.cw) {            // "Show, Episode 3"
                var c = text.indexOf(", ");
                it.title = c > 0 ? text.substring(0, c) : (text || "Continue watching");
                it.sub = c > 0 ? text.substring(c + 2) : ""; it.desc = "Pick up where you left off";
                cw.push(it); continue;
            }
            it.title = r.title;
            var d = text.indexOf(" - ");     // "Series 1, Episode 1 - Gemma appears to…"
            if (d > 0 && d < 50) { it.sub = text.substring(0, d); it.desc = text.substring(d + 3); }
            else { it.sub = ""; it.desc = text; }
            if (seen[r.pkg + it.title]) continue; seen[r.pkg + it.title] = true;
            if (!byApp[r.pkg]) byApp[r.pkg] = [];
            if (byApp[r.pkg].length < per) byApp[r.pkg].push(it);
        }
        var out = [];
        if (cw.length) out.push({ name: "Continue watching", items: cw });
        for (i = 0; i < order.length; i++) if (byApp[order[i]]) out.push({ name: "On " + appName(order[i]), items: byApp[order[i]] });
        return out;
    }
    function refreshShelf() {
        if (!cin || shelfLoading) return;
        shelfLoading = true;
        adbRun(cinScript("feed"), function (txt) {
            root.shelfLoading = false;
            var s = parseFeed(txt);
            if (s.length) { root.shelf = s; root.shelfAt = Date.now(); root.shelfTime = Qt.formatTime(new Date(), "HH:mm"); findPosters(); }
        });
    }

    function parseNow(txt) {
        var m = /mCurrentFocus=Window\{\S+ \S+ ([A-Za-z0-9_.]+)\//.exec(txt);
        if (!m) return { awake: false, pkg: "", app: "", state: "", title: "" };
        var pkg = m[1], lines = txt.split("\n"), cur = "", st = {}, desc = {};
        for (var i = 0; i < lines.length; i++) {
            var l = lines[i], p = /package=([A-Za-z0-9_.]+)/.exec(l), s = /PlaybackState \{state=(\d+)/.exec(l), d = /description=([^,]*)/.exec(l);
            if (p) cur = p[1]; else if (s && cur) st[cur] = Number(s[1]); else if (d && cur && d[1] !== "null") desc[cur] = d[1];
        }
        return { awake: true, pkg: pkg, app: appName(pkg),
                 state: st[pkg] === 3 ? "playing" : st[pkg] === 2 ? "paused" : "", title: desc[pkg] || "" };
    }
    function refreshNow() {
        if (!cin) return;
        if (stateOf(cin.player) === "off") { tvNow = { awake: false, pkg: "", app: "", state: "", title: "" }; return; }
        adbRun(cinScript("now"), function (txt) { if (txt) root.tvNow = root.parseNow(txt); });
    }

    // posters from TVmaze (free, no key); only kept when the show name matches exactly
    property var posterQueue: []   // looked up one at a time (TVmaze allows ~20 requests / 10 s)
    function findPosters() {
        var q = posterQueue.slice(), p = posters;
        for (var i = 0; i < shelf.length; i++) for (var j = 0; j < shelf[i].items.length; j++) {
            var t = shelf[i].items[j].title;
            if (p[t] === undefined && q.indexOf(t) < 0) q.push(t);
        }
        posterQueue = q; if (!posterTimer.running) posterTimer.start();
    }
    Timer {
        id: posterTimer; interval: 700; repeat: true
        onTriggered: {
            if (root.posterQueue.length === 0) { stop(); return; }
            var q = root.posterQueue.slice(), t = q.shift(); root.posterQueue = q;
            var x = new XMLHttpRequest();
            x.onreadystatechange = function () {
                if (x.readyState !== XMLHttpRequest.DONE) return;
                var url = "";
                try {
                    var r = JSON.parse(x.responseText);
                    if (r && r.image && r.name && r.name.toLowerCase() === t.toLowerCase()) url = (r.image.medium || "").replace("http://static.tvmaze.com", "https://static.tvmaze.com");
                } catch (e) {}
                var p = Object.assign({}, root.posters); p[t] = url; root.posters = p;
            };
            x.open("GET", (cin && cin.posterApi ? cin.posterApi : "https://api.tvmaze.com") + "/singlesearch/shows?q=" + encodeURIComponent(t));
            x.send();
        }
    }

    // Netflix asks "Who's watching?" whenever it starts fresh, so OK is only pressed for you when Netflix is
    // already the open app (profile chosen); otherwise pick the profile with the arrows and press OK yourself.
    property string hint: ""
    function openItem(it) {
        var warm = it.pkg === "com.netflix.ninja" && tvNow.pkg === "com.netflix.ninja";
        api("POST", "/api/services/script/turn_on", { entity_id: "script." + cinScript("open"),
            variables: { uri: it.uri, pkg: it.pkg, cmp: it.cmp, ok: it.ok && warm } });
        showFlash("Opening " + it.title + (stateOf(cin.player) === "off" ? " · TV on" : ""));
        hint = it.pkg === "com.netflix.ninja" && !warm ? "If Netflix asks who's watching, pick with the arrows and press OK, then OK again to play."
             : it.pkg === "com.channel4.ondemand" ? "Channel 4 opens the programme page: press OK to play." : "";
        hintTimer.restart();
        cinemaSoon.restart();
    }
    Timer { id: hintTimer; interval: 60000; onTriggered: root.hint = "" }
    readonly property string watchEntity: cin && cin.watchlist ? cin.watchlist : (listByKind("watch") >= 0 ? allLists[listByKind("watch")].entity : "")
    function shelfMatch(title) {        // a to-watch title that's also on the shelf can be opened directly
        var t = (title || "").toLowerCase().replace(/^the /, "");
        for (var i = 0; i < shelf.length; i++) for (var j = 0; j < shelf[i].items.length; j++) {
            var u = shelf[i].items[j].title.toLowerCase().replace(/^the /, "");
            if (u === t) return shelf[i].items[j];
        }
        return null;
    }
    function tvKey(k) {
        api("POST", "/api/services/script/turn_on", { entity_id: "script." + cinScript("key"), variables: { key: k } });
        if (k === "play_pause" && tvNow.state) { var n = Object.assign({}, tvNow); n.state = tvNow.state === "playing" ? "paused" : "playing"; tvNow = n; }
        cinemaSoon.restart();
    }
    function tvVolume(dir) {     // cin.volume = { up: "script.…", down: "script.…" } once something can reach the TV
        var e = cin.volume[dir]; if (!e) return;
        api("POST", "/api/services/" + e.split(".")[0] + "/turn_on", { entity_id: e });
    }
    function tvService(svc, extra) {
        var b = { entity_id: cin.player }; if (extra) for (var k in extra) b[k] = extra[k];
        api("POST", "/api/services/media_player/" + svc, b);
        if (svc === "turn_on" || svc === "turn_off") { var p = Object.assign({}, pending); p[cin.player] = svc === "turn_on" ? "idle" : "off"; pending = p; soon.restart(); cinemaSoon.restart(); }
    }
    Timer { id: cinemaPoll; interval: 15000; repeat: true; running: root.page === "cinema" && !!root.cin; triggeredOnStart: true; onTriggered: root.refreshNow() }
    Timer { id: cinemaSoon; interval: 6000; onTriggered: root.refreshNow() }
    Timer { id: feedPoll; interval: 15 * 60 * 1000; repeat: true; running: root.page === "cinema" && !!root.cin; onTriggered: { root.refreshShelf(); if (root.watchEntity) root.refreshList(root.watchEntity); } }
    function enterCinema() { if (Date.now() - shelfAt > 10 * 60 * 1000) refreshShelf(); refreshNow(); if (watchEntity) refreshList(watchEntity); }

    // ---------- layout ----------
    readonly property int pad: 48
    readonly property int gap: 24
    readonly property int tabH: 120
    QtObject { id: clock; property date now: new Date() }
    Timer { interval: 30000; running: true; repeat: true; onTriggered: clock.now = new Date() }

    // ---------- helpers ----------
    function statusText(it) {
        var v = stateOf(it.entity);
        if (v === "unavailable" || v === "unknown") return "—";
        if (it.kind === "bins") { var bd = binDays(); return bd.length ? bd[0].what : "—"; }
        if (it.kind === "door") return v === "on" ? "OPEN" : "closed";
        if (it.kind === "power") { var w = Number(v); return w > (it.threshold || 8) ? "running · " + (w >= 1000 ? (w / 1000).toFixed(1) + " kW" : Math.round(w) + " W") : "idle"; }
        if (it.kind === "media") { if (v === "playing") { var app = attr(it.entity, "app_name"); return app ? "▶ " + app : "playing"; } return v === "off" || v === "standby" ? "off" : v; }
        var n = Number(v); var u = it.unit !== undefined ? it.unit : (attr(it.entity, "unit_of_measurement") || "");
        return isNaN(n) ? v : (it.decimals !== undefined ? n.toFixed(it.decimals) : n) + u;
    }
    function statusAlert(it) {
        var v = stateOf(it.entity);
        if (it.kind === "door") return v === "on";
        if (it.kind === "bins") { var bd = binDays(); return bd.length > 0 && (bd[0].days === 1 || (bd[0].days === 0 && clock.now.getHours() < 12)); }
        if (it.kind === "power") return Number(v) > (it.threshold || 8);
        if (it.kind === "media") return v === "playing";
        if (it.alertAbove !== undefined) return Number(v) > it.alertAbove;
        return false;
    }
    function conditionText(c) {
        var m = { "clear-night": "Clear", "cloudy": "Cloudy", "fog": "Foggy", "hail": "Hail", "lightning": "Thunder",
                  "lightning-rainy": "Thunderstorms", "partlycloudy": "Partly cloudy", "pouring": "Heavy rain", "rainy": "Rain",
                  "snowy": "Snow", "snowy-rainy": "Sleet", "sunny": "Sunny", "windy": "Windy", "windy-variant": "Windy and cloudy",
                  "exceptional": "Unusual weather" };
        return m[c] || c || "";
    }
    function shortCondition(c) {
        var m = { "clear-night": "clear", "partlycloudy": "some cloud", "lightning-rainy": "storms", "snowy-rainy": "sleet", "windy-variant": "windy" };
        return m[c] || conditionText(c).toLowerCase();
    }
    function guessIcon(t) {
        var n = (t.name || "").toLowerCase();
        if (t.all_off) return "alloff";
        if (n.indexOf("blanket") >= 0) return "blanket";
        if (n.indexOf("cat") >= 0) return "cat";
        if (n.indexOf("lamp") >= 0) return "lamp";
        if (n.indexOf("dehumid") >= 0) return "droplet";
        if (n.indexOf("tv") >= 0) return "tv";
        if (n.indexOf("christmas") >= 0) return "tree";
        if (n.indexOf("light") >= 0) return "bulb";
        return "";
    }
    function iconFor(c) {
        var known = ["clear-night", "cloudy", "exceptional", "fog", "hail", "lightning", "lightning-rainy", "partlycloudy",
                     "pouring", "rainy", "snowy", "snowy-rainy", "sunny", "windy", "windy-variant"];
        return "qrc:/ui/icons/" + (known.indexOf(c) >= 0 ? c : "cloudy") + ".png";
    }
    function alertItems() {                     // status lines that need attention right now
        var out = [], st = cfg ? cfg.status : [];
        for (var i = 0; i < st.length; i++) if (statusAlert(st[i]) || st[i].always) out.push(st[i]);
        return out;
    }
    function rainText(mm) { return !mm ? "dry" : (mm < 1 ? "a little rain" : Math.round(mm) + " mm rain"); }
    function sunText() {
        var s = states["sun.sun"]; if (!s) return "";
        var r = new Date(s.attributes.next_rising), t = new Date(s.attributes.next_setting);
        return "Sunrise " + Qt.formatTime(r, "HH:mm") + "  ·  sunset " + Qt.formatTime(t, "HH:mm");
    }
    function nextHours() {                      // six slots, two hours apart
        var out = [];
        for (var i = 0; i < root.hourly.length && out.length < 6; i += 2) {
            var h = root.hourly[i];
            out.push({ time: Qt.formatTime(new Date(h.datetime), "HH:mm"), temperature: h.temperature, condition: h.condition });
        }
        return out;
    }
    function houseNotes() {
        var out = [], st = cfg ? cfg.status : [], quiet = [];
        for (var i = 0; i < st.length; i++) {
            var it = st[i], v = stateOf(it.entity);
            if (v === "unavailable" || v === "unknown") continue;
            if (it.kind === "door" && v === "on") out.push(it.name + " is open");
            else if (it.kind === "power" && statusAlert(it)) out.push(it.name + " is " + statusText(it));
            else if (it.alertAbove !== undefined && statusAlert(it)) out.push(it.name + " is high (" + statusText(it) + ")");
        }
        var temps = cfg && cfg.today && cfg.today.temperatures ? cfg.today.temperatures : [];
        var parts = [];
        for (var j = 0; j < temps.length; j++) { var n = Number(stateOf(temps[j].entity)); if (!isNaN(n)) parts.push(temps[j].name + " " + n.toFixed(1) + "°"); }
        if (out.length === 0) out.push("All quiet: doors shut, nothing running");
        return out;
    }

    // ---------- photo frame ----------
    // After a few idle minutes HomePad turns into a landscape photo frame: a photo from the shared album (prepared by
    // Home Assistant's homepad_photos.py as 1872×1404 16-grey PNGs that fade into white at the bottom), with the
    // time, the next 12 hours of temperature and rain, cat-flap activity and the next bus on the "paper" below.
    // Any tap goes back to the controls. cfg.frame = { photos: "/local/homepad/<folder>/", idleMinutes, minutes,
    // turn (90 or 270), catFlap: "binary_sensor…" } — leave it out to turn the frame off.
    readonly property var frameCfg: cfg && cfg.frame ? cfg.frame : null
    property bool framing: false
    property var photos: []
    property int photoIdx: -1
    property string photoUrl: ""
    property var flapTicks: []          // visit times as fractions of the last 24 h (0 = 24 h ago, 1 = now)
    function touched() { if (frameCfg) idleTimer.restart(); }
    function loadPhotos(then) {
        if (!frameCfg || !frameCfg.photos) return;
        var x = new XMLHttpRequest();
        x.onreadystatechange = function () {
            if (x.readyState !== XMLHttpRequest.DONE) return;
            try {
                var list = JSON.parse(x.responseText).photos.map(function (p) { return p.file; });
                for (var i = list.length - 1; i > 0; i--) { var j = Math.floor(Math.random() * (i + 1)); var t = list[i]; list[i] = list[j]; list[j] = t; }
                root.photos = list; root.photoIdx = -1;
            } catch (e) {}
            if (then) then();
        };
        x.open("GET", cfg.url + frameCfg.photos + "index.json?t=" + Date.now()); x.send();
    }
    function nextPhoto() {
        if (!photos.length) return;
        if (photoIdx + 1 >= photos.length) { loadPhotos(function () { if (root.photos.length) { root.photoIdx = 0; root.photoUrl = cfg.url + frameCfg.photos + root.photos[0]; } }); return; }
        photoIdx++;
        photoUrl = cfg.url + frameCfg.photos + photos[photoIdx];
    }
    function prevPhoto() {
        if (!photos.length) return;
        photoIdx = (photoIdx - 1 + photos.length) % photos.length;
        photoUrl = cfg.url + frameCfg.photos + photos[photoIdx];
    }
    function startFrame(manual) {
        if (!frameCfg || framing || (!manual && (page === "cinema" || showOffline))) return;
        framing = true;
        refreshToday(); refreshFlap();
        if (photos.length) nextPhoto(); else loadPhotos(nextPhoto);
    }
    function stopFrame() { framing = false; idleTimer.restart(); refresh(); clearScreen(); }
    // e-ink ghosting: after the dithered photo, flash the whole screen black then white so the panel does a
    // full clean redraw instead of leaving the photo's imprint under the controls
    function clearScreen() { cleaner.color = "black"; cleaner.visible = true; cleanStep.restart(); }
    Timer { id: cleanStep; interval: 350; onTriggered: { if (cleaner.color == "#000000") { cleaner.color = "white"; restart(); } else cleaner.visible = false; } }
    function refreshFlap() {
        if (!frameCfg || !frameCfg.catFlap) return;
        var start = new Date(Date.now() - 24 * 3600 * 1000);
        api("GET", "/api/history/period/" + start.toISOString() + "?filter_entity_id=" + frameCfg.catFlap + "&minimal_response&no_attributes", null, function (r) {
            var out = [], rows = r && r.length ? r[0] : [], t0 = start.getTime();
            for (var i = 0; i < rows.length; i++) {
                if (rows[i].state !== "on") continue;
                var f = (new Date(rows[i].last_changed).getTime() - t0) / (24 * 3600 * 1000);
                if (f >= 0 && f <= 1) out.push(f);
            }
            root.flapTicks = out;
        });
    }
    function next12() { return root.hourly.slice(0, 12); }
    Timer { id: idleTimer; interval: (root.frameCfg && root.frameCfg.idleMinutes ? root.frameCfg.idleMinutes : 5) * 60000; running: !!root.frameCfg && !root.framing; onTriggered: root.startFrame() }
    Timer { id: photoTimer; interval: (root.frameCfg && root.frameCfg.minutes ? root.frameCfg.minutes : 20) * 60000; repeat: true; running: root.framing; onTriggered: { root.nextPhoto(); root.refreshFlap(); } }
    onHourlyChanged: if (typeof frameWeather !== "undefined") frameWeather.requestPaint()
    onFlapTicksChanged: if (typeof frameFlap !== "undefined") frameFlap.requestPaint()

    Item {
        id: view
        anchors.centerIn: parent
        width: root.land ? root.height : root.width
        height: root.land ? root.width : root.height
        rotation: root.turn

        // header (shared)
        Item {
            id: header
            x: root.pad; y: root.pad; width: view.width - 2 * root.pad; height: 120
            Text { text: root.page === "today" ? Qt.formatDate(clock.now, "dddd d MMMM") : root.page === "cinema" && root.cin ? (root.cin.title || "Cinema room") : root.page === "buses" && root.bus ? (root.bus.title || "Buses") : (cfg ? cfg.title : "Home"); font.pixelSize: root.page === "today" ? 66 : 84; font.bold: true; anchors.left: parent.left; anchors.verticalCenter: parent.verticalCenter }
            Rectangle {   // open the photo frame now (old header button; the ⋯ menu has it now)
                visible: false
                anchors.right: rotateBtn.left; anchors.rightMargin: 24; anchors.verticalCenter: parent.verticalCenter
                width: 92; height: 92; radius: 46; border.width: 3
                Canvas {   // a little framed picture: border, sun, hill
                    anchors.centerIn: parent; width: 54; height: 44
                    onPaint: {
                        var c = getContext("2d"); c.reset(); c.strokeStyle = "black"; c.fillStyle = "black"; c.lineWidth = 4;
                        c.strokeRect(2, 2, 50, 40);
                        c.beginPath(); c.arc(38, 14, 5, 0, 2 * Math.PI); c.fill();
                        c.beginPath(); c.moveTo(4, 40); c.lineTo(20, 20); c.lineTo(32, 32); c.lineTo(38, 26); c.lineTo(50, 40); c.closePath(); c.fill();
                    }
                }
                MouseArea { anchors.fill: parent; onClicked: root.startFrame(true) }
            }
            Rectangle {   // rotate between portrait and landscape
                id: rotateBtn
                visible: false
                anchors.right: timeCol.left; anchors.rightMargin: 40; anchors.verticalCenter: parent.verticalCenter
                width: 92; height: 92; radius: 46; border.width: 3
                Image { anchors.centerIn: parent; width: 60; height: 60; source: "qrc:/ui/icons/rotate.png"; smooth: true }
                MouseArea { anchors.fill: parent; onClicked: root.rotate() }
            }
            Column {
                id: timeCol
                anchors.right: parent.right; anchors.verticalCenter: parent.verticalCenter
                Text { anchors.right: parent.right; text: Qt.formatTime(clock.now, "HH:mm"); font.pixelSize: 64; font.bold: true }
                Text { anchors.right: parent.right; text: root.showOffline ? "offline" : root.status !== "" && root.status !== "Can't reach Home Assistant" ? root.status : (root.lastUpdate ? "updated " + root.lastUpdate : ""); font.pixelSize: 26; color: "#444"; font.bold: root.showOffline }
            }
        }
        Rectangle { id: rule; x: root.pad; y: header.y + header.height + root.gap; width: header.width; height: 4; color: "black" }

        // ================= ROOMS (Home, when cfg.rooms is set) =================
        // summary figures (plain text), then each room: name, sensor line (plain text), controls (filled = tappable)
        Flickable {
            id: roomsPage
            visible: root.page === "home" && !!(cfg && cfg.rooms)
            x: root.pad; y: rule.y + rule.height + 24
            width: header.width; height: tabBar.y - y - 20
            contentHeight: roomsCol.height; clip: true
            boundsBehavior: Flickable.StopAtBounds
            Column {
                id: roomsCol
                width: parent.width; spacing: 24
                Row {      // summary
                    width: parent.width
                    visible: !!(cfg && cfg.summary)
                    Repeater {
                        model: cfg && cfg.summary ? cfg.summary : []
                        Item {
                            width: roomsCol.width / cfg.summary.length; height: 96
                            property var f: root.summaryFig(modelData)
                            Rectangle { visible: index > 0; width: 2; height: parent.height - 8; anchors.verticalCenter: parent.verticalCenter; color: "#bbb" }
                            Column {
                                x: index > 0 ? 24 : 0; anchors.verticalCenter: parent.verticalCenter; width: parent.width - x - 8
                                Text { text: f[0]; font.pixelSize: 44; font.bold: true; elide: Text.ElideRight; width: parent.width }
                                Text { text: f[1]; font.pixelSize: 23; color: "#555"; elide: Text.ElideRight; width: parent.width }
                            }
                        }
                    }
                }
                Repeater {
                    model: cfg && cfg.rooms ? cfg.rooms : []
                    Column {
                        id: roomBox
                        property var r: modelData
                        width: roomsCol.width; spacing: 12
                        Text { text: r.name; font.pixelSize: 42; font.bold: true }
                        Flow {     // sensors: plain text, not buttons
                            width: parent.width; spacing: 36
                            visible: !!r.sensors
                            Repeater {
                                model: r.sensors || []
                                Row {
                                    property string t: root.sensorText(modelData)
                                    property var pts: modelData.spark ? (root.sparks[modelData.entity] || []) : []
                                    visible: t !== ""; spacing: 12
                                    Text {
                                        text: parent.t; font.pixelSize: 27; color: "#333"; anchors.verticalCenter: parent.verticalCenter
                                        font.bold: modelData.kind !== "power" && root.statusAlert(modelData)
                                    }
                                    Canvas {     // last 24 h, now at the right
                                        visible: parent.pts.length > 1; width: 130; height: 36; anchors.verticalCenter: parent.verticalCenter
                                        property var pts: parent.pts
                                        onPtsChanged: requestPaint()
                                        onPaint: {
                                            var c = getContext("2d"); c.reset();
                                            var p = pts; if (p.length < 2) return;
                                            var lo = Math.min.apply(null, p), hi = Math.max.apply(null, p);
                                            if (hi - lo < 1e-6) { hi += 1; lo -= 1; }
                                            c.strokeStyle = "black"; c.lineWidth = 3; c.lineJoin = "round"; c.beginPath();
                                            for (var i = 0; i < p.length; i++) {
                                                var x = 2 + (width - 10) * i / (p.length - 1), y = 4 + (height - 8) * (1 - (p[i] - lo) / (hi - lo));
                                                if (i) c.lineTo(x, y); else c.moveTo(x, y);
                                            }
                                            c.stroke();
                                            c.fillStyle = "black"; c.beginPath(); c.arc(2 + (width - 10), 4 + (height - 8) * (1 - (p[p.length - 1] - lo) / (hi - lo)), 4, 0, 2 * Math.PI); c.fill();
                                        }
                                    }
                                }
                            }
                        }
                        Item { width: 1; height: 4 }
                        Flow {
                            width: parent.width; spacing: 16
                            readonly property int cols: root.land ? 4 : 3
                            readonly property int pillW: Math.floor((width - (cols - 1) * spacing) / cols)
                            Repeater {
                                model: r.controls || []
                                Item {
                                    property var m: modelData
                                    width: m.scenes ? roomBox.width : parent.pillW
                                    height: m.scenes ? 88 : 100
                                    // a row of scenes (e.g. Kitchen: Bright, Cosy, Dinner, Off)
                                    Row {
                                        visible: !!m.scenes; spacing: 16; anchors.fill: parent
                                        Repeater {
                                            model: m.scenes || []
                                            Rectangle {
                                                property bool active: root.sceneOn(m, modelData)
                                                width: Math.floor((roomBox.width - (m.scenes.length - 1) * 16) / m.scenes.length); height: 92; radius: 24
                                                color: active ? "black" : "#e6e6e6"
                                                Text { anchors.centerIn: parent; text: modelData.name; font.pixelSize: 31; font.bold: true; color: parent.active ? "white" : "black" }
                                                MouseArea { anchors.fill: parent; onClicked: root.tapScene(m, modelData) }
                                            }
                                        }
                                    }
                                    // a single control
                                    Rectangle {
                                        visible: !m.scenes; anchors.fill: parent; radius: 24
                                        property bool on: root.itemOn(m)
                                        property bool offline: m.entity ? root.stateOf(m.entity) === "unavailable" : false
                                        color: on ? "black" : "#e6e6e6"; opacity: offline ? 0.5 : 1
                                        Column {
                                            x: 26; anchors.verticalCenter: parent.verticalCenter; width: parent.width - 40; spacing: 2
                                            Text { text: m.name; font.pixelSize: 30; font.bold: true; color: parent.parent.on ? "white" : "black"; elide: Text.ElideRight; width: parent.width }
                                            Text { text: root.itemState(m); font.pixelSize: 24; color: parent.parent.on ? "#ddd" : "#555"; elide: Text.ElideRight; width: parent.width; visible: text !== "" }
                                        }
                                        MouseArea { anchors.fill: parent; enabled: !parent.offline; onClicked: root.itemTap(m) }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }

        // ================= HOME PAGE =================
        Flow {
            id: homePage
            visible: root.page === "home" && !(cfg && cfg.rooms)
            x: root.pad; y: rule.y + rule.height + root.gap
            width: header.width
            spacing: root.gap
            readonly property int statusW: root.land ? 580 : width

            // status lines (doors, laundry, air…) — two columns in portrait, one beside the tiles in landscape
            Grid {
                id: statusGrid
                width: homePage.statusW
                columns: root.land ? 1 : 2; columnSpacing: root.gap; rowSpacing: root.land ? 18 : 14
                Repeater {
                    model: alertItems()
                    delegate: Row {
                        spacing: 16
                        width: root.land ? statusGrid.width : (statusGrid.width - root.gap) / 2
                        property var it: modelData
                        property string v: statusText(it)
                        property bool alert: statusAlert(it)
                        Rectangle { width: 22; height: 22; radius: 11; anchors.verticalCenter: parent.verticalCenter; color: alert ? "black" : "white"; border.width: 3 }
                        Text { text: it.kind === "bins" ? (binDays().length && binDays()[0].days === 0 ? "Bins today" : "Bins out tonight") : it.name; font.pixelSize: 34; width: root.land ? 240 : 290; elide: Text.ElideRight }
                        Text { text: v; font.pixelSize: 34; font.bold: true }
                    }
                }
            }
            Text {
                visible: alertItems().length === 0
                width: homePage.statusW; wrapMode: Text.WordWrap
                text: "All quiet · doors shut, nothing running"; font.pixelSize: 34; color: "#333"
            }
            Rectangle { width: root.land ? 2 : homePage.width; height: root.land ? tiles.height : 2; color: "black" }

            // tiles — `wide: true` tiles take a whole row (used for dimmers)
            Flow {
                id: tiles
                width: root.land ? homePage.width - homePage.statusW - 2 - 2 * root.gap : homePage.width
                spacing: root.gap
                readonly property int cols: cfg && cfg.columns ? cfg.columns : 3
                readonly property int tileW: Math.floor((width - (cols - 1) * root.gap) / cols)
                Repeater {
                    model: cfg ? cfg.tiles : []
                    delegate: Rectangle {
                        id: tile
                        property var t: modelData
                        property bool dimmer: !!t.dimmer
                        // scenes: a whole-row tile with a button per scene, e.g. the kitchen (see sceneOn / tapScene)
                        property bool scenes: !!t.scenes
                        property bool wideHead: dimmer || scenes        // name beside the badge, controls along the bottom
                        property bool on: t.entity ? isOn(t.entity) : scenes ? (t.lights || []).some(function (e) { return isOn(e); }) : false
                        property bool offline: t.entity ? (stateOf(t.entity) === "unavailable") : false
                        property int bri: dimmer ? brightness(t.entity) : 0
                        property bool inverted: on && !wideHead        // black tile when switched on
                        readonly property string icon: t.icon || guessIcon(t)
                        width: t.wide ? tiles.width : tiles.tileW
                        height: 190
                        radius: 18
                        color: inverted ? "black" : "white"
                        border.width: offline ? 2 : 4
                        border.color: offline ? "#aaa" : "black"

                        // icon badge, top-left
                        Rectangle {
                            id: badge
                            visible: tile.icon !== ""
                            x: 24; y: 24; width: 72; height: 72; radius: 36
                            color: tile.inverted ? "white" : (tile.wideHead && tile.on ? "black" : "#e6e6e6")
                            opacity: tile.offline ? 0.45 : 1
                            Image {
                                anchors.centerIn: parent; width: 48; height: 48; smooth: true
                                source: tile.icon ? "qrc:/ui/tile/" + tile.icon + "-" + (tile.wideHead && tile.on ? "white" : "dark") + ".png" : ""
                            }
                        }
                        // state, top-right (level of the slider for dimmers)
                        Text {
                            anchors.right: parent.right; anchors.rightMargin: 26
                            anchors.verticalCenter: badge.verticalCenter
                            text: tile.offline ? "Offline"
                                  : tile.dimmer ? (track.shown > 0 ? track.shown + "%" : "Off")
                                  : tile.scenes ? (tile.on ? (root.activeScene(t) || "On") : "Off")
                                  : t.action || t.all_off ? (t.hint || "")
                                  : (tile.on ? "On" : "Off")
                            font.pixelSize: 28; font.bold: tile.on || tile.wideHead
                            color: tile.inverted ? "white" : (tile.offline ? "#999" : "#444")
                        }
                        // name: bottom-left, or beside the badge on a dimmer (the slider sits at the bottom)
                        Text {
                            x: tile.wideHead ? badge.x + badge.width + 18 : 26
                            y: tile.wideHead ? badge.y + (badge.height - height) / 2 : parent.height - height - 22
                            width: tile.wideHead ? parent.width - x - 200 : parent.width - 52
                            text: t.name; font.pixelSize: 34; font.bold: true; elide: Text.ElideRight
                            fontSizeMode: Text.HorizontalFit; minimumPixelSize: 26
                            color: tile.inverted ? "white" : (tile.offline ? "#999" : "black")
                        }
                        // tapping anywhere above the slider toggles / runs
                        MouseArea {
                            anchors.left: parent.left; anchors.right: parent.right; anchors.top: parent.top
                            height: tile.dimmer ? 104 : parent.height
                            enabled: !tile.offline && !tile.scenes; onClicked: tap(tile.t)
                        }

                        // scene buttons along the bottom; the one in use is black
                        Row {
                            visible: tile.scenes
                            anchors.left: parent.left; anchors.leftMargin: 26; anchors.right: parent.right; anchors.rightMargin: 26
                            anchors.bottom: parent.bottom; anchors.bottomMargin: 22
                            spacing: 14
                            Repeater {
                                model: tile.scenes ? tile.t.scenes : []
                                Rectangle {
                                    property bool active: root.sceneOn(tile.t, modelData)
                                    width: Math.floor((parent.width - (tile.t.scenes.length - 1) * 14) / tile.t.scenes.length); height: 64
                                    radius: 12; border.width: 3; color: active ? "black" : "white"
                                    Text { anchors.centerIn: parent; text: modelData.name; font.pixelSize: 30; font.bold: true; color: parent.active ? "white" : "black" }
                                    MouseArea { anchors.fill: parent; anchors.margins: -6; onClicked: root.tapScene(tile.t, modelData) }
                                }
                            }
                        }

                        // brightness slider: tap or drag along the bar, sent when you lift your finger
                        Rectangle {
                            id: track
                            visible: tile.dimmer
                            property int preview: -1                 // value while dragging
                            readonly property int shown: preview >= 0 ? preview : (tile.on ? tile.bri : 0)
                            anchors.left: parent.left; anchors.leftMargin: 26; anchors.right: parent.right; anchors.rightMargin: 26
                            anchors.bottom: parent.bottom; anchors.bottomMargin: 24
                            height: 56; radius: 28; border.width: 3; border.color: tile.offline ? "#999" : "black"
                            Rectangle {
                                x: 3; y: 3; height: parent.height - 6; radius: 25; color: "black"
                                width: Math.max(0, (parent.width - 6) * track.shown / 100)
                            }
                            MouseArea {
                                anchors.fill: parent; anchors.margins: -16; enabled: !tile.offline
                                function pctAt(x) { return Math.max(5, Math.min(100, Math.round((x - 16) / (track.width) * 20) * 5)); }
                                onPressed: track.preview = pctAt(mouse.x)
                                onPositionChanged: track.preview = pctAt(mouse.x)
                                onReleased: { setBrightness(tile.t.entity, track.preview); track.preview = -1; }
                                onCanceled: track.preview = -1
                            }
                        }
                    }
                }
            }
        }

        // ================= TODAY PAGE =================
        Flickable {      // scrolls only if a long note doesn't fit
            visible: root.page === "today"
            x: root.pad; y: rule.y + rule.height + root.gap
            width: header.width; height: tabBar.y - y - 20
            contentHeight: todayPage.height; clip: true
            boundsBehavior: Flickable.StopAtBounds
        Column {
            id: todayPage
            width: parent.width
            spacing: 28



            Flow {
                id: todayCols
                width: parent.width; spacing: 60
                readonly property int colW: root.land ? Math.floor((width - spacing) / 2) : width
                Column {
                    width: todayCols.colW; spacing: 36
                    // --- weather ---
                    Column {
                        width: parent.width; spacing: 14
                        visible: root.daily.length > 0
                        property var d0: root.daily.length ? root.daily[0] : null
                        Row {
                            spacing: 20
                            Image { width: 96; height: 96; anchors.verticalCenter: parent.verticalCenter; smooth: true
                                    source: parent.parent.d0 ? iconFor(parent.parent.d0.condition) : "" }
                            Text {
                                anchors.verticalCenter: parent.verticalCenter
                                text: parent.parent.d0 ? conditionText(parent.parent.d0.condition) + (root.states[cfg.today.weather] ? ", " + Math.round(root.states[cfg.today.weather].attributes.temperature) + "° now" : "") : ""
                                font.pixelSize: 56; font.bold: true
                            }
                        }
                        Text {
                            text: parent.d0 ? "High " + Math.round(parent.d0.temperature) + "°  ·  low " + Math.round(parent.d0.templow) + "°  ·  " + rainText(parent.d0.precipitation) + "  ·  wind " + Math.round(parent.d0.wind_speed) + " km/h" : ""
                            font.pixelSize: 34; color: "#222"
                        }
                        Text { text: sunText(); font.pixelSize: 34; color: "#222" }

                        // next hours
                        Row {
                            spacing: 12; topPadding: 10
                            Repeater {
                                model: nextHours()
                                delegate: Rectangle {
                                    width: Math.floor((todayCols.colW - 5 * 12) / 6); height: 160; radius: 14; border.width: 3
                                    Column {
                                        anchors.centerIn: parent; spacing: 6
                                        Text { anchors.horizontalCenter: parent.horizontalCenter; text: modelData.time; font.pixelSize: 28; color: "#444" }
                                        Text { anchors.horizontalCenter: parent.horizontalCenter; text: Math.round(modelData.temperature) + "°"; font.pixelSize: 46; font.bold: true }
                                        Image { anchors.horizontalCenter: parent.horizontalCenter; width: 48; height: 48; smooth: true; source: iconFor(modelData.condition) }
                                    }
                                }
                            }
                        }
                    }

                    // --- next days ---
                    Column {
                        width: parent.width; spacing: 10
                        visible: root.daily.length > 1 && (root.land || !noteBox.visible)
                        Text { text: "Next few days"; font.pixelSize: 40; font.bold: true }
                        Rectangle { width: parent.width; height: 2; color: "black" }
                        Repeater {
                            model: root.daily.slice(1, root.land ? 4 : 5)
                            delegate: Row {
                                spacing: 20
                                Text { width: 220; text: Qt.formatDate(new Date(modelData.datetime), "dddd"); font.pixelSize: 34; font.bold: true }
                                Image { width: 44; height: 44; smooth: true; source: iconFor(modelData.condition) }
                                Text { width: root.land ? 250 : 470; text: conditionText(modelData.condition); font.pixelSize: 34; elide: Text.ElideRight }
                                Text { width: root.land ? 170 : 220; text: Math.round(modelData.temperature) + "° / " + Math.round(modelData.templow) + "°"; font.pixelSize: 34 }
                                Text { text: rainText(modelData.precipitation); font.pixelSize: 30; color: "#444" }
                            }
                        }
                    }


                    // --- around the house ---
                    Column {
                        width: parent.width; spacing: 10
                        Text { text: "Around the house"; font.pixelSize: 40; font.bold: true }
                        Rectangle { width: parent.width; height: 2; color: "black" }
                        Repeater {
                            model: houseNotes()
                            delegate: Text { width: todayCols.colW; text: "•  " + modelData; font.pixelSize: 34; wrapMode: Text.WordWrap }
                        }
                    }

                }
                Column {
                    width: todayCols.colW; spacing: 36
                    // --- calendar ---
                    Column {
                        width: parent.width; spacing: 10
                        visible: root.events.length > 0
                        Text { text: "Today"; font.pixelSize: 40; font.bold: true }
                        Rectangle { width: parent.width; height: 2; color: "black" }
                        Repeater {
                            model: root.events
                            delegate: Row {
                                spacing: 24
                                Text { width: 160; text: modelData.time; font.pixelSize: 34; font.bold: true }
                                Text { width: todayCols.colW - 184; text: modelData.summary; font.pixelSize: 34; elide: Text.ElideRight }
                            }
                        }
                    }

                    // --- bins (Waste Collection Schedule integration) ---
                    Column {
                        width: parent.width; spacing: 10
                        property var days: { clock.now; return root.binDays().slice(0, 2); }
                        visible: days.length > 0
                        Text { text: "Bins"; font.pixelSize: 40; font.bold: true }
                        Rectangle { width: parent.width; height: 2; color: "black" }
                        Repeater {
                            model: parent.days
                            delegate: Row {
                                spacing: 24
                                Text { width: 260; text: root.binWhen(modelData); font.pixelSize: 34; font.bold: true }
                                Text { width: todayCols.colW - 284; text: modelData.what; font.pixelSize: 34; wrapMode: Text.WordWrap }
                            }
                        }
                    }

                    // --- morning note (filled in later by Claude, via an entity in Home Assistant) ---
                    Column {
                        width: parent.width; spacing: 10
                        id: noteBox
                    property string note: cfg && cfg.today && cfg.today.note && root.states[cfg.today.note]
                                              ? (root.states[cfg.today.note].attributes.text || root.states[cfg.today.note].state) : ""
                        visible: note !== "" && note !== "unknown" && note !== "unavailable"
                        Text { text: "Morning note"; font.pixelSize: 40; font.bold: true }
                        Rectangle { width: parent.width; height: 2; color: "black" }
                        Text { width: parent.width; text: parent.note; font.pixelSize: 31; wrapMode: Text.WordWrap; lineHeight: 1.12 }
                    }

                }
            }
        }
        }

        // ================= LISTS PAGE =================
        // handwriting strip: write items, tap Add, Claude reads them onto the list (only if an OpenRouter key is set)
        Item {
            id: writeStrip
            readonly property bool on: !!(cfg && cfg.openrouterKey && cfg.openrouterKey.indexOf("sk-") === 0)
            visible: root.page === "lists" && on
            x: root.pad; y: rule.y + rule.height + root.gap
            width: header.width; height: on ? 230 : 0
            Rectangle {
                id: stripPaper
                width: parent.width - addBtn.width - 24; height: parent.height; radius: 14; border.width: 3
                InkPad { id: listInk; anchors.fill: parent; anchors.margins: 5; ruleSpacing: 0 }
            }
            Column {
                id: addBtn
                anchors.right: parent.right; width: 210; spacing: 16
                Rectangle { width: parent.width; height: 120; radius: 16; color: root.reading || listInk.isEmpty ? "#888" : "black"
                    Text { anchors.centerIn: parent; text: root.reading ? "Reading…" : "Add"; color: "white"; font.pixelSize: 42; font.bold: true }
                    MouseArea { anchors.fill: parent; onClicked: root.addWritten() } }
                Rectangle { width: parent.width; height: 94; radius: 16; border.width: 4
                    Text { anchors.centerIn: parent; text: "Clear"; font.pixelSize: 36; font.bold: true }
                    MouseArea { anchors.fill: parent; onClicked: listInk.clear() } }
            }
        }
        Flickable {
            visible: root.page === "lists"
            x: root.pad; y: writeStrip.y + writeStrip.height + (writeStrip.on ? 30 : 0)
            width: header.width; height: tabBar.y - y - 20
            contentHeight: listCol.height; clip: true
            boundsBehavior: Flickable.StopAtBounds
            Column {
                id: listCol
                width: parent.width; spacing: 18
                Row {      // which list (Shopping / To watch …)
                    spacing: root.gap
                    Repeater {
                        model: root.allLists
                        delegate: Rectangle {
                            readonly property bool sel: index === Math.min(root.listIdx, root.allLists.length - 1)
                            readonly property var items: root.listData[modelData.entity] || []
                            width: Math.max(260, nm.implicitWidth + 70); height: 92; radius: 46
                            color: sel ? "black" : "white"; border.width: 4
                            Text { id: nm; anchors.centerIn: parent; font.pixelSize: 40; font.bold: true; color: parent.sel ? "white" : "black"
                                   text: modelData.name + (parent.items.length ? "  " + parent.items.length : "") }
                            MouseArea { anchors.fill: parent; onClicked: { root.listIdx = index; root.refreshList(modelData.entity); } }
                        }
                    }
                }
                Text { visible: root.listItems.length === 0; text: "Nothing on this list."; font.pixelSize: 36; color: "#444" }
                Flow {
                    id: listFlow
                    width: parent.width; spacing: 18
                    readonly property int itemW: root.land ? Math.floor((width - spacing) / 2) : width
                    Repeater {
                        model: root.listItems
                        delegate: Rectangle {
                            property bool done: !!root.ticked[modelData.uid]
                            width: listFlow.itemW; height: Math.max(100, label.paintedHeight + 44); radius: 14
                            border.width: 3; border.color: done ? "#999" : "black"
                            Rectangle {   // tick box
                                id: box
                                x: 26; anchors.verticalCenter: parent.verticalCenter
                                width: 52; height: 52; radius: 8; border.width: 4; border.color: done ? "#999" : "black"
                                color: done ? "black" : "white"
                                Tick { anchors.fill: parent; anchors.margins: 4; visible: done }
                            }
                            Text {
                                id: label
                                anchors.left: box.right; anchors.leftMargin: 26; anchors.right: parent.right; anchors.rightMargin: 26
                                anchors.verticalCenter: parent.verticalCenter
                                text: modelData.summary; font.pixelSize: 40; wrapMode: Text.WordWrap
                                font.strikeout: done; color: done ? "#888" : "black"
                            }
                            MouseArea { anchors.fill: parent; onClicked: tickItem(modelData) }
                        }
                    }
                }
                Text { width: parent.width; wrapMode: Text.WordWrap; font.pixelSize: 28; color: "#555"; topPadding: 10
                       text: (writeStrip.on ? (root.curList && root.curList.kind === "watch" ? "Write shows or films in the box and tap Add. " : "Write items in the box and tap Add. ") : "")
                             + "Tap an item to tick it off. It all syncs through Home Assistant." }
            }
        }

        // ================= CINEMA PAGE =================
        Item {
            id: cinemaPage
            visible: root.page === "cinema" && !!root.cin
            x: root.pad; y: rule.y + rule.height + root.gap
            width: header.width; height: tabBar.y - y - 20
            readonly property bool ps5On: !!root.cin && !!root.cin.playstation && ["off", "unavailable", "unknown", "standby"].indexOf(stateOf(root.cin.playstation)) < 0
            readonly property bool tvOn: !!root.cin && stateOf(root.cin.player) !== "off" && stateOf(root.cin.player) !== "unavailable"
            readonly property bool tvOffline: !!root.cin && stateOf(root.cin.player) === "unavailable"

            Column {
            id: cinControls
            width: root.land ? Math.floor(cinemaPage.width * 0.44) : cinemaPage.width
            spacing: root.gap
            // --- now playing ---
            Rectangle {
                id: nowCard
                width: parent.width; height: 220; radius: 18; border.width: 4
                readonly property string art: cinemaPage.ps5On ? (attr(root.cin.playstation, "entity_picture") || "")
                                             : (root.tvNow.title && root.posters[root.tvNow.title] ? root.posters[root.tvNow.title] : "")
                Image {
                    id: nowArt
                    visible: nowCard.art !== "" && status === Image.Ready
                    x: 24; anchors.verticalCenter: parent.verticalCenter; width: visible ? 172 : 0; height: 172
                    fillMode: Image.PreserveAspectFit; asynchronous: true
                    source: nowCard.art === "" ? "" : (nowCard.art.indexOf("/") === 0 ? cfg.url + nowCard.art : nowCard.art)
                }
                Column {
                    anchors.left: nowArt.right; anchors.leftMargin: 30; anchors.right: powerBtn.left; anchors.rightMargin: 24
                    anchors.verticalCenter: parent.verticalCenter; spacing: 6
                    Text { text: cinemaPage.ps5On ? "PLAYSTATION 5" : "FIRE TV"; font.pixelSize: 26; font.bold: true; color: "#555"; font.letterSpacing: 2 }
                    Text {
                        width: parent.width; elide: Text.ElideRight; font.pixelSize: 56; font.bold: true
                        text: cinemaPage.ps5On ? (attr(root.cin.playstation, "media_title") || "On")
                              : cinemaPage.tvOffline ? "Can't reach the Fire TV"
                              : !cinemaPage.tvOn ? "TV is off"
                              : root.tvNow.title ? root.tvNow.title
                              : root.tvNow.app ? root.tvNow.app : "On"
                    }
                    Text {
                        width: parent.width; elide: Text.ElideRight; font.pixelSize: 32; color: "#333"
                        text: cinemaPage.ps5On ? (stateOf(root.cin.playstation) === "playing" ? "Playing now" : "Switched on")
                              : !cinemaPage.tvOn ? "Pick something below, or tap the power button"
                              : (root.tvNow.title && root.tvNow.app ? root.tvNow.app + " · " : "")
                                + (root.tvNow.state === "playing" ? "Playing" : root.tvNow.state === "paused" ? "Paused"
                                   : root.tvNow.pkg === "com.amazon.tv.launcher" ? "Fire TV home screen" : root.tvNow.awake ? "Open" : "On")
                    }
                }
                Rectangle {
                    id: powerBtn
                    anchors.right: parent.right; anchors.rightMargin: 26; anchors.verticalCenter: parent.verticalCenter
                    width: 160; height: 160; radius: 80; border.width: 4; color: cinemaPage.tvOn ? "black" : "white"
                    Column {
                        anchors.centerIn: parent; spacing: 4
                        CinemaIcon { anchors.horizontalCenter: parent.horizontalCenter; kind: "power"; width: 64; height: 64; ink: cinemaPage.tvOn ? "white" : "black" }
                        Text { anchors.horizontalCenter: parent.horizontalCenter; text: cinemaPage.tvOn ? "TV off" : "TV on"; font.pixelSize: 28; font.bold: true; color: cinemaPage.tvOn ? "white" : "black" }
                    }
                    MouseArea { anchors.fill: parent; onClicked: tvService(cinemaPage.tvOn ? "turn_off" : "turn_on") }
                }
            }

            // --- remote: transport keys + D-pad (for profile pickers and skipping trailers) ---
            Item {
                id: remoteBox
                width: cinControls.width; height: dpad.height
                readonly property bool vol: !!(root.cin && root.cin.volume)
                readonly property var keys: vol
                    ? [ { k: "rewind", label: "Back 10s" }, { k: "play_pause", icon: "playpause", label: "Play / pause" }, { k: "forward", label: "Ahead 10s" },
                        { k: "back", label: "Back" }, { k: "home", label: "Home" }, { vol: "down", icon: "voldown", label: "Quieter" }, { vol: "up", icon: "volup", label: "Louder" } ]
                    : [ { k: "rewind", label: "Back 10s" }, { k: "play_pause", icon: "playpause", label: "Play / pause" }, { k: "forward", label: "Ahead 10s" },
                        { k: "back", label: "Back" }, { k: "home", label: "Home" } ]
                Grid {
                    id: remoteRow
                    width: remoteBox.width - dpad.width - root.gap
                    columns: 3; spacing: 16
                    readonly property int rows: Math.ceil(remoteBox.keys.length / 3)
                    Repeater {
                        model: remoteBox.keys
                        delegate: Rectangle {
                            width: Math.floor((remoteRow.width - 2 * remoteRow.spacing) / 3)
                            height: Math.floor((dpad.height - (remoteRow.rows - 1) * remoteRow.spacing) / remoteRow.rows)
                            radius: 16; border.width: 4; opacity: cinemaPage.tvOn ? 1 : 0.4
                            Column {
                                anchors.centerIn: parent; spacing: 6
                                CinemaIcon { anchors.horizontalCenter: parent.horizontalCenter; width: 56; height: 56; kind: modelData.icon || modelData.k }
                                Text { anchors.horizontalCenter: parent.horizontalCenter; text: modelData.label; font.pixelSize: 22; font.bold: true }
                            }
                            MouseArea {
                                anchors.fill: parent; enabled: cinemaPage.tvOn
                                onClicked: modelData.vol ? root.tvVolume(modelData.vol) : tvKey(modelData.k)
                            }
                        }
                    }
                }
                Item {      // D-pad: arrows round a big OK
                    id: dpad
                    anchors.right: parent.right; width: 330; height: 330
                    opacity: cinemaPage.tvOn ? 1 : 0.4
                    Rectangle { anchors.fill: parent; radius: width / 2; border.width: 4 }
                    Repeater {
                        model: [ { k: "up", x: 115, y: 8 }, { k: "down", x: 115, y: 222 }, { k: "left", x: 8, y: 115 }, { k: "right", x: 222, y: 115 } ]
                        delegate: Item {
                            x: modelData.x; y: modelData.y; width: 100; height: 100
                            CinemaIcon { anchors.centerIn: parent; width: 64; height: 64; kind: modelData.k }
                            MouseArea { anchors.fill: parent; anchors.margins: -8; enabled: cinemaPage.tvOn; onClicked: tvKey(modelData.k) }
                        }
                    }
                    Rectangle {
                        anchors.centerIn: parent; width: 118; height: 118; radius: 59; color: "black"
                        Text { anchors.centerIn: parent; text: "OK"; color: "white"; font.pixelSize: 40; font.bold: true }
                        MouseArea { anchors.fill: parent; enabled: cinemaPage.tvOn; onClicked: tvKey("ok") }
                    }
                }
            }
            Text {
                visible: root.hint !== ""; width: cinControls.width; wrapMode: Text.WordWrap
                text: root.hint; font.pixelSize: 28; font.bold: true
            }

            // --- switches (cfg.cinema.switches) ---
            Flow {
                id: lightRow
                width: cinControls.width; spacing: root.gap
                readonly property var items: root.cin ? (root.cin.switches || root.cin.lights || []) : []
                Repeater {
                    model: lightRow.items
                    delegate: Rectangle {
                        // entity = toggle; entities = toggle together (any on → all off); action = script/scene,
                        // shown "on" while every state in onWhen matches (e.g. pendant off + lamp on = Watching)
                        property bool on: root.itemOn(modelData)
                        property bool offline: modelData.entity ? stateOf(modelData.entity) === "unavailable" : false
                        readonly property int perRow: root.land ? 1 : (lightRow.items.length > 3 ? 2 : lightRow.items.length)
                        width: Math.floor((cinControls.width - (perRow - 1) * root.gap) / Math.max(1, perRow)); height: 110
                        radius: 16; border.width: offline ? 2 : 4; border.color: offline ? "#aaa" : "black"; color: on ? "black" : "white"
                        Image { x: 24; anchors.verticalCenter: parent.verticalCenter; width: 56; height: 56; smooth: true
                                source: "qrc:/ui/tile/" + (modelData.icon || "floorlamp") + "-" + (parent.on ? "white" : "dark") + ".png" }
                        Column {
                            x: 100; anchors.verticalCenter: parent.verticalCenter
                            Text { text: modelData.name; font.pixelSize: 36; font.bold: true; color: parent.parent.on ? "white" : (parent.parent.offline ? "#999" : "black") }
                            Text { visible: !!modelData.note; text: modelData.note || ""; font.pixelSize: 24; color: parent.parent.on ? "#ddd" : "#555" }
                        }
                        Text { anchors.right: parent.right; anchors.rightMargin: 28; anchors.verticalCenter: parent.verticalCenter
                               text: parent.offline ? "Offline" : parent.on ? "On" : "Off"; font.pixelSize: 30; font.bold: parent.on; color: parent.on ? "white" : "#444" }
                        MouseArea { anchors.fill: parent; enabled: !parent.offline; onClicked: root.itemTap(modelData) }
                    }
                }
            }

            }

            // --- up next: the apps' own continue-watching and picks, read from the Fire TV ---
            Item {
                id: shelfArea
                x: root.land ? cinControls.width + 2 * root.gap : 0
                y: root.land ? 0 : cinControls.height + root.gap
                width: cinemaPage.width - x; height: cinemaPage.height - y
            Item {
                id: shelfHead
                width: parent.width; height: 70
                Text { anchors.verticalCenter: parent.verticalCenter; text: "Up next"; font.pixelSize: 48; font.bold: true }
                Text {
                    anchors.right: refreshBtn.left; anchors.rightMargin: 24; anchors.verticalCenter: parent.verticalCenter
                    text: root.shelfLoading ? "Asking the Fire TV…" : root.shelfTime ? "from the Fire TV · " + root.shelfTime : ""
                    font.pixelSize: 28; color: "#444"
                }
                Rectangle {
                    id: refreshBtn
                    anchors.right: parent.right; anchors.verticalCenter: parent.verticalCenter; width: 70; height: 70; radius: 35; border.width: 3
                    CinemaIcon { anchors.centerIn: parent; width: 44; height: 44; kind: "refresh" }
                    MouseArea { anchors.fill: parent; anchors.margins: -10; onClicked: root.refreshShelf() }
                }
            }
            Rectangle { id: shelfRule; y: shelfHead.y + shelfHead.height + 8; width: parent.width; height: 3; color: "black" }
            Flickable {
                y: shelfRule.y + 3 + root.gap; width: parent.width; height: shelfArea.height - y
                contentHeight: shelfCol.height; clip: true; boundsBehavior: Flickable.StopAtBounds
                Column {
                    id: shelfCol
                    width: parent.width; spacing: 22
                    Text {
                        visible: root.shelf.length === 0; width: parent.width; wrapMode: Text.WordWrap; font.pixelSize: 32; color: "#444"
                        text: root.shelfLoading ? "Fetching what your apps suggest…" : cinemaPage.tvOffline ? "The Fire TV isn't answering, so there's nothing to show yet."
                              : "Nothing yet. Tap the refresh button to ask the Fire TV."
                    }
                    Column {    // the shared "To watch" list
                        visible: root.watchEntity !== ""
                        width: shelfCol.width; spacing: 14
                        readonly property var items: root.listData[root.watchEntity] || []
                        Item {
                            width: parent.width; height: 56
                            Text { anchors.verticalCenter: parent.verticalCenter; text: "To watch"; font.pixelSize: 36; font.bold: true }
                            Rectangle {
                                anchors.right: parent.right; anchors.verticalCenter: parent.verticalCenter; width: 200; height: 56; radius: 28; border.width: 3
                                Text { anchors.centerIn: parent; text: "Add / edit"; font.pixelSize: 26; font.bold: true }
                                MouseArea { anchors.fill: parent; anchors.margins: -8
                                            onClicked: { var i = root.listByKind("watch"); if (i >= 0) root.listIdx = i; root.page = "lists"; root.refreshList(root.watchEntity); } }
                            }
                        }
                        Text { visible: parent.items.length === 0; text: "Nothing yet. Tap Add / edit to write some down."; font.pixelSize: 28; color: "#555" }
                        Flow {
                            width: parent.width; spacing: 14
                            Repeater {
                                model: parent.parent.items
                                delegate: Rectangle {
                                    readonly property var m: root.shelfMatch(modelData.summary)
                                    readonly property bool done: !!root.ticked[modelData.uid]
                                    width: wl.implicitWidth + (m ? 170 : 48); height: 76; radius: 38; border.width: 3
                                    border.color: done ? "#999" : "black"
                                    Text { id: wl; x: 24; anchors.verticalCenter: parent.verticalCenter; text: modelData.summary; font.pixelSize: 30; font.bold: true
                                           font.strikeout: parent.done; color: parent.done ? "#888" : "black" }
                                    Rectangle {
                                        visible: !!parent.m; anchors.right: parent.right; anchors.rightMargin: 8; anchors.verticalCenter: parent.verticalCenter
                                        width: 136; height: 58; radius: 29; color: "black"
                                        Row { anchors.centerIn: parent; spacing: 8
                                              CinemaIcon { width: 26; height: 26; kind: "play"; ink: "white"; anchors.verticalCenter: parent.verticalCenter }
                                              Text { text: "Play"; color: "white"; font.pixelSize: 26; font.bold: true; anchors.verticalCenter: parent.verticalCenter } }
                                    }
                                    MouseArea { anchors.fill: parent
                                                onClicked: parent.m ? openItem(parent.m) : tickItem(modelData, root.watchEntity) }
                                }
                            }
                        }
                        Text { visible: parent.items.length > 0; font.pixelSize: 24; color: "#555"; width: parent.width; wrapMode: Text.WordWrap
                               text: "Tap a title to tick it off once you've watched it. Titles with a Play button are in your apps below." }
                    }
                    Repeater {
                        model: root.shelf
                        delegate: Column {
                            width: shelfCol.width; spacing: 16
                            property var sec: modelData
                            Text { text: sec.name; font.pixelSize: 36; font.bold: true; topPadding: 4 }
                            Flow {
                                id: cards
                                width: parent.width; spacing: root.gap
                                readonly property int cols: root.land ? 1 : 2
                                readonly property int cardW: Math.floor((width - (cols - 1) * spacing) / cols)
                                Repeater {
                                    model: sec.items
                                    delegate: Rectangle {
                                        property var it: modelData
                                        readonly property string poster: root.posters[it.title] || ""
                                        width: it.cw ? cards.width : cards.cardW; height: it.cw ? 250 : 230
                                        radius: 14; border.width: it.cw ? 5 : 3
                                        Rectangle {          // poster, or the app's name where there isn't one
                                            id: pbox
                                            x: 14; anchors.verticalCenter: parent.verticalCenter; width: 144; height: parent.height - 28; radius: 8
                                            color: "#e6e6e6"; clip: true
                                            Text { anchors.centerIn: parent; width: parent.width - 16; horizontalAlignment: Text.AlignHCenter; wrapMode: Text.WordWrap
                                                   visible: pimg.status !== Image.Ready; text: it.app; font.pixelSize: 26; font.bold: true; color: "#555" }
                                            Image { id: pimg; anchors.fill: parent; source: parent.parent.poster; fillMode: Image.PreserveAspectCrop; asynchronous: true }
                                        }
                                        Column {
                                            anchors.left: pbox.right; anchors.leftMargin: 22; anchors.right: parent.right; anchors.rightMargin: 20
                                            anchors.verticalCenter: parent.verticalCenter; spacing: 6
                                            Text { width: parent.width; text: it.title; font.pixelSize: it.cw ? 46 : 34; font.bold: true; wrapMode: Text.WordWrap; maximumLineCount: 2; elide: Text.ElideRight }
                                            Text { width: parent.width; visible: text !== ""; text: (it.sub ? it.sub + "  ·  " : "") + it.app; font.pixelSize: 26; color: "#333"; elide: Text.ElideRight }
                                            Text { width: parent.width; visible: text !== ""; text: it.desc || ""; font.pixelSize: 24; color: "#555"; wrapMode: Text.WordWrap; maximumLineCount: it.cw ? 1 : 2; elide: Text.ElideRight }
                                            Rectangle {
                                                visible: !!it.cw; width: 230; height: 64; radius: 12; color: "black"
                                                Row { anchors.centerIn: parent; spacing: 10
                                                      CinemaIcon { width: 34; height: 34; kind: "play"; ink: "white"; anchors.verticalCenter: parent.verticalCenter }
                                                      Text { text: "Play"; color: "white"; font.pixelSize: 32; font.bold: true; anchors.verticalCenter: parent.verticalCenter } }
                                            }
                                        }
                                        MouseArea { anchors.fill: parent; onClicked: openItem(it) }
                                    }
                                }
                            }
                        }
                    }
                    Text { width: parent.width; wrapMode: Text.WordWrap; topPadding: 8; font.pixelSize: 26; color: "#555"
                           text: "Tap anything to start it on the TV. These come from the apps themselves, so they change as you watch." }
                }
            }
            }
        }

        // ================= BUSES PAGE =================
        Column {
            id: busPage
            visible: root.page === "buses" && !!root.bus
            x: root.pad; y: rule.y + rule.height + root.gap
            width: header.width; spacing: 14
            readonly property var st: root.bus ? root.states[root.bus.entity] : null
            readonly property var rows: { clock.now; return root.busRows().slice(0, root.land ? 6 : 10); }
            readonly property int walk: root.bus && root.bus.walkMinutes !== undefined ? root.bus.walkMinutes : 2
            Row {
                width: parent.width
                Text { width: parent.width - upd.width; text: root.bus ? (root.bus.label || "Into town") : ""; font.pixelSize: 48; font.bold: true }
                Text { id: upd; anchors.bottom: parent.bottom; font.pixelSize: 26; color: "#444"
                       text: busPage.st && busPage.st.attributes.fetched ? "bustimes.org · " + Qt.formatTime(new Date(busPage.st.attributes.fetched), "HH:mm") : "" }
            }
            Text { text: busPage.st && busPage.st.attributes.stop ? busPage.st.attributes.stop : ""; font.pixelSize: 28; color: "#444" }
            Rectangle { width: parent.width; height: 3; color: "black" }
            Text {
                visible: busPage.rows.length === 0; topPadding: 10; font.pixelSize: 34; color: "#555"; width: parent.width; wrapMode: Text.WordWrap
                text: !busPage.st ? "Waiting for Home Assistant…" : busPage.st.state === "unavailable" ? "bustimes.org isn't answering at the moment." : "No more buses listed today."
            }
            Repeater {
                model: busPage.rows
                delegate: Item {
                    width: busPage.width; height: 104
                    opacity: modelData.mins < busPage.walk ? 0.4 : 1      // too soon to catch
                    Rectangle {
                        id: badge
                        anchors.verticalCenter: parent.verticalCenter
                        width: 110; height: 76; radius: 14; color: "black"
                        Text { anchors.centerIn: parent; text: modelData.line; color: "white"; font.pixelSize: 44; font.bold: true }
                    }
                    Column {
                        anchors.left: badge.right; anchors.leftMargin: 26; anchors.right: when.left; anchors.rightMargin: 16
                        anchors.verticalCenter: parent.verticalCenter; spacing: 4
                        Text { width: parent.width; text: modelData.dest; font.pixelSize: 40; elide: Text.ElideRight }
                        Text {
                            text: modelData.live ? "● live" + (modelData.late > 0 ? " · " + modelData.late + " min late (due " + modelData.sched + ")" : modelData.late < 0 ? " · early" : " · on time")
                                                 : "timetable · " + modelData.sched
                            font.pixelSize: 26; color: "#555"
                        }
                    }
                    Column {
                        id: when
                        anchors.right: parent.right; anchors.verticalCenter: parent.verticalCenter
                        Text { anchors.right: parent.right; font.pixelSize: 52; font.bold: true
                               text: modelData.mins <= 0 ? "Due" : modelData.mins < 60 ? modelData.mins + " min" : modelData.time }
                        Text { anchors.right: parent.right; visible: modelData.mins > 0 && modelData.mins < 60; text: modelData.time; font.pixelSize: 26; color: "#555" }
                    }
                    Rectangle { anchors.bottom: parent.bottom; width: parent.width; height: 1; color: "#bbb" }
                }
            }
        }

        // ================= OFFLINE PANEL =================
        // Covers the page (controls can't work without HA) and says plainly what's wrong and what to do.
        Item {
            id: offlinePanel
            visible: root.showOffline
            x: 0; y: rule.y + rule.height; width: view.width; height: tabBar.y - y - 10
            Rectangle { anchors.fill: parent; color: "white"; opacity: 0.88 }
            MouseArea { anchors.fill: parent }        // swallow taps meant for the controls underneath
            Rectangle {
                anchors.centerIn: parent
                width: Math.min(parent.width - 2 * root.pad, 1100); height: offCol.height + 100
                radius: 24; border.width: 6; color: "white"
                Column {
                    id: offCol
                    x: 60; y: 50; width: parent.width - 120; spacing: 28
                    Text { width: parent.width; wrapMode: Text.WordWrap; text: "Can't reach Home Assistant"; font.pixelSize: 64; font.bold: true }
                    Text { width: parent.width; wrapMode: Text.WordWrap; font.pixelSize: 38
                           text: root.why || "Checking what's wrong…" }
                    Text {
                        width: parent.width; wrapMode: Text.WordWrap; font.pixelSize: 30; color: "#444"
                        text: "Trying again automatically every few seconds"
                              + (root.lastOkAt ? " · last connected " + Qt.formatTime(new Date(root.lastOkAt), "HH:mm") : "")
                              + (root.battery >= 0 ? " · battery " + root.battery + "%" + (root.charging ? " (charging)" : "") : "")
                    }
                    Rectangle {
                        width: 340; height: 110; radius: 20; color: "black"
                        Text { anchors.centerIn: parent; text: "Try now"; color: "white"; font.pixelSize: 44; font.bold: true }
                        MouseArea { anchors.fill: parent; onClicked: { root.why = "Trying…"; root.refresh(); } }
                    }
                }
            }
        }

        // ================= TAB BAR =================
        Row {
            id: tabBar
            anchors.bottom: parent.bottom; anchors.bottomMargin: 24
            x: root.pad
            spacing: root.gap
            property var tabs: {
                var t = [{ id: "home", label: "Home" }, { id: "today", label: "Today" }];
                if (root.allLists.length) t.push({ id: "lists", label: root.allLists.length > 1 ? "Lists" : root.allLists[0].name });
                if (root.cin) t.push({ id: "cinema", label: root.cin.name || "Cinema" });
                if (root.bus) t.push({ id: "buses", label: root.bus.name || "Buses" });
                return t;
            }
            Repeater {
                model: tabBar.tabs
                delegate: Rectangle {
                    width: Math.min(380, Math.floor((header.width - 110 - tabBar.tabs.length * root.gap) / tabBar.tabs.length)); height: 96; radius: 18
                    color: root.page === modelData.id ? "black" : "white"; border.width: 4
                    Text { anchors.centerIn: parent; text: modelData.label; font.pixelSize: 40; font.bold: true; color: root.page === modelData.id ? "white" : "black" }
                    MouseArea { anchors.fill: parent; onClicked: { root.menuOpen = false; root.page = modelData.id; if (modelData.id === "today") refreshToday(); if (modelData.id === "lists") refreshList(); if (modelData.id === "cinema") enterCinema(); if (modelData.id === "buses") refresh(); } }
                }
            }
        }

        // ⋯ = HomePad itself (not the page): photo frame, turn the screen, refresh
        Rectangle {
            id: moreBtn
            anchors.verticalCenter: tabBar.verticalCenter; anchors.right: header.right
            width: 110; height: 96; radius: 18; border.width: 4
            color: root.menuOpen ? "black" : "white"
            Row {
                anchors.centerIn: parent; spacing: 12
                Repeater { model: 3; Rectangle { width: 14; height: 14; radius: 7; color: root.menuOpen ? "white" : "black" } }
            }
            MouseArea { anchors.fill: parent; onClicked: root.menuOpen = !root.menuOpen }
        }
        Item {
            id: menuLayer
            visible: root.menuOpen
            anchors.fill: parent; z: 50
            Rectangle { anchors.fill: parent; color: "white"; opacity: 0.7 }
            MouseArea { anchors.fill: parent; onClicked: root.menuOpen = false }
            Rectangle {
                id: menuSheet
                x: 0; width: parent.width; anchors.bottom: parent.bottom; anchors.bottomMargin: 24 + 96 + 24
                height: menuCol.height + 64; color: "white"
                Rectangle { width: parent.width; height: 4; color: "black" }
                MouseArea { anchors.fill: parent }      // taps on the sheet don't close it
                Column {
                    id: menuCol
                    x: root.pad; y: 36; width: parent.width - 2 * root.pad; spacing: 0
                    Item {
                        width: parent.width; height: 70
                        Text { text: "HomePad"; font.pixelSize: 48; font.bold: true; anchors.verticalCenter: parent.verticalCenter }
                        Text {
                            anchors.right: parent.right; anchors.verticalCenter: parent.verticalCenter; font.pixelSize: 25; color: "#444"
                            text: (root.showOffline ? "Offline" : "Home Assistant ok") + (root.lastUpdate ? " · updated " + root.lastUpdate : "") + (root.battery >= 0 ? " · battery " + root.battery + "%" : "")
                        }
                    }
                    Repeater {
                        model: [
                            { id: "frame", name: "Photo frame", sub: root.frameCfg ? "Show photos now · comes on by itself after " + (root.frameCfg.idleMinutes || 5) + " min" : "Not set up", show: !!root.frameCfg },
                            { id: "turn", name: "Turn the screen", sub: root.land ? "Now landscape · switch to portrait" : "Now portrait · switch to landscape", show: true },
                            { id: "refresh", name: "Refresh now", sub: root.lastUpdate ? "Last updated " + root.lastUpdate : "", show: true }
                        ]
                        Item {
                            visible: modelData.show; width: menuCol.width; height: visible ? 118 : 0
                            Rectangle { width: parent.width; height: 2; color: "#ccc" }
                            Column {
                                anchors.verticalCenter: parent.verticalCenter; spacing: 2
                                Text { text: modelData.name; font.pixelSize: 36; font.bold: true }
                                Text { text: modelData.sub; font.pixelSize: 25; color: "#555"; visible: text !== "" }
                            }
                            MouseArea {
                                anchors.fill: parent
                                onClicked: {
                                    root.menuOpen = false;
                                    if (modelData.id === "frame") root.startFrame(true);
                                    else if (modelData.id === "turn") root.rotate();
                                    else root.refresh();
                                }
                            }
                        }
                    }
                }
            }
        }

        // little confirmation banner for actions (e.g. "✓ Feed cats")
        Rectangle {
            id: flashBox
            visible: flash.visible
            anchors.horizontalCenter: parent.horizontalCenter; anchors.bottom: tabBar.top; anchors.bottomMargin: 40
            width: flash.width + 80; height: 110; radius: 20; color: "black"
            Text { id: flash; visible: false; anchors.centerIn: parent; color: "white"; font.pixelSize: 44; font.bold: true; text: "" }
        }

        // shown if config.qml is missing or broken
        Rectangle {
            visible: cfgLoader.status !== Loader.Ready
            anchors.fill: parent; color: "white"
            Text {
                anchors.centerIn: parent; width: parent.width - 120; wrapMode: Text.WordWrap; horizontalAlignment: Text.AlignHCenter
                font.pixelSize: 40
                text: "HomePad can't read its settings.\n\nPut config.qml in\n/home/root/xovi/exthome/appload/homepad/"
            }
        }

    }

    // ================= PHOTO FRAME (landscape, over everything) =================
    Item {
        id: frame
        visible: root.framing
        anchors.centerIn: parent
        width: root.height; height: root.width
        rotation: root.frameCfg && root.frameCfg.turn !== undefined ? root.frameCfg.turn : (root.land ? root.turn : 90)
        readonly property string serif: "EB Garamond"

        Rectangle { anchors.fill: parent; color: "white" }
        Image {      // already 1872×1404 and dithered on the Pi: show it pixel for pixel
            anchors.fill: parent; source: root.framing ? root.photoUrl : ""; fillMode: Image.PreserveAspectCrop
            smooth: false; asynchronous: true; cache: false
        }
        // swipe left/right for the next/previous photo; a tap goes back to the controls
        MouseArea {
            anchors.fill: parent
            property real sx: 0; property real sy: 0
            onPressed: function (m) { sx = m.x; sy = m.y; }
            onReleased: function (m) {
                var dx = m.x - sx, dy = m.y - sy;
                if (Math.abs(dx) > 120 && Math.abs(dx) > 1.5 * Math.abs(dy)) {
                    if (dx < 0) root.nextPhoto(); else root.prevPhoto();
                    photoTimer.restart();
                } else if (Math.abs(dx) < 40 && Math.abs(dy) < 40) root.stopFrame();
            }
        }

        // info band: four columns on the white paper below the photo's fade (the Pi fades 66–80 % of the height)
        Item {
            id: band
            x: 64; width: parent.width - 128; height: 236
            anchors.bottom: parent.bottom; anchors.bottomMargin: 36
            readonly property int gap: 52
            readonly property int head: 22      // the small-caps headings share one line across the columns
            readonly property int bodyTop: 40

            // 1. time + date (+ bins on bin night)
            Column {
                id: frameClock
                width: 420; spacing: 0
                Text { text: Qt.formatTime(clock.now, "HH:mm"); font.pixelSize: 140; font.bold: true; font.letterSpacing: -4; lineHeight: 0.82; topPadding: -6 }
                Text {
                    font.family: frame.serif; font.italic: true; font.pixelSize: 38; topPadding: 6
                    text: Qt.formatDate(clock.now, "dddd d MMMM")
                }
                Text {
                    property var bd: root.binDays()
                    font.pixelSize: 28; textFormat: Text.StyledText; topPadding: 6
                    text: bd.length && bd[0].days <= 1 ? "<b>" + (bd[0].days === 0 ? "Bins today" : "Bins out tonight") + "</b>: " + bd[0].what : ""
                    visible: text !== ""
                }
            }

            // 2. next 12 hours: temperature line over rain bars
            Item {
                id: weatherBox
                x: frameClock.width + band.gap; width: 520; height: parent.height
                Text { text: "NEXT 12 HOURS"; font.pixelSize: band.head; font.bold: true; font.letterSpacing: 2 }
                Text {
                    anchors.right: parent.right; font.pixelSize: band.head; font.bold: true
                    text: { var hs = root.next12(); if (!hs.length) return "";
                            var now = cfg && cfg.today && root.states[cfg.today.weather] ? Math.round(attr(cfg.today.weather, "temperature")) + "° " + shortCondition(stateOf(cfg.today.weather)).toLowerCase() + "  ·  " : "";
                            var t = 0; for (var i = 0; i < hs.length; i++) t += hs[i].precipitation || 0;
                            return now + (t < 0.2 ? "dry" : (t < 1 ? "a little rain" : Math.round(t) + " mm rain")); }
                }
                Canvas {
                    id: frameWeather
                    y: band.bodyTop; width: parent.width; height: parent.height - band.bodyTop
                    onPaint: {
                        var c = getContext("2d"); c.reset();
                        var hs = root.next12(); if (hs.length < 2) return;
                        var w = width, h = height, top = 30, bottom = h - 34, mid = top + (bottom - top) * 0.6;
                        var lo = 1e9, hi = -1e9, rainMax = 1;
                        for (var i = 0; i < hs.length; i++) { lo = Math.min(lo, hs[i].temperature); hi = Math.max(hi, hs[i].temperature); rainMax = Math.max(rainMax, hs[i].precipitation || 0); }
                        if (hi - lo < 4) { var m = (hi + lo) / 2; lo = m - 2; hi = m + 2; }
                        var step = w / hs.length;
                        c.fillStyle = "#666";
                        for (i = 0; i < hs.length; i++) {
                            var mm = hs[i].precipitation || 0; if (mm <= 0) continue;
                            var bh = Math.max(6, (bottom - mid) * mm / rainMax);
                            c.fillRect(i * step + 6, bottom - bh, step - 12, bh);
                        }
                        c.fillStyle = "black"; c.fillRect(0, bottom, w, 2);
                        function ty(t) { return top + (mid - top) * (1 - (t - lo) / (hi - lo)); }
                        c.strokeStyle = "black"; c.lineWidth = 5; c.lineJoin = "round"; c.beginPath();
                        for (i = 0; i < hs.length; i++) { var x = i * step + step / 2; if (i) c.lineTo(x, ty(hs[i].temperature)); else c.moveTo(x, ty(hs[i].temperature)); }
                        c.stroke();
                        c.font = "bold 26px sans-serif"; c.textAlign = "center";
                        var iHi = 0, iLo = 0;
                        for (i = 1; i < hs.length; i++) { if (hs[i].temperature > hs[iHi].temperature) iHi = i; if (hs[i].temperature < hs[iLo].temperature) iLo = i; }
                        c.fillText(Math.round(hs[iHi].temperature) + "°", Math.min(w - 24, Math.max(24, iHi * step + step / 2)), ty(hs[iHi].temperature) - 12);
                        if (iLo !== iHi) c.fillText(Math.round(hs[iLo].temperature) + "°", Math.min(w - 24, Math.max(24, iLo * step + step / 2)), Math.min(bottom - 8, ty(hs[iLo].temperature) + 34));
                        c.font = "22px sans-serif";
                        for (i = 0; i < hs.length; i += 3) {
                            c.textAlign = i === 0 ? "left" : "center";
                            c.fillText(Qt.formatTime(new Date(hs[i].datetime), "HH:mm"), i === 0 ? 0 : i * step + step / 2, h - 4);
                        }
                    }
                }
            }

            // 3. next buses: route badge, time, countdown in columns
            Item {
                id: busBox
                x: weatherBox.x + weatherBox.width + band.gap; width: 330; height: parent.height
                property var rows: root.busRows().filter(function (r) { return r.mins >= 0; }).slice(0, 3)
                visible: !!root.bus
                Row {
                    spacing: 10
                    Canvas {        // a little bus (the tablet's fonts have no symbols)
                        width: 30; height: 26; anchors.verticalCenter: parent.verticalCenter
                        onPaint: {
                            var c = getContext("2d"); c.reset(); c.fillStyle = "black";
                            c.beginPath(); c.moveTo(4, 0); c.lineTo(26, 0); c.quadraticCurveTo(30, 0, 30, 4); c.lineTo(30, 20); c.lineTo(0, 20); c.lineTo(0, 4); c.quadraticCurveTo(0, 0, 4, 0); c.fill();
                            c.fillStyle = "white"; c.fillRect(3, 3, 11, 8); c.fillRect(16, 3, 11, 8); c.fillRect(3, 14, 3, 3); c.fillRect(24, 14, 3, 3);
                            c.fillStyle = "black"; c.fillRect(3, 20, 6, 6); c.fillRect(21, 20, 6, 6);
                        }
                    }
                    Text { text: "NEXT BUSES"; font.pixelSize: band.head; font.bold: true; font.letterSpacing: 2 }
                }
                Column {
                    y: band.bodyTop; width: parent.width; spacing: 12
                    Repeater {
                        model: busBox.rows
                        Item {
                            width: busBox.width; height: 50
                            Rectangle {
                                id: badge; width: 72; height: 46; radius: 8; color: "black"; anchors.verticalCenter: parent.verticalCenter
                                Text { anchors.centerIn: parent; text: modelData.line; color: "white"; font.pixelSize: 30; font.bold: true }
                            }
                            Text { x: badge.width + 18; anchors.verticalCenter: parent.verticalCenter; text: modelData.time; font.pixelSize: 32; font.bold: true }
                            Text { anchors.right: parent.right; anchors.verticalCenter: parent.verticalCenter; font.pixelSize: 30
                                   text: modelData.mins <= 0 ? "due" : modelData.mins + " min" }
                        }
                    }
                    Text { visible: busBox.rows.length === 0; text: "No buses soon"; font.pixelSize: 28; color: "#555" }
                }
            }

            // 4. cat flap activity over the last day (no direction or cat, just when)
            Item {
                id: flapBox
                x: busBox.visible ? busBox.x + busBox.width + band.gap : weatherBox.x + weatherBox.width + band.gap
                width: parent.width - x; height: parent.height
                visible: !!(root.frameCfg && root.frameCfg.catFlap)
                Text { text: "CAT FLAP"; font.pixelSize: band.head; font.bold: true; font.letterSpacing: 2 }
                Text { anchors.right: parent.right; font.pixelSize: band.head; color: "#444"
                       text: root.flapTicks.length ? root.flapTicks.length + " visits" : "" }
                Canvas {
                    id: frameFlap
                    y: band.bodyTop; width: parent.width; height: parent.height - band.bodyTop
                    onPaint: {
                        var c = getContext("2d"); c.reset();
                        var w = width, h = height, top = 10, base = h - 34;
                        var now = new Date(), t0 = now.getTime() - 24 * 3600 * 1000;
                        // night shading 18:00–07:00 for context
                        c.fillStyle = "#e3e3e3";
                        for (var k = 0; k < 96; k++) {
                            var hr = new Date(t0 + k * 15 * 60000).getHours();
                            if (hr >= 18 || hr < 7) c.fillRect(k / 96 * w, top, w / 96 + 1, base - top);
                        }
                        c.fillStyle = "black"; c.fillRect(0, base, w, 2);
                        var t = root.flapTicks;
                        for (var i = 0; i < t.length; i++) c.fillRect(Math.round(t[i] * (w - 5)), top + 8, 5, base - top - 8);
                        // hour marks at 00, 06, 12, 18
                        c.font = "22px sans-serif"; c.textAlign = "center";
                        for (var hh = 0; hh < 24; hh++) {
                            var d = new Date(t0 + hh * 3600000); d.setMinutes(0, 0, 0); d = new Date(d.getTime() + 3600000);
                            if (d.getHours() % 6 !== 0) continue;
                            var x = (d.getTime() - t0) / (24 * 3600000) * w;
                            if (x < 30 || x > w - 70) continue;
                            c.fillRect(x - 1, base, 2, 8); c.fillText(Qt.formatTime(d, "HH:mm"), x, h - 4);
                        }
                        c.textAlign = "right"; c.fillText("now", w, h - 4);
                    }
                }
            }
        }
    }

    // remote control for testing: write lines to /tmp/homepad/cmd on the tablet, e.g.
    //   echo "page cinema" > /tmp/homepad/cmd     (pages: home today lists cinema buses)
    //   frame | stopframe | nextphoto | prevphoto | refresh | rotate | menu | nomenu
    // HomePad reads the file every 2 s, runs the lines and empties it.
    function runCmd(line) {
        var a = line.trim().split(/\s+/), c = a[0];
        if (c === "page" && a[1]) { menuOpen = false; if (framing) framing = false; page = a[1];
            if (page === "today") refreshToday(); if (page === "lists") refreshList(); if (page === "cinema") enterCinema(); refresh(); }
        else if (c === "frame") startFrame(true);
        else if (c === "stopframe") stopFrame();
        else if (c === "nextphoto") nextPhoto();
        else if (c === "prevphoto") prevPhoto();
        else if (c === "refresh") refresh();
        else if (c === "rotate") rotate();
        else if (c === "clear") clearScreen();
        else if (c === "menu") menuOpen = true;
        else if (c === "nomenu") menuOpen = false;
    }
    Timer {
        interval: 2000; repeat: true; running: true
        onTriggered: {
            var x = new XMLHttpRequest();
            x.onreadystatechange = function () {
                if (x.readyState !== 4 || !x.responseText || !x.responseText.trim()) return;
                var lines = x.responseText.split("\n");
                var clear = new XMLHttpRequest(); clear.open("PUT", "file:///tmp/homepad/cmd"); clear.send("");
                for (var i = 0; i < lines.length; i++) if (lines[i].trim()) root.runCmd(lines[i]);
            };
            x.open("GET", "file:///tmp/homepad/cmd"); x.send();
        }
    }

    Rectangle { id: cleaner; anchors.fill: parent; z: 3000; visible: false; color: "black" }

    // any touch keeps the controls awake (the press still goes through to whatever is underneath)
    MouseArea {
        anchors.fill: parent; z: 1000
        onPressed: { root.touched(); mouse.accepted = false; }
    }
}
