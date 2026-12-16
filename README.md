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
  `.github/prices.ps1` reads the new sales about every half hour and keeps the result in `prices.json` on the
  branch `prices`.
- **Cases and crates:** typed from EXBO's announcements on Steam.

The game, its names and its pictures belong to EXBO.
