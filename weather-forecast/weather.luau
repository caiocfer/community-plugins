--!nonstrict
-- Weather Forecast desktop widget.
--
-- A small Material You weather card: what it is now in the header (icon pill +
-- temperature + condition + H/L · city) and the next steps of the forecast
-- under it — the current hour in a filled "Now" chip, then one lighter chip
-- per three-hour step (15:00, 18:00, ...), five items in all.
--
-- Data comes from Open-Meteo over `noctalia.http`, so there are no external
-- dependencies. The location follows this widget's Location setting, then the
-- shell location settings (auto-locate, address, manual coordinates), geocoding
-- with the same endpoint the shell uses; units follow the shell weather
-- setting. The last snapshot is cached on disk, so a reload paints instantly.
--
-- Sizing: the desktop widget API exposes no box-size call, so the script reads
-- its own instance from `desktop_widgets.widget` (matched by plugin entry id,
-- then by settings) and lays everything out in display pixels, drawn inside a
-- fixed REF×REF reference and pre-divided by the same scale the host will
-- apply (same scheme as the Spotify player widget). The card adapts to the box
-- in both directions: typography scales with it, the strip chips stretch with
-- the width, and height the content doesn't need is spread through the card —
-- the header moves up, the hours down, most of the room between them.
-- Before the widget is boxed it draws at its natural design size.
--
-- The optional Border setting draws an inset outline on the card in the same
-- color as the "Now" chip; its width is the Border width setting, scaled with
-- the card.

local REF = 1000 -- fixed natural reference; must never change at runtime
local DESIGN_W = 340.0 -- card the metrics below were designed at
local STRIP_ITEMS = 5 -- chips in the strip: "Now" plus four three-hour steps
local TICK_MS = 60000 -- render tick: the hour strip rolls over on the clock
local RETRY_S = 300 -- refetch backoff after a failed request
local GEOCODE_TTL_S = 30 * 86400 -- geocode results stay valid for a month
local CACHE_MAX_AGE_S = 6 * 3600 -- older snapshots are never shown

--------------------------------------------------------------------------------
-- Settings
--------------------------------------------------------------------------------

local function cfgString(key, fallback)
  local v = noctalia.getConfig(key)
  if type(v) == "string" and v ~= "" then return v end
  return fallback
end

local function cfgNumber(key, fallback)
  local v = noctalia.getConfig(key)
  if type(v) == "number" then return v end
  if type(v) == "string" then
    local n = tonumber(v)
    if n then return n end
  end
  return fallback
end

local function cfgBool(key, fallback)
  local v = noctalia.getConfig(key)
  if type(v) == "boolean" then return v end
  if v == "true" then return true end
  if v == "false" then return false end
  return fallback
end

-- auto follows the shell weather units.
local function unitsMode()
  local v = cfgString("units", "auto")
  if v == "metric" or v == "imperial" then return v end
  local shell = noctalia.getSetting("weather")
  if type(shell) == "table" and shell.unit == "imperial" then return "imperial" end
  return "metric"
end

local function unitsImperial()
  return unitsMode() == "imperial"
end

local function refreshSeconds()
  local m = cfgNumber("refresh_minutes", 30)
  if m < 10 then m = 10 end
  if m > 360 then m = 360 end
  return m * 60
end

local function tr(key, subst)
  if subst == nil then return noctalia.tr(key) end
  return noctalia.tr(key, subst)
end

--------------------------------------------------------------------------------
-- Design metrics
--------------------------------------------------------------------------------

-- Reference pixels at scale u = 1 (card designed at 340 wide).
local M = {
  pad = 16, -- card padding
  headerGap = 12, -- pill to text stack
  pillIcon = 30, -- weather glyph in the header pill
  pillPad = 13, -- pill padding around the glyph
  temp = 40, -- header temperature
  desc = 13, -- header condition line
  meta = 11, -- H/L · city line
  line = 1.3, -- assumed label line height per font size (estimates only)
  gap = 14, -- header to hour strip
  hourLabel = 10, -- hour chip label
  hourIcon = 18, -- hour chip glyph
  hourTemp = 13, -- hour chip temperature
  hourPad = 4, -- hour chip vertical padding
  hourGap = 1, -- hour chip inner gap
  hourStripGap = 4, -- between hour chips
  hourRadius = 14,
}

-- Section heights at u = 1, used for the scale factor. They are estimates on
-- purpose: the chips center their content in a fixed height, so any slack left
-- by the real (shorter) label heights is invisible.
local HEADER_H = math.max(M.pillPad * 2 + M.pillIcon, (M.temp + M.desc + M.meta) * M.line)
local HOURS_H = (M.hourLabel + M.hourIcon + M.hourTemp) * M.line + 2 * M.hourGap + 2 * M.hourPad
local CORE_H = 2 * M.pad + HEADER_H + M.gap + HOURS_H

-- Uniform "responsive" factor: derived from the width and from the height the
-- card needs at design size.
local function scaleFor(w, h)
  local u = math.min(w / DESIGN_W, h / CORE_H)
  if u < 0.55 then return 0.55 end
  if u > 3.0 then return 3.0 end
  return u
end

--------------------------------------------------------------------------------
-- Layout space (box size + host fit compensation)
--------------------------------------------------------------------------------

local SCORE_KEYS = {
  "location",
  "units",
  "refresh_minutes",
  "border",
  "border_width",
}

-- The widget instance records the box the user dragged. There is no direct box
-- API, so pick the instance of this plugin whose settings match the settings
-- this script was loaded with. Returns width, height, settings; the width and
-- height are nil until the widget is boxed, but the settings stay readable so
-- the host's background geometry is known either way.
local function instanceInfo()
  local dir = noctalia.pluginDataDir()
  if type(dir) ~= "string" then return nil, nil, nil end
  local author, plugin = dir:match("([^/]+)/([^/]+)$")
  if author == nil then return nil, nil, nil end

  local mine = {}
  for _, key in ipairs(SCORE_KEYS) do
    local v = noctalia.getConfig(key)
    if v ~= nil then mine[key] = tostring(v) end
  end

  local all = noctalia.getSetting("desktop_widgets.widget")
  if type(all) ~= "table" then return nil end

  local prefix = author .. "/" .. plugin .. ":"
  local best, bestScore = nil, -1
  for _, inst in pairs(all) do
    if type(inst) == "table" and type(inst.type) == "string" and inst.type:sub(1, #prefix) == prefix then
      local score = 0
      if type(inst.settings) == "table" then
        for key, value in pairs(mine) do
          local other = inst.settings[key]
          if other ~= nil and tostring(other) == value then score = score + 1 end
        end
      end
      if score > bestScore then
        best, bestScore = inst, score
      end
    end
  end

  if best == nil then return nil, nil, nil end
  local bw = tonumber(best.box_width)
  local bh = tonumber(best.box_height)
  if bw == nil or bh == nil or bw <= 0 or bh <= 0 then
    return nil, nil, best.settings
  end
  return bw, bh, best.settings
end

-- The host insets boxed content by its own background padding (only when the
-- background is enabled). Mirror that so the fit math matches the host exactly.
local function hostPadding(settings)
  if type(settings) ~= "table" or settings.background ~= true then return 0 end
  local padding = tonumber(settings.background_padding) or 10
  local uiScale = tonumber(noctalia.getSetting("accessibility.ui_scale")) or 1
  return math.floor(padding * uiScale + 0.5)
end

-- Corner radius the host gives the background, in display pixels, scaled the
-- same way. The card border follows this curve pulled in by the padding above.
local function hostRadius(settings)
  if type(settings) ~= "table" or settings.background ~= true then return 0 end
  local radius = tonumber(settings.background_radius) or 12
  local uiScale = tonumber(noctalia.getSetting("accessibility.ui_scale")) or 1
  return math.floor(radius * uiScale + 0.5)
end

-- `w`/`h` are the display-pixel extents the content must cover; `s` is the
-- uniform scale Noctalia will apply to the script's tree (so the script emits
-- `value / s` and the host turns it back into `value`).
local function layoutSpace()
  local bw, bh, settings = instanceInfo()
  local pad = hostPadding(settings)
  local radius = hostRadius(settings)
  if bw ~= nil then
    local iw = math.max(1, bw - 2 * pad)
    local ih = math.max(1, bh - 2 * pad)
    local s = math.min(iw / REF, ih / REF)
    if s > 0 then
      return { box = true, w = iw, h = ih, s = s, hostPad = pad, hostRadius = radius }
    end
  end
  -- Auto-fit (no box yet): the host sizes the widget to the natural content,
  -- so draw the card at its design size and don't pre-scale.
  return { box = false, w = DESIGN_W, h = CORE_H, s = 1, hostPad = pad, hostRadius = radius }
end

-- In box mode the visible tree is a canvas of exactly the box size (already
-- divided by `s`), wrapped in the fixed REF reference so the host's natural
-- size stays constant. The canvas overflows REF on one axis; a row lets the
-- cross (vertical) axis center that overflow with a negative offset, a column
-- does the same for the horizontal axis.
local function present(canvas, space)
  if not space.box then
    desktopWidget.render(canvas)
    return
  end
  if space.h / space.s > REF + 0.01 then
    desktopWidget.render(ui.row({
      width = REF,
      height = REF,
      align = "center",
      justify = "center",
    }, { canvas }))
  else
    desktopWidget.render(ui.column({
      width = REF,
      height = REF,
      align = "center",
      justify = "center",
    }, { canvas }))
  end
end

--------------------------------------------------------------------------------
-- WMO weather codes (same grouping as the built-in weather service)
--------------------------------------------------------------------------------

local function weatherGlyph(code, isDay)
  if code == 0 then
    return isDay and "sun" or "moon"
  end
  if code == 1 or code == 2 then
    return isDay and "cloud-sun" or "moon-stars"
  end
  if code == 3 then
    return "cloud"
  end
  if code >= 45 and code <= 48 then
    return "cloud-fog"
  end
  if (code >= 51 and code <= 67) or (code >= 80 and code <= 82) then
    return "cloud-rain"
  end
  if (code >= 71 and code <= 77) or (code >= 85 and code <= 86) then
    return "cloud-snow"
  end
  if code >= 95 then
    return "cloud-bolt"
  end
  return "cloud"
end

local function conditionKey(code)
  if code == 0 then return "conditions.clear" end
  if code == 1 then return "conditions.mostly_clear" end
  if code == 2 then return "conditions.partly_cloudy" end
  if code == 3 then return "conditions.overcast" end
  if code == 45 or code == 48 then return "conditions.fog" end
  if code >= 51 and code <= 67 then return "conditions.drizzle" end
  if code >= 71 and code <= 77 then return "conditions.snow" end
  if code >= 80 and code <= 82 then return "conditions.showers" end
  if code >= 85 and code <= 86 then return "conditions.snow_showers" end
  if code >= 95 then return "conditions.storm" end
  return "conditions.unknown"
end

--------------------------------------------------------------------------------
-- Time and text helpers
--------------------------------------------------------------------------------

-- Integer display string (tostring formats integral numbers without a
-- fraction, so no %d rounding issues).
local function num(v)
  return tostring(math.floor(v + 0.5))
end

local function deg(v)
  return num(v) .. "°"
end

-- "Now" at the forecast location: the machine clock shifted by the location's
-- UTC offset, rendered as an ISO string comparable with the hourly slot times.
local function locationNowIso(offset)
  if offset == nil then return nil end
  local t = os.date("!*t", os.time() + offset)
  return string.format("%04d-%02d-%02dT%02d:%02d", t.year, t.month, t.day, t.hour, t.min)
end

-- "3PM" / "15:00" style hour label, following the shell clock format. The
-- strip only ever shows whole hours, so the 24h form carries a flat ":00".
local function hourLabel(hour)
  local fmt = tostring(noctalia.timeFormat() or "")
  local twelve = string.find(fmt, "%I", 1, true) ~= nil or string.find(fmt, "%p", 1, true) ~= nil
  local h = math.floor(hour)
  if twelve then
    local h12 = h % 12
    if h12 == 0 then h12 = 12 end
    return tostring(h12) .. (h < 12 and tr("time.am") or tr("time.pm"))
  end
  return string.format("%02d:00", h)
end

-- "Springfield, IL 62704" -> "Springfield": the card only has room for the
-- city itself.
local function cityLabel(name)
  if type(name) ~= "string" then return "" end
  local first = name:match("^([^,]+)") or name
  return (first:gsub("^%s+", ""):gsub("%s+$", ""))
end

local function urlEncode(s)
  return (s:gsub("[^%w%-._~]", function(c)
    return string.format("%%%02X", string.byte(c))
  end))
end

--------------------------------------------------------------------------------
-- State and caches
--------------------------------------------------------------------------------

local state = {
  view = nil, -- parsed forecast view model
  notice = "loading", -- shown while there is no view
  fetchedAt = 0, -- epoch seconds of the last successful fetch
  nextTryAt = 0, -- epoch seconds before which no new fetch is started
  fetchBusy = false,
}

local function dataFile(name)
  local dir = noctalia.pluginDataDir()
  if type(dir) ~= "string" then return nil end
  return dir .. "/" .. name
end

local function readJsonFile(name)
  local path = dataFile(name)
  if path == nil then return nil end
  local raw = noctalia.readFile(path)
  if type(raw) ~= "string" then return nil end
  local data = noctalia.json.decode(raw)
  if type(data) ~= "table" then return nil end
  return data
end

local function writeJsonFile(name, value)
  local path = dataFile(name)
  if path == nil then return end
  local payload = noctalia.json.encode(value)
  if payload ~= nil then
    noctalia.writeFile(path, payload)
  end
end

-- Signature of everything the fetched data depends on, minus the resolved
-- coordinates. A mismatch means the cache was written for other settings.
local function settingsKey()
  local shell = noctalia.getSetting("location")
  if type(shell) ~= "table" then shell = {} end
  return table.concat({
    cfgString("location", ""),
    unitsMode(),
    tostring(shell.auto_locate == true),
    tostring(shell.address or ""),
    tostring(shell.latitude or ""),
    tostring(shell.longitude or ""),
  }, "|")
end

local function loadCachedView()
  local data = readJsonFile("cache.json")
  if data == nil or data.key ~= settingsKey() or type(data.view) ~= "table" then return end
  local fetchedAt = tonumber(data.fetchedAt) or 0
  if os.time() - fetchedAt > CACHE_MAX_AGE_S then return end
  state.view = data.view
  state.fetchedAt = fetchedAt
end

local function saveCache(view)
  writeJsonFile("cache.json", { key = settingsKey(), fetchedAt = os.time(), view = view })
end

--------------------------------------------------------------------------------
-- Location resolution
--------------------------------------------------------------------------------

local function geocodeCity(city, done)
  local key = city:lower()
  local cached = readJsonFile("geocode.json")
  if type(cached) == "table" and cached.query == key
    and (os.time() - (tonumber(cached.at) or 0)) < GEOCODE_TTL_S
    and tonumber(cached.lat) ~= nil and tonumber(cached.lng) ~= nil then
    done({ lat = tonumber(cached.lat), lng = tonumber(cached.lng), label = cityLabel(cached.name) })
    return
  end

  local started = noctalia.http({
    url = "https://api.noctalia.dev/geocode?city=" .. urlEncode(city),
  }, function(res)
    local lat, lng, name = nil, nil, nil
    if res ~= nil and res.ok == true and res.status == 200 and type(res.body) == "string" then
      local data = noctalia.json.decode(res.body)
      if type(data) == "table" then
        lat = tonumber(data.lat)
        lng = tonumber(data.lng)
        name = data.name
      end
    end
    if lat ~= nil and lng ~= nil then
      writeJsonFile("geocode.json", {
        query = key, lat = lat, lng = lng, name = tostring(name or ""), at = os.time(),
      })
      done({ lat = lat, lng = lng, label = cityLabel(name) })
    else
      done(nil, "geocode_failed")
    end
  end)
  if not started then done(nil, "geocode_failed") end
end

local function geolocate(done)
  local started = noctalia.http({ url = "https://api.noctalia.dev/geolocate" }, function(res)
    local lat, lng, name = nil, nil, nil
    if res ~= nil and res.ok == true and res.status == 200 and type(res.body) == "string" then
      local data = noctalia.json.decode(res.body)
      if type(data) == "table" then
        lat = tonumber(data.lat)
        lng = tonumber(data.lng)
        name = data.city
      end
    end
    if lat ~= nil and lng ~= nil then
      done({ lat = lat, lng = lng, label = cityLabel(name) })
    else
      done(nil, "geolocate_failed")
    end
  end)
  if not started then done(nil, "geolocate_failed") end
end

-- Location priority: the widget's Location setting, then the shell location
-- settings (auto-locate, address, manual coordinates). Auto-locate failures
-- fall through to the address and manual coordinates instead of erroring out.
local function resolveLocation(done)
  local custom = cfgString("location", "")
  if custom ~= "" then
    geocodeCity(custom, done)
    return
  end

  local shell = noctalia.getSetting("location")
  if type(shell) ~= "table" then shell = {} end

  local function tryManual()
    local lat = tonumber(shell.latitude)
    local lng = tonumber(shell.longitude)
    if lat ~= nil and lng ~= nil then
      done({ lat = lat, lng = lng, label = "" })
      return
    end
    done(nil, "no_location")
  end

  local function tryAddress()
    local address = shell.address
    if type(address) == "string" and address ~= "" then
      geocodeCity(address, done)
      return
    end
    tryManual()
  end

  if shell.auto_locate == true then
    geolocate(function(loc)
      if loc ~= nil then
        done(loc)
      else
        tryAddress()
      end
    end)
    return
  end
  tryAddress()
end

--------------------------------------------------------------------------------
-- Open-Meteo fetch and view model
--------------------------------------------------------------------------------

-- Turns the Open-Meteo response into a plain view model that survives a JSON
-- round-trip through the disk cache. Returns nil when the response is unusable.
local function parseResponse(data, label)
  if type(data) ~= "table" then return nil end
  local cur = data.current
  if type(cur) ~= "table" then return nil end
  local temp = tonumber(cur.temperature_2m)
  if temp == nil then return nil end

  -- Hourly slots: location-local ISO times ("2026-11-10T13:00").
  local slots = {}
  local hourly = data.hourly
  if type(hourly) == "table" and type(hourly.time) == "table" then
    local temps = hourly.temperature_2m or {}
    local codes = hourly.weather_code or {}
    local days = hourly.is_day or {}
    for i = 1, #hourly.time do
      local t = hourly.time[i]
      local v = tonumber(temps[i])
      if type(t) == "string" and v ~= nil then
        table.insert(slots, {
          time = t,
          temp = v,
          code = tonumber(codes[i]) or 0,
          isDay = days[i] == 1 or days[i] == true,
          hour = tonumber(string.sub(t, 12, 13)) or 0,
        })
      end
    end
  end
  if #slots == 0 then return nil end

  -- Today's range for the H/L line.
  local today = nil
  local daily = data.daily
  if type(daily) == "table" then
    local his = daily.temperature_2m_max or {}
    local los = daily.temperature_2m_min or {}
    local hi = tonumber(his[1])
    local lo = tonumber(los[1])
    if hi ~= nil and lo ~= nil then
      today = { hi = hi, lo = lo }
    end
  end

  return {
    label = label,
    utcOffset = tonumber(data.utc_offset_seconds),
    current = {
      temp = temp,
      code = tonumber(cur.weather_code) or 0,
      isDay = cur.is_day == 1 or cur.is_day == true,
    },
    slots = slots,
    today = today,
  }
end

-- Index of the slot covering "now", recomputed on every render from the
-- machine clock so the strip rolls over without waiting for a refetch.
-- Without the location's UTC offset the first slot is the best guess.
local function currentSlotIndex(view)
  local nowIso = locationNowIso(view.utcOffset)
  if nowIso == nil then
    return 1
  end
  local idx = 1
  for i = 1, #view.slots do
    if view.slots[i].time <= nowIso then idx = i end
  end
  return idx
end

local function fetchWeather(loc, imperial, done)
  local url = "https://api.open-meteo.com/v1/forecast"
    .. "?latitude=" .. string.format("%.4f", loc.lat)
    .. "&longitude=" .. string.format("%.4f", loc.lng)
    .. "&current=temperature_2m,is_day,weather_code"
    .. "&hourly=temperature_2m,weather_code,is_day"
    .. "&daily=temperature_2m_max,temperature_2m_min"
    .. "&forecast_days=1&forecast_hours=48&timezone=auto"
  if imperial then
    url = url .. "&temperature_unit=fahrenheit"
  end

  local started = noctalia.http({ url = url }, function(res)
    if res ~= nil and res.ok == true and res.status == 200 and type(res.body) == "string" then
      local view = parseResponse(noctalia.json.decode(res.body), loc.label)
      if view ~= nil then
        done(view, nil)
        return
      end
    end
    done(nil, "fetch_failed")
  end)
  if not started then done(nil, "fetch_failed") end
end

--------------------------------------------------------------------------------
-- Refresh
--------------------------------------------------------------------------------

local function refresh()
  if state.fetchBusy then return end
  state.fetchBusy = true

  resolveLocation(function(loc, errKey)
    if loc == nil then
      state.fetchBusy = false
      state.nextTryAt = os.time() + RETRY_S
      if state.view == nil then
        state.notice = errKey or "fetch_failed"
        render()
      end
      return
    end

    fetchWeather(loc, unitsImperial(), function(view, errKey)
      state.fetchBusy = false
      if view == nil then
        state.nextTryAt = os.time() + RETRY_S
        if state.view == nil then
          state.notice = errKey or "fetch_failed"
          render()
        end
        return
      end
      state.view = view
      state.fetchedAt = os.time()
      state.nextTryAt = state.fetchedAt + refreshSeconds()
      state.notice = nil
      saveCache(view)
      render()
    end)
  end)
end

--------------------------------------------------------------------------------
-- Rendering
--------------------------------------------------------------------------------

local NOTICE_GLYPHS = {
  loading = "cloud",
  locating = "map-pin",
  no_location = "map-pin",
  geocode_failed = "alert-triangle",
  geolocate_failed = "alert-triangle",
  fetch_failed = "alert-triangle",
}

-- The optional card border: an inset outline in the "Now" chip highlight
-- color. The canvas sits `hostPad` inside the card edge, so the outline follows
-- the host background's corner curve pulled in by that same inset. The props
-- are always emitted, because the reconciler keeps absent ones: the renderer
-- skips the ring at width 0.
local function frameProps(space, u)
  local width, radius = 0.0, 0.0
  if cfgBool("border", false) then
    local bw = cfgNumber("border_width", 2)
    if bw < 1 then bw = 1 end
    if bw > 8 then bw = 8 end
    width = bw * u
    radius = math.max(0, space.hostRadius - space.hostPad)
  end
  return {
    border = "primary_container",
    borderWidth = width / space.s,
    radius = radius / space.s,
  }
end

local function renderNotice(key)
  local space = layoutSpace()
  local w, h = space.w, space.h
  local function px(v) return v / space.s end
  local u = scaleFor(w, h)
  local frame = frameProps(space, u)

  present(ui.column({
    width = px(w),
    height = px(h),
    gap = px(8 * u),
    align = "center",
    justify = "center",
    border = frame.border,
    borderWidth = frame.borderWidth,
    radius = frame.radius,
  }, {
    ui.glyph({ name = NOTICE_GLYPHS[key] or "cloud", size = px(28 * u), color = "on_surface_variant" }),
    ui.label({
      text = tr("state." .. key),
      fontSize = px(M.desc * u),
      color = "on_surface_variant",
      textAlign = "center",
      maxLines = 3,
    }),
  }), space)
end

local function renderWeather(view)
  local space = layoutSpace()
  local w, h = space.w, space.h
  local function px(v) return v / space.s end
  local u = scaleFor(w, h)
  local frame = frameProps(space, u)

  -- Vertical slack: height the content doesn't need at scale u. Instead of
  -- centering the card as a rigid block, the slack is spread through it: the
  -- header hugs the top, the hours sit low, and most of the room goes between
  -- the two sections, so a tall box still reads as one card. Height-limited
  -- and exact-fit boxes have no slack and keep the design spacing.
  local slack = math.max(0, h - CORE_H * u)
  local pad = M.pad * u + slack * 0.15
  local gap = M.gap * u + slack * 0.7

  -- Header: the condition pill next to temperature, condition and H/L · city.
  local meta = ""
  if view.today ~= nil then
    meta = tr("label.range", { high = deg(view.today.hi), low = deg(view.today.lo) })
  end
  if view.label ~= nil and view.label ~= "" then
    if meta ~= "" then
      meta = meta .. " · "
    end
    meta = meta .. view.label
  end

  local summary = {
    ui.label({
      key = "temp",
      text = deg(view.current.temp),
      fontSize = px(M.temp * u),
      fontWeight = "bold",
      color = "on_surface",
      maxLines = 1,
    }),
    ui.label({
      key = "desc",
      text = tr(conditionKey(view.current.code)),
      fontSize = px(M.desc * u),
      fontWeight = "medium",
      color = "on_surface",
      maxLines = 1,
    }),
  }
  if meta ~= "" then
    table.insert(summary, ui.label({
      key = "meta",
      text = meta,
      fontSize = px(M.meta * u),
      color = "on_surface_variant",
      maxLines = 1,
    }))
  end

  local pillSize = (M.pillPad * 2 + M.pillIcon) * u
  local header = ui.row({
    key = "header",
    gap = px(M.headerGap * u),
    align = "center",
  }, {
    ui.column({
      key = "pill",
      width = px(pillSize),
      height = px(pillSize),
      radius = px(pillSize * 0.45),
      fill = "primary_container",
      align = "center",
      justify = "center",
    }, {
      ui.glyph({
        name = weatherGlyph(view.current.code, view.current.isDay),
        size = px(M.pillIcon * u),
        color = "on_primary_container",
      }),
    }),
    ui.column({
      key = "summary",
      gap = 0,
      flexGrow = 1,
    }, summary),
  })

  -- The forecast strip: the current hour in its filled "Now" chip, then one
  -- lighter chip per three-hour step of the local clock (15:00, 18:00, ...),
  -- "Now" plus four steps in all. Steps stay on the hours that are multiples
  -- of three, so the grid stays aligned across days; a fetch that ends
  -- mid-strip simply shows fewer chips.
  local nowIdx = currentSlotIndex(view)
  local steps = {}
  for i = nowIdx + 1, #view.slots do
    if view.slots[i].hour % 3 == 0 then
      table.insert(steps, i)
      if #steps == STRIP_ITEMS - 1 then break end
    end
  end

  local chips = {}
  for i = 1, #steps + 1 do
    local slot = view.slots[i == 1 and nowIdx or steps[i - 1]]
    local isNow = i == 1
    table.insert(chips, ui.column({
      key = "hour-" .. tostring(i),
      flexGrow = 1,
      height = px(HOURS_H * u),
      radius = px(M.hourRadius * u),
      fill = isNow and "primary_container" or "#00000000",
      gap = px(M.hourGap * u),
      align = "center",
      justify = "center",
    }, {
      ui.label({
        text = isNow and tr("label.now") or hourLabel(slot.hour),
        fontSize = px(M.hourLabel * u),
        fontWeight = "medium",
        color = isNow and "on_primary_container" or "on_surface_variant",
        maxLines = 1,
      }),
      ui.glyph({
        name = weatherGlyph(slot.code, slot.isDay),
        size = px(M.hourIcon * u),
        color = isNow and "on_primary_container" or "primary",
      }),
      ui.label({
        text = deg(slot.temp),
        fontSize = px(M.hourTemp * u),
        fontWeight = "semibold",
        color = isNow and "on_primary_container" or "on_surface",
        maxLines = 1,
      }),
    }))
  end

  local strip = ui.row({
    key = "hours",
    gap = px(M.hourStripGap * u),
    align = "stretch",
  }, chips)

  present(ui.column({
    width = px(w),
    height = px(h),
    padding = px(pad),
    gap = px(gap),
    align = "stretch",
    justify = "center",
    border = frame.border,
    borderWidth = frame.borderWidth,
    radius = frame.radius,
  }, { header, strip }), space)
end

function render()
  if state.view ~= nil then
    renderWeather(state.view)
  else
    renderNotice(state.notice or "loading")
  end
end

--------------------------------------------------------------------------------
-- Update loop
--------------------------------------------------------------------------------

function update()
  noctalia.setUpdateInterval(TICK_MS)
  -- Re-render on every tick so the hour strip rolls over on the machine clock
  -- (the "now" slot is recomputed from the location's UTC offset).
  if state.view ~= nil then
    render()
  end
  if state.fetchBusy then return end
  local now = os.time()
  local stale = state.view == nil or (now - state.fetchedAt) >= refreshSeconds()
  if stale and now >= state.nextTryAt then
    refresh()
  end
end

loadCachedView()
if state.view ~= nil then
  render()
  if os.time() - state.fetchedAt >= refreshSeconds() then
    refresh()
  end
else
  render()
  refresh()
end
