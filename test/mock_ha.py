#!/usr/bin/env python3
"""A pretend Home Assistant for trying HomePad on a computer: serves states for every entity named in a config file
and records service calls. Usage: python3 test/mock_ha.py config.example.qml   (listens on 127.0.0.1:8124)"""
import datetime, http.server, json, re, sys
cfg = open(sys.argv[1] if len(sys.argv) > 1 else "config.example.qml").read()
ents = sorted(set(re.findall(r'"((?:light|switch|sensor|binary_sensor|media_player|script|weather|calendar|todo)\.[a-z0-9_]+)"', cfg)))
S, A = {}, {}
for e in ents:
    d = e.split(".")[0]
    S[e] = {"light": "on", "switch": "off", "binary_sensor": "off", "media_player": "off", "script": "off",
            "weather": "cloudy", "calendar": "off", "todo": "2"}.get(d, "20.5")
    if "co2" in e or "carbon_dioxide" in e: S[e] = "870"
    if "power" in e: S[e] = "3.1"
    if d == "light": A[e] = {"brightness": 140}
S["weather.forecast_home"] = "partlycloudy"; A["weather.forecast_home"] = {"temperature": 7.5}
now = datetime.datetime.now()
day = lambda n: (datetime.date.today() + datetime.timedelta(days=n)).isoformat()
S["sensor.bins"] = "1"; A["sensor.bins"] = {day(1): "General Waste, Food Waste", day(8): "Recycling, Garden Waste", "daysTo": 1}
hm = lambda m: (now + datetime.timedelta(minutes=m)).strftime("%H:%M")
S["sensor.buses_into_town"] = hm(4)
A["sensor.buses_into_town"] = {"departures": [{"line": ["1", "2"][i % 2], "dest": "City Centre", "sched": hm(4 + 9 * i), "expected": ""} for i in range(8)]}
def forecast(kind):
    c = ["cloudy", "partlycloudy", "sunny", "rainy"]
    if kind == "daily":
        return [{"datetime": (now + datetime.timedelta(days=i)).isoformat(), "condition": c[i % 4], "temperature": 8 + i, "templow": 2, "precipitation": [0, 1.2][i % 2], "wind_speed": 14} for i in range(6)]
    return [{"datetime": (now + datetime.timedelta(hours=i)).isoformat(), "condition": c[(i // 3) % 4], "temperature": 5 + i * 0.3} for i in range(24)]
# a made-up Fire TV shelf for the Cinema tab (same format as script.cinema_feed's output)
SHOWS = [("com.netflix.ninja", "continueWatching", "The Lighthouse Keepers, Series 2: Episode 4", ""),
         ("com.netflix.ninja", "-", "Midnight Bakery", "Series 1, Episode 1 - A pastry chef opens a shop that only trades after dark."),
         ("com.netflix.ninja", "-", "Orbit", "A stranded engineer has 90 minutes to get home."),
         ("uk.co.bbc.iplayer", "-", "Coastal Walks", "Series 3, Episode 2 - From St Ives to Zennor along the cliffs."),
         ("uk.co.bbc.iplayer", "-", "The Quiz Barge", "Series 5, Episode 7 - Four canal boats race for the trophy."),
         ("uk.co.bbc.iplayer", "-", "Allotment Wars", "Series 1, Episode 3 - Marrows at dawn."),
         ("com.channel4.ondemand", "-", "Grand Designs on a Shoestring", "Series 2, Episode 1 - A shed becomes a home."),
         ("com.channel4.ondemand", "-", "Night Shift", "Series 1, Episode 1 - Six hours in a city A&E.")]
FEED = ""
for i, (pkg, grp, title, text) in enumerate(SHOWS):
    FEED += "R %s %s\nI h%d\nT %s\nX %s\n" % (pkg, grp, i, title if grp == "-" else "Continue watching", text or title)
FEED += "@@\n" + "".join("H h%d https://example.com/watch/%d -\n" % (i, i) for i in range(len(SHOWS)))
CALLS = []
class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def send(self, obj, code=200):
        b = json.dumps(obj).encode(); self.send_response(code); self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(b))); self.end_headers(); self.wfile.write(b)
    def do_GET(self):
        if self.path == "/calls": return self.send(CALLS)
        if self.headers.get("Authorization") != "Bearer TESTTOKEN": return self.send({"message": "401"}, 401)
        if self.path == "/api/states": return self.send([{"entity_id": k, "state": v, "attributes": A.get(k, {})} for k, v in S.items()])
        if self.path.startswith("/api/states/"):
            e = self.path[12:]; return self.send({"entity_id": e, "state": S.get(e, "unknown"), "attributes": A.get(e, {})})
        if self.path.startswith("/api/calendars/"):
            t = now.replace(hour=18, minute=30).isoformat()
            return self.send([{"summary": "Dinner with friends", "start": {"dateTime": t}, "end": {"dateTime": t}}])
        self.send({}, 404)
    def do_POST(self):
        n = int(self.headers.get("Content-Length", 0)); body = json.loads(self.rfile.read(n) or b"{}")
        CALLS.append([self.path, body])
        if self.path.endswith("/script/cinema_feed"):
            A.setdefault("media_player.fire_tv", {})["adb_response"] = FEED; return self.send([])
        if self.path.endswith("/script/cinema_now"):
            A.setdefault("media_player.fire_tv", {})["adb_response"] = ""; return self.send([])
        if "get_forecasts" in self.path: return self.send({"service_response": {body["entity_id"]: {"forecast": forecast(body["type"])}}})
        if "todo/get_items" in self.path:
            return self.send({"service_response": {body["entity_id"]: {"items": [{"uid": "a%d" % i, "summary": s, "status": "needs_action"} for i, s in enumerate(["Milk", "Bread", "Bin bags"])]}}})
        if self.path.endswith("/turn_on") or self.path.endswith("/turn_off") or self.path.endswith("/toggle"):
            ids = body.get("entity_id", []); ids = ids if isinstance(ids, list) else [ids]
            for i in ids:
                if i in S and not i.startswith("script."): S[i] = "on" if self.path.endswith("turn_on") else "off"
        self.send([])
http.server.ThreadingHTTPServer(("127.0.0.1", 8124), H).serve_forever()
