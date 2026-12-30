# FormGridViewer

- Requirements: `local-docs/requirements.md` (the customer's brief, do not rewrite; the Russian original is
  `local-docs/requirements.original.ru.md`). Limits and decisions: `local-docs/analysis.md`.
- Everything in the project is always in English: the interface of both apps, errors, permission requests, code comments,
  documentation and the web page.
- The product is for any sport: no terms or assumptions of a single sport (arrow, shot, release) in the interface or logic.
  The brief was written for archery, which is only the first example. A take is `Take` in the interface, `Shot` in code and files.
- Build and test commands: `README.md`.
- The ring buffer holds only compressed frames. Decoded, 30 s × 3 cameras take about 17 GB.
- Cameras are lined up by capture time with clock correction, not by packet arrival time.
- Logic without UI or camera lives in `Packages/FormGridCore` and is covered by tests.
- New dependencies only after approval. Do not copy code from GPL projects or projects without a license.
- File formats: `local-docs/formats.md`. When you change fields, change the document and `version`.
- Do not add training videos or signing material (certificates, profiles, Team ID) to the repository.
- Distribution: the Mac app is a notarized `.pkg` in GitHub Releases, also through Homebrew and its own update check, without the App Store
  (Developer ID); the iPhone camera comes from the App Store.
- A new function of the Mac app gets its MCP tool too: `AgentTool.all` and `AgentHost.run`.
- Website: `docs/`, GitHub Pages serves it from `main`. Promise only what the app already does.
- `local-docs/` is kept only on this Mac and is not in git: do not add it with `-f`, do not link to it from `README.md` or `docs/`.
  A fresh clone does not have it.
