#pragma once
#ifdef __cplusplus
extern "C" {
#endif

// The prefix at prefix_path (Documents/wine), ready for a session: made from
// the bundled template if it's new, and what each session renews. Before the
// wineserver starts, and before anything else reads or writes its registry.
void madeira_seed_prefix_if_needed(const char *prefix_path);

// wineboot got through in a session on it: it's this app's Wine's prefix now.
void madeira_prefix_was_set_up(const char *prefix_path);

// Japanese locale: on for this session (the game's setting, or madeira.cfg's).
int madeira_japanese_locale(void);

#ifdef __cplusplus
}
#endif
