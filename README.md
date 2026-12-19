# HomePad: Home Assistant on a reMarkable 2

A bedside control panel for [Home Assistant](https://www.home-assistant.io) that runs as an app on a **reMarkable 2**
e-ink tablet. Big, tappable tiles for lights and plugs; a morning "Today" page with weather, calendar and bin day;
to-do lists you can add to by handwriting; a Fire TV remote with a "continue watching" shelf; and live bus times.

| Home | Today |
| --- | --- |
| ![Home page](docs/home.png) | ![Today page](docs/today.png) |

Everything is set in one file, `config.qml`, which lives on the tablet. Change it over SSH and reopen the app: no rebuild.

## What you need

- A **reMarkable 2** with developer mode / SSH access and **[xovi](https://github.com/asivery/xovi) +
  [AppLoad](https://github.com/asivery/rm-appload)** installed (AppLoad is what runs third-party apps inside the normal
  reMarkable interface). Tested on firmware 3.29. **Turn off automatic software updates** on the tablet: a firmware
  update can stop xovi loading until it's updated too.
- **Home Assistant** reachable from the tablet's Wi-Fi, and a **long-lived access token** (your profile → Security).
- A computer with Python 3 and `pip install PySide6` (for Qt's `rcc`, used to build the app, and for the preview).

## Install

```sh
./build.sh                       # builds build/homepad/
./install.sh 10.11.99.1          # tablet over USB (or its Wi-Fi address)
```

The first install copies `config.example.qml` to the tablet as `config.qml`. Edit it there:

```sh
ssh root@10.11.99.1
vi /home/root/xovi/exthome/appload/homepad/config.qml
```

Set `url` (use the IP address, not `homeassistant.local`), `token`, and replace the example entity ids with your own.
Then on the tablet: AppLoad menu → **Reload** → open HomePad. Later installs never overwrite your `config.qml`.

## Config at a glance

| Section | What it does |
| --- | --- |
| `status` | One-line alerts at the top of Home: doors open, appliances running, CO₂ high, bins out tonight. |
| `tiles` | Toggle tiles, dimmers (`dimmer: true`), script/scene buttons (`action`) and "all off" buttons (`all_off`). |
| `today` | Weather entity, calendars, a few temperatures, and an optional note entity. Opens automatically before 10am. |
| `lists` | Any Home Assistant to-do lists. With an OpenRouter key, write items by hand and tap **Add**. |
| `cinema` | Fire TV control. Needs `homeassistant/packages/homepad_cinema.yaml`. Delete the section to hide the tab. |
| `buses` | UK bus departures. Needs `homeassistant/packages/homepad_buses.yaml`. Delete the section to hide the tab. |
| `bins` | Bin days from the [Waste Collection Schedule](https://github.com/mampfes/hacs_waste_collection_schedule) integration. |

The comments in `config.example.qml` explain every option.

## Home Assistant side (optional tabs)

Copy the packages you want into your Home Assistant config and enable packages if you haven't
(`homeassistant: packages: !include_dir_named packages` in `configuration.yaml`), then restart.

- `homepad_cinema.yaml`: four scripts that drive a Fire TV over ADB (the core *Android Debug Bridge* integration).
  The shelf reads Netflix, BBC iPlayer and Channel 4's own "continue watching" suggestions.
- `homepad_buses.yaml`: polls [bustimes.org](https://bustimes.org) once a minute for one stop. Put your stop code in.

## Faster handwriting (optional)

Without anything extra, handwriting on the Lists tab is drawn by the app (works, but laggy). `extras/inkpad` is a
small xovi extension that draws ink natively, at the same speed as a notebook. It finds internal functions by byte
pattern, so it is tied to firmware 3.29; test carefully on other versions. Build it with an ARM cross-compiler
(`arm-linux-gnueabihf-gcc`) after cloning xovi next to it (`git clone https://github.com/asivery/xovi extras/xovi`),
then copy `inkpad.so` into the tablet's xovi extensions folder.

## Try it on a computer first

```sh
python3 test/mock_ha.py config.example.qml &     # a pretend Home Assistant on 127.0.0.1:8124
python3 test/preview.py                         # renders each tab to test/out/*.png
```

Point it at your own config to check it before copying it to the tablet: `python3 test/mock_ha.py my-config.qml &`
then `python3 test/preview.py my-config.qml` (entity states are made up).

## Tips

- **Restart the reMarkable UI sparingly.** Several `systemctl restart xochitl` in a few minutes trip a safety limit
  and the tablet reboots without xovi. Use AppLoad's Reload for app changes. (Recovery: run `/home/root/xovi/start`.)
- If the tablet's Wi-Fi goes quiet after sleeping, HomePad shows an offline panel with the reason and retries.
- `config.qml` holds your token: keep it `chmod 600` and out of any repository.

## Licence

MIT. See `LICENSE`.
