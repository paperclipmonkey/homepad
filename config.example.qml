// HomePad settings. Copy this to the tablet as
//   /home/root/xovi/exthome/appload/homepad/config.qml
// and edit it there (over SSH) whenever you like: no rebuild needed, just close and reopen HomePad.
//
// Every entity id below is an EXAMPLE. Replace them with your own (Home Assistant → Settings → Entities).
// Delete any section you don't want: the Lists, Cinema and Buses tabs only appear when their section is here.
import QtQuick 2.5

Item {
    property string title: "Home"

    // Your Home Assistant address. Use the IP address: the tablet often can't resolve homeassistant.local.
    property string url: "http://192.168.1.10:8123"
    // Home Assistant → your profile → Security → Long-lived access tokens → Create token
    property string token: "PASTE_HA_TOKEN"
    property int refreshSeconds: 20

    // When Home Assistant stops answering, HomePad checks the router to tell "Wi-Fi problem" from "HA problem".
    property string routerUrl: "http://192.168.1.1/"

    // Optional: read handwriting onto your to-do lists (Lists tab). Needs an OpenRouter key (https://openrouter.ai);
    // leave it as it is to hide the handwriting strip.
    property string openrouterKey: "PASTE_OPENROUTER_KEY"
    property string model: "anthropic/claude-sonnet-5.5"

    // Tiles per row on the Home page
    property int columns: 3

    // Status lines at the top of the Home page.
    //   kind: door (on = OPEN) | power (watts above `threshold` = running) | media | bins | (blank = number/text)
    //   unit / decimals for numbers; alertAbove fills the dot when the value is higher.
    property var status: [
        { name: "Front door",  entity: "binary_sensor.front_door", kind: "door" },
        { name: "Back door",   entity: "binary_sensor.back_door",  kind: "door" },
        { name: "Washer",      entity: "sensor.washing_machine_power", kind: "power", threshold: 8 },
        { name: "TV",          entity: "media_player.fire_tv", kind: "media" },
        { name: "Bedroom CO₂", entity: "sensor.bedroom_carbon_dioxide", unit: " ppm", decimals: 0, alertAbove: 1200 },
        { name: "Bedroom",     entity: "sensor.bedroom_temperature", unit: "°", decimals: 1 },
        { name: "Bins",        entity: "sensor.bins", kind: "bins" }      // only shows the evening before collection
    ]

    // Tiles on the Home page.
    //   entity  = tap to toggle it (light, switch, fan…)
    //   dimmer: true = brightness steps (the tile takes a whole row)
    //   action  = run a script or scene instead of toggling
    //   all_off = a list of entities to switch off
    //   icon: lamp | floorlamp | bulb | blanket | cat | droplet | tv | tree | alloff (guessed from the name if left out)
    //   hint = small text under the name
    property var tiles: [
        { name: "Bedside lamp",   entity: "switch.bedside_lamp" },
        { name: "Ceiling",        entity: "light.bedroom_ceiling", dimmer: true, icon: "bulb" },
        { name: "Blanket",        entity: "switch.electric_blanket" },
        { name: "Good night",     action: "script.good_night", hint: "Tap to run", icon: "alloff" },
        { name: "All lights off", all_off: ["light.bedroom_ceiling", "switch.bedside_lamp", "light.living_room"], hint: "Tap to run" },
        { name: "Dehumidifier",   entity: "switch.dehumidifier" }
    ]

    // The Today page (opens automatically before 10am)
    property var today: ({
        weather: "weather.forecast_home",
        calendars: ["calendar.family"],
        temperatures: [
            { name: "Bedroom", entity: "sensor.bedroom_temperature" },
            { name: "Kitchen", entity: "sensor.kitchen_temperature" }
        ],
        // Optional: an entity whose `text` attribute (or state) is shown as a note, e.g. filled by an AI automation
        note: ""
    })

    // The Lists tab (any Home Assistant to-do list: Local To-do, Google Keep, Todoist…).
    //   kind: shopping | watch (tells the handwriting reader what sort of items to expect)
    property var lists: [
        { name: "Shopping", entity: "todo.shopping_list", kind: "shopping" }
    ]

    // The Cinema tab: a Fire TV controlled over ADB by the scripts in homeassistant/packages/homepad_cinema.yaml.
    // Delete this section if you don't have a Fire TV / Android TV.
    property var cinema: ({
        name: "Cinema", title: "Living room",
        player: "media_player.fire_tv",
        playstation: "",                                 // e.g. "media_player.playstation_5" (PlayStation Network integration)
        switches: [ { name: "Lamp", entity: "switch.living_room_lamp", icon: "floorlamp" } ],
        watchlist: "",                                   // a todo.* list of things to watch (titles also on the shelf open directly)
        apps: ["com.netflix.ninja", "uk.co.bbc.iplayer", "com.channel4.ondemand"],   // shelf order
        perApp: 6,
        // the HA scripts, if you renamed them
        scripts: { feed: "script.cinema_feed", now: "script.cinema_now", open: "script.cinema_open", key: "script.cinema_key" }
    })

    // The Buses tab: reads a sensor made by homeassistant/packages/homepad_buses.yaml (UK, bustimes.org).
    // walkMinutes: buses leaving sooner than this are greyed out. Delete this section if you don't want it.
    property var buses: ({ name: "Buses", title: "Buses", label: "Into town", entity: "sensor.buses_into_town", walkMinutes: 3 })

    // Bin days from the Waste Collection Schedule integration (Marketplace). The sensor needs details format "upcoming".
    //   names: your council's container names → what you call them
    //   weekly: containers collected every week (councils often list only each container's next date)
    property var bins: ({
        entity: "sensor.bins",
        names: { "General Waste": "black bin", "Recycling": "recycling", "Food Waste": "food", "Garden Waste": "garden" },
        weekly: ["Food Waste"]
    })

    // Photo frame (optional): after idleMinutes untouched, show photos from an iCloud shared album that Home Assistant
    // prepares (homeassistant/packages/homepad_photos.yaml). photos = "/local/homepad/" + your homepad_photos_dir + "/".
    // minutes = how long each photo stays; turn = 90 or 270, whichever way up your tablet sits on its side;
    // catFlap = any binary_sensor whose last day of "on" moments you'd like as a little strip (or leave it out).
    // Delete this section to turn the frame off.
    property var frame: ({ photos: "/local/homepad/CHANGE-ME-random-folder/", idleMinutes: 5, minutes: 20, turn: 90,
                           catFlap: "" })

    // Optional: Home as rooms instead of tiles. summary = plain figures across the top (lights, doors, bins, weather);
    // each room has sensors (plain text; spark: true adds a 24-hour line) and controls (entity, entities = together,
    // action + onWhen, or scenes = a row of scene buttons run by a script with a `scene` field).
    // property var summary: [ { kind: "lights", entities: ["light.kitchen"] }, { kind: "bins" }, { kind: "weather" } ]
    // property var rooms: [ { name: "Kitchen",
    //     sensors: [ { entity: "sensor.kitchen_temperature", unit: "°", decimals: 1, spark: true } ],
    //     controls: [ { name: "Lamp", entity: "light.kitchen" } ] } ]
}
