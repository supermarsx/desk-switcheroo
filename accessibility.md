# Accessibility

Desk Switcheroo's accessibility work focuses on **visual comfort**: reducing glare and sudden brightness changes, and keeping controls readable without turning everything up to full brightness. This is a statement of scope, not a claim of full accessibility or conformance to a standard.

## What you can adjust today

- **Theme:** In **Settings → Display**, try **Dark**, **Darker**, or **Midnight** for lower-luminance backgrounds. Restart the app to apply a theme change. The darkest theme isn't always the most readable for you.
- **Widget opacity:** If wallpaper or taskbar content makes text hard to read, try a more opaque widget. Lower opacity isn't necessarily dimmer; the background can show through.
- **Accents and fades:** Choose a less intense per-desktop accent, or turn the accents off. If visual transitions are uncomfortable, use **Settings → Animations** to turn fades off or adjust individual surfaces.

See [Coloring & Theming](docs/guides/coloring.md) and the [settings reference](docs/configuration/ini-reference.md) for the controls and their limits.

## What to report

If a panel is unusually bright in a dark theme, a desktop switch produces a sharp brightness jump, or a label disappears against its background, [open an issue](https://github.com/supermarsx/desk-switcheroo/issues/new). Include the app version, Windows version, theme, affected surface, and relevant opacity or animation settings. If it matters, note whether HDR was on. A cropped screenshot is helpful but optional; don't include private windows or information. You don't need to explain or disclose a medical condition.

For visual contributions, check both a dark and a light theme. Check a translucent widget over light and dark backgrounds, keep text and focus markers distinct, and avoid bright flashes or relying on color alone to convey state. Describe what you checked in the pull request. See [Contributing](contributing.md) for the rest of the workflow.
