# Weather Forecast

A small Material You weather card for the Noctalia desktop: what it is right
now in the header (condition pill + temperature + condition + H/L · city), and
the next steps of the forecast under it — the current hour in a filled "Now"
chip, then one lighter chip per three-hour step (15:00, 18:00, 21:00, ...),
five items in all.

Forecast data comes from Open-Meteo over `noctalia.http`, so there are no
external dependencies and no API keys.

## Requirements

None. The widget only talks to Open-Meteo and Noctalia's own geocoding
endpoint.

## Setup

1. Install the plugin from this source and enable it.
2. Open the **desktop widget editor** and add a widget of type
   **Weather Forecast**.
3. Resize the widget box freely — the card adapts on its own. Until the
   widget is boxed it draws at its natural design size (`340 × ~193`); once
   you drag a box, the card scales with it and spreads its content to fill
   tall boxes. No size settings to manage.

Location and units come from the shell by default: the widget follows the
shell location settings (auto-locate, address, or manual coordinates) and the
shell weather unit. Set the **Location** setting to a city name to override
the location for this widget only.

## Settings

| Setting | Default | Description |
| --- | --- | --- |
| Location | *(empty)* | City override, geocoded with the same endpoint the shell uses. Empty follows the shell location settings. |
| Units | `auto` | `auto` follows the shell weather unit; `metric` / `imperial` force it. |
| Refresh interval | `30` | Minutes between forecast refetches (10–360). The widget still re-renders every minute. |
| Border | `off` | Draw an inset border around the card, in the same color as the "Now" chip. |
| Border width | `2` | Border thickness in design pixels (1–8); it scales with the widget size. |

## Responsive sizing

The desktop widget API exposes no box-size call, so the script reads its own
widget instance from `desktop_widgets.widget` (matched by plugin id, then by
settings) and lays out in display pixels, drawn inside a fixed `1000×1000`
reference and pre-divided by the scale the host will apply (the same scheme as
the Spotify player widget). The card adapts to the box in both directions:

- Typography and spacing scale uniformly with the box, clamped to `0.55×`–`3×`
  the design size so a small widget never renders 6px text.
- The strip is a fixed five chips — "Now" plus the next four three-hour steps
  — that stretch with the width; their labels follow the shell clock format
  (`15:00` or `3PM`).
- Height the content doesn't need is spread through the card: the header
  moves toward the top, the hour strip toward the bottom, and most of the
  room goes between the two sections. A box without height to spare scales
  the card down to fit instead.
- The optional **Border** setting draws an inset outline on the card in the
  "Now" chip highlight color. It follows the widget background's corner curve
  and is drawn while loading too, so the frame doesn't pop in with the data.

## Details

- Data: Open-Meteo current conditions plus a 48-hour hourly forecast, in the
  widget location's timezone.
- The strip steps on the three-hour grid of the location's local clock
  (15:00, 18:00, 21:00, 00:00, ...) and rolls over with the machine time and
  the location's UTC offset every render, without waiting for a refetch. If
  the fetched data ends mid-strip, the remaining chips are dropped.
- The "Now" chip shows the hourly slot temperature while the header shows the
  current reading, so the two can differ by a degree around the hour.
- The last snapshot and geocode results are cached under the plugin data
  directory (6 hours / 30 days), so a reload paints instantly and a flaky
  network degrades to the stale snapshot instead of an error.
- Failed fetches back off for 5 minutes before retrying.
