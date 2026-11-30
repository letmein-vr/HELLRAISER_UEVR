Offline tools for the Hellraiser manual reload learner (scripts/hellraiser/reload_learn.lua), 2026-11-30.
Run from the Hellraiser-Win64-Shipping folder with the HUD Tool Lua:
  "../0. HUD Tool/tools/lua.exe" data/dev/reload_learn_offline/run.lua scripts <dump.json> [...]
      prints what the learner makes of recorded reloads (no files written)
  "../0. HUD Tool/tools/lua.exe" data/dev/reload_learn_offline/relearn.lua scripts data/hr_manual_reload_auto.json <dumps...>
      re-learns those guns from the dumps and REWRITES data/hr_manual_reload_auto.json (reset scripts after)
Dumps (data/hr_reload_frames_<key>_<tactical|empty>.json) are written while DUMP_FRAMES = true in scripts/reload_analyzer.lua.
relearn.lua reads the JSON decoder out of run.lua - keep both in the same folder.
