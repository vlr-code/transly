<p align="center">
  <img src="docs/hero.png" alt="Transly — select, hit ⌥C ×2, translated" width="100%">
</p>

# Transly

> Press ⌘C twice. See the translation. Replace it back where you copied from.

A free, open-source macOS menu-bar translator powered by local large language
models (MLX on Apple Silicon). Hit `⌘C` twice on any selected text — a
floating, DeepL-style panel appears over whatever you're working in, shows
the translation, and offers to paste it back in place of the original.

**Free · Apple Silicon · macOS 14+ · 99 languages · 100 % on-device**

No cloud API. No account. No telemetry. Selections never leave your Mac.

## Download

<p align="center">
  <a href="https://github.com/vlr-code/transly/releases/latest/download/Transly.zip">
    <img src="https://img.shields.io/github/v/release/vlr-code/transly?label=Download%20Transly&style=for-the-badge&logo=apple&color=orange" alt="Download latest Transly">
  </a>
</p>

A signed, notarized build. Prefer to compile it yourself? See
[Building from source](#building-from-source) below.

### Installing

1. Unzip the download.
2. Drag **Transly.app** into `/Applications`.
3. Double-click to launch.

On first launch:

- Onboarding walks you through granting **Accessibility** permission (needed
  for the global double-⌘C watcher), picks a translation model under your
  Mac's RAM budget, and points you at the menu-bar icon.
- Models live in `~/Documents/huggingface/models/`. The recommended starting
  point on a 16 GB Mac is **Qwen 2.5 7B Instruct (4-bit, ~4.2 GB)** — smaller
  variants miss idiom and switch scripts on short input.

## Highlights

- **Double-⌘C trigger** — copy anywhere twice; the panel appears next to your
  cursor with the translation.
- **Live translate window** — also openable from the menu bar; edit the
  source on the fly, the translation refreshes as you type.
- **Alternatives popover** — select a word in the result, get 4–6
  context-aware synonyms (filters out morphological variants, dictionary
  padding, and the original word).
- **Swap languages** in one click — arrow between the language pills flips
  source / target and re-translates.
- **Replace selection** — push the translation back into the app you copied
  from (synthesised ⌘V), in DeepL fashion.
- **Live model catalog** — curated picks plus everything matching
  `mlx-community` on HuggingFace; one-click download, switch, delete.
- **Local-only** — MLX runs the model on your GPU. No outbound traffic
  except when you ask to download a new model from HuggingFace (or
  `hf-mirror.com` if HF is unreliable on your network).
- **Pure AppKit**, no SwiftUI dependencies.

## Project layout

```
transly/
├── transly.xcodeproj/
├── transly/                          main app target sources
│   ├── App/                          AppDelegate, TranslationCoordinator,
│   │                                 TranslationWindowController,
│   │                                 TranslationHUDView, alternatives popover
│   ├── MenuBar/                      NSStatusItem + menu
│   ├── Hotkey/                       KeyCombo + Carbon RegisterEventHotKey
│   ├── Onboarding/                   First-run window (permission + model)
│   ├── Permissions/                  Accessibility check / open System Settings
│   ├── Settings/                     UserDefaults wrapper, Settings window
│   │                                 (inline model catalog, font size,
│   │                                  mirror picker, hotkey recorder)
│   ├── Translation/                  Engine protocol, MLX implementation,
│   │                                 prompt templates, ModelManager (cache),
│   │                                 ModelDownloader (HubApi snapshot),
│   │                                 ModelCatalogService (HF API + curated)
│   ├── Design/                       DesignTokens, BrandButton
│   ├── Assets.xcassets/
│   └── transly.entitlements          (sandbox-off direct distribution)
└── README.md
```

## Building from source

### Prerequisites

- macOS 14 (Sonoma) or newer
- Apple Silicon Mac (8 GB RAM minimum; 16 GB+ strongly recommended)
- Xcode 16+

### Steps

```bash
# 1. Open in Xcode
open transly.xcodeproj

# 2. Set your own signing team:
#    • Project → target transly → Signing & Capabilities
#    • Team: pick your Apple Developer team
#    • Bundle Identifier: change `com.mydear.transly` to something
#      registered to your team (e.g. `com.yourname.transly`)

# 3. Build & run. The first time you translate, the chosen model is
#    pulled from HuggingFace into ~/Documents/huggingface/models/.
```

Or from the command line:

```bash
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer \
  xcodebuild -project transly.xcodeproj \
             -scheme transly -configuration Release build

open "$(find ~/Library/Developer/Xcode/DerivedData -name transly.app -type d | head -1)"
```

## How it works (one-paragraph version)

`TranslationCoordinator` owns the long-lived components. On a double-⌘C
trigger (detected by a passive `CGEventTap` listener), the clipboard's
current contents are passed to `MLXTranslationEngine`, which runs the
selected Qwen/Gemma/Llama model via [mlx-swift-examples](https://github.com/ml-explore/mlx-swift-examples)
locally on the GPU. The result is rendered in the `TranslationHUDView`
panel — same component for the floating popup and the bigger Translate
window — and (optionally) pasted back into the source app via a synthesised
⌘V. Alternatives are produced by re-prompting the same model with the
selected phrase, the surrounding sentence, and the full translation as
context; results pass through a strict parser that rejects morphological
variants of the original.

## Configuration

Open Settings from the menu-bar icon → ⚙️ Settings… Everything is
configurable without restart.

### Models

Inline list of every translation-capable `mlx-community/*-Instruct-4bit`
model HuggingFace currently exposes, with the curated picks pinned to
the top. Each row shows a quality grade (★★★ … ★★★★★), speed tier
(Instant / Fast / Balanced / Heavy / Slow), and recommended RAM. The
"Recommended" pill points at the highest-quality model that comfortably
fits your Mac. Buttons: Download → Use → Delete.

### Triggers

- **Translate on double ⌘C** — main trigger. Watches global key events
  through a passive `CGEventTap` (Accessibility permission required).
- **Translate on manual hotkey** — optional Carbon `RegisterEventHotKey`
  for cases where double-⌘C clashes with another app's behaviour. Bindable
  to either a regular key combo (`⌥⌘T`) or a modifier-only key (Fn,
  right ⌥, …).

### Translation

- **Download mirror** — switch between `huggingface.co` and `hf-mirror.com`
  when your network has trouble with the main host.
- **Target language** — 16 popular languages plus auto-detect for source.
- **Popup source** — read from the clipboard (the natural double-⌘C flow)
  or grab the current selection by synthesising a ⌘C first.

## Caveats

- **Translation quality scales with model size.** Anything below 7B
  parameters tends to hallucinate on short inputs, switch scripts (Russian
  → Korean / Chinese), or pad single words with surrounding context. The
  in-app filters catch most of that, but the cleanest fix is to use a
  bigger model.
- **MLX cache** — we cap the Metal-buffer pool at 256 MB and clear after
  each generation, so the resident set stays flat after the model itself
  is loaded. If you see steady RAM growth, please file an issue.
- **First-run download** is large (1–8 GB depending on model). Plan
  accordingly on a metered connection.

## Acknowledgements

- [MLX](https://github.com/ml-explore/mlx) and
  [mlx-swift-examples](https://github.com/ml-explore/mlx-swift-examples)
  by Apple — the on-device inference engine.
- [swift-transformers](https://github.com/huggingface/swift-transformers)
  by HuggingFace — model fetch + tokenisation.
- Design language and several core components (HotkeyManager, BrandButton,
  PermissionsChecker, DesignTokens) borrowed from
  [Dictly](https://github.com/vlr-code/dictly), my menu-bar dictation app.

## Contributors

Huge thanks to everyone who's sent a PR, opened an issue, or just tried
Transly and reported back.

<a href="https://github.com/vlr-code/transly/graphs/contributors">
  <img src="https://contrib.rocks/image?repo=vlr-code/transly" alt="Contributors" />
</a>

## License

MIT — see [LICENSE](LICENSE).
