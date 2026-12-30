# Changelog

## 0.3.0

- Web engine now includes voice cloning and word timings
  (`createVoiceWeb`, `synthesizeWithWordsAsync`,
  `synthesizeStreamWithWords` work on web, not just native).
- Synthesis never blocks the UI: native async APIs
  (`NeuTts.openAsync`, `voiceOpenAsync`, `synthesizeAsync`,
  `synthesizeStreamByVoice`, `synthesizeWithWordsAsync`,
  `createVoiceAsync`) run on a dedicated worker isolate; on web the
  WASM engine runs in a Web Worker (main-thread fallback only when
  Workers are unavailable). Cancelling a stream stops synthesis.
- Example: dedicated per-file Downloads page (own progress, size and
  purpose per file; voices on demand, encoder separate), byte-range
  resume with host fallback and SHA256 verification on native, demo
  home page separate from downloads.
- Web downloads use the original huggingface.co URLs, no mirrors;
  engine files come from the GitHub Pages mirror (CORS-enabled).
- Packaging fixes: Android prebuilt library/data no longer silently
  missing from the APK (CI verifies example builds on all platforms),
  Windows/Linux fail loudly when `neutts-data` is missing, Apple
  re-downloads a deleted prebuilt instead of trusting a stale marker,
  Windows-generated data manifests use POSIX paths.

## 0.2.0

- Web WASM engine (single- and multi-threaded builds), voice cloning
  and word timings on native, full demo example app.

## 0.1.0

- Initial release: FFI plugin with prebuilt native libraries for
  Android, iOS, macOS, Windows and Linux, downloaded at build time
  with SHA256 verification.
