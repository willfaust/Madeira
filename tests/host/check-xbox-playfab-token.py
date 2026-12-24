#!/usr/bin/env python3
"""xbox-playfab-token: which service name an Xbox game's token request is made for, and what reaches the log.
Compiles the real functions from build/xodus-ios/src/lib.rs with rustc; skipped without it."""
from pathlib import Path
import os
import shutil
import subprocess
import tempfile

src = (Path(__file__).resolve().parents[2] / 'build/xodus-ios/src/lib.rs').read_text()


def function(sig):
    start = src.index(sig)
    return src[start:src.index('\n}\n', start) + 3]


assert src.count('relying_party_for_url(url)') == 1 and 'log_token_request(url, rp, "ok")' in src
if not shutil.which('rustc'):
    print('SKIP: no rustc')
    raise SystemExit(0)
main = '\n'.join(function(f'fn {n}(') for n in ('relying_party_for_url', 'xbox_service_rp_on', 'host_for_log')) + r'''
fn main() {
    let on = std::env::var("MADEIRA_XBOX_SERVICE_RP").as_deref() != Ok("0");
    let x = "http://xboxlive.com";
    for (url, rp) in [
        ("https://1A2B3.playfabapi.com/Client/LoginWithXbox", if on { "http://playfab.xboxlive.com/" } else { x }),
        ("https://playfabapi.com/", if on { "http://playfab.xboxlive.com/" } else { x }),
        ("https://api.minecraftservices.com/a", if on { "rp://api.minecraftservices.com/" } else { x }),
        ("https://collections.mp.microsoft.com/v9", "http://licensing.xboxlive.com"),
        ("https://profile.xboxlive.com/users/me", x),
    ] {
        assert_eq!(relying_party_for_url(url), rp, "{url}");
    }
    assert_eq!(host_for_log("https://name:secret@Host.example.com:443/users/123?t=9"), "Host.example.com");
    assert_eq!(host_for_log("host.example.com/x"), "host.example.com");
    assert_eq!(host_for_log(""), "");
}
'''
with tempfile.TemporaryDirectory() as tmp:
    rs, exe = os.path.join(tmp, 't.rs'), os.path.join(tmp, 't')
    Path(rs).write_text(main)
    subprocess.run(['rustc', '--edition', '2024', '-o', exe, rs], check=True)
    for value in (None, '1', '0'):
        env = {k: v for k, v in os.environ.items() if k != 'MADEIRA_XBOX_SERVICE_RP'}
        if value is not None:
            env['MADEIRA_XBOX_SERVICE_RP'] = value
        subprocess.run([exe], check=True, env=env)
print("PASS: PlayFab and Minecraft's service get a token made for them, 0 = as before; the log line holds the server name only")
