-- Standalone Lua 5.4 tests for the Navidrome plugin.
-- Run: lua5.4 tests/run.lua  (or lua54 tests\run.lua on Windows)

local script_dir = (arg and arg[0] and arg[0]:match("^(.*)[/\\][^/\\]+$")) or "."
local plugin_dir = script_dir .. "/.."

-- Minimal JSON codec (no external deps) -------------------------------------

local function json_decode(text)
  local pos = 1
  local function skip()
    while pos <= #text and text:sub(pos, pos):match("%s") do pos = pos + 1 end
  end
  local parse
  local function parse_string()
    pos = pos + 1 -- opening quote
    local out = {}
    while true do
      local c = text:sub(pos, pos)
      if c == "" then error("unterminated string") end
      if c == '"' then pos = pos + 1 break end
      if c == "\\" then
        local e = text:sub(pos + 1, pos + 1)
        local map = { ['"'] = '"', ["\\"] = "\\", ["/"] = "/", b = "\b", f = "\f", n = "\n", r = "\r", t = "\t" }
        if map[e] then
          out[#out + 1] = map[e]
          pos = pos + 2
        elseif e == "u" then
          local hex = text:sub(pos + 2, pos + 5)
          local code = tonumber(hex, 16) or 0
          if code < 128 then
            out[#out + 1] = string.char(code)
          else
            out[#out + 1] = "?"
          end
          pos = pos + 6
        else
          error("bad escape")
        end
      else
        out[#out + 1] = c
        pos = pos + 1
      end
    end
    return table.concat(out)
  end
  local function parse_number()
    local s, e = text:find("^-?%d+%.?%d*[eE]?[+-]?%d*", pos)
    local num = tonumber(text:sub(s, e))
    pos = e + 1
    return num
  end
  parse = function()
    skip()
    local c = text:sub(pos, pos)
    if c == "{" then
      pos = pos + 1
      local obj = {}
      skip()
      if text:sub(pos, pos) == "}" then pos = pos + 1 return obj end
      while true do
        skip()
        local key = parse_string()
        skip()
        pos = pos + 1 -- colon
        obj[key] = parse()
        skip()
        local sep = text:sub(pos, pos)
        pos = pos + 1
        if sep == "}" then return obj end
      end
    elseif c == "[" then
      pos = pos + 1
      local list = {}
      skip()
      if text:sub(pos, pos) == "]" then pos = pos + 1 return list end
      while true do
        list[#list + 1] = parse()
        skip()
        local sep = text:sub(pos, pos)
        pos = pos + 1
        if sep == "]" then return list end
      end
    elseif c == '"' then
      return parse_string()
    elseif text:sub(pos, pos + 3) == "true" then
      pos = pos + 4 return true
    elseif text:sub(pos, pos + 4) == "false" then
      pos = pos + 5 return false
    elseif text:sub(pos, pos + 3) == "null" then
      pos = pos + 4 return nil
    else
      return parse_number()
    end
  end
  return parse()
end

local function json_encode(v)
  local t = type(v)
  if t == "string" then
    return '"' .. v:gsub('[%c"\\]', function(c)
      if c == '"' then return '\\"' end
      if c == "\\" then return "\\\\" end
      return string.format("\\u%04x", c:byte())
    end) .. '"'
  elseif t == "number" or t == "boolean" then
    return tostring(v)
  elseif t == "table" then
    if #v > 0 then
      local parts = {}
      for i, item in ipairs(v) do parts[i] = json_encode(item) end
      return "[" .. table.concat(parts, ",") .. "]"
    end
    local parts = {}
    for k, item in pairs(v) do
      parts[#parts + 1] = json_encode(tostring(k)) .. ":" .. json_encode(item)
    end
    return "{" .. table.concat(parts, ",") .. "}"
  end
  return "null"
end

-- Fixture -------------------------------------------------------------------

local fixture_raw
do
  local f = assert(io.open(plugin_dir .. "/tests/fixtures/search3.json", "rb"))
  fixture_raw = f:read("a")
  f:close()
end
local fixture = json_decode(fixture_raw)
local fixture_songs = fixture["subsonic-response"].searchResult3.song

local playlists_raw
do
  local f = assert(io.open(plugin_dir .. "/tests/fixtures/playlists.json", "rb"))
  playlists_raw = f:read("a")
  f:close()
end
local playlists_fixture = json_decode(playlists_raw)["subsonic-response"].playlists.playlist
local mock_playlists_raw = playlists_raw

local similar_raw
do
  local f = assert(io.open(plugin_dir .. "/tests/fixtures/similar.json", "rb"))
  similar_raw = f:read("a")
  f:close()
end
local mock_similar_raw = similar_raw
local mock_starred_empty = false

local function find_song(id)
  for _, s in ipairs(fixture_songs) do
    if s.id == id then return s end
  end
  return nil
end

-- Mock jarvis ---------------------------------------------------------------

local DEFAULT_SETTINGS = {
  url = "http://navidrome.test:4533",
  username = "tester",
  password = "secret",
}

local audio_calls = {}
local audio_state = { generation = 0, playing = false, pos = 0, dur = 0 }
local store_data = {}

local function urlencode(s)
  return (tostring(s):gsub("[^%w%-%._~]", function(c)
    return string.format("%%%02X", c:byte())
  end))
end

jarvis = {
  settings = {},
  calls = {},
  logs = {},
  json = {
    decode = function(s)
      if type(s) == "table" then return s end
      return json_decode(s)
    end,
    encode = json_encode,
  },
  norm = function(s) return tostring(s or ""):lower():match("^%s*(.-)%s*$") end,
  md5 = function(s) return "0123456789abcdef0123456789abcdef" end,
  urlencode = urlencode,
  random = function(a, b) return math.random(a, b) end,
  now = function() return 1767000000 end,
  log = function(msg) jarvis.logs[#jarvis.logs + 1] = tostring(msg) end,
  status = function(s) jarvis.status_text = tostring(s or "") end,
  timers = {
    every = function(ms, fn)
      jarvis.timer_fn = fn
      return 1
    end,
  },
  store = {
    get = function(k)
      if store_data[k] == nil then return nil end
      return json_decode(store_data[k])
    end,
    set = function(k, v)
      if v == nil then store_data[k] = nil else store_data[k] = json_encode(v) end
    end,
    keys = function()
      local out = {}
      for k in pairs(store_data) do out[#out + 1] = k end
      table.sort(out)
      return out
    end,
  },
  audio = {
    play = function(url, opts)
      audio_calls[#audio_calls + 1] = { url = url, opts = opts }
      audio_state.generation = audio_state.generation + 1
      audio_state.playing = true
      audio_state.pos = tonumber(opts and opts.start_sec) or 0
      audio_state.dur = tonumber(opts and opts.duration) or 0
      return { generation = audio_state.generation }
    end,
    stop = function()
      audio_state.playing = false
      audio_state.generation = audio_state.generation + 1
    end,
    state = function() return audio_state end,
    set_gain = function(v) end,
  },
  fetch = function(url, opts)
    jarvis.calls[#jarvis.calls + 1] = { url = url, opts = opts }
    if url:find("/rest/search3?", 1, true) then
      return { ok = true, status = 200, body = fixture_raw }
    elseif url:find("/rest/getSong?", 1, true) then
      local id = url:match("[?&]id=([^&]+)")
      local song = id and find_song(id)
      if not song then
        return { ok = true, status = 200, body = '{"subsonic-response":{"status":"failed","error":{"code":70,"message":"Song not found"}}}' }
      end
      return { ok = true, status = 200, body = '{"subsonic-response":{"status":"ok","version":"1.16.1","song":' .. json_encode(song) .. '}}' }
    elseif url:find("/rest/star?", 1, true) or url:find("/rest/unstar?", 1, true) then
      return { ok = true, status = 200, body = '{"subsonic-response":{"status":"ok","version":"1.16.1"}}' }
    elseif url:find("/rest/getPlaylists?", 1, true) then
      return { ok = true, status = 200, body = mock_playlists_raw }
    elseif url:find("/rest/getPlaylist?", 1, true) then
      local id = url:match("[?&]id=([^&]+)")
      local pl = nil
      for _, p in ipairs(playlists_fixture) do
        if p.id == id then pl = p break end
      end
      if not pl then
        return { ok = true, status = 200, body = '{"subsonic-response":{"status":"failed","error":{"code":70,"message":"Playlist not found"}}}' }
      end
      local body = json_encode({ id = pl.id, name = pl.name, songCount = pl.songCount, entry = fixture_songs })
      return { ok = true, status = 200, body = '{"subsonic-response":{"status":"ok","version":"1.16.1","playlist":' .. body .. '}}' }
    elseif url:find("/rest/getRandomSongs?", 1, true) then
      return { ok = true, status = 200, body = '{"subsonic-response":{"status":"ok","version":"1.16.1","randomSongs":{"song":' .. json_encode(fixture_songs) .. '}}}' }
    elseif url:find("/rest/getSimilarSongs?", 1, true) then
      return { ok = true, status = 200, body = mock_similar_raw }
    elseif url:find("/rest/getStarred2?", 1, true) then
      local songs = mock_starred_empty and {} or fixture_songs
      return { ok = true, status = 200, body = '{"subsonic-response":{"status":"ok","version":"1.16.1","starred2":{"song":' .. json_encode(songs) .. '}}}' }
    elseif url:find("/rest/getAlbumList2?", 1, true) then
      local albums = {
        { id = "al-001", name = "Aurora", artist = "Example Artist", coverArt = "al-001", songCount = 10 },
        { id = "al-002", name = "Neon Roads", artist = "Another Artist", coverArt = "al-002", songCount = 8 },
      }
      return { ok = true, status = 200, body = '{"subsonic-response":{"status":"ok","version":"1.16.1","albumList2":{"album":' .. json_encode(albums) .. '}}}' }
    elseif url:find("/rest/getArtists?", 1, true) then
      local artists = {
        { name = "E", artist = { { id = "ar-001", name = "Example Artist", albumCount = 1 } } },
        { name = "A", artist = { { id = "ar-002", name = "Another Artist", albumCount = 1 } } },
      }
      return { ok = true, status = 200, body = '{"subsonic-response":{"status":"ok","version":"1.16.1","artists":{"index":' .. json_encode(artists) .. '}}}' }
    elseif url:find("/rest/scrobble?", 1, true) then
      return { ok = true, status = 200, body = '{"subsonic-response":{"status":"ok","version":"1.16.1"}}' }
    end
    return { ok = false, status = 404, body = "" }
  end,
}

local function fresh(extra_settings)
  jarvis.calls = {}
  jarvis.logs = {}
  audio_calls = {}
  audio_state = { generation = 0, playing = false, pos = 0, dur = 0 }
  store_data = {}
  jarvis.on_event_handler = nil
  mock_playlists_raw = playlists_raw
  mock_similar_raw = similar_raw
  mock_starred_empty = false
  local s = {}
  for k, v in pairs(DEFAULT_SETTINGS) do s[k] = v end
  for k, v in pairs(extra_settings or {}) do s[k] = v end
  jarvis.settings = s
  local plugin = dofile(plugin_dir .. "/main.lua")
  jarvis.on_event_handler = plugin.on_event
  return plugin
end

local function fetch_urls(pattern)
  local out = {}
  for _, c in ipairs(jarvis.calls) do
    if c.url:find(pattern, 1, true) then out[#out + 1] = c.url end
  end
  return out
end

local function contains(list, value)
  for _, v in ipairs(list) do
    if v == value then return true end
  end
  return false
end

-- Test harness --------------------------------------------------------------

local tests = {}
local function section(name)
  tests[#tests + 1] = { section = name }
end
local function test(name, fn)
  tests[#tests + 1] = { name = name, fn = fn }
end

-- Task 1: snapshot — обложки, лайки, качество стрима -----------------------

section("Task 1: snapshot — обложки и лайки")

test("snapshot: Art/Thumb с getCoverArt, can_like=true, liked, liked_ids", function()
  local plugin = fresh()
  plugin.init()
  plugin.music({ op = "play", args = { query = "Northern" } })
  local snap = plugin.music({ op = "snapshot" }).value
  assert(snap.track.ID == "tr-001", "ожидался tr-001, получен " .. tostring(snap.track.ID))
  assert(type(snap.track.Art) == "string" and snap.track.Art:find("/rest/getCoverArt?", 1, true), "track.Art = " .. tostring(snap.track.Art))
  assert(snap.track.Art:find("id=al-001", 1, true), "track.Art без coverArt id: " .. tostring(snap.track.Art))
  assert(snap.track.Art:find("u=", 1, true) and snap.track.Art:find("&t=", 1, true) and snap.track.Art:find("&s=", 1, true), "track.Art без auth: " .. tostring(snap.track.Art))
  assert(snap.track.Thumb == snap.track.Art, "track.Thumb должен совпадать с Art")
  assert(snap.can_like == true, "can_like = " .. tostring(snap.can_like))
  assert(snap.liked == true, "liked = " .. tostring(snap.liked))
  assert(type(snap.liked_ids) == "table" and #snap.liked_ids == 1 and snap.liked_ids[1] == "tr-001", "liked_ids неверны")
end)

test("snapshot: незвёздный трек — liked=false, liked_ids сохраняет звёздные", function()
  local plugin = fresh()
  plugin.init()
  plugin.music({ op = "play", args = { query = "Northern" } })
  plugin.music({ op = "play_id", args = { id = "tr-002" } })
  local snap = plugin.music({ op = "snapshot" }).value
  assert(snap.track.ID == "tr-002", "ожидался tr-002")
  assert(snap.track.Art:find("/rest/getCoverArt?", 1, true) and snap.track.Art:find("&id=al-002", 1, true), "Art второго трека: " .. tostring(snap.track.Art))
  assert(snap.track.Thumb == snap.track.Art)
  assert(snap.can_like == true)
  assert(snap.liked == false, "liked = " .. tostring(snap.liked))
  assert(#snap.liked_ids == 1 and snap.liked_ids[1] == "tr-001", "liked_ids = " .. tostring(#snap.liked_ids))
end)

section("Task 1: like / dislike")

test("like: Subsonic star по id текущего трека", function()
  local plugin = fresh()
  plugin.init()
  plugin.music({ op = "play", args = { query = "Northern" } })
  plugin.music({ op = "play_id", args = { id = "tr-002" } })
  plugin.music({ op = "like" })
  local urls = fetch_urls("/rest/star?")
  assert(#urls == 1, "ожидался 1 вызов star, было " .. tostring(#urls))
  assert(urls[1]:find("id=tr-002", 1, true), "star URL без id текущего трека: " .. urls[1])
  assert(urls[1]:find("u=", 1, true) and urls[1]:find("&t=", 1, true) and urls[1]:find("&s=", 1, true), "star URL без auth: " .. urls[1])
  local snap = plugin.music({ op = "snapshot" }).value
  assert(snap.liked == true, "liked после like = " .. tostring(snap.liked))
  assert(contains(snap.liked_ids, "tr-002") and contains(snap.liked_ids, "tr-001"), "liked_ids после like")
end)

test("dislike: Subsonic unstar по id текущего трека", function()
  local plugin = fresh()
  plugin.init()
  plugin.music({ op = "play", args = { query = "Northern" } })
  plugin.music({ op = "dislike" })
  local urls = fetch_urls("/rest/unstar?")
  assert(#urls == 1, "ожидался 1 вызов unstar, было " .. tostring(#urls))
  assert(urls[1]:find("id=tr-001", 1, true), "unstar URL без id текущего трека: " .. urls[1])
  local snap = plugin.music({ op = "snapshot" }).value
  assert(snap.liked == false, "liked после dislike = " .. tostring(snap.liked))
  assert(#snap.liked_ids == 0, "liked_ids после dislike не пуст")
end)

test("like: без активного трека — ошибка", function()
  local plugin = fresh()
  plugin.init()
  local ok = pcall(plugin.music, { op = "like" })
  assert(not ok, "like без трека должен падать")
end)

section("Task 1: качество стрима (max_bitrate)")

test("stream_url: по умолчанию maxBitRate=320", function()
  local plugin = fresh()
  plugin.init()
  plugin.music({ op = "play", args = { query = "Northern" } })
  assert(#audio_calls == 1, "audio.play не вызван")
  assert(audio_calls[1].url:find("maxBitRate=320", 1, true), "stream URL: " .. audio_calls[1].url)
end)

test("stream_url: cfg.max_bitrate=192", function()
  local plugin = fresh({ max_bitrate = "192" })
  plugin.init()
  plugin.music({ op = "play", args = { query = "Northern" } })
  assert(audio_calls[1].url:find("maxBitRate=192", 1, true), "stream URL: " .. audio_calls[1].url)
end)

test("stream_url: недопустимое значение max_bitrate откатывается к 320", function()
  local plugin = fresh({ max_bitrate = "999" })
  plugin.init()
  plugin.music({ op = "play", args = { query = "Northern" } })
  assert(audio_calls[1].url:find("maxBitRate=320", 1, true), "stream URL: " .. audio_calls[1].url)
end)

-- Task 2: волна — pick_wave_playlist и генерик-фразы -------------------------

section("Task 2: pick_wave_playlist")

test("pick_wave_playlist: из фикстуры выбирает Daily Mix, а не более ранний Discover", function()
  local plugin = fresh()
  assert(type(plugin.pick_wave_playlist) == "function", "pick_wave_playlist не экспортирован")
  local p = plugin.pick_wave_playlist(playlists_fixture)
  assert(type(p) == "table", "ожидался плейлист, получено " .. tostring(p))
  assert(p.id == "pl-003", "ожидался pl-003 (Daily Mix), получен " .. tostring(p.id))
  assert(jarvis.norm(p.name):find("daily mix", 1, true), "имя без Daily Mix: " .. tostring(p.name))
end)

test("pick_wave_playlist: без Daily Mix — первый discovery-плейлист", function()
  local plugin = fresh()
  local p = plugin.pick_wave_playlist({
    { id = "p-1", name = "Chill Evening" },
    { id = "p-2", name = "Discovery Radio" },
    { id = "p-3", name = "Discover Weekly" },
  })
  assert(type(p) == "table" and p.id == "p-2", "ожидался первый discovery p-2, получен " .. tostring(p and p.id))
end)

test("pick_wave_playlist: пустой список → nil", function()
  local plugin = fresh()
  assert(plugin.pick_wave_playlist({}) == nil, "пустой список должен давать nil")
  assert(plugin.pick_wave_playlist(nil) == nil, "nil должен давать nil")
end)

section("Task 2: генерик-фразы → волна")

test("play: «включи музыку» → Daily Mix, не getRandomSongs", function()
  local plugin = fresh()
  plugin.init()
  plugin.music({ op = "play", args = { query = "включи музыку" } })
  assert(#fetch_urls("/rest/getPlaylists?") == 1, "ожидался getPlaylists")
  local pl_urls = fetch_urls("/rest/getPlaylist?")
  assert(#pl_urls == 1 and pl_urls[1]:find("id=pl-003", 1, true), "ожидался getPlaylist id=pl-003: " .. tostring(pl_urls[1]))
  assert(#fetch_urls("/rest/getRandomSongs?") == 0, "getRandomSongs не должен вызываться")
  assert(#audio_calls == 1 and audio_calls[1].url:find("/rest/stream?", 1, true) and audio_calls[1].url:find("id=tr-001", 1, true), "stream первого трека плейлиста")
end)

test("play: «что-нибудь» → Daily Mix, не getRandomSongs", function()
  local plugin = fresh()
  plugin.init()
  plugin.music({ op = "play", args = { query = "что-нибудь" } })
  local pl_urls = fetch_urls("/rest/getPlaylist?")
  assert(#pl_urls == 1 and pl_urls[1]:find("id=pl-003", 1, true), "ожидался getPlaylist id=pl-003: " .. tostring(pl_urls[1]))
  assert(#fetch_urls("/rest/getRandomSongs?") == 0, "getRandomSongs не должен вызываться")
  assert(#audio_calls == 1, "audio.play не вызван")
end)

test("play: генерик после нормализации (регистр/пробелы) → Daily Mix", function()
  local plugin = fresh()
  plugin.init()
  plugin.music({ op = "play", args = { query = "  Play Some Music  " } })
  local pl_urls = fetch_urls("/rest/getPlaylist?")
  assert(#pl_urls == 1 and pl_urls[1]:find("id=pl-003", 1, true), "ожидался getPlaylist id=pl-003: " .. tostring(pl_urls[1]))
  assert(#fetch_urls("/rest/getRandomSongs?") == 0, "getRandomSongs не должен вызываться")
end)

test("play: «плейлист» → Daily Mix, не поиск треков", function()
  local plugin = fresh()
  plugin.init()
  plugin.music({ op = "play", args = { query = "плейлист" } })
  local pl_urls = fetch_urls("/rest/getPlaylist?")
  assert(#pl_urls == 1 and pl_urls[1]:find("id=pl-003", 1, true), "ожидался getPlaylist id=pl-003: " .. tostring(pl_urls[1]))
  assert(#fetch_urls("/rest/getRandomSongs?") == 0, "getRandomSongs не должен вызываться")
  assert(#fetch_urls("/rest/search3?") == 0, "search3 не должен вызываться")
  assert(#audio_calls == 1 and audio_calls[1].url:find("/rest/stream?", 1, true), "audio.play не вызван")
end)

test("play: «включи какой-нибудь плейлист» → Daily Mix", function()
  local plugin = fresh()
  plugin.init()
  plugin.music({ op = "play", args = { query = "включи какой-нибудь плейлист" } })
  local pl_urls = fetch_urls("/rest/getPlaylist?")
  assert(#pl_urls == 1 and pl_urls[1]:find("id=pl-003", 1, true), "ожидался getPlaylist id=pl-003: " .. tostring(pl_urls[1]))
  assert(#fetch_urls("/rest/search3?") == 0, "search3 не должен вызываться")
end)

test("play: «какой-нибудь плейлист» без wave → обычный плейлист, не случайные треки", function()
  local plugin = fresh()
  plugin.init()
  mock_playlists_raw = json_encode({
    ["subsonic-response"] = {
      status = "ok",
      version = "1.16.1",
      playlists = { playlist = { { id = "pl-001", name = "Road Trip", songCount = 24 } } },
    },
  })
  local reply = plugin.music({ op = "play", args = { query = "какой-нибудь плейлист" } })
  local pl_urls = fetch_urls("/rest/getPlaylist?")
  assert(#pl_urls == 1 and pl_urls[1]:find("id=pl-001", 1, true), "ожидался getPlaylist id=pl-001: " .. tostring(pl_urls[1]))
  assert(tostring(reply.value.Title):find("Road Trip", 1, true), "в ответе должно быть имя плейлиста: " .. tostring(reply.value.Title))
  assert(#fetch_urls("/rest/getRandomSongs?") == 0, "getRandomSongs не должен вызываться")
  assert(#fetch_urls("/rest/search3?") == 0, "search3 не должен вызываться")
  assert(#audio_calls == 1, "audio.play не вызван")
end)

test("play: «плейлист» без плейлистов → ошибка, не случайные треки", function()
  local plugin = fresh()
  plugin.init()
  mock_playlists_raw = json_encode({
    ["subsonic-response"] = { status = "ok", version = "1.16.1", playlists = {} },
  })
  local ok, err = pcall(plugin.music, { op = "play", args = { query = "плейлист" } })
  assert(not ok and tostring(err):find("нет плейлистов", 1, true), "ожидалась ошибка про отсутствие плейлистов: " .. tostring(err))
  assert(#fetch_urls("/rest/getRandomSongs?") == 0, "getRandomSongs не должен вызываться")
  assert(#fetch_urls("/rest/search3?") == 0, "search3 не должен вызываться")
  assert(#audio_calls == 0, "audio.play не должен вызываться")
end)

test("play: генерик без wave-плейлиста → getRandomSongs 50", function()
  local plugin = fresh()
  plugin.init()
  mock_playlists_raw = json_encode({
    ["subsonic-response"] = {
      status = "ok",
      version = "1.16.1",
      playlists = { playlist = { { id = "pl-001", name = "Road Trip", songCount = 24 } } },
    },
  })
  plugin.music({ op = "play", args = { query = "музычку" } })
  local urls = fetch_urls("/rest/getRandomSongs?")
  assert(#urls == 1 and urls[1]:find("size=50", 1, true), "ожидался getRandomSongs size=50: " .. tostring(urls[1]))
  assert(#fetch_urls("/rest/getPlaylist?") == 0, "getPlaylist не должен вызываться")
  assert(#audio_calls == 1, "audio.play не вызван")
end)

section("Fix: пустой coverArt в map_tracks")

test("snapshot: coverArt=\"\" откатывается к id трека", function()
  local plugin = fresh()
  plugin.init()
  plugin.music({ op = "play_id", args = { id = "tr-003" } })
  local snap = plugin.music({ op = "snapshot" }).value
  assert(snap.track.ID == "tr-003", "ожидался tr-003, получен " .. tostring(snap.track.ID))
  assert(type(snap.track.Art) == "string" and snap.track.Art:find("/rest/getCoverArt?", 1, true), "track.Art = " .. tostring(snap.track.Art))
  assert(snap.track.Art:find("&id=tr-003", 1, true), "Art должен откатиться к id трека: " .. tostring(snap.track.Art))
  assert(snap.track.Thumb == snap.track.Art)
end)

-- Task 3: бесконечное радио — refill_similar / getSimilarSongs -----------------

section("Task 3: refill_similar (чистый helper)")

test("refill_similar: фикстура — исключает текущий и уже стоящие в очереди id", function()
  local plugin = fresh()
  plugin.init()
  assert(type(plugin.refill_similar) == "function", "refill_similar не экспортирован")
  local tracks = plugin.refill_similar("tr-001", { "tr-002" })
  local urls = fetch_urls("/rest/getSimilarSongs?")
  assert(#urls == 1, "ожидался 1 вызов getSimilarSongs, было " .. tostring(#urls))
  assert(urls[1]:find("id=tr-001", 1, true), "getSimilarSongs без id текущего трека: " .. urls[1])
  assert(urls[1]:find("count=10", 1, true), "getSimilarSongs без count=10: " .. urls[1])
  assert(type(tracks) == "table" and #tracks == 3, "ожидалось 3 трека после дедупа, было " .. tostring(type(tracks) == "table" and #tracks or tracks))
  local ids = {}
  for _, t in ipairs(tracks) do ids[#ids + 1] = t.ID end
  assert(ids[1] == "tr-004" and ids[2] == "tr-005" and ids[3] == "tr-006", "ids после дедупа: " .. table.concat(ids, ","))
  assert(tracks[1].Title == "Velvet Horizon", "Title первого похожего: " .. tostring(tracks[1].Title))
  assert(tracks[1].Author == "Fourth Artist", "Author первого похожего: " .. tostring(tracks[1].Author))
  assert(tracks[1].Art:find("/rest/getCoverArt?", 1, true) and tracks[1].Art:find("id=al-004", 1, true), "Art похожего: " .. tostring(tracks[1].Art))
  local more = plugin.refill_similar("tr-001", { "tr-002", "tr-004", "tr-005" })
  assert(#more == 1 and more[1].ID == "tr-006", "дедуп по нескольким id очереди неверен")
end)

test("refill_similar: пустой ответ (пустой song и отсутствие similarSongs) → пустой список", function()
  local plugin = fresh()
  plugin.init()
  mock_similar_raw = json_encode({
    ["subsonic-response"] = { status = "ok", version = "1.16.1", similarSongs = { song = {} } },
  })
  local ok, tracks = pcall(plugin.refill_similar, "tr-001", {})
  assert(ok, "пустой ответ не должен падать: " .. tostring(tracks))
  assert(type(tracks) == "table" and #tracks == 0, "ожидался пустой список")
  mock_similar_raw = '{"subsonic-response":{"status":"ok","version":"1.16.1"}}'
  local ok2, tracks2 = pcall(plugin.refill_similar, "tr-001", {})
  assert(ok2, "ответ без similarSongs не должен падать: " .. tostring(tracks2))
  assert(type(tracks2) == "table" and #tracks2 == 0, "ожидался пустой список без similarSongs")
end)

section("Task 3: related / next — догрузка похожего")

test("related: исчерпание очереди при similar_refill=true → getSimilarSongs id=текущий count=10, треки в очереди", function()
  local plugin = fresh()
  plugin.init()
  plugin.music({ op = "play_id", args = { id = "tr-001" } })
  local res = plugin.music({ op = "related" })
  assert(res.value:find("Midnight Drive", 1, true), "ответ related: " .. tostring(res.value))
  local urls = fetch_urls("/rest/getSimilarSongs?")
  assert(#urls == 1, "ожидался 1 вызов getSimilarSongs, было " .. tostring(#urls))
  assert(urls[1]:find("id=tr-001", 1, true), "getSimilarSongs без id текущего трека: " .. urls[1])
  assert(urls[1]:find("count=10", 1, true), "getSimilarSongs без count=10: " .. urls[1])
  assert(#fetch_urls("/rest/getRandomSongs?") == 0, "getRandomSongs не должен вызываться при similar_refill")
  local snap = plugin.music({ op = "snapshot" }).value
  assert(snap.track.ID == "tr-002", "должен играть первый похожий tr-002, получен " .. tostring(snap.track.ID))
  assert(snap.queue == 3, "в очереди должно остаться 3 похожих трека, было " .. tostring(snap.queue))
  assert(#snap.next == 3 and snap.next[1].ID == "tr-004" and snap.next[2].ID == "tr-005" and snap.next[3].ID == "tr-006", "очередь похожих неверна")
  assert(#audio_calls == 2 and audio_calls[2].url:find("id=tr-002", 1, true), "stream не переключился на tr-002")
end)

test("next: исчерпание очереди при similar_refill=true → getSimilarSongs и дозаполнение очереди", function()
  local plugin = fresh()
  plugin.init()
  plugin.music({ op = "play_id", args = { id = "tr-001" } })
  plugin.music({ op = "next" })
  local urls = fetch_urls("/rest/getSimilarSongs?")
  assert(#urls == 1 and urls[1]:find("id=tr-001", 1, true) and urls[1]:find("count=10", 1, true), "getSimilarSongs в next: " .. tostring(urls[1]))
  local snap = plugin.music({ op = "snapshot" }).value
  assert(snap.track.ID == "tr-002", "должен играть первый похожий tr-002, получен " .. tostring(snap.track.ID))
  assert(snap.queue == 3 and #snap.next == 3, "очередь не дозаполнена: queue=" .. tostring(snap.queue))
end)

test("similar_refill=false → getSimilarSongs не вызывается, прежний getRandomSongs", function()
  local plugin = fresh({ similar_refill = false })
  plugin.init()
  plugin.music({ op = "play_id", args = { id = "tr-001" } })
  plugin.music({ op = "next" })
  assert(#fetch_urls("/rest/getSimilarSongs?") == 0, "getSimilarSongs не должен вызываться при similar_refill=false")
  local rand = fetch_urls("/rest/getRandomSongs?")
  assert(#rand == 1 and rand[1]:find("size=50", 1, true), "ожидался прежний getRandomSongs size=50")
  local snap = plugin.music({ op = "snapshot" }).value
  assert(snap.track.ID == "tr-002" or snap.track.ID == "tr-003", "должен играть случайный трек, получен " .. tostring(snap.track.ID))
end)

test("next: очередь не исчерпана → getSimilarSongs не вызывается", function()
  local plugin = fresh()
  plugin.init()
  plugin.music({ op = "play_id", args = { id = "tr-001" } })
  plugin.music({ op = "enqueue", args = { id = "tr-002" } })
  plugin.music({ op = "next" })
  assert(#fetch_urls("/rest/getSimilarSongs?") == 0, "getSimilarSongs не должен вызываться, пока очередь не пуста")
  local snap = plugin.music({ op = "snapshot" }).value
  assert(snap.track.ID == "tr-002", "должен играть трек из очереди, получен " .. tostring(snap.track.ID))
end)

test("plugin.json: настройка similar_refill — bool, default true, «Догружать похожее»", function()
  local f = assert(io.open(plugin_dir .. "/plugin.json", "rb"))
  local raw = f:read("a")
  f:close()
  local manifest = json_decode(raw)
  local found = nil
  for _, s in ipairs(manifest.settings or {}) do
    if s.key == "similar_refill" then found = s end
  end
  assert(found, "в plugin.json нет настройки similar_refill")
  assert(found.type == "bool", "type = " .. tostring(found.type))
  assert(found.default == true, "default = " .. tostring(found.default))
  assert(found.label == "Догружать похожее", "label = " .. tostring(found.label))
end)

-- Task 4: внутренние инструменты-мосты (tools) --------------------------------

section("Task 4: tools — экспорт и манифест")

local function find_tool(plugin, name)
  for _, t in ipairs(plugin.tools or {}) do
    if type(t) == "table" and t.name == name then return t end
  end
  return nil
end

test("tools: три инструмента с точными именами, (внутренний) в description, есть parameters/handler", function()
  local plugin = fresh()
  assert(type(plugin.tools) == "table", "tools не экспортированы")
  for _, name in ipairs({ "navidrome_play_ids", "navidrome_enqueue_ids", "navidrome_state" }) do
    local t = find_tool(plugin, name)
    assert(t, "нет инструмента " .. name)
    assert(type(t.description) == "string" and t.description:find("внутренний", 1, true), name .. ": description без «(внутренний)»: " .. tostring(t.description))
    assert(type(t.parameters) == "table" and t.parameters.type == "object", name .. ": parameters не object")
    assert(type(t.handler) == "function", name .. ": handler не функция")
  end
end)

test("plugin.json: provides содержит music и tools, permissions содержит tools", function()
  local f = assert(io.open(plugin_dir .. "/plugin.json", "rb"))
  local raw = f:read("a")
  f:close()
  local manifest = json_decode(raw)
  assert(contains(manifest.provides or {}, "music"), "provides без music")
  assert(contains(manifest.provides or {}, "tools"), "provides без tools")
  assert(contains(manifest.permissions or {}, "tools"), "permissions без tools")
end)

section("Task 4: navidrome_play_ids")

test("navidrome_play_ids: getSong по каждому id, очередь, audio.play с URL первого ID", function()
  local plugin = fresh()
  plugin.init()
  local res = find_tool(plugin, "navidrome_play_ids").handler({ ids = { "tr-001", "tr-002" } })
  local song_urls = fetch_urls("/rest/getSong?")
  assert(#song_urls == 2, "ожидалось 2 вызова getSong, было " .. tostring(#song_urls))
  assert(#audio_calls == 1, "audio.play не вызван")
  assert(audio_calls[1].url:find("/rest/stream?", 1, true) and audio_calls[1].url:find("id=tr-001", 1, true), "stream URL: " .. tostring(audio_calls[1].url))
  local snap = plugin.music({ op = "snapshot" }).value
  assert(snap.track.ID == "tr-001", "играет не tr-001: " .. tostring(snap.track.ID))
  assert(snap.queue == 1 and snap.next[1].ID == "tr-002", "очередь неверна: queue=" .. tostring(snap.queue))
  assert(type(res) == "table" and res.source_id == "tr-001" and res.playing == true, "возврат play_ids неверен")
end)

test("navidrome_play_ids: shuffle=true не ломает выборку и играет один из ids", function()
  local plugin = fresh()
  plugin.init()
  find_tool(plugin, "navidrome_play_ids").handler({ ids = { "tr-001", "tr-002", "tr-003" }, shuffle = true })
  local snap = plugin.music({ op = "snapshot" }).value
  assert(#audio_calls == 1)
  assert(snap.track.ID == "tr-001" or snap.track.ID == "tr-002" or snap.track.ID == "tr-003", "играет чужой трек: " .. tostring(snap.track.ID))
  assert(snap.queue == 2, "в очереди должно остаться 2 трека, было " .. tostring(snap.queue))
  local ids = { [snap.track.ID] = true }
  for _, t in ipairs(snap.next) do ids[t.ID] = true end
  assert(ids["tr-001"] and ids["tr-002"] and ids["tr-003"], "набор треков после shuffle неверен")
end)

section("Task 4: navidrome_enqueue_ids")

test("navidrome_enqueue_ids: добавляет в конец очереди, порядок сохранён", function()
  local plugin = fresh()
  plugin.init()
  plugin.music({ op = "play_id", args = { id = "tr-001" } })
  assert(plugin.music({ op = "snapshot" }).value.queue == 0)
  find_tool(plugin, "navidrome_enqueue_ids").handler({ ids = { "tr-003", "tr-002" } })
  local snap = plugin.music({ op = "snapshot" }).value
  assert(snap.track.ID == "tr-001", "текущий трек изменился: " .. tostring(snap.track.ID))
  assert(snap.queue == 2, "queue_len = " .. tostring(snap.queue))
  assert(snap.next[1].ID == "tr-003" and snap.next[2].ID == "tr-002", "порядок очереди нарушен")
  assert(#audio_calls == 1, "audio.play не должен вызываться повторно")
end)

section("Task 4: navidrome_state")

test("navidrome_state: playing — поля из состояния", function()
  local plugin = fresh()
  plugin.init()
  plugin.music({ op = "play_id", args = { id = "tr-001" } })
  plugin.music({ op = "enqueue", args = { id = "tr-002" } })
  local st = find_tool(plugin, "navidrome_state").handler({})
  assert(st.playing == true, "playing = " .. tostring(st.playing))
  assert(st.paused == false, "paused = " .. tostring(st.paused))
  assert(st.track_title == "Northern Lights", "track_title = " .. tostring(st.track_title))
  assert(st.queue_len == 1, "queue_len = " .. tostring(st.queue_len))
  assert(st.source_id == "tr-001", "source_id = " .. tostring(st.source_id))
end)

test("navidrome_state: paused — paused=true, playing=false, трек сохранён", function()
  local plugin = fresh()
  plugin.init()
  plugin.music({ op = "play_id", args = { id = "tr-002" } })
  plugin.music({ op = "pause" })
  local st = find_tool(plugin, "navidrome_state").handler({})
  assert(st.playing == false, "playing = " .. tostring(st.playing))
  assert(st.paused == true, "paused = " .. tostring(st.paused))
  assert(st.track_title == "Midnight Drive", "track_title = " .. tostring(st.track_title))
  assert(st.queue_len == 0, "queue_len = " .. tostring(st.queue_len))
  assert(st.source_id == "tr-002", "source_id = " .. tostring(st.source_id))
end)

test("navidrome_state: idle — всё пусто", function()
  local plugin = fresh()
  plugin.init()
  local st = find_tool(plugin, "navidrome_state").handler({})
  assert(st.playing == false, "playing = " .. tostring(st.playing))
  assert(st.paused == false, "paused = " .. tostring(st.paused))
  assert(st.track_title == nil, "track_title = " .. tostring(st.track_title))
  assert(st.queue_len == 0, "queue_len = " .. tostring(st.queue_len))
  assert(st.source_id == nil, "source_id = " .. tostring(st.source_id))
end)

section("Task 4: валидация ids")

test("play_ids/enqueue_ids: числа в массиве → ошибка, очередь не тронута", function()
  local plugin = fresh()
  plugin.init()
  plugin.music({ op = "play_id", args = { id = "tr-001" } })
  plugin.music({ op = "enqueue", args = { id = "tr-002" } })
  local song_calls = #fetch_urls("/rest/getSong?")
  local play = find_tool(plugin, "navidrome_play_ids").handler
  local enq = find_tool(plugin, "navidrome_enqueue_ids").handler
  for _, bad in ipairs({ { "tr-003", 42 }, { "tr-003", true } }) do
    assert(not pcall(play, { ids = bad }), "play_ids должен падать на числах")
    assert(not pcall(enq, { ids = bad }), "enqueue_ids должен падать на числах")
  end
  assert(not pcall(play, { ids = { "tr-003", "" } }), "пустой id должен падать")
  local snap = plugin.music({ op = "snapshot" }).value
  assert(snap.track.ID == "tr-001" and snap.queue == 1 and snap.next[1].ID == "tr-002", "очередь изменилась после ошибки")
  assert(#fetch_urls("/rest/getSong?") == song_calls, "getSong не должен вызываться при невалидном ids")
end)

test("play_ids/enqueue_ids: >50 элементов → ошибка, очередь не тронута", function()
  local plugin = fresh()
  plugin.init()
  plugin.music({ op = "play_id", args = { id = "tr-001" } })
  local many = {}
  for i = 1, 51 do many[i] = "tr-00" .. tostring((i % 3) + 1) end
  assert(not pcall(find_tool(plugin, "navidrome_play_ids").handler, { ids = many }), "51 id должен падать")
  assert(not pcall(find_tool(plugin, "navidrome_enqueue_ids").handler, { ids = many }), "51 id в enqueue должен падать")
  local ok50 = pcall(find_tool(plugin, "navidrome_enqueue_ids").handler, { ids = { table.unpack(many, 1, 50) } })
  assert(ok50, "50 id должно приниматься")
  assert(plugin.music({ op = "snapshot" }).value.track.ID == "tr-001", "текущий трек изменился")
end)

test("play_ids/enqueue_ids: не-массив (строка, объект, nil, пустой) → ошибка, очередь не тронута", function()
  local plugin = fresh()
  plugin.init()
  plugin.music({ op = "play_id", args = { id = "tr-001" } })
  local play = find_tool(plugin, "navidrome_play_ids").handler
  local enq = find_tool(plugin, "navidrome_enqueue_ids").handler
  for _, bad in ipairs({ "tr-002", { a = "tr-002" }, {}, nil }) do
    assert(not pcall(play, { ids = bad }), "play_ids должен падать на не-массиве")
    assert(not pcall(enq, { ids = bad }), "enqueue_ids должен падать на не-массиве")
  end
  assert(not pcall(play, nil), "play_ids без args должен падать")
  local snap = plugin.music({ op = "snapshot" }).value
  assert(snap.track.ID == "tr-001" and snap.queue == 0, "очередь изменилась после ошибки")
  assert(#fetch_urls("/rest/getSong?") == 1, "getSong не должен вызываться при невалидном ids")
end)

-- Task 3 fix: радио без текущего трека не дёргает getSimilarSongs -------------

section("Fix Task 3: radio on + нет текущего трека")

test("next без текущего трека при radio=true → getSimilarSongs не вызывается", function()
  local plugin = fresh()
  plugin.init()
  plugin.music({ op = "next" })
  assert(#fetch_urls("/rest/getSimilarSongs?") == 0, "getSimilarSongs не должен вызываться без текущего трека")
  local rand = fetch_urls("/rest/getRandomSongs?")
  assert(#rand == 1, "ожидался getRandomSongs, было " .. tostring(#rand))
end)

-- Task 1 (1.1.0): мультиаккаунт по голосу ------------------------------------

section("Task 1 1.1.0: dialog.speaker и активные креды")

local function seed_bindings(map)
  jarvis.store.set("bindings", map)
end

local function last_url(pattern)
  local urls = fetch_urls(pattern)
  return urls[#urls]
end

test("speaker_event_sets_current", function()
  local plugin = fresh()
  seed_bindings({ vp1 = { username = "alice", password = "pw" } })
  plugin.init()
  assert(type(jarvis.on_event_handler) == "function", "on_event не экспортирован")
  jarvis.on_event_handler({ type = "dialog.speaker", speaker = { id = "vp1", name = "Алиса", confident = true } })
  plugin.music({ op = "play_id", args = { id = "tr-001" } })
  plugin.music({ op = "like" })
  local url = last_url("/rest/star?") or ""
  assert(url:find("u=alice", 1, true), "star должен идти под alice: " .. url)
  assert(not url:find("u=tester", 1, true), "star не должен идти под дефолтом: " .. url)
end)

test("speaker_fallback_default", function()
  local plugin = fresh()
  seed_bindings({ vp1 = { username = "alice", password = "pw" } })
  plugin.init()
  assert(type(jarvis.on_event_handler) == "function", "on_event не экспортирован")
  jarvis.on_event_handler({ type = "dialog.speaker" })
  plugin.music({ op = "play_id", args = { id = "tr-001" } })
  plugin.music({ op = "like" })
  local url = last_url("/rest/star?") or ""
  assert(url:find("u=tester", 1, true), "star без speaker должен идти под tester: " .. url)
  jarvis.on_event_handler({ type = "dialog.speaker", speaker = { id = "vp1", name = "Алиса", confident = false } })
  plugin.music({ op = "like" })
  url = last_url("/rest/star?") or ""
  assert(url:find("u=tester", 1, true), "star при confident=false должен идти под tester: " .. url)
end)

test("dialog_ended_resets", function()
  local plugin = fresh()
  seed_bindings({ vp1 = { username = "alice", password = "pw" } })
  plugin.init()
  assert(type(jarvis.on_event_handler) == "function", "on_event не экспортирован")
  jarvis.on_event_handler({ type = "dialog.speaker", speaker = { id = "vp1", name = "Алиса", confident = true } })
  plugin.music({ op = "play_id", args = { id = "tr-001" } })
  plugin.music({ op = "like" })
  local first = last_url("/rest/star?") or ""
  assert(first:find("u=alice", 1, true), "первый star должен идти под alice: " .. first)
  jarvis.on_event_handler({ type = "dialog.ended" })
  plugin.music({ op = "like" })
  local stars = fetch_urls("/rest/star?")
  local last = stars[#stars] or ""
  assert(#stars == 2, "ожидалось 2 star, было " .. tostring(#stars))
  assert(last:find("u=tester", 1, true), "после dialog.ended star должен идти под tester: " .. last)
end)

test("bind_wizard_stores_binding", function()
  local plugin = fresh()
  plugin.init()
  assert(type(plugin.panel_action) == "function", "panel_action не экспортирован")
  assert(type(jarvis.on_event_handler) == "function", "on_event не экспортирован")
  jarvis.on_event_handler({ type = "dialog.speaker", speaker = { id = "vp1", name = "Вася", confident = true } })
  local r = plugin.panel_action({ action = "bind-user", step = "", value = "" })
  assert(type(r) == "table" and type(r.prompt) == "table", "ожидался prompt на первом шаге")
  assert(r.prompt.step == "speaker" and r.prompt.type == "select", "ожидался select спикера")
  local has_vp1 = false
  for _, o in ipairs(r.prompt.options or {}) do
    if o.value == "vp1" and tostring(o.label):find("Вася", 1, true) then has_vp1 = true end
  end
  assert(has_vp1, "в options нет vp1 с именем Васи")
  r = plugin.panel_action({ action = "bind-user", step = r.prompt.step, value = "vp1" })
  assert(r.prompt and r.prompt.step == "login" and r.prompt.type == "text", "ожидался prompt логина")
  r = plugin.panel_action({ action = "bind-user", step = r.prompt.step, value = "alice" })
  assert(r.prompt and r.prompt.step == "password" and r.prompt.type == "password", "ожидался prompt пароля")
  r = plugin.panel_action({ action = "bind-user", step = r.prompt.step, value = "pw" })
  assert(type(r) == "table" and r.message and not r.prompt, "ожидалось финальное сообщение")
  local b = jarvis.store.get("bindings")
  assert(type(b) == "table" and type(b.vp1) == "table", "bindings.vp1 не сохранён")
  assert(b.vp1.username == "alice" and b.vp1.password == "pw", "bindings.vp1 неверен")
end)

test("unbind_removes_binding", function()
  local plugin = fresh()
  seed_bindings({ vp1 = { username = "alice", password = "pw" } })
  plugin.init()
  assert(type(plugin.panel_action) == "function", "panel_action не экспортирован")
  local r = plugin.panel_action({ action = "unbind-user", step = "", value = "" })
  assert(r.prompt and r.prompt.type == "select", "ожидался select привязок")
  local has = false
  for _, o in ipairs(r.prompt.options or {}) do if o.value == "vp1" then has = true end end
  assert(has, "в options нет vp1")
  r = plugin.panel_action({ action = "unbind-user", step = r.prompt.step, value = "vp1" })
  assert(type(r) == "table" and r.message, "ожидалось сообщение")
  local b = jarvis.store.get("bindings") or {}
  assert(b.vp1 == nil, "привязка vp1 не удалена")
end)

test("seen_speaker_recorded", function()
  local plugin = fresh()
  plugin.init()
  assert(type(jarvis.on_event_handler) == "function", "on_event не экспортирован")
  jarvis.on_event_handler({ type = "dialog.speaker", speaker = { id = "vp1", name = "Вася", confident = true } })
  local seen = jarvis.store.get("seen_speakers")
  assert(type(seen) == "table" and seen.vp1 == "Вася", "seen_speakers.vp1 = " .. tostring(seen and seen.vp1))
end)

test("speaker_creds_split: плейлисты под спикером, поиск под дефолтом", function()
  local plugin = fresh()
  seed_bindings({ vp1 = { username = "alice", password = "pw" } })
  plugin.init()
  assert(type(jarvis.on_event_handler) == "function", "on_event не экспортирован")
  jarvis.on_event_handler({ type = "dialog.speaker", speaker = { id = "vp1", name = "Алиса", confident = true } })
  plugin.music({ op = "library" })
  local pl = last_url("/rest/getPlaylists?") or ""
  assert(pl:find("u=alice", 1, true), "getPlaylists должен идти под alice: " .. pl)
  plugin.music({ op = "search", args = { query = "Northern" } })
  local sr = last_url("/rest/search3?") or ""
  assert(sr:find("u=tester", 1, true), "search3 должен идти под дефолтом: " .. sr)
  local st = audio_calls[1] and audio_calls[1].url or ""
  plugin.music({ op = "play", args = { query = "Northern" } })
  st = audio_calls[#audio_calls] and audio_calls[#audio_calls].url or ""
  assert(st:find("u=tester", 1, true), "stream должен идти под дефолтом: " .. st)
end)

section("Task 1 1.2.0: публичный манифест 0.11.10")

test("plugin.json 1.2.0: events, actions, CIDR, url из настроек, типы, пустой url, автор, без старого IP", function()
  local f = assert(io.open(plugin_dir .. "/plugin.json", "rb"))
  local raw = f:read("a")
  f:close()
  local m = json_decode(raw)
  assert(m.version == "1.2.0", "version = " .. tostring(m.version))
  assert(m.author == "Nicornru", "author = " .. tostring(m.author))
  assert(m.min_core == "0.11.10", "min_core = " .. tostring(m.min_core))
  assert(m.homepage == "https://github.com/Nicornru/yajarvis-navidrome", "homepage = " .. tostring(m.homepage))
  assert(contains(m.types or {}, "music"), "types без music")
  assert(contains(m.network_allow_from_settings or {}, "url"), "network_allow_from_settings без url")
  assert(contains(m.permissions or {}, "events"), "permissions без events")
  local acts = {}
  for _, a in ipairs(m.actions or {}) do acts[a.id] = a.label end
  assert(acts["bind-user"] == "Привязать пользователя", "action bind-user: " .. tostring(acts["bind-user"]))
  assert(acts["unbind-user"] == "Отвязать", "action unbind-user: " .. tostring(acts["unbind-user"]))
  assert(acts.bind_user == nil and acts.unbind_user == nil, "в actions остались underscore-id")
  for _, cidr in ipairs({ "192.168.0.0/16", "10.0.0.0/8", "172.16.0.0/12" }) do
    assert(contains(m.network_allow or {}, cidr), "network_allow без " .. cidr)
  end
  local url_set = nil
  for _, s in ipairs(m.settings or {}) do if s.key == "url" then url_set = s end end
  assert(url_set and url_set.default == "", "setting url default не пустой")
  local old_ip = "192.168.1." .. "53"
  assert(not raw:find(old_ip, 1, true), "в plugin.json остался старый IP")
end)

section("0.11.10: исключения, shuffle, live, автозапуск, избранное")

test("snapshot: live=false и пустой blocked", function()
  local plugin = fresh()
  plugin.init()
  local snap = plugin.music({ op = "snapshot" }).value
  assert(snap.live == false, "live = " .. tostring(snap.live))
  assert(type(snap.blocked) == "table", "blocked нет")
  assert(type(snap.blocked.artists) == "table" and #snap.blocked.artists == 0, "blocked.artists не пуст")
  assert(type(snap.blocked.tracks) == "table" and #snap.blocked.tracks == 0, "blocked.tracks не пуст")
end)

test("dont_recommend track: сохраняется, snapshot.blocked, skip переключает трек", function()
  local plugin = fresh()
  plugin.init()
  plugin.music({ op = "play_id", args = { id = "tr-001" } })
  local r = plugin.music({ op = "dont_recommend", args = {
    kind = "track", id = "tr-001", title = "Northern Lights", author = "Example Artist", skip = true,
  } })
  assert(r.value and r.value.ok == true and r.value.kind == "track", "ответ: " .. json_encode(r.value))
  local b = jarvis.store.get("blocked")
  assert(b and type(b.tracks) == "table" and #b.tracks == 1 and b.tracks[1].id == "tr-001", "исключение не сохранено")
  local snap = plugin.music({ op = "snapshot" }).value
  assert(#snap.blocked.tracks == 1 and snap.blocked.tracks[1].id == "tr-001", "blocked в snapshot неверен")
  assert(snap.blocked.tracks[1].title == "Northern Lights" and snap.blocked.tracks[1].author == "Example Artist")
  assert(snap.track.ID ~= "tr-001", "skip должен переключить трек, остался " .. tostring(snap.track.ID))
end)

test("рекомендации и похожее фильтруют исключённый трек", function()
  local plugin = fresh()
  plugin.init()
  plugin.music({ op = "dont_recommend", args = {
    kind = "track", id = "tr-001", title = "Northern Lights", author = "Example Artist",
  } })
  plugin.music({ op = "resume_saved" })
  local snap = plugin.music({ op = "snapshot" }).value
  assert(snap.track.ID ~= "tr-001", "исключённый трек всё ещё играет")
  for _, t in ipairs(snap.next) do
    assert(t.ID ~= "tr-001", "исключённый трек попал в очередь")
  end
  local last = audio_calls[#audio_calls] and audio_calls[#audio_calls].url or ""
  assert(not last:find("id=tr-001", 1, true), "audio.play запустил исключённый трек: " .. last)
  local similar = plugin.refill_similar("tr-002", {})
  for _, t in ipairs(similar) do
    assert(t.ID ~= "tr-001", "refill_similar вернул исключённый трек")
  end
end)

test("dont_recommend/allow_recommend исполнителя и undo по id+name", function()
  local plugin = fresh()
  plugin.init()
  plugin.music({ op = "dont_recommend", args = { kind = "artist", name = "Example Artist" } })
  local snap = plugin.music({ op = "snapshot" }).value
  assert(#snap.blocked.artists == 1 and snap.blocked.artists[1].name == "Example Artist", "blocked.artists неверен")
  plugin.music({ op = "resume_saved" })
  snap = plugin.music({ op = "snapshot" }).value
  assert(not tostring(snap.track.Author):find("Example Artist", 1, true), "трек исключённого исполнителя играет")
  local r = plugin.music({ op = "allow_recommend", args = {
    kind = "artist", id = "ar-001", name = "Example Artist",
  } })
  assert(r.value and r.value.ok == true, "allow_recommend не подтвердил")
  snap = plugin.music({ op = "snapshot" }).value
  assert(#snap.blocked.artists == 0, "исполнитель не вернулся в рекомендации")
  local ok, err = pcall(plugin.music, { op = "allow_recommend", args = { kind = "artist", name = "Example Artist" } })
  assert(not ok and tostring(err):find("нет такой записи", 1, true), "повторный allow должен вернуть ошибку: " .. tostring(err))
  -- повторное добавление идемпотентно, запись одна
  plugin.music({ op = "dont_recommend", args = { kind = "track", id = "tr-002", title = "Midnight Drive", author = "Another Artist" } })
  local r2 = plugin.music({ op = "dont_recommend", args = { kind = "track", id = "tr-002", title = "Midnight Drive", author = "Another Artist" } })
  assert(r2.value and r2.value.ok == true, "повторный dont_recommend должен быть ok")
  assert(#plugin.music({ op = "snapshot" }).value.blocked.tracks == 1, "дубль исключения записан дважды")
end)

test("like с liked=false снимает звезду", function()
  local plugin = fresh()
  plugin.init()
  plugin.music({ op = "play_id", args = { id = "tr-001" } })
  local r = plugin.music({ op = "like", args = { id = "tr-001", liked = false } })
  assert(r.value and r.value.liked == false, "ответ like: " .. json_encode(r.value))
  local urls = fetch_urls("/rest/unstar?")
  assert(#urls == 1, "ожидался 1 unstar, было " .. tostring(#urls))
  local snap = plugin.music({ op = "snapshot" }).value
  assert(snap.liked == false and #snap.liked_ids == 0, "трек остался в избранном")
end)

test("shuffle on/off: текущий трек на месте, очередь возвращается", function()
  local plugin = fresh()
  plugin.init()
  plugin.music({ op = "play", args = { query = "Northern" } })
  local old = jarvis.random
  jarvis.random = function(a, b) return a end
  local ok, err = pcall(function()
    local r = plugin.music({ op = "shuffle", args = { on = true } })
    assert(r.value == true, "shuffle не подтверждён")
    local snap = plugin.music({ op = "snapshot" }).value
    assert(snap.track.ID == "tr-001", "текущий трек сменился: " .. tostring(snap.track.ID))
    assert(snap.next[1].ID == "tr-003" and snap.next[2].ID == "tr-002", "порядок после shuffle неверен")
    plugin.music({ op = "shuffle", args = { on = false } })
    snap = plugin.music({ op = "snapshot" }).value
    assert(snap.next[1].ID == "tr-002" and snap.next[2].ID == "tr-003", "исходный порядок не вернулся")
  end)
  jarvis.random = old
  assert(ok, err)
end)

test("autoplay: дефолтный запрос ядра запускает волну без поиска", function()
  local plugin = fresh()
  plugin.init()
  local r = plugin.music({ op = "play", args = { query = "Популярные музыкальные хиты", autoplay = true } })
  assert(r.state and r.state.playing == true, "плеер не подтвердил запуск")
  assert(#fetch_urls("/rest/search3?") == 0, "autoplay не должен идти в search3")
  assert(#audio_calls == 1, "audio.play не вызван")
end)

test("play_liked: избранное, index, queue", function()
  local plugin = fresh()
  plugin.init()
  plugin.music({ op = "play_liked", args = { shuffle = false } })
  assert(#fetch_urls("/rest/getStarred2?") == 1, "ожидался getStarred2")
  local snap = plugin.music({ op = "snapshot" }).value
  assert(snap.track.ID == "tr-001" and snap.playing == true, "играет не tr-001")
  assert(snap.queue == #fixture_songs - 1, "queue = " .. tostring(snap.queue))

  plugin = fresh()
  plugin.init()
  plugin.music({ op = "play_liked", args = { index = 1, shuffle = false } })
  assert(audio_calls[1].url:find("id=tr-002", 1, true), "index=1 должен стартовать с tr-002")

  plugin = fresh()
  plugin.init()
  plugin.music({ op = "play_id", args = { id = "tr-003" } })
  local before = #audio_calls
  local r = plugin.music({ op = "play_liked", args = { queue = true, shuffle = false } }).value
  assert(r.queued == true and r.track and r.track.ID == "tr-001", "queue-ответ неверен")
  assert(#audio_calls == before, "queue не должен перезапускать звук")
  snap = plugin.music({ op = "snapshot" }).value
  assert(snap.track.ID == "tr-003", "текущий трек сменился")
end)

test("library: albums/artists и playlist_items liked", function()
  local plugin = fresh()
  plugin.init()
  local lib = plugin.music({ op = "library" }).value
  assert(#lib.albums == 2 and lib.albums[1].Title == "Aurora", "albums: " .. json_encode(lib.albums))
  assert(#lib.artists == 2 and lib.artists[1].Title == "Example Artist", "artists: " .. json_encode(lib.artists))
  assert(#lib.playlists > 0, "playlists пропали")
  local r = plugin.music({ op = "playlist_items", args = { id = "liked" } }).value
  assert(#r.items == #fixture_songs, "liked items = " .. tostring(#r.items))
end)

-- Runner --------------------------------------------------------------------

local passed, failed = 0, 0
for _, t in ipairs(tests) do
  if t.section then
    print("\n== " .. t.section .. " ==")
  else
    local ok, err = pcall(t.fn)
    if ok then
      passed = passed + 1
      print("  PASS  " .. t.name)
    else
      failed = failed + 1
      print("  FAIL  " .. t.name .. "\n        " .. tostring(err))
    end
  end
end

print(string.format("\n%d passed, %d failed", passed, failed))
if failed > 0 then os.exit(1) end
