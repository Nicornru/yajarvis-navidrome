-- Navidrome (Subsonic API) music source for YaJarvis.
local cfg = {
  url = "",
  user = "",
  pass = "",
  salt = "",
  max_bitrate = "320",
  similar_refill = true,
}

local function trim(s)
  if s == nil then return "" end
  return (tostring(s):gsub("^%s+", ""):gsub("%s+$", ""))
end

local function arr(t)
  if type(t) ~= "table" or #t == 0 then return jarvis.json.decode("[]") end
  return t
end

local function norm(s)
  return jarvis.norm(tostring(s or ""))
end

local function empty_track()
  return {
    ID = "",
    Title = "",
    Author = "",
    Album = "",
    Art = "",
    Thumb = "",
    Url = "",
    Duration = 0,
    AlbumID = "",
  }
end

local state = {
  phase = "idle",
  track = empty_track(),
  pos = 0,
  dur = 0,
  queue = {},
  prev_stack = {},
  history = {},
  playlist = false,
  repeat_all = false,
  is_repeat = false,
  radio = true,
  played = {},
  audio_gen = 0,
  consecutive_errors = 0,
  error = "",
  liked_ids = {},
  current_speaker = nil,
  shuffle_saved = nil,
}

local function is_playing()
  return state.phase == "playing" or state.phase == "buffering"
end

local function is_active()
  return state.phase ~= "idle"
end

local function shuffle_list(list)
  local n = #list
  for i = n, 2, -1 do
    local j = jarvis.random(1, i)
    list[i], list[j] = list[j], list[i]
  end
end

local function default_creds()
  return { url = cfg.url, username = cfg.user, password = cfg.pass, salt = cfg.salt }
end

local bind_cache = nil
local seen_cache = nil

local function load_bindings()
  if bind_cache == nil then
    local ok, v = pcall(jarvis.store.get, "bindings")
    bind_cache = (ok and type(v) == "table") and v or {}
  end
  return bind_cache
end

local function save_bindings(b)
  bind_cache = b
  jarvis.store.set("bindings", b)
end

local function load_seen()
  if seen_cache == nil then
    local ok, v = pcall(jarvis.store.get, "seen_speakers")
    seen_cache = (ok and type(v) == "table") and v or {}
  end
  return seen_cache
end

local function save_seen(s)
  seen_cache = s
  jarvis.store.set("seen_speakers", s)
end

-- Исключения из рекомендаций (0.11.10): храним в jarvis.store ключом "blocked".
local blocked_cache = nil

local function normalize_blocked_artist(raw)
  local id = trim(raw.id or raw.ID)
  local name = trim(raw.name or raw.Name)
  if name == "" and id == "" then return nil end
  if id == "" then id = "name:" .. norm(name) end
  return { id = id, name = name }
end

local function normalize_blocked_track(args)
  local id = trim(args.id)
  local title = trim(args.title)
  if title == "" then title = trim(args.name) end
  local author = trim(args.author)
  if id == "" and title ~= "" then id = "name:" .. norm(title) .. "|" .. norm(author) end
  if id == "" then return nil end
  return { id = id, title = title, author = author }
end

local function load_blocked()
  if blocked_cache == nil then
    local ok, v = pcall(jarvis.store.get, "blocked")
    local artists, tracks = {}, {}
    if ok and type(v) == "table" then
      for _, a in ipairs(type(v.artists) == "table" and v.artists or {}) do
        if type(a) == "table" then
          local e = normalize_blocked_artist(a)
          if e then artists[#artists + 1] = e end
        end
      end
      for _, t in ipairs(type(v.tracks) == "table" and v.tracks or {}) do
        if type(t) == "table" then
          local e = normalize_blocked_track(t)
          if e then tracks[#tracks + 1] = e end
        end
      end
    end
    blocked_cache = { artists = artists, tracks = tracks }
  end
  return blocked_cache
end

local function save_blocked(b)
  blocked_cache = b
  jarvis.store.set("blocked", b)
end

local function artist_blocked(author, blocked)
  local an = norm(blocked and blocked.name or "")
  if an == "" then return false end
  local raw = tostring(author or "")
  if norm(raw) == an then return true end
  for part in raw:gmatch("[^,;/&]+") do
    if norm(part) == an then return true end
  end
  return false
end

local function track_blocked(track, b)
  if type(track) ~= "table" or trim(track.ID) == "" then return false end
  b = b or load_blocked()
  for _, t in ipairs(b.tracks) do
    if t.id ~= "" and t.id == track.ID then return true end
    if norm(t.title) ~= "" and norm(t.title) == norm(track.Title)
        and (norm(t.author) == "" or norm(t.author) == norm(track.Author)) then
      return true
    end
  end
  for _, a in ipairs(b.artists) do
    if artist_blocked(track.Author, a) then return true end
  end
  return false
end

local function filter_blocked(tracks)
  local b = load_blocked()
  if #b.tracks == 0 and #b.artists == 0 then return tracks end
  local out = {}
  for _, t in ipairs(tracks) do
    if not track_blocked(t, b) then out[#out + 1] = t end
  end
  return out
end

local function blocked_view()
  local b = load_blocked()
  local artists, tracks = {}, {}
  for _, a in ipairs(b.artists) do
    artists[#artists + 1] = { id = a.id, name = a.name }
  end
  for _, t in ipairs(b.tracks) do
    tracks[#tracks + 1] = { id = t.id, title = t.title, author = t.author }
  end
  return { artists = arr(artists), tracks = arr(tracks) }
end

local function update_recommendation(add, args)
  local kind = trim(args.kind)
  if kind ~= "track" and kind ~= "artist" then error("Укажите трек или исполнителя") end
  local b = load_blocked()
  local changed = false
  if kind == "artist" then
    local incoming = {}
    if type(args.artists) == "table" and #args.artists > 0 then
      for _, a in ipairs(args.artists) do
        if type(a) == "table" then
          local e = normalize_blocked_artist(a)
          if e then incoming[#incoming + 1] = e end
        end
      end
    else
      local e = normalize_blocked_artist({ id = args.id, name = args.name })
      if not e and add then error("Не указан исполнитель") end
      if e then incoming[#incoming + 1] = e end
    end
    if add then
      for _, e in ipairs(incoming) do
        local dup = false
        for _, old in ipairs(b.artists) do
          if (e.id ~= "" and old.id == e.id)
              or (e.name ~= "" and norm(old.name) == norm(e.name)) then
            dup = true
            break
          end
        end
        if not dup then
          b.artists[#b.artists + 1] = e
          changed = true
        end
      end
    else
      local out = {}
      for _, old in ipairs(b.artists) do
        local hit = false
        for _, e in ipairs(incoming) do
          if (e.id ~= "" and e.id == old.id)
              or (e.name ~= "" and norm(old.name) == norm(e.name)) then
            hit = true
            break
          end
        end
        if hit then changed = true else out[#out + 1] = old end
      end
      b.artists = out
    end
  else
    local e = normalize_blocked_track(args)
    if add then
      if not e then error("Не указан трек") end
      local dup = false
      for _, old in ipairs(b.tracks) do
        if old.id == e.id or (e.title ~= "" and norm(old.title) == norm(e.title)
            and norm(old.author or "") == norm(e.author or "")) then
          dup = true
          break
        end
      end
      if not dup then
        b.tracks[#b.tracks + 1] = e
        changed = true
      end
    else
      local out = {}
      for _, old in ipairs(b.tracks) do
        local hit = false
        if e then
          if old.id == e.id then hit = true end
          if e.title ~= "" and norm(old.title) == norm(e.title)
              and (e.author == "" or norm(old.author or "") == norm(e.author)) then
            hit = true
          end
        end
        if hit then changed = true else out[#out + 1] = old end
      end
      b.tracks = out
    end
  end
  if changed then save_blocked(b) end
  return changed
end

local function active_creds()
  local sid = state.current_speaker
  if sid ~= nil and sid ~= "" then
    local b = load_bindings()[sid]
    if type(b) == "table" and trim(b.username) ~= "" then
      return { url = cfg.url, username = trim(b.username), password = tostring(b.password or ""), salt = cfg.salt }
    end
  end
  return default_creds()
end

local function auth_query(creds)
  creds = creds or active_creds()
  local salt = creds.salt or cfg.salt
  local token = jarvis.md5(tostring(creds.password or "") .. salt)
  return "u=" .. jarvis.urlencode(creds.username or "")
    .. "&t=" .. token
    .. "&s=" .. salt
    .. "&v=1.16.1&c=YaJarvis&f=json"
end

local function art_url(id)
  return cfg.url .. "/rest/getCoverArt?" .. auth_query(default_creds())
    .. "&id=" .. jarvis.urlencode(id)
end

local function stream_url(id)
  return cfg.url .. "/rest/stream?" .. auth_query(default_creds())
    .. "&id=" .. jarvis.urlencode(id)
    .. "&format=mp3&maxBitRate=" .. cfg.max_bitrate
end

local function api(path, params, creds)
  creds = creds or active_creds()
  if (creds.url or "") == "" then error("Не настроен адрес Navidrome") end
  if (creds.username or "") == "" then error("Не настроен логин Navidrome") end
  local url = creds.url .. "/rest/" .. path .. "?" .. auth_query(creds)
  if params and params ~= "" then url = url .. "&" .. params end
  local ok, res = pcall(jarvis.fetch, url, {
    method = "GET",
    headers = { ["Accept"] = "application/json" },
    timeout_ms = 8000,
  })
  if not ok then error("Navidrome недоступен: " .. tostring(res)) end
  if type(res) ~= "table" then error("Navidrome вернул пустой ответ") end
  if not res.ok then error("Navidrome ответил HTTP " .. tostring(res.status)) end
  local decoded, data = pcall(jarvis.json.decode, res.body)
  if not decoded or type(data) ~= "table" then error("Navidrome вернул некорректный JSON") end
  local root = data["subsonic-response"]
  if type(root) ~= "table" then error("Navidrome: неожиданный ответ API") end
  if root.status ~= "ok" then
    local msg = type(root.error) == "table" and root.error.message or "ошибка запроса"
    error("Navidrome: " .. tostring(msg))
  end
  return root
end

local function as_list(x)
  if type(x) ~= "table" then return {} end
  if x.id ~= nil or x.title ~= nil or x.name ~= nil then return { x } end
  return x
end

local function map_tracks(raw)
  local out = {}
  for _, s in ipairs(as_list(raw)) do
    if type(s) == "table" and s.id ~= nil then
      local id = tostring(s.id)
      local art = ""
      local cover = s.coverArt ~= nil and tostring(s.coverArt) or id
      if cover == "" then cover = id end
      if cover ~= "" then art = art_url(cover) end
      if s.starred ~= nil then
        state.liked_ids[id] = true
      else
        state.liked_ids[id] = nil
      end
      out[#out + 1] = {
        ID = id,
        Title = tostring(s.title or s.name or "Без названия"),
        Author = tostring(s.artist or s.displayArtist or ""),
        Album = tostring(s.album or ""),
        Art = art,
        Thumb = art,
        Url = "",
        Duration = tonumber(s.duration) or 0,
        AlbumID = tostring(s.albumId or ""),
      }
    end
  end
  return out
end

local function api_random(size)
  local root = api("getRandomSongs", "size=" .. tostring(size or 50), default_creds())
  return map_tracks(root.randomSongs and root.randomSongs.song)
end

local function api_search(query, limit)
  local root = api("search3", "query=" .. jarvis.urlencode(query)
    .. "&songCount=" .. tostring(limit or 20) .. "&albumCount=0&artistCount=0", default_creds())
  return map_tracks(root.searchResult3 and root.searchResult3.song)
end

local function api_song(id)
  local root = api("getSong", "id=" .. jarvis.urlencode(id), default_creds())
  local tracks = map_tracks(root.song)
  if #tracks == 0 then error("Трек не найден в Navidrome") end
  return tracks[1]
end

local function api_similar(id, count)
  local root = api("getSimilarSongs", "id=" .. jarvis.urlencode(id) .. "&count=" .. tostring(count or 10), default_creds())
  return map_tracks(root.similarSongs and root.similarSongs.song)
end

local function api_playlists()
  local root = api("getPlaylists", "", active_creds())
  local out = {}
  for _, p in ipairs(as_list(root.playlists and root.playlists.playlist)) do
    if type(p) == "table" and p.id ~= nil then
      local count = tonumber(p.songCount) or 0
      out[#out + 1] = {
        ID = tostring(p.id),
        Title = tostring(p.name or p.title or "Плейлист"),
        Count = tostring(count),
        track_count = count,
      }
    end
  end
  return out
end

local function api_playlist(id)
  local root = api("getPlaylist", "id=" .. jarvis.urlencode(id), active_creds())
  local pl = type(root.playlist) == "table" and root.playlist or {}
  return {
    id = tostring(pl.id or id),
    title = tostring(pl.name or ""),
    tracks = map_tracks(pl.entry),
  }
end

local function api_album(id)
  local root = api("getAlbum", "id=" .. jarvis.urlencode(id), default_creds())
  local al = type(root.album) == "table" and root.album or {}
  return {
    title = tostring(al.name or ""),
    tracks = map_tracks(al.song),
  }
end

local function api_starred(creds)
  local root = api("getStarred2", "", creds or active_creds())
  return map_tracks(root.starred2 and root.starred2.song)
end

local function api_newest_albums(size)
  local root = api("getAlbumList2", "type=newest&size=" .. tostring(size or 20), default_creds())
  local out = {}
  for _, a in ipairs(as_list(root.albumList2 and root.albumList2.album)) do
    if type(a) == "table" and a.id ~= nil then
      local id = tostring(a.id)
      out[#out + 1] = {
        ID = id,
        Title = tostring(a.name or "Без названия"),
        Author = tostring(a.artist or ""),
        Thumb = art_url(tostring(a.coverArt or id)),
        Count = tostring(a.songCount or 0),
      }
    end
  end
  return out
end

local function api_artists()
  local root = api("getArtists", "", default_creds())
  local out = {}
  for _, ix in ipairs(as_list(type(root.artists) == "table" and root.artists.index or nil)) do
    for _, a in ipairs(as_list(type(ix) == "table" and ix.artist or nil)) do
      if type(a) == "table" and a.id ~= nil then
        local id = tostring(a.id)
        out[#out + 1] = {
          ID = id,
          Title = tostring(a.name or "Без имени"),
          Thumb = art_url(id),
          Count = tostring(a.albumCount or 0),
        }
      end
    end
  end
  return out
end

local function record_history(tr)
  if tr.ID == "" then return end
  for i, t in ipairs(state.history) do
    if t.ID == tr.ID then
      table.remove(state.history, i)
      break
    end
  end
  state.history[1] = {
    ID = tr.ID,
    Title = tr.Title,
    Author = tr.Author,
    Album = tr.Album,
    Art = tr.Art,
    Thumb = tr.Thumb,
    Url = tr.Url,
    Duration = tr.Duration,
    AlbumID = tr.AlbumID,
    Updated = jarvis.now(),
  }
  while #state.history > 30 do
    table.remove(state.history)
  end
end

local function push_prev(tr)
  if tr.ID == "" then return end
  state.prev_stack[#state.prev_stack + 1] = tr
  while #state.prev_stack > 50 do
    table.remove(state.prev_stack, 1)
  end
end

local function remote_state()
  local active = is_active()
  local status_text
  if state.phase == "idle" then
    status_text = state.error ~= "" and state.error or "Сейчас ничего не играет"
  elseif state.phase == "paused" then
    status_text = "На паузе «" .. state.track.Title .. "»"
  else
    status_text = "Играет «" .. state.track.Title .. "»"
  end
  return {
    playing = is_playing(),
    active = active,
    paused = state.phase == "paused",
    proposal = false,
    personal_search = false,
    ["repeat"] = state.is_repeat,
    cur = active and state.track or empty_track(),
    pos = active and (math.floor((state.pos or 0) * 10 + 0.5) / 10) or 0,
    dur = active and (state.dur or 0) or 0,
    status = status_text,
  }
end

local function build_snapshot()
  local active = is_active()
  local next_list = {}
  for _, t in ipairs(state.queue) do
    next_list[#next_list + 1] = t
    if #next_list >= 50 then break end
  end
  local hist = {}
  for i = 1, math.min(30, #state.history) do
    hist[i] = state.history[i]
  end
  local tr = active and state.track or empty_track()
  local dur = 0
  if active then
    dur = (state.dur and state.dur > 0) and state.dur or (tr.Duration or 0)
  end
  local liked_list = {}
  for id, yes in pairs(state.liked_ids) do
    if yes then liked_list[#liked_list + 1] = id end
  end
  table.sort(liked_list)
  return {
    source = "navidrome",
    source_name = "Navidrome",
    playing = is_playing(),
    paused = state.phase == "paused",
    loading = state.phase == "loading" or state.phase == "buffering",
    track = tr,
    album = active and tr.Album or "",
    cover = active and tr.Art or "",
    link = active and tr.Url or "",
    pos = active and (state.pos or 0) or 0,
    dur = dur,
    live = false,
    next = arr(next_list),
    queue = #state.queue,
    wave = false,
    can_reorder = true,
    repeat_mode = state.is_repeat and "one" or state.repeat_all and "all" or "off",
    radio = state.radio,
    ["repeat"] = state.is_repeat,
    liked = active and tr.ID ~= "" and (state.liked_ids[tr.ID] == true) or false,
    can_like = true,
    liked_ids = arr(liked_list),
    blocked = blocked_view(),
    history = arr(hist),
    error = state.error,
  }
end

local function ok_reply(value)
  return { state = remote_state(), value = value }
end

local function stop_audio_only()
  if jarvis.audio then
    pcall(jarvis.audio.stop)
  end
  state.audio_gen = (state.audio_gen or 0) + 1
end

local function halt(pause)
  stop_audio_only()
  if pause and is_active() and state.track.ID ~= "" then
    state.phase = "paused"
  else
    state.phase = "idle"
    state.track = empty_track()
    state.pos = 0
    state.dur = 0
    state.queue = {}
    state.played = {}
    state.playlist = false
    state.shuffle_saved = nil
  end
  if not pause then
    state.error = ""
  end
end

local function apply_settings(s)
  s = type(s) == "table" and s or {}
  local old_url, old_user, old_pass = cfg.url, cfg.user, cfg.pass
  local new_url = trim(s.url ~= nil and s.url or cfg.url)
  new_url = new_url:gsub("/+$", "")
  cfg.url = new_url
  cfg.user = trim(s.username ~= nil and s.username or cfg.user)
  cfg.pass = tostring(s.password ~= nil and s.password or cfg.pass)
  local br = tostring(s.max_bitrate ~= nil and s.max_bitrate or cfg.max_bitrate)
  if br ~= "128" and br ~= "192" and br ~= "320" then br = "320" end
  cfg.max_bitrate = br
  local sr = s.similar_refill
  if sr == nil then sr = cfg.similar_refill end
  cfg.similar_refill = not (sr == false or sr == "false")
  if cfg.url ~= old_url or cfg.user ~= old_user or cfg.pass ~= old_pass then
    cfg.salt = tostring(jarvis.random(100000, 999999))
    if old_url ~= "" and is_active() then
      halt(false)
    end
  end
end

function on_event(ev)
  if type(ev) ~= "table" then return end
  if ev.type == "dialog.speaker" then
    local sp = ev.speaker
    if type(sp) == "table" and sp.confident == true and sp.id ~= nil and tostring(sp.id) ~= "" then
      local id = tostring(sp.id)
      state.current_speaker = id
      local seen = load_seen()
      local name = trim(sp.name)
      if name == "" then name = id end
      if seen[id] ~= name then
        seen[id] = name
        save_seen(seen)
      end
    else
      state.current_speaker = nil
    end
  elseif ev.type == "dialog.ended" then
    state.current_speaker = nil
  end
end

local pending_bind = {}

local function speaker_text(id, seen)
  local name = seen and seen[id]
  if name and name ~= "" then return tostring(name) .. " (" .. tostring(id) .. ")" end
  return tostring(id)
end

local function ask_bind_speaker()
  local seen = load_seen()
  local opts = {}
  for id in pairs(seen) do
    opts[#opts + 1] = { value = tostring(id), label = speaker_text(id, seen) }
  end
  table.sort(opts, function(a, b) return a.value < b.value end)
  if #opts == 0 then
    return { message = "Пока не слышно ни одного голоса. Скажите что-нибудь Джарвису и повторите." }
  end
  pending_bind = {}
  return { prompt = { step = "speaker", type = "select", label = "Кто это говорит?", options = opts } }
end

function panel_action(req)
  req = type(req) == "table" and req or {}
  local action = trim(req.action)
  local step = trim(req.step)
  local value = tostring(req.value or "")
  if action == "bind-user" or action == "bind_user" then
    if step == "" then
      return ask_bind_speaker()
    elseif step == "speaker" then
      if trim(value) == "" then return ask_bind_speaker() end
      pending_bind = { speaker = trim(value) }
      return { prompt = { step = "login", type = "text", label = "Логин Navidrome" } }
    elseif step == "login" then
      if not pending_bind.speaker then return ask_bind_speaker() end
      if trim(value) == "" then
        return { prompt = { step = "login", type = "text", label = "Логин Navidrome" } }
      end
      pending_bind.login = trim(value)
      return { prompt = { step = "password", type = "password", label = "Пароль Navidrome" } }
    elseif step == "password" then
      if not pending_bind.speaker or pending_bind.login == nil then return ask_bind_speaker() end
      if value == "" then
        return { prompt = { step = "password", type = "password", label = "Пароль Navidrome" } }
      end
      local sid, login = pending_bind.speaker, pending_bind.login
      pending_bind = {}
      local bindings = load_bindings()
      bindings[sid] = { username = login, password = value }
      save_bindings(bindings)
      return { message = "Пользователь " .. sid .. " привязан к аккаунту " .. login .. "." }
    end
  elseif action == "unbind-user" or action == "unbind_user" then
    if step == "" then
      local bindings = load_bindings()
      local seen = load_seen()
      local opts = {}
      for sid, b in pairs(bindings) do
        if type(b) == "table" then
          opts[#opts + 1] = { value = tostring(sid), label = speaker_text(sid, seen) .. " — " .. tostring(b.username or "") }
        end
      end
      table.sort(opts, function(a, b) return a.value < b.value end)
      if #opts == 0 then return { message = "Нет привязанных пользователей." } end
      return { prompt = { step = "binding", type = "select", label = "Кого отвязать?", options = opts } }
    elseif step == "binding" then
      local sid = trim(value)
      local bindings = load_bindings()
      if sid == "" or bindings[sid] == nil then return { message = "Привязка не найдена." } end
      bindings[sid] = nil
      save_bindings(bindings)
      return { message = "Пользователь " .. sid .. " отвязан." }
    end
  end
  return { message = "Неизвестное действие" }
end

local function start_track(track, start_sec)
  start_sec = tonumber(start_sec) or 0
  if start_sec < 0 then start_sec = 0 end
  if is_active() and state.track.ID ~= "" and state.track.ID ~= track.ID then
    push_prev(state.track)
  end
  state.track = track
  state.pos = start_sec
  state.dur = track.Duration or 0
  state.phase = "buffering"
  state.error = ""
  record_history(track)
  local ok, res = pcall(jarvis.audio.play, stream_url(track.ID), {
    start_sec = start_sec,
    duration = track.Duration or 0,
  })
  if not ok then
    state.phase = "idle"
    state.error = tostring(res)
    error("Не удалось запустить трек: " .. tostring(res))
  end
  state.audio_gen = tonumber(res and res.generation) or (state.audio_gen + 1)
  return track
end

local function begin_batch(tracks, playlist_mode)
  local first = table.remove(tracks, 1)
  if not first then error("Список треков пуст") end
  state.played = {}
  state.queue = {}
  state.shuffle_saved = nil
  for _, t in ipairs(tracks) do
    state.queue[#state.queue + 1] = t
  end
  state.playlist = playlist_mode == true
  if state.playlist then state.repeat_all = false end
  state.consecutive_errors = 0
  return start_track(first, 0)
end

local WAVE_QUERIES = {
  [""] = true,
  ["музыка"] = true,
  ["музыку"] = true,
  ["музыки"] = true,
  ["музыка мне"] = true,
  ["музыку мне"] = true,
  ["включи музыку"] = true,
  ["что-нибудь"] = true,
  ["музычку"] = true,
  ["моя волна"] = true,
  ["популярные музыкальные хиты"] = true,
  ["play some music"] = true,
}

local PLAYLIST_QUERIES = {
  ["плейлист"] = true,
  ["какой-нибудь плейлист"] = true,
  ["какой нибудь плейлист"] = true,
  ["любой плейлист"] = true,
  ["случайный плейлист"] = true,
  ["включи плейлист"] = true,
  ["включи какой-нибудь плейлист"] = true,
  ["play playlist"] = true,
  ["play some playlist"] = true,
}

local function is_playlist_query(q)
  return PLAYLIST_QUERIES[norm(q)] == true
end

local function is_generic_query(q)
  local n = norm(q)
  return WAVE_QUERIES[n] == true or PLAYLIST_QUERIES[n] == true
end

local function play_random()
  local tracks = filter_blocked(api_random(50))
  if #tracks == 0 then error("В библиотеке Navidrome нет треков (или все исключены из рекомендаций)") end
  shuffle_list(tracks)
  return begin_batch(tracks, false)
end

local function refill_similar(current_id, queue_ids)
  local seen = { [tostring(current_id or "")] = true }
  for _, id in ipairs(queue_ids or {}) do
    seen[tostring(id)] = true
  end
  local b = load_blocked()
  local out = {}
  for _, t in ipairs(api_similar(current_id, 10)) do
    if not seen[t.ID] and not track_blocked(t, b) then
      seen[t.ID] = true
      out[#out + 1] = t
    end
  end
  return out
end

local function advance_next(skip_feedback)
  if state.is_repeat and not skip_feedback and state.track.ID ~= "" then
    return start_track(state.track, 0)
  end
  if state.playlist or state.repeat_all then
    if state.track.ID ~= "" then state.played[#state.played + 1] = state.track end
    if #state.queue == 0 and state.repeat_all and #state.played > 0 then
      state.queue, state.played = state.played, {}
    end
  end
  if #state.queue > 0 then
    while #state.queue > 0 do
      local nxt = table.remove(state.queue, 1)
      if state.playlist or not track_blocked(nxt) then
        return start_track(nxt, 0)
      end
    end
  end
  if state.playlist then
    halt(false)
    return nil
  end
  if state.radio then
    local cur_id = state.track.ID
    local tracks = nil
    if cfg.similar_refill and cur_id ~= "" then
      local qids = {}
      for _, t in ipairs(state.queue) do qids[#qids + 1] = t.ID end
      local ok, res = pcall(refill_similar, cur_id, qids)
      if ok then
        tracks = res
      else
        jarvis.log("Navidrome: не удалось догрузить похожее: " .. tostring(res))
      end
    end
    if not tracks or #tracks == 0 then
      tracks = api_random(50)
      local filtered = {}
      for _, t in ipairs(tracks) do
        if t.ID ~= cur_id then filtered[#filtered + 1] = t end
      end
      tracks = filter_blocked(filtered)
      shuffle_list(tracks)
    end
    if #tracks > 0 then
      local first = table.remove(tracks, 1)
      state.queue = tracks
      state.played = {}
      return start_track(first, 0)
    end
  end
  halt(false)
  return nil
end

local function on_tick()
  if not (state.phase == "playing" or state.phase == "buffering") then
    return
  end
  if not jarvis.audio then return end
  local ast = jarvis.audio.state()
  if type(ast) ~= "table" or tonumber(ast.generation) ~= state.audio_gen then
    return
  end
  if ast.playing then
    state.phase = "playing"
    state.pos = tonumber(ast.pos) or state.pos
    if (tonumber(ast.dur) or 0) > 0 then
      state.dur = tonumber(ast.dur)
    end
    state.consecutive_errors = 0
  elseif ast.ended then
    local err = trim(ast.error)
    if err ~= "" then
      jarvis.log("Navidrome: " .. err)
      state.error = err
      state.consecutive_errors = (state.consecutive_errors or 0) + 1
      if state.consecutive_errors >= 3 then
        halt(false)
        state.error = err
        return
      end
      local ok, e = pcall(advance_next, false)
      if not ok then
        state.phase = "idle"
        state.error = err
        jarvis.log("Navidrome: не удалось перейти к следующему треку: " .. tostring(e))
      end
    else
      state.consecutive_errors = 0
      local ok, e = pcall(advance_next, false)
      if not ok then
        state.phase = "idle"
        state.error = tostring(e)
        jarvis.log("Navidrome: не удалось перейти к следующему треку: " .. tostring(e))
      end
    end
  end
end

function init()
  apply_settings(jarvis.settings)
  jarvis.timers.every(500, function()
    local ok, err = pcall(on_tick)
    if not ok then jarvis.log("Navidrome tick: " .. tostring(err)) end
  end)
  jarvis.status("Готов")
end

function configure(s)
  apply_settings(s)
end

function stop()
  halt(false)
end

function volume(req)
  if jarvis.audio and type(req) == "table" and tonumber(req.v) then
    jarvis.audio.set_gain(tonumber(req.v))
  end
  return true
end

local function find_playlist(pls, query)
  local q = norm(query)
  if q == "" then return nil end
  for _, p in ipairs(pls) do
    if norm(p.Title) == q then return p end
  end
  for _, p in ipairs(pls) do
    if norm(p.Title):find(q, 1, true) or q:find(norm(p.Title), 1, true) then return p end
  end
  return nil
end

local function pick_wave_playlist(list)
  local discovery = nil
  for _, p in ipairs(list or {}) do
    if type(p) == "table" then
      local name = norm(p.Title or p.name)
      if name:find("daily mix", 1, true) then return p end
      if not discovery and name:find("discover", 1, true) then discovery = p end
    end
  end
  return discovery
end

local function start_playlist(pl, shuffle)
  local tracks = pl.tracks
  if #tracks == 0 then error("В плейлисте нет треков") end
  if shuffle == true then shuffle_list(tracks) end
  return begin_batch(tracks, true)
end

local function locate_queue(index, expected)
  local n = tonumber(index)
  if not n or n < 0 or n ~= math.floor(n) then error("Неверная позиция") end
  local pos = n + 1
  local tr = state.queue[pos]
  if not tr or (type(expected) == "string" and expected ~= "" and expected ~= tr.ID) then
    error("Очередь уже изменилась")
  end
  return pos, tr
end

function music(req)
  req = type(req) == "table" and req or {}
  local op = trim(req.op)
  local args = type(req.args) == "table" and req.args or {}

  if op == "state" or op == "status" then
    return ok_reply(remote_state())
  elseif op == "snapshot" then
    return ok_reply(build_snapshot())
  elseif op == "play" then
    local q = trim(args.query)
    if args.autoplay == true or is_generic_query(q) then
      local pls = api_playlists()
      local found = pick_wave_playlist(pls)
      if not found and is_playlist_query(q) then
        for _, p in ipairs(pls) do
          if type(p) == "table" then found = p break end
        end
      end
      if found then
        local pl = api_playlist(found.ID)
        if #pl.tracks > 0 then
          local tr = start_playlist(pl, args.shuffle)
          if is_playlist_query(q) and pl.title ~= "" then
            local reply = {}
            for k, v in pairs(tr) do reply[k] = v end
            reply.Title = "плейлист «" .. pl.title .. "» — " .. tostring(tr.Title or tr.title or "трек")
            return ok_reply(reply)
          end
          return ok_reply(tr)
        end
      end
      if is_playlist_query(q) then error("В Navidrome нет плейлистов") end
      local tr = play_random()
      return ok_reply(tr)
    end
    local tracks = api_search(q, 20)
    if #tracks == 0 then
      error("Ничего не нашёл в Navidrome по запросу «" .. q .. "»")
    end
    if args.shuffle == true then shuffle_list(tracks) end
    local tr = begin_batch(tracks, true)
    return ok_reply(tr)
  elseif op == "propose" then
    error("Не поддерживается")
  elseif op == "enqueue" then
    local id = trim(args.id)
    local tr = nil
    if id ~= "" then
      tr = api_song(id)
    else
      local q = trim(args.query)
      if q == "" then error("Не указан трек") end
      local tracks = api_search(q, 1)
      if #tracks == 0 then error("Не нашёл «" .. q .. "» в Navidrome") end
      tr = tracks[1]
    end
    if is_active() then
      state.queue[#state.queue + 1] = tr
    else
      state.playlist = false
      state.repeat_all = false
      state.queue = {}
      state.played = {}
      start_track(tr, 0)
    end
    return ok_reply(tr)
  elseif op == "play_id" then
    local id = trim(args.id)
    if id == "" then error("Не указан id трека") end
    local tr = api_song(id)
    state.playlist = false
    state.repeat_all = false
    state.queue = {}
    state.played = {}
    start_track(tr, 0)
    return ok_reply(tr)
  elseif op == "play_liked" then
    local tracks = api_starred(active_creds())
    if #tracks == 0 then error("В избранном пусто") end
    local from = math.floor(tonumber(args.index) or 0) + 1
    if from < 1 or from > #tracks then from = 1 end
    local ordered = {}
    for i = from, #tracks do ordered[#ordered + 1] = tracks[i] end
    for i = 1, from - 1 do ordered[#ordered + 1] = tracks[i] end
    tracks = ordered
    if args.shuffle == true then shuffle_list(tracks) end
    while #tracks > 50 do table.remove(tracks) end
    if args.queue == true and is_active() then
      for _, t in ipairs(tracks) do state.queue[#state.queue + 1] = t end
      return ok_reply({ track = tracks[1], queued = true })
    end
    local tr = begin_batch(tracks, true)
    return ok_reply(tr)
  elseif op == "shuffle" then
    local on = args.on
    if on == nil then on = true end
    if on == true then
      if not state.shuffle_saved then
        local copy = {}
        for i, t in ipairs(state.queue) do copy[i] = t end
        state.shuffle_saved = copy
      end
      shuffle_list(state.queue)
      return ok_reply(true)
    end
    if state.shuffle_saved then
      local remaining, used = {}, {}
      for _, old in ipairs(state.shuffle_saved) do
        for i, cur in ipairs(state.queue) do
          if not used[i] and cur.ID == old.ID then
            remaining[#remaining + 1] = cur
            used[i] = true
            break
          end
        end
      end
      for i, cur in ipairs(state.queue) do
        if not used[i] then remaining[#remaining + 1] = cur end
      end
      state.queue = remaining
      state.shuffle_saved = nil
    end
    return ok_reply(false)
  elseif op == "dont_recommend" or op == "allow_recommend" then
    local add = op == "dont_recommend"
    local changed = update_recommendation(add, args)
    if not add and not changed then error("В исключениях нет такой записи") end
    if add and args.skip == true then
      local ok, err = pcall(advance_next, true)
      if not ok then jarvis.log("Navidrome: не удалось переключить после исключения: " .. tostring(err)) end
    end
    return ok_reply({ ok = true, kind = trim(args.kind) })
  elseif op == "play_playlist" then
    local pl = nil
    local id = trim(args.id)
    if id ~= "" then
      pl = api_playlist(id)
    else
      local q = trim(args.query)
      if q == "" then error("Не указан плейлист") end
      local found = find_playlist(api_playlists(), q)
      if not found then error("Плейлист «" .. q .. "» не найден в Navidrome") end
      pl = api_playlist(found.ID)
    end
    return ok_reply(start_playlist(pl, args.shuffle))
  elseif op == "play_album" then
    local id = trim(args.id)
    if id == "" then error("Не указан альбом") end
    local al = api_album(id)
    local tracks = al.tracks
    if #tracks == 0 then error("В альбоме нет треков") end
    if args.shuffle == true then shuffle_list(tracks) end
    local tr = begin_batch(tracks, true)
    return ok_reply(tr)
  elseif op == "pause" then
    if state.phase == "playing" or state.phase == "buffering" then
      halt(true)
    end
    return ok_reply(remote_state())
  elseif op == "resume" then
    if state.phase == "paused" and state.track.ID ~= "" then
      local tr = start_track(state.track, state.pos or 0)
      return ok_reply(tr)
    end
    return ok_reply(remote_state())
  elseif op == "resume_saved" then
    if state.track.ID ~= "" then
      local tr = start_track(state.track, state.pos or 0)
      return ok_reply(tr)
    end
    if #state.history > 0 then
      local tr = start_track(state.history[1], 0)
      return ok_reply(tr)
    end
    local tr = play_random()
    return ok_reply(tr)
  elseif op == "stop" then
    halt(false)
    return ok_reply(remote_state())
  elseif op == "next" or op == "related" then
    local tr = advance_next(true)
    if tr then
      return ok_reply("Включил «" .. tr.Title .. "».")
    end
    return ok_reply("Остановлено.")
  elseif op == "prev" then
    if #state.prev_stack > 0 then
      local prev_tr = table.remove(state.prev_stack)
      start_track(prev_tr, 0)
      return ok_reply(prev_tr)
    end
    if is_active() and state.track.ID ~= "" then
      start_track(state.track, 0)
      return ok_reply(state.track)
    end
    error("Нет предыдущего трека")
  elseif op == "seek" then
    if not is_active() or state.track.ID == "" then
      error("Сейчас ничего не играет")
    end
    local dur = state.dur > 0 and state.dur or (state.track.Duration or 0)
    local target
    if args.sec ~= nil then
      target = tonumber(args.sec) or 0
    else
      local delta = tonumber(args.delta) or 0
      target = (args.abs == true) and delta or ((state.pos or 0) + delta)
    end
    if target < 0 then target = 0 end
    if dur > 1 and target > dur - 1 then target = dur - 1 end
    local tr = start_track(state.track, target)
    return ok_reply(tr)
  elseif op == "like" or op == "dislike" then
    local id = trim(args.id)
    if id == "" then id = state.track.ID end
    if id == "" then error("Нет активного трека") end
    local liked = (op == "like") and args.liked ~= false
    api(liked and "star" or "unstar", "id=" .. jarvis.urlencode(id), active_creds())
    state.liked_ids[id] = liked or nil
    return ok_reply({ id = id, liked = liked })
  elseif op == "radio" then
    local on = args.on
    if on == nil then on = not state.radio end
    state.radio = (on == true)
    return ok_reply(state.radio)
  elseif op == "repeat" then
    local on = args.on
    if args.mode ~= nil then on = args.mode == "one" end
    if args.on == nil and args.mode == nil then on = not state.is_repeat end
    state.repeat_all = args.mode == "all"
    state.is_repeat = on == true
    if not state.playlist and not state.repeat_all then state.played = {} end
    return ok_reply(state.is_repeat)
  elseif op == "search" then
    local q = trim(args.query)
    if q == "" then return ok_reply({ items = arr({}) }) end
    local items = api_search(q, 20)
    return ok_reply({ items = arr(items) })
  elseif op == "library" then
    local pls = api_playlists()
    local ok, albums = pcall(api_newest_albums, 20)
    if not ok then albums = {} end
    local ok2, artists = pcall(api_artists)
    if not ok2 then artists = {} end
    return ok_reply({ playlists = arr(pls), items = arr(pls), albums = arr(albums), artists = arr(artists) })
  elseif op == "playlist_tracks" or op == "playlist_items" then
    local id = trim(args.id)
    if id == "" then error("Не указан id плейлиста") end
    if id == "liked" then
      local tracks = api_starred(active_creds())
      return ok_reply({ items = arr(tracks), tracks = arr(tracks), title = "Избранное" })
    end
    local pl = api_playlist(id)
    local tracks = pl.tracks
    return ok_reply({ items = arr(tracks), tracks = arr(tracks), title = pl.title })
  elseif op == "queue_move" or op == "queue_remove" or op == "unqueue" or op == "queue_play" then
    local pos, tr = locate_queue(args.index, args.expected)
    if op == "queue_move" then
      local to, target = locate_queue(args.to, args.target)
      table.remove(state.queue, pos)
      table.insert(state.queue, to, tr)
      return ok_reply(build_snapshot())
    elseif op == "queue_play" then
      local previous = state.track
      start_track(tr, 0)
      if (state.playlist or state.repeat_all) and previous.ID ~= "" then
        state.played[#state.played + 1] = previous
      end
      table.remove(state.queue, pos)
      return ok_reply(tr)
    else
      table.remove(state.queue, pos)
      return ok_reply(build_snapshot())
    end
  elseif op == "queue_clear" then
    state.queue = {}
    state.shuffle_saved = nil
    return ok_reply(build_snapshot())
  else
    error("Операция не поддерживается: " .. op)
  end
end

local function validate_ids(ids)
  if type(ids) ~= "table" then error("ids должен быть массивом строк") end
  local n = #ids
  if n == 0 then error("Список id пуст") end
  if n > 50 then error("Слишком много id (максимум 50)") end
  local count = 0
  for k, v in pairs(ids) do
    count = count + 1
    if math.type(k) ~= "integer" or k < 1 or k > n then error("ids должен быть массивом строк") end
    if type(v) ~= "string" or trim(v) == "" then error("ids должен содержать непустые строки") end
  end
  if count ~= n then error("ids должен быть массивом строк") end
  return ids
end

local function state_view()
  local active = is_active()
  local id = active and state.track.ID or ""
  local title = active and state.track.Title or ""
  return {
    playing = is_playing(),
    paused = state.phase == "paused",
    track_title = title ~= "" and title or nil,
    queue_len = #state.queue,
    source_id = id ~= "" and id or nil,
  }
end

local function tool_play_ids(args)
  args = type(args) == "table" and args or {}
  local tracks = {}
  for _, id in ipairs(validate_ids(args.ids)) do
    tracks[#tracks + 1] = api_song(id)
  end
  if args.shuffle == true then shuffle_list(tracks) end
  begin_batch(tracks, true)
  return state_view()
end

local function tool_enqueue_ids(args)
  local ids = validate_ids(type(args) == "table" and args.ids or nil)
  local tracks = {}
  for _, id in ipairs(ids) do
    tracks[#tracks + 1] = api_song(id)
  end
  if is_active() then
    for _, t in ipairs(tracks) do
      state.queue[#state.queue + 1] = t
    end
  else
    state.playlist = false
    state.repeat_all = false
    state.played = {}
    local first = table.remove(tracks, 1)
    state.queue = tracks
    start_track(first, 0)
  end
  return state_view()
end

return {
  init = init,
  configure = configure,
  stop = stop,
  volume = volume,
  music = music,
  on_event = on_event,
  panel_action = panel_action,
  active_creds = active_creds,
  auth_query = auth_query,
  api = api,
  pick_wave_playlist = pick_wave_playlist,
  refill_similar = refill_similar,
  tools = {
    {
      name = "navidrome_play_ids",
      description = "Включить треки из Navidrome по их ID (внутренний).",
      parameters = {
        type = "object",
        properties = {
          ids = { type = "array", items = { type = "string" }, description = "ID треков Navidrome (1–50)" },
          shuffle = { type = "boolean", description = "Перемешать перед воспроизведением" },
        },
        required = { "ids" },
      },
      handler = tool_play_ids,
    },
    {
      name = "navidrome_enqueue_ids",
      description = "Добавить треки из Navidrome по их ID в конец очереди (внутренний).",
      parameters = {
        type = "object",
        properties = {
          ids = { type = "array", items = { type = "string" }, description = "ID треков Navidrome (1–50)" },
        },
        required = { "ids" },
      },
      handler = tool_enqueue_ids,
    },
    {
      name = "navidrome_state",
      description = "Текущее состояние плеера Navidrome (внутренний).",
      parameters = { type = "object", properties = {} },
      handler = function() return state_view() end,
    },
  },
}
