# Spotify Remote for Q-SYS — Text Controller

Controls a Spotify Connect device (Amazon Echo now, Sonos Port later) from a Q-SYS UCI via the Spotify Web API. Now-playing with album art, transport, shuffle/repeat, volume, seek, device picker, and a pageable grid of the playlists in your library.

The Core is a **remote**, not the player. Audio still comes from the Connect device (Echo line-out / Sonos Port) into a Core input.

---

## 1. Spotify developer dashboard (one-time)

1. Log in at <https://developer.spotify.com/dashboard> with the **Premium** account you'll control. Development Mode requires the app owner to be Premium.
2. **Create app** → tick **Web API**.
3. Redirect URI: `http://127.0.0.1:8888/callback` (must match the `RedirectURI` control exactly).
4. Copy the **Client ID**. The Client Secret is optional — the script uses PKCE by default and only falls back to the secret if you enter one.
5. In the app's **User Management**, add the Spotify account's email if it isn't the owner. Dev Mode allows 5 users; non-allow-listed users get 403.

> Spotify consumer accounts aren't licensed for background music in a commercial venue. If this is going into a restaurant, a licensed service (Soundtrack Your Brand etc.) is the proper route; most have APIs you can drive from Q-SYS the same way.

---

## 2. Q-SYS Text Controller setup

Drop a **Text Controller** into the design (Scripting Engine license required), paste `SpotifyRemote.lua` into it, then add the controls below in the component's Properties → Controls. **Every control is optional** — leave out any you don't want; the script skips them.

### Settings / auth

| Name | Type | Notes |
|---|---|---|
| `ClientID` | Text | from the dashboard |
| `ClientSecret` | Text | optional; leave blank for PKCE |
| `RedirectURI` | Text | auto-fills `http://127.0.0.1:8888/callback` |
| `GetAuthURL` | Button (Trigger) | builds the login URL |
| `AuthURL` | Text | read it from here; copy to a browser |
| `AuthQR` | Button (Toggle) | optional — shows the URL as a QR code |
| `AuthCode` | Text | paste the code (or the whole redirected URL) here |
| `RefreshToken` | Text | filled automatically; **keep this** (see note below) |
| `Status` | Text | messages / errors |
| `PollInterval` | Knob, Integer, 1–30 | seconds between polls while playing (default 3) |
| `RefreshNow` | Button (Trigger) | force a poll |
| `Debug` | Button (Toggle) | prints HTTP traffic to the debug window |

### Now playing

| Name | Type | Notes |
|---|---|---|
| `TrackTitle` | Text | |
| `TrackArtist` | Text | |
| `TrackAlbum` | Text | |
| `TrackTime` | Text | `1:23 / 4:05` |
| `Progress` | Knob, Float | any range; driven by Position. Drag to seek |
| `AlbumArt` | Text | **in the UCI set the element's Presentation to "Media Display"** |
| `AlbumArtURL` | Text | optional, plain URL for debugging |
| `ActiveDevice` | Text | device Spotify is currently playing on |
| `NowPlayingContext` | Text | playlist name (or album/artist) the queue came from |

### Transport

| Name | Type | Notes |
|---|---|---|
| `PlayPause` | Button (Toggle) | state follows Spotify |
| `Play`, `Pause` | Button (Trigger) | optional separate buttons |
| `Next`, `Previous` | Button (Trigger) | |
| `Shuffle` | Button (Toggle) | |
| `RepeatMode` | Text (combo) | choices `off / context / track` set by the script |
| `Repeat` | Button (Trigger) | optional — cycles off → context → track |
| `Volume` | Knob, Float, 0–100 | auto-disabled when the device can't be volume-controlled (phones) |

### Devices

| Name | Type | Notes |
|---|---|---|
| `Devices` | Text (combo) | populated from Spotify; pick the Echo / Sonos |
| `RefreshDevices` | Button (Trigger) | |
| `Transfer` | Button (Trigger) | moves playback to the selected device and starts it |

### Playlists

| Name | Type | Notes |
|---|---|---|
| `PlaylistButtons` | Button (Trigger), **Count = 6–12** | grid; legends show playlist names |
| `PlaylistPrev`, `PlaylistNext` | Button (Trigger) | page the grid |
| `PlaylistPageText` | Text | `2 / 5` |
| `RefreshPlaylists` | Button (Trigger) | reload the library |
| `Playlists` + `PlayPlaylist` | Text (combo) + Button (Trigger) | optional combo alternative to the grid |

---

## 3. First authorization

1. Run the design on the Core (not Emulate — the Core needs internet).
2. Enter `ClientID`, press `GetAuthURL`.
3. Open the URL from `AuthURL` on your laptop. Log in and accept the permissions.
4. The browser redirects to `http://127.0.0.1:8888/callback?code=AQ…` and shows a "can't connect" page — that's expected. Copy the URL (or just the `code=` value).
5. Paste it into `AuthCode`. Status goes to **Authorized**, devices and playlists load, and polling starts.

**Keep the refresh token.** It lives in the `RefreshToken` control on the Core. If you later push the design from Designer with that control empty, you'll have to re-authorize — so either copy the token into the control in Designer, or pull the design from the Core before editing. Spotify rotates refresh tokens on each PKCE refresh; the script updates the control automatically.

If `GetAuthURL` says PKCE is unavailable, enter the Client Secret from the dashboard and press it again.

---

## 4. Amazon Echo notes

- Link Spotify in the Alexa app (Settings → Music & Podcasts) first. The Echo then shows up under `Devices` as a Spotify Connect speaker.
- Press `Transfer` once to make it the active device. After that, Play / playlist buttons target it directly.
- Echoes sometimes drop off the device list after long idle periods. If `Devices` comes back empty, say "Alexa, play Spotify" once, then `RefreshDevices`. A Sonos Port stays registered permanently, so this goes away when you swap.
- Volume works on Echo via the API; the `Volume` knob is Spotify's device volume, independent of the Core's gain.

---

## 5. Behaviour and limits

- **Polling, not push.** 3 s while playing (`PollInterval`), 10 s+ when idle, 0.8 s after any button press. Expect ~1–3 s of UI lag; the script updates play state and progress optimistically.
- **Quota.** Dev Mode quota is shared across all your apps on the account. If `Status` shows *API quota exceeded* or *Rate limited*, raise `PollInterval`. The script backs off automatically on 429 and honours `Retry-After`.
- **Playlists:** `/me/playlists` lists everything in your library (owned and followed), capped at 300. Playing a followed playlist works; listing its tracks does not (Spotify only returns items for playlists you own/collaborate on), so no track-list view is included.
- **Album art** uses the UCI *Media Display* presentation with a JSON string pointing at Spotify's HTTPS CDN. Works on TSC panels, UCI Viewer, Core Manager and Reflect.
- **No active device** errors mean nothing is "awake" — select the device and press `Transfer`.
- `403 Forbidden` usually means: account not Premium, user not on the app's allow-list, or the device refuses that command (e.g. volume on a phone).

---

## 6. Moving to a .qplug later

The script is written so the control names map 1:1 to a plugin's `GetControls()` table; wrap the file in the plugin runtime section, declare the same controls, and the logic ports unchanged.
