# HomePad

**A Home Assistant control panel for the reMarkable 2.**

HomePad turns a reMarkable 2 e-ink tablet into a calm, always-ready bedside (or kitchen, or hallway) panel for
[Home Assistant](https://www.home-assistant.io). It runs as an app inside the normal reMarkable interface, next to your
notebooks, using [xovi](https://github.com/asivery/xovi) and [AppLoad](https://github.com/asivery/rm-appload).

<p align="center">
  <img src="docs/home.png" width="30%" alt="Home page: tiles for lamps, a dimmer, scripts and an all-off button">
  <img src="docs/today.png" width="30%" alt="Today page: weather, hourly forecast, calendar and bin day">
  <img src="docs/cinema.png" width="30%" alt="Cinema page: Fire TV remote and a continue-watching shelf">
</p>

Everything specific to your house lives in one file on the tablet, `config.qml`. Edit it over SSH, reopen the app,
done: no rebuild. Tabs you don't set up simply don't appear.

## Features

### Home
- **Tiles** for anything you can switch: lights, plugs, fans. Tap to toggle; the tile flips straight away and
  catches up when Home Assistant confirms.
- **Dimmers**: a light can take a whole row with brightness steps.
- **Script and scene buttons** ("Good night", "Feed the cats") and **all-off** buttons for a list of things.
- **Status line** that only speaks up when something needs you: a door left open, the washing machine running,
  CO₂ high in the bedroom, or *"Bins out tonight: black bin, food"* the evening before collection.

### Today
Opens by itself in the morning (before 10am):
- current weather and a six-hour strip, then the next four days, from any Home Assistant weather entity;
- today's events from your calendars;
- **bin day** (via [Waste Collection Schedule](https://github.com/mampfes/hacs_waste_collection_schedule), including
  weekly food bins your council only lists once);
- a quick "around the house" summary, a few room temperatures, and an optional note (for example, one written each
  morning by an AI automation).

### Lists
<img src="docs/lists.png" width="30%" align="right" alt="Lists page: a handwriting box above a shopping list">

- Any Home Assistant to-do list: Local To-do, Google Keep, Todoist and so on. Switch between several.
- Tap an item to tick it off.
- **Write on the tablet to add items.** Scribble "milk, bin bags" with the pen and tap **Add**: the handwriting is
  read by a vision model (via [OpenRouter](https://openrouter.ai), your own key) and lands on the list as tidy items.
  A "to watch" list gets proper film and series titles.
- With the optional `inkpad` extension the pen draws at notebook speed.

<br clear="right">

### Cinema (Fire TV / Android TV)
- A big **remote**: play/pause, skip, back, home, and a D-pad, plus your living-room lamps.
- **What's on**: shows when the TV's on, which app is open and whether it's playing.
- **Up next**: a shelf read from the apps' own *continue watching* and recommendations (Netflix, BBC iPlayer,
  Channel 4). Tap a title and it starts on the TV, switching the TV on first if needed.
- PlayStation now-playing too, if you use the PlayStation Network integration.

### Buses (UK)
<img src="docs/buses.png" width="30%" align="right" alt="Buses page: departures with minutes to go">

- Live departures for your stop from [bustimes.org](https://bustimes.org), refreshed every minute by Home Assistant.
- Minutes to go, live times when the bus is tracked, and buses you can't walk to in time greyed out.

<br clear="right">

### Photo frame (optional)
- After a few idle minutes HomePad turns into a landscape photo frame, showing photos from an iCloud **shared album**.
- Each photo fades into white "paper" at the bottom, with the time, the next 12 hours of temperature and rain, the
  last day of cat-flap activity (or any motion sensor), the next bus and, on bin night, the bins.
- Home Assistant does the photo work: it checks the album every 15 minutes, crops each photo to the screen, and
  converts it to the tablet's 16 greys with dithering, so the tablet only shows a ready-made picture. Swipe for the next or previous photo; tap to go back.

### Made for e-ink
- Black on white, large type and big touch targets; nothing animates.
- Portrait or landscape (the rotate button is remembered).
- When Home Assistant can't be reached it says *why* (Wi-Fi off, router unreachable, Home Assistant not answering,
  battery low) and retries, then refreshes as soon as the tablet wakes.

## What you need

- A **reMarkable 2** with SSH access, and **xovi + AppLoad** installed (follow their instructions for your firmware).
  Tested on firmware 3.29. **Turn off automatic updates** on the tablet: a firmware update can stop xovi loading
  until it's updated too.
- **Home Assistant** on the same network, and a **long-lived access token** (your profile → Security).
- A computer with Python 3 and `pip install PySide6` (it provides Qt's `rcc` to build the app, and runs the preview).

## Install

```sh
git clone https://github.com/paperclipmonkey/homepad && cd homepad
./build.sh                       # builds build/homepad/
./install.sh 10.11.99.1          # the tablet over USB (or its Wi-Fi address)
```

The first install puts `config.example.qml` on the tablet as `config.qml`. Edit it there:

```sh
ssh root@10.11.99.1
vi /home/root/xovi/exthome/appload/homepad/config.qml
```

Set `url` (use the **IP address**, not `homeassistant.local`), `token`, and swap the example entity ids for yours.
Then on the tablet open AppLoad's menu → **Reload** → HomePad. Reinstalling never overwrites your `config.qml`.

## Configure

`config.example.qml` is commented line by line. In short:

| Section | What it sets |
| --- | --- |
| `url`, `token`, `refreshSeconds` | How to reach Home Assistant. |
| `status` | Alert lines. `kind`: `door`, `power` (watts above `threshold` = running), `media`, `bins`, or a plain number with `unit` and `alertAbove`. |
| `tiles` | `entity` to toggle, `dimmer: true`, `action` for a script/scene, `all_off: [...]`, optional `icon` and `hint`. |
| `today` | `weather`, `calendars`, `temperatures`, optional `note` entity. |
| `lists` | To-do entities, each `kind: shopping` or `watch`. Add `openrouterKey` for handwriting. |
| `cinema` | `player`, lamp `switches`, shelf `apps`, optional `playstation` and `watchlist`. Remove to hide the tab. |
| `buses` | The sensor from `homepad_buses.yaml`, a label and `walkMinutes`. Remove to hide the tab. |
| `bins` | The Waste Collection Schedule sensor, friendly `names` and `weekly` containers. |

## Home Assistant extras

The Cinema and Buses tabs need a little Home Assistant config. Copy the files you want from
`homeassistant/packages/` into your config's `packages` folder (enable packages with
`homeassistant: packages: !include_dir_named packages` in `configuration.yaml`) and restart.

- **`homepad_cinema.yaml`**: four scripts that drive a Fire TV over ADB with the core *Android Debug Bridge*
  integration (turn on ADB debugging in the Fire TV's developer options). Your player should be
  `media_player.fire_tv`, or rename it in the file.
- **`homepad_buses.yaml`**: one sensor for one bus stop. Put your stop code (from its bustimes.org address) and bus
  numbers in the places marked `CHANGE ME`.

- **`homepad_photos.yaml`** + **`scripts/homepad_photos.py`** (photo frame): put the script, `homepad_faces.py`
  and `haarcascade_frontalface_default.xml` in your config's `scripts` folder (crops are chosen around faces; the
  cascade file is OpenCV's, under the Intel License Agreement). In the Photos app, make a shared album, turn on **Public Website** and copy its link
  (`https://photos.icloud.com/shared/album/<key>`). Then add to `secrets.yaml`:
  `homepad_album_key: <key>` and `homepad_photos_dir: <any long random name>`. The random folder name matters,
  because Home Assistant serves `/local/` without a login. Set `frame.photos` in config.qml to
  `/local/homepad/<that name>/`. Videos are skipped. The script reads Apple's public web API for shared albums,
  which isn't documented and could change.

- **`www/homepad-frame-card.js`** (optional): the same photo frame for a Home Assistant dashboard (tablet or iPad,
  in colour). Copy it to `/config/www/homepad-frame/`, add it as a dashboard resource
  (`/local/homepad-frame/homepad-frame-card.js`, JavaScript module), then add a panel view with
  `type: custom:homepad-frame-card`, `photos: /local/homepad/<that name>/` and optionally `weather`, `buses`, `bins`,
  `cat_flap`, `tap_path` (where a tap goes) and `minutes`. The sync script saves landscape and portrait colour
  versions; the card picks whichever fits the screen. Swipe for the next or previous photo.

## Try it on a computer

You can see exactly how your config will look before it goes near the tablet:

```sh
python3 test/mock_ha.py my-config.qml &   # a pretend Home Assistant with made-up states for your entities
python3 test/preview.py my-config.qml     # renders every tab to test/out/*.png
```

(The screenshots in this README come from the example config this way.)

## Faster handwriting (optional)

On its own, HomePad draws handwriting in QML, which works but lags. `extras/inkpad` is a small xovi extension that
draws the pen natively, as fast as a notebook. It finds internal functions by byte pattern, so it's tied to firmware
3.29: test it carefully on anything else. Build with an ARM cross-compiler after cloning xovi beside it
(`git clone https://github.com/asivery/xovi extras/xovi`, then `make -C extras/inkpad`) and copy `inkpad.so` into the
tablet's xovi extensions folder.

## Good to know

- **Restart the reMarkable interface sparingly.** Several `systemctl restart xochitl` within a few minutes trip a
  safety limit and the tablet reboots without xovi (run `/home/root/xovi/start` to recover). AppLoad's Reload is
  all an app update needs.
- If the tablet sometimes stays "connected" to Wi-Fi without passing traffic after sleeping, turning off Wi-Fi power
  saving for your home network fixes it: `nmcli con modify <your-ssid> 802-11-wireless.powersave 2`.
- `config.qml` holds your Home Assistant token: keep it `chmod 600` (the installer does) and out of git.

## Licence

MIT. See [LICENSE](LICENSE).
