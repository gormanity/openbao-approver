# Contributing

Start with the [demo and tests](README.md). Keep changes focused and include a regression test. Use synthetic requests and disposable servers. Never automate a real human approval.

For UI changes, check light and dark appearances, increased contrast, keyboard navigation and accessibility labels. Include screenshots with synthetic data. Summarize the macOS and Swift versions used, tests run and any checks omitted.

Keep local configuration, build products and signing materials outside commits. Follow [the private reporting guidance](SECURITY.md) for security issues.

## Public source checks

Run `python3 -B scripts/check-public.py` with Gitleaks 8.30.1 on PATH to scan staged files before committing. Pass a commit to check its tree. Add private identifiers to the untracked file returned by `git rev-parse --git-path private-terms`, one literal per line. The scan flags personal addresses, local paths, network addresses and signing identifiers. Review the diff and outgoing history manually as well, especially screenshots and commit messages.
