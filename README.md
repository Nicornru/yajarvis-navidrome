# Navidrome — плагин YaJarvis

Lua-плагин для голосового управления музыкой из **Navidrome** (Subsonic API).
«Включи музыку» — случайные треки, «включи <исполнитель или трек>» — поиск по
библиотеке, плюс плейлисты, догрузка похожего (`getSimilarSongs`) при окончании
очереди и пауза/продолжение/следующий/громкость.

Версия 1.1.0 — **мультиаккаунт по голосу**: ядро присылает событие
`dialog.speaker` с опознанным голосом, и для привязанного спикера плагин берёт
его логин/пароль Navidrome из `jarvis.store` (иначе — аккаунт из настроек).
Привязка и отвязка — мастером в панели (действия `bind-user` / `unbind-user`).

Версия 1.2.0 — для YaJarvis 0.11.10: исключения треков/исполнителей из
рекомендаций (`dont_recommend` / `allow_recommend`, `blocked` в snapshot),
перемешивание текущей очереди (`shuffle`), `autoplay` с дефолтными запросами
ядра, `live = false`, избранное (`play_liked`), альбомы/артисты в `library`,
`playlist_items` с `id = "liked"` и `like` с `liked = false`.

## Требования

- Ядро YaJarvis ≥ 0.11.10 (`min_core`).
- Сервер **Navidrome** с доступом по Subsonic API; проверялось на **Navidrome
  v0.66.0**.
- Адрес `url` можно указывать как IP, DNS-имя или полный URL: с 0.11.10
  `network_allow_from_settings: ["url"]` разрешает origin из поля настроек;
  приватные CIDR (`192.168.0.0/16`, `10.0.0.0/8`, `172.16.0.0/12`) остаются
  для IP-литералов.

## Установка и настройка

1. Скачайте `jarvis-plugin.zip` из GitHub Releases и установите через
   веб-панель YaJarvis («Плагины» → установить из файла). В ZIP — `plugin.json`
   и `main.lua`.
2. В настройках плагина укажите `url` (адрес Navidrome, например `http://IP:4533` или `https://music.example.com`), `username`,
   `password`; при желании — качество стрима (`max_bitrate`: 128/192/320) и
   догрузку похожего (`similar_refill`).
3. Для мультиаккаунта откройте действие «Привязать пользователя»: выберите
   голосового пользователя и введите его логин/пароль Navidrome. Сначала
   пользователь должен хотя бы раз попасть в `seen_speakers` (его имя
   запоминается при событии `dialog.speaker`).

## Инструменты для ассистента

- `navidrome_play_ids(ids, shuffle?)` — включить треки по ID.
- `navidrome_enqueue_ids(ids)` — добавить треки в очередь.
- `navidrome_state()` — текущее состояние плеера.

## Тесты

```bash
wsl -d Debian lua5.4 tests/run.lua
```

## Кредиты

- Платформа и API плагинов: [newfpv/YaJarvis](https://github.com/newfpv/YaJarvis) —
  plugin API, Lua-рантайм, `docs/PLUGIN-AGENT.md`.
- Мультиаккаунт по голосу (событие `dialog.speaker`, мастер привязки, действия
  `bind-user` / `unbind-user`) сделан по образцу плагина
  [xpoh697/yajarvis-plugin-music-assistant](https://github.com/xpoh697/yajarvis-plugin-music-assistant)
  (MIT, © 2026 xpoh697).
