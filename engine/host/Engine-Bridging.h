// The engine's C side, for Swift (included by app/Madeira/Madeira-Bridging-Header.h).
#pragma once
#include "channel/channel_file.h"
#include "fs/host_fs.h"
#include "ui/host_ui.h"
#include "audio/host_audio.h"
#include "net/net_host.h"
#include "../translator/translator.h"
#include "../../build/madeira_redact.h"

// Direct3D's calls from the guest, one channel each guest thread (dxmt/src/winemetal/wasm/wmt_app.c)
int32_t wmt_app_serve(const uint8_t *req, uint32_t len, uint8_t *resp, uint32_t cap);
