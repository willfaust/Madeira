// SPDX-License-Identifier: GPL-3.0-or-later
// Madeira hardware-TSO probe (fix folder tso-probe). See MadeiraTsoProbe.c.
#pragma once
#include <stddef.h>
// Runs the probe once. Writes one line per step into buf and also into <docs_dir>/tso-probe.txt
// (each line flushed to disk before the next step, so a kill still leaves the last step on disk).
// Returns the number of failed steps. Takes about 2-4 s (litmus loops); call it off the main thread.
int madeira_tso_probe(const char *docs_dir, char *buf, size_t len);
