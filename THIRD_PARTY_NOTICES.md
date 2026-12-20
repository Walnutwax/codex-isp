# Third-party notices

## Codex ISP

Original launcher scripts, templates, and documentation in this repository are licensed under the [MIT license](LICENSE), copyright © 2026 Codex ISP contributors.

## Mihomo

Mihomo is a separate proxy core maintained by MetaCubeX and its contributors. Codex ISP starts the core as a separate process and communicates with it over a local loopback proxy (`127.0.0.1`).

- Project: [MetaCubeX/mihomo](https://github.com/MetaCubeX/mihomo)
- Pinned version: [v1.19.34](https://github.com/MetaCubeX/mihomo/releases/tag/v1.19.34)
- Corresponding source tree: [v1.19.34 source](https://github.com/MetaCubeX/mihomo/tree/v1.19.34)
- Source archive: [v1.19.34 tar.gz](https://github.com/MetaCubeX/mihomo/archive/refs/tags/v1.19.34.tar.gz)
- License: [GNU General Public License, version 3](https://github.com/MetaCubeX/mihomo/blob/v1.19.34/LICENSE)

No Mihomo executable is committed to this repository. On first use, `setup.ps1` retrieves the appropriate official Windows release asset (`amd64-compatible` or `arm64`), checks it against the SHA-256 digest pinned in source, and installs it under the user's `%LOCALAPPDATA%\CodexISP\bin\` directory.

This repository's MIT license does not apply to Mihomo or alter its GPLv3 license. If you redistribute Mihomo, you must satisfy the applicable GPLv3 license requirements.

## OpenAI Codex and Microsoft Windows

The official OpenAI Codex application is installed separately and is not distributed by this project. OpenAI, Codex, ChatGPT, Windows, and other product names are the property of their respective owners. This project is not affiliated with or endorsed by those owners.

The launcher uses built-in Windows PowerShell and .NET system assemblies supplied by Microsoft. These are governed by their respective terms and are not relicensed by this repository.
