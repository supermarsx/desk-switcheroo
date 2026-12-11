# Desk Switcheroo package feed

Project-local Chocolatey V3 source (Chocolatey 2.x) and a WinGet local manifest:
<https://supermarsx.github.io/desk-switcheroo/package-feed/>.

Regenerate from the latest public stable GitHub release, using no token:

```sh
python3 packaging/feed/publish.py
python3 -m unittest discover -s packaging/feed
python3 packaging/feed/publish.py --check
node --test packaging/feed/worker.test.mjs
git add docs/package-feed
git commit -m "Refresh Desk Switcheroo package feed [skip release]"
git push
```

This project uses GitHub Pages' existing `main:/docs` branch publishing. The normal
maintainer push deploys both the existing documentation and the static feed. A
GitHub Actions `GITHUB_TOKEN` push does not reliably trigger branch-source Pages
builds, so this workflow verifies publishing but does not auto-commit refreshes.
No registry publication, registry API key, or Pages settings change is required.

The static WinGet manifest is installable locally. Optional `worker.mjs` implements
the WinGet REST protocol against this one project catalog and can be deployed
separately by the owner (e.g. Cloudflare Workers using `wrangler.toml`). After
deployment, validate the actual endpoint with `winget source add NAME URL --type
Microsoft.Rest` and `winget search --source NAME --id Mariana.DeskSwitcheroo --exact`.
A Workers endpoint is not deployed by this workflow.
