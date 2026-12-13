# Contributing to Desk Switcheroo

This is a maintainer-led project. Bug reports, docs fixes, translations, and focused patches are welcome. The project creator, [@supermarsx](https://github.com/supermarsx), has final say on direction and what merges. A working patch isn't necessarily a change the project wants to carry. You're always free to fork under the [MIT license](license.md).

## Start with the problem

- **Found a bug?** Check [existing issues](https://github.com/supermarsx/desk-switcheroo/issues) first. Include the app version, Windows version, install method, steps, and what you expected versus what happened. Strip personal information from screenshots and logs. For security issues, follow the [security policy](SECURITY.md) instead.
- **Small fix?** Open a focused pull request against `main`. No issue required for a typo or similarly small correction.
- **Bigger change?** Open an issue before writing the patch, especially for new features, UI redesigns, dependencies, broad refactors, or changes to installers and updates. Explain the problem and the smallest change that would solve it. An open issue isn't an approval or a delivery promise.

## Before opening a pull request

1. Keep one change per PR. Match existing style and leave unrelated formatting alone.
2. Explain why the change is useful, what it touches, and how you checked it. Include a screenshot for visible changes and a regression test for behavior changes where practical.
3. For AutoIt changes, follow [Building from Source](docs/reference/building.md) and run `pwsh scripts/test.ps1` and `pwsh scripts/lint.ps1` on x64 Windows. If you couldn't run a check, say which one and why.
4. Don't include generated releases, credentials, personal logs, or unrelated dependency updates. Submit only material you have the right to contribute under the project's [MIT license](license.md).

Review is about correctness, fit, and maintenance cost, not who submitted the patch. The maintainer can ask for changes, defer, or close a PR. Keep interactions in line with the [code of conduct](CODE_OF_CONDUCT.md).
