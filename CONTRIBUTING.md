# Contributing

Contributions to Madeira are accepted under **GPL-3.0-or-later**. By submitting
a change you certify that you wrote it or otherwise have the right to submit it
under that licence, per the
[Developer Certificate of Origin](https://developercertificate.org/), and you
sign off your commits:

    git commit -s

Each submodule fork carries its own `LICENSE-MADEIRA.md` and `CONTRIBUTING.md`.
Do not remove or alter upstream copyright or licence notices in any of them.

Changes intended for an upstream project should be sent to that project against
its own tree, under its own licence. Note that FEX-Emu's contribution policy
prohibits AI-generated code. Madeira's forks contain a lot of AI-assisted work, so
please **do not send changes from these forks upstream** to FEX-Emu, and check
each upstream project's contribution policy before proposing anything to it.

## How your work is credited

- A pull request that fits is merged as it is, with a merge commit, so your
  commits keep your name.
- When a larger change goes in through another pull request, your commits are
  cherry-picked with you as the author.
- When a small fix is rewritten or goes in with other changes, that commit gets
  a `Co-authored-by:` line with the name and address from your own commit.
- You are also added to `CREDITS.md`, with the pull request's number.

If something of yours is missing, open an issue or comment on the pull request.

## Additional permission for Apple's Metal Shader Converter

Madeira links with Apple's proprietary Metal Shader Converter library and
Apple system frameworks. Contributions to this repository are accepted under
GPL-3.0-or-later **with the Madeira Converter Exception, version 1** (the
additional permission in `LICENSE-EXCEPTION.md`, prepared 2026-09-16 and
adopted on 2026-09-24, before any public push), so that the combination
can be conveyed. By submitting a contribution you
agree that your contribution carries that additional permission too.
