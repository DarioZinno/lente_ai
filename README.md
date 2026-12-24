# Lente AI

*[Versione italiana, con la guida completa](README.it.md)*

A Flutter app for the [Brilliant Labs Frame](https://brilliant.xyz) smart glasses: take a photo with
the glasses, send it to an LLM (Gemini or Claude) and read the answer on the lens, in short blocks
you scroll by tapping the frame.

Built-in prompts describe a scene, or summarize, transcribe, translate and explain a document.

## Features

- **Tap controls:** taps are counted on the glasses, with a dot on the lens for each one detected
- **Document capture:** burst shots are aligned and merged, two sensor areas are joined into a full
  page, then the image is straightened, cleaned up and enlarged on the phone
- **Reference PDFs:** answers can be based on PDFs you load, with the source cited
- **Photo archive:** photos, questions and answers are stored in the app's private folder
- **Firmware update:** the glasses can be updated from the app
- **Simulator mode:** works without the glasses, using on-screen tap buttons and phone photos

## How it works

| Part | Role |
|---|---|
| `assets/frame_app.lua` | runs on the glasses: taps, camera, display |
| `lib/lens_controller.dart` | gesture state machine |
| `lib/photo_processing.dart` | burst merging, page stitching, document clean-up |
| `lib/lens_renderer.dart` | draws the text and splits it into blocks |
| `lib/llm_client.dart` | Gemini and Claude API calls |
| `codemagic.yaml` | cloud build of the unsigned iOS app |

The glasses have about 100 KB of memory for the Lua app, its libraries and the displayed page, so
image processing and text rendering happen on the phone.

## Setup

You need an iPhone and your own Gemini or Claude API key. Build the app with the `ios-sidestore`
workflow on Codemagic, install the `.ipa` with SideStore, then paste the key in the settings.
Step-by-step instructions are in the [Italian README](README.it.md).

## Privacy

API keys are stored in the phone's secure storage. Photos, and any active reference PDFs, are sent to
the LLM provider you choose. Ask before photographing people or their documents, and follow the rules
of the place you are in.

## Status and license

Personal project, version 0.1, not affiliated with Brilliant Labs. Original code is released under the
[MIT license](LICENSE); see [third-party notices](THIRD_PARTY_NOTICES.md) for the bundled firmware.
