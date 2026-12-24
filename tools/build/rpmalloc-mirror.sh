# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
#
# Source this before any `git submodule update` that reaches FEX/External/rpmalloc.
# (engine review E368, marker ml-erE368)
#
# FEX pins rpmalloc at f7f3e0bd735c565f3a3e3ad0e47b42ea99c61798 (SOURCE-INFO.txt), a
# commit that no branch of willfaust/rpmalloc contains (its `ios-madeira` branch stops at
# 2dc128f, which still has the spinning allocator lock and 16 MB spans). An unreferenced
# commit can be dropped by GitHub at any time, and then a fresh checkout fails or the
# corresponding source for the shipped IPA is gone. The same commit, with its full
# history, is kept on camhoc/Madeira branch fix/rpmalloc-madeira-0.2.180 (rpmalloc by
# Ryan Houdek / mjansson, iOS work by Will Faust; credit stays with them). This sends
# fetches of willfaust/rpmalloc there instead. Git still checks out the exact SHA the FEX
# tree pins, so the source is the same; only where it is fetched from changes.
#
# Off switch: MADEIRA_RPMALLOC_MIRROR=0 fetches from willfaust/rpmalloc as before.
if [ "${MADEIRA_RPMALLOC_MIRROR:-1}" != 0 ]; then
    _n="${GIT_CONFIG_COUNT:-0}"
    export "GIT_CONFIG_KEY_${_n}=url.https://github.com/camhoc/Madeira.git.insteadOf"
    export "GIT_CONFIG_VALUE_${_n}=https://github.com/willfaust/rpmalloc.git"
    export GIT_CONFIG_COUNT=$((_n + 1))
    unset _n
fi
