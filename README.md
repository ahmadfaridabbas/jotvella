# Jotvella

A personal knowledge-base / note-taking app for **macOS** (iOS planned). Notes, at home.

Jotvella organizes your thinking into a familiar hierarchy — notebook → section → page — with pages that hold text, tables and pictures together. It is a clean-room design built from scratch using public Apple frameworks and the openly published Microsoft OneNote file-format specifications. **No code, assets, or UI are copied from any existing product.**

**[Website & download →](https://ahmadfaridabbas.github.io/jotvella/)**

macOS 13+ · Apple Silicon

---

## Features

- Hierarchical notebooks (notebook → section → page)
- Pages that mix rich text, tables, code blocks and pictures; pictures can be dragged anywhere
- Headings, lists, checklists, highlights, tags and links between pages
- Local storage: notes are plain files on your Mac and nothing is uploaded
- OneNote import from `.one` section files (text, tables and pictures; not formatting, ink or attachments)
- Search across titles, text, tables and tags, and find in page
- Backup and restore: one-file library backups (File menu), plus an automatic daily backup that keeps the last seven

### Planned, not available yet

Per-section encryption, iCloud sync, drawings, file attachments, section groups, indexed search and an iOS version. **Notes are currently stored unencrypted**, so rely on FileVault to protect sensitive content.

## Tech stack

| Layer | Technology |
|---|---|
| UI | SwiftUI + AppKit |
| Text editing | `NSTextView` (TextKit), saved as RTF |
| Storage | One `.jotpkg` folder per notebook, with JSON section files and pictures |
| Search | In-memory text match |
| OneNote import | Bundled Rust helper using onenote.rs |

## Building

Requires Xcode / Swift toolchain (Swift 5.9+) and, to rebuild the OneNote importer, a Rust toolchain.

```sh
# Build and run via SwiftPM
make run

# Assemble a double-clickable Jotvella.app
make app
open Jotvella.app
```

`swift build` alone bundles the prebuilt Rust OneNote importer committed at
`Sources/Jotvella/Resources/jotvella-one-importer`. Run `make importer` to rebuild
it from `Tools/OneNoteImporter`.

## Download

Grab the latest built `Jotvella.app` from the [Releases](https://github.com/ahmadfaridabbas/jotvella/releases) page.

> This build is locally signed and not Apple-notarized. macOS may ask you to approve it in **System Settings → Privacy & Security**.

## Project layout

```
Sources/Jotvella/        Swift app source (SwiftUI)
Tools/OneNoteImporter/   Rust OneNote importer (uses onenote.rs, MPL-2.0)
Packaging/Info.plist     App bundle metadata
Assets/                  App icon (iconset + 1024px PNG)
Local Data/              Local exports; excluded from version control
Makefile                 Build orchestration
docs/                    GitHub Pages website
```

## Third-party

The OneNote importer vendors [onenote.rs](https://github.com/msiemens/onenote.rs)
under the MPL-2.0 license. See [`ThirdPartyLicenses/`](ThirdPartyLicenses/).

## License

Jotvella is released under the [MIT License](LICENSE). © 2026 Ahmad Farid Abbas.

The bundled OneNote importer is a separate component under the MPL-2.0 license
(see [Third-party](#third-party) above); it is not covered by the MIT License.

---

*Jotvella is a clean-room design reference and implementation. The name and
`.jotpkg` / `.jottoc` / `.jotdoc` extensions are provisional.*
