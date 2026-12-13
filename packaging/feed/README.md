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

The **Docs and package feed** Actions workflow assembles the existing Jekyll
docs and a fresh catalog in one artifact. It and **Refresh Scoop manifest**
run automatically only after a stable GitHub release is published. The main
release job calls them after uploading the assets; manually published stable
releases trigger them directly. Neither runs on a timer or after ordinary CI.
Both still support manual runs from main for recovery. Actions uses its
built-in token for release metadata; public asset downloads are unchanged. With Pages set to **Deploy from a branch**, the workflow
only builds the artifact; use the manual refresh above for the live source.
To turn on automatic deployment, inspect the artifact first, then select
**GitHub Actions** as the Pages source and run **Docs and package feed** from
main. The URL and package IDs stay the same. No registry API key is required.
If the new build cannot be deployed, switch Pages back to `main:/docs`.

The static WinGet manifest is installable locally. Optional `worker.mjs` implements
the WinGet REST protocol against this one project catalog and can be deployed
separately by the owner (e.g. Cloudflare Workers using `wrangler.toml`). After
deployment, validate the actual endpoint with `winget source add NAME URL --type
Microsoft.Rest` and `winget search --source NAME --id Mariana.DeskSwitcheroo --exact`.
A Workers endpoint is not deployed by this workflow.
