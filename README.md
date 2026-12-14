# RoomTwin (`3d-scanner`)

Active human-in-the-loop residential & furniture physical digital twin system targeting **iPhone 16 Pro** (iOS 26.0+) with a cross-platform **Swift 6 + Metal + C++20** core engine shared with macOS (Apple Silicon).

## Repository Tooling & Formatting

This repository uses automated CI and formatters configured via `scripts/setup-ci.mjs`:

- **Markdown / JSON / YAML**: Prettier (`prettier.config.mjs`) + `markdownlint-cli2` (`.markdownlint-cli2.jsonc`) via `pnpm`
- **Swift 6**: Apple `swift-format` (`.swift-format`) + SwiftLint (`.swiftlint.yml`)
- **C++20 & Metal shaders**: `clang-format` (`.clang-format`)
- **GitHub Actions & Shell**: `actionlint`, `shfmt`, and `shellcheck`

Run formatting or checks locally:

```bash
pnpm install
./scripts/format.sh        # format Markdown/JSON/YAML, Swift, and C++/Metal
./scripts/format.sh check  # verify formatting and Markdown lint
```

## Local Signing (Free Personal Apple Developer Account)

RoomTwin is local-first and requires no paid-only Apple entitlements. Personal signing settings live in `Config/LocalSigning.xcconfig` (gitignored) and are never committed.

## Governance

Pull requests targeting `master` are squash-merged and verified by the `codex/github-review-gate` v2 workflow.
