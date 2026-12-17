# Stalzone Matter DB

A fan-made item database, Workshop and build planner for STALZONE (EU).
Unofficial: not made by, endorsed by or affiliated with EXBO.

## Where the data comes from

- **Items, icons, barter, crafting, achievements:** EXBO's official public database,
  https://github.com/EXBO-Studio/stalcraft-database, licensed under the Apache License 2.0
  (see `LICENSE-game-data.txt`). Changed here: the files were combined, shortened and renamed, and some
  values, such as artefact grades and upgrade levels, are calculated from them.
- **EU auction prices:** sales from EXBO's official API, https://eapi.stalzone.com, and the public archive
  https://github.com/mzmrk/stalzone-market-history. They remain subject to EXBO's rights and API terms.
  `.github/prices.ps1` reads the new sales about every hour and keeps the result on the branch `prices`: `prices.json`
  (artefacts), `market.json` (all other items, read in turns), `history/` (the typical price of each item per day) and
  `emission.json` (the times of the emissions on the EU server). While the Emission page is open, a small Cloudflare
  Worker asks the same API once a minute whether one is running.
- **News:** `.github/news.ps1` reads EXBO's official posts from Steam's public news API and the newest videos from
  YouTube's public feed. Only the title, date, first lines, a link and a small picture are kept, in `news.json` and `pics/`
  on the branch `news`; the full posts stay on Steam and YouTube.
- **Cases and crates:** typed from EXBO's announcements on Steam.

The game, its names and its pictures belong to EXBO.
