# Rule 5 read-through: MetalVulkan 14.0 (outside code, BOR1NG). Does not block.
- Licence: MetalVulkan repository AGPL-3.0 (MARK AGPL: post full source for any build carrying it; his OK Dec 16 for AGPL fixes).
  MoltenVK Apache-2.0, SPIRV-Cross Apache-2.0. Texts copied by build.sh to app/Madeira/licenses. Credit BOR1NG in every new file.
- Safety (grep of the 4.6 MB MoltenVK diff for network, sockets, exec, spawn): none. File I/O: its pipeline/binary-archive cache
  under MVK_CONFIG_PIPELINE_CACHE_PATH or $HOME/Library/Caches/MoltenVK (app container on iOS): grows with play (their note: ~8
  files the first hour, 2 per hour after), quarantined after a crash. MVK_CONFIG_PIPELINE_CACHE_PATH=0 turns it off.
- Conflicts: duplicate ObjC class/categories with stock MoltenVK (see README). Exports the same vk* names as libMoltenVK; loaded by
  dlopen path only, so no symbol clash. No change to default sessions.
