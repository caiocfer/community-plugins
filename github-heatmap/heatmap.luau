--!nonstrict
-- GitHub Heatmap desktop widget.
--
-- A Material You card that shows the last year of GitHub contributions as the
-- familiar calendar grid: one column per week (53), one cell per weekday, with
-- the header naming the account and its total and a Less/More legend under the
-- grid. Green levels follow GitHub's own contribution quartiles.
--
-- Data comes from the GitHub GraphQL API through the `gh` CLI, so authentication
-- is whatever `gh` already holds (run `gh auth login` once). Leave Username
-- empty to show the authenticated account; set it to show any public profile.
-- The last snapshot is cached on disk, so a reload paints instantly.
--
-- Sizing follows the same scheme as the weather widget: everything is designed
-- at a fixed reference size and pre-divided by the scale the host will apply,
-- using the widget box recorded in `desktop_widgets.widget` when there is one.

local REF = 1000 -- fixed natural reference; must never change at runtime
local WEEKS = 53 -- columns in the contribution grid (one year)
local TICK_MS = 60000
local RETRY_S = 300
local CACHE_MAX_AGE_S = 7 * 86400
local FETCH_TIMEOUT_MS = 20000

--------------------------------------------------------------------------------
-- Settings
--------------------------------------------------------------------------------

local function cfgString(key, fallback)
  local v = noctalia.getConfig(key)
  if type(v) == "string" then return v end
  return fallback
end

local function cfgNumber(key, fallback)
  local v = noctalia.getConfig(key)
  if type(v) == "number" then return v end
  if type(v) == "string" then
    local n = tonumber(v)
    if n ~= nil then return n end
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

local function refreshSeconds()
  local s = cfgNumber("refresh_seconds", 300)
  if s < 60 then s = 60 end
  if s > 86400 then s = 86400 end
  return s
end

local function cellOpacity()
  local v = cfgNumber("cell_opacity", 0.75)
  if v < 0 then v = 0 end
  if v > 1 then v = 1 end
  return v
end

local function usernameSetting()
  local v = cfgString("username", "")
  return (v:gsub("^%s+", ""):gsub("%s+$", ""))
end

local function showUsername()
  return cfgBool("show_username", true)
end

local function tr(key, subst)
  local v = nil
  if subst == nil then
    v = noctalia.tr(key)
  else
    v = noctalia.tr(key, subst)
  end
  -- The host echoes the key when a translation is unavailable; never show it.
  if type(v) ~= "string" or v == "" or v == key then return nil end
  if subst ~= nil then
    for name, value in pairs(subst) do
      v = v:gsub("{" .. name .. "}", tostring(value))
    end
  end
  return v
end

local function trOr(key, fallback, subst)
  return tr(key, subst) or fallback
end

local function clamp(v, lo, hi)
  if v < lo then return lo end
  if v > hi then return hi end
  return v
end

--------------------------------------------------------------------------------
-- Layout space (box size + host fit compensation), same scheme as weather
--------------------------------------------------------------------------------

-- Natural size used only when the host does not report a widget box.
local DESIGN_W = 340
local CORE_H = 120

local SCORE_KEYS = {
  "username",
  "refresh_seconds",
  "cell_opacity",
  "show_username",
}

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
  if type(all) ~= "table" then return nil, nil, nil end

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

local function hostPadding(settings)
  if type(settings) ~= "table" or settings.background ~= true then return 0 end
  local padding = tonumber(settings.background_padding) or 10
  local uiScale = tonumber(noctalia.getSetting("accessibility.ui_scale")) or 1
  return math.floor(padding * uiScale + 0.5)
end

local function hostRadius(settings)
  if type(settings) ~= "table" or settings.background ~= true then return 0 end
  local radius = tonumber(settings.background_radius) or 12
  local uiScale = tonumber(noctalia.getSetting("accessibility.ui_scale")) or 1
  return math.floor(radius * uiScale + 0.5)
end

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
  return { box = false, w = DESIGN_W, h = CORE_H, s = 1, hostPad = pad, hostRadius = radius }
end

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
-- Cache
--------------------------------------------------------------------------------

local state = {
  view = nil,
  notice = "loading",
  fetchedAt = 0,
  nextTryAt = 0,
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

local function settingsKey()
  return usernameSetting()
end

local function loadCachedView()
  local data = readJsonFile("cache.json")
  if data == nil or data.key ~= settingsKey() or type(data.view) ~= "table" then return end
  local fetchedAt = tonumber(data.fetchedAt) or 0
  if os.time() - fetchedAt > CACHE_MAX_AGE_S then return end
  state.view = data.view
  state.fetchedAt = fetchedAt
  state.notice = nil
end

local function saveCache(view)
  writeJsonFile("cache.json", { key = settingsKey(), fetchedAt = os.time(), view = view })
end

--------------------------------------------------------------------------------
-- GitHub GraphQL fetch through the gh CLI
--------------------------------------------------------------------------------

local function normalizeCalendar(cal, login)
  local weeks = {}
  local rawWeeks = cal.weeks
  if type(rawWeeks) == "table" then
    for wi = 1, math.min(#rawWeeks, WEEKS) do
      local rw = rawWeeks[wi]
      local days = {}
      local rawDays = nil
      if type(rw) == "table" then rawDays = rw.contributionDays end
      for di = 1, 7 do
        local d = nil
        if type(rawDays) == "table" then d = rawDays[di] end
        if type(d) == "table" then
          local level = d.contributionLevel
          if type(level) ~= "string" then level = "NONE" end
          days[di] = { level = level, count = tonumber(d.contributionCount) or 0 }
        else
          days[di] = { level = "MISSING", count = 0 }
        end
      end
      weeks[wi] = { days = days }
    end
  end
  return {
    login = tostring(login or ""),
    total = tonumber(cal.totalContributions) or 0,
    weeks = weeks,
  }
end

local function fetchContributions(done)
  local user = usernameSetting()
  local target
  if user ~= "" then
    user = user:gsub('["\\]', "")
    target = 'user(login: "' .. user .. '")'
  else
    target = "viewer"
  end

  local now = os.time()
  local fromIso = os.date("!%Y-%m-%dT%H:%M:%SZ", now - 364 * 86400)
  local toIso = os.date("!%Y-%m-%dT%H:%M:%SZ", now)
  local query = "{ " .. target
    .. ' { login contributionsCollection(from: "' .. fromIso
    .. '", to: "' .. toIso .. '") { contributionCalendar {'
    .. " totalContributions weeks { contributionDays {"
    .. " date contributionCount contributionLevel } } } } } }"

  local started = noctalia.runAsync(
    { "gh", "api", "graphql", "-f", "query=" .. query },
    function(res)
      if res == nil or type(res.stdout) ~= "string" then
        done(nil, "fetch_failed")
        return
      end
      local decoded = noctalia.json.decode(res.stdout)
      if type(decoded) ~= "table" then
        done(nil, "parse_error")
        return
      end
      if type(decoded.errors) == "table" then
        local msg = ""
        local first = decoded.errors[1]
        if type(first) == "table" and type(first.message) == "string" then msg = first.message end
        if string.find(msg:lower(), "auth", 1, true) ~= nil then
          done(nil, "auth_failed")
        else
          done(nil, "fetch_failed")
        end
        return
      end
      local data = decoded.data
      if type(data) ~= "table" then
        done(nil, "fetch_failed")
        return
      end
      local node = data.viewer
      if type(node) ~= "table" then node = data.user end
      if type(node) ~= "table" or type(node.contributionsCollection) ~= "table" then
        done(nil, "fetch_failed")
        return
      end
      local cal = node.contributionsCollection.contributionCalendar
      if type(cal) ~= "table" then
        done(nil, "fetch_failed")
        return
      end
      done(normalizeCalendar(cal, node.login), nil)
    end,
    FETCH_TIMEOUT_MS
  )
  if not started then
    done(nil, "gh_missing")
  end
end

--------------------------------------------------------------------------------
-- Refresh
--------------------------------------------------------------------------------

local function refresh()
  if state.fetchBusy then return end
  state.fetchBusy = true

  fetchContributions(function(view, errKey)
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
end

--------------------------------------------------------------------------------
-- Colors
--------------------------------------------------------------------------------

-- The heatmap follows the active Noctalia palette: four steps of `primary`
-- blended toward the card, plus a faint surface for empty days. Using token
-- alpha lets the host resolve against whatever surface/wallpaper is behind it.
local LEVEL_ORDER = {
  "FIRST_QUARTILE",
  "SECOND_QUARTILE",
  "THIRD_QUARTILE",
  "FOURTH_QUARTILE",
}

local LEVEL_ALPHA = { 0.25, 0.48, 0.72, 1.0 }
local LEVEL_INDEX = {
  FIRST_QUARTILE = 1,
  SECOND_QUARTILE = 2,
  THIRD_QUARTILE = 3,
  FOURTH_QUARTILE = 4,
}

local EMPTY_FILL = "surface_variant/0.55"
local CLEAR_FILL = "#00000000"

-- Fill for one contribution level. `opacity` is the user's cell-opacity
-- setting, applied on top of the level's own strength.
local function levelFill(level, opacity)
  if level == "MISSING" then return CLEAR_FILL end
  local index = LEVEL_INDEX[level]
  if index == nil then return EMPTY_FILL end
  local alpha = LEVEL_ALPHA[index] * clamp(opacity, 0, 1)
  if alpha <= 0.01 then return CLEAR_FILL end
  return string.format("primary/%.2f", alpha)
end

local function cellFill(day, opacity)
  if type(day) ~= "table" then return CLEAR_FILL end
  return levelFill(day.level, opacity)
end

--------------------------------------------------------------------------------
-- Grid shaping: fold days into a grid that matches the widget box
--------------------------------------------------------------------------------

-- Fraction of a cell used as the gap between cells.
local GAP_FRAC = 0.18

-- Chronological list of real days (skip padding days the API marks MISSING).
local function flattenDays(weeks)
  local flat = {}
  for wi = 1, #weeks do
    local week = weeks[wi]
    local days = type(week) == "table" and week.days or nil
    if type(days) == "table" then
      for di = 1, 7 do
        local day = days[di]
        if type(day) == "table" and day.level ~= "MISSING" then
          flat[#flat + 1] = day
        end
      end
    end
  end
  return flat
end

-- Fold `count` items into the rows x cols grid whose square cells come out as
-- large as possible for the given box.
local function bestFold(count, availW, availH)
  if count < 1 then return 1, 1, 1 end
  local bestRows, bestCols, bestCell, bestEmpty = 1, count, -1, math.huge
  for rows = 1, count do
    local cols = math.ceil(count / rows)
    local byWidth = availW / (cols + GAP_FRAC * math.max(0, cols - 1))
    local byHeight = availH / (rows + GAP_FRAC * math.max(0, rows - 1))
    local cell = math.min(byWidth, byHeight)
    local empty = rows * cols - count
    if cell > bestCell + 1e-9
      or (math.abs(cell - bestCell) <= 1e-9 and empty < bestEmpty) then
      bestRows, bestCols, bestCell, bestEmpty = rows, cols, cell, empty
    end
  end
  return bestRows, bestCols, bestCell
end

-- Combine every `step` consecutive days into one square (counts add up).
local function bucketDays(flat, step)
  local groups = {}
  local i = 1
  while i <= #flat do
    local last = math.min(#flat, i + step - 1)
    local count = 0
    for j = i, last do
      count = count + (tonumber(flat[j].count) or 0)
    end
    groups[#groups + 1] = { count = count }
    i = last + 1
  end
  return groups
end

-- Color buckets by quartiles of the non-empty ones, like GitHub's scale.
local function assignLevels(groups)
  local counts = {}
  for gi = 1, #groups do
    if groups[gi].count > 0 then counts[#counts + 1] = groups[gi].count end
  end
  table.sort(counts)
  local function cutoff(p)
    local n = #counts
    if n == 0 then return 0 end
    local idx = math.max(1, math.min(n, math.ceil(n * p)))
    return counts[idx]
  end
  local q1, q2, q3 = cutoff(0.25), cutoff(0.5), cutoff(0.75)
  for gi = 1, #groups do
    local group = groups[gi]
    local c = group.count
    if c <= 0 then
      group.level = "NONE"
    elseif c <= q1 then
      group.level = LEVEL_ORDER[1]
    elseif c <= q2 then
      group.level = LEVEL_ORDER[2]
    elseif c <= q3 then
      group.level = LEVEL_ORDER[3]
    else
      group.level = LEVEL_ORDER[4]
    end
  end
end

--------------------------------------------------------------------------------
-- Rendering
--------------------------------------------------------------------------------

local NOTICE_GLYPHS = {
  loading = "calendar",
  gh_missing = "alert-triangle",
  auth_failed = "alert-triangle",
  fetch_failed = "alert-triangle",
  parse_error = "alert-triangle",
}

local NOTICE_FALLBACKS = {
  loading = "Loading contributions…",
  gh_missing = "GitHub CLI (gh) not found",
  auth_failed = "Run `gh auth login` first",
  fetch_failed = "Could not load contributions",
  parse_error = "Unexpected response from GitHub",
}

local function renderNotice(key)
  local space = layoutSpace()
  local w, h = space.w, space.h
  local function px(v) return v / space.s end
  local minDim = math.min(w, h)
  local font = clamp(minDim * 0.045, 9, 15)

  present(ui.column({
    width = px(w),
    height = px(h),
    gap = px(font * 0.8),
    align = "center",
    justify = "center",
  }, {
    ui.glyph({ name = NOTICE_GLYPHS[key] or "calendar", size = px(font * 2.4), color = "on_surface_variant" }),
    ui.label({
      text = trOr("state." .. key, NOTICE_FALLBACKS[key] or "Loading contributions…"),
      fontSize = px(font),
      color = "on_surface_variant",
      textAlign = "center",
      maxLines = 2,
    }),
  }), space)
end

local function renderHeatmap(view)
  local space = layoutSpace()
  local w, h = space.w, space.h
  local function px(v) return v / space.s end
  local opacity = cellOpacity()

  local minDim = math.min(w, h)
  local pad = clamp(minDim * 0.02, 2, 9)
  local sectionGap = clamp(minDim * 0.03, 3, 12)
  local headerFont = clamp(minDim * 0.055, 10, 16)
  local legendFont = clamp(minDim * 0.036, 8, 12)
  local headerH = headerFont * 1.3
  local legendH = legendFont * 1.3

  local gridAreaW = math.max(1, w - 2 * pad)
  local gridAreaH = math.max(1, h - 2 * pad - headerH - legendH - 2 * sectionGap)

  -- Flatten to one value per day, then find the finest bucket size (1 = one
  -- day per square) that still yields comfortably large squares in this box.
  local flat = flattenDays(view.weeks or {})
  local dayCount = #flat
  local targetCell = clamp(minDim * 0.09, 10, 18)
  local step, rows, cols, cell = 1, 1, 1, 1
  while true do
    local bucketCount = math.max(1, math.ceil(dayCount / step))
    rows, cols, cell = bestFold(bucketCount, gridAreaW, gridAreaH)
    if cell >= targetCell or step >= 7 then break end
    step = step + 1
  end

  local groups = bucketDays(flat, step)
  assignLevels(groups)

  -- Exact gaps so the folded grid fills the whole area.
  local gapBase = clamp(cell * GAP_FRAC, 1, 4)
  local usedW = cols * cell + (cols - 1) * gapBase
  local usedH = rows * cell + (rows - 1) * gapBase
  local gapX = gapBase
  local gapY = gapBase
  if cols > 1 then
    gapX = gapBase + math.max(0, gridAreaW - usedW) / (cols - 1)
  end
  if rows > 1 then
    gapY = gapBase + math.max(0, gridAreaH - usedH) / (rows - 1)
  end
  local radius = clamp(cell * 0.18, 0.5, 3)

  -- Header: one compact line, total first, account last and small.
  local label = trOr("label.contributions", tostring(view.total) .. " contributions",
    { count = tostring(view.total) })
  if showUsername() and view.login ~= "" then
    label = label .. " · @" .. view.login
  end

  local header = ui.row({
    key = "header",
    width = px(gridAreaW),
    gap = px(sectionGap * 0.6),
    align = "center",
  }, {
    ui.glyph({ name = "calendar", size = px(headerFont * 1.2), color = "primary" }),
    ui.label({
      key = "header-label",
      text = label,
      fontSize = px(headerFont),
      color = "on_surface_variant",
      maxLines = 1,
      flexGrow = 1,
    }),
  })

  -- One square per bucket, laid out row by row so the grid fills the box.
  local rowNodes = {}
  for ri = 1, rows do
    local cells = {}
    for ci = 1, cols do
      local idx = (ri - 1) * cols + ci
      local group = groups[idx]
      table.insert(cells, ui.box({
        key = "cell-" .. tostring(ri) .. "-" .. tostring(ci),
        width = px(cell),
        height = px(cell),
        radius = px(radius),
        fill = group ~= nil and cellFill(group, opacity) or CLEAR_FILL,
      }))
    end
    rowNodes[ri] = ui.row({
      key = "row-" .. tostring(ri),
      width = px(gridAreaW),
      gap = px(gapX),
      align = "center",
      justify = "start",
    }, cells)
  end

  local grid = ui.column({
    key = "grid",
    width = px(gridAreaW),
    height = px(gridAreaH),
    gap = px(gapY),
    align = "center",
    justify = "start",
  }, rowNodes)

  -- Legend: Less [five swatches] More.
  local swatch = clamp(cell, 4, 12)
  local swatches = {
    ui.box({
      key = "legend-none",
      width = px(swatch),
      height = px(swatch),
      radius = px(radius),
      fill = EMPTY_FILL,
    }),
  }
  for _, level in ipairs(LEVEL_ORDER) do
    table.insert(swatches, ui.box({
      key = "legend-" .. level,
      width = px(swatch),
      height = px(swatch),
      radius = px(radius),
      fill = levelFill(level, 1),
    }))
  end

  local legend = ui.row({
    key = "legend",
    gap = px(gapBase * 2),
    align = "center",
    justify = "center",
  }, {
    ui.label({
      key = "legend-less",
      text = trOr("legend.less", "Less"),
      fontSize = px(legendFont),
      color = "on_surface_variant",
      maxLines = 1,
    }),
    swatches[1], swatches[2], swatches[3], swatches[4], swatches[5],
    ui.label({
      key = "legend-more",
      text = trOr("legend.more", "More"),
      fontSize = px(legendFont),
      color = "on_surface_variant",
      maxLines = 1,
    }),
  })

  present(ui.column({
    width = px(w),
    height = px(h),
    padding = px(pad),
    gap = px(sectionGap),
    align = "center",
    justify = "space_between",
  }, { header, grid, legend }), space)
end

function render()
  if state.view ~= nil then
    renderHeatmap(state.view)
  else
    renderNotice(state.notice or "loading")
  end
end

--------------------------------------------------------------------------------
-- Update loop
--------------------------------------------------------------------------------

function update()
  noctalia.setUpdateInterval(TICK_MS)
  if state.fetchBusy then return end
  local now = os.time()
  local stale = state.view == nil or (now - state.fetchedAt) >= refreshSeconds()
  if stale and now >= state.nextTryAt then
    refresh()
  end
end

loadCachedView()
render()
if state.view == nil then
  refresh()
elseif os.time() - state.fetchedAt >= refreshSeconds() then
  refresh()
end
