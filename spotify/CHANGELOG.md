# Changelog — Spotify Remote for Q-SYS

Only v1.0 and the current v1.9 are archived under `versions/`; the intermediate
builds were delivered as chat downloads and not retained. Their changes are
listed here so the history is traceable.

| Version | Change |
|---|---|
| 1.0 | Initial Text Controller script: PKCE auth, polling, transport, volume, seek, devices, album art, playlist button grid with paging |
| 1.1 | Playlist grid replaced by a `Playlists` list control; selection follows the playing context; optional `PlayPlaylist` arm button |
| 1.2 | Guard every optional JSON field against rapidjson's null sentinel (fixed `attempt to index a function value (field 'images')`); `PollInterval` forced to ≥2 s |
| 1.3 | Play resumes on the active device instead of re-targeting the selected one; 2 s optimistic hold on play/pause state; `[restricted]` devices flagged; richer debug logging for PUT/POST |
| 1.4 | Warn on controls created with Count > 1; README lists one control per row |
| 1.5 | Inline SVG icons on all transport/utility buttons; `IconColor` control |
| 1.6 | Automatic retry with backoff on Spotify 5xx for GETs; partial playlist pages kept; staggered startup; transient poll errors kept off the panel |
| 1.7 | `PlayPauseIconColor` control |
| 1.8 | Play/pause glyph defaults to black (white disc) |
| 1.9 | Shuffle/Repeat glyphs Spotify green when active, white when off; `ActiveIconColor` control; shuffle optimistic hold |
