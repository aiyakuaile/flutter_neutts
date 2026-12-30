# flutter_neutts example

Demo app exercising every `flutter_neutts` feature: model download with
progress and SHA256 verification, voice/language selection,
whole-utterance and streaming synthesis, word-timing highlight, and
voice cloning from a microphone recording.

```bash
flutter run            # Android, iOS, macOS, Windows, Linux
flutter run -d chrome  # Web (microphone needs HTTPS or localhost)
```

Microphone permission entries are already declared for Android
(`RECORD_AUDIO`), iOS and macOS (usage description + audio-input
entitlement). The app asks for permission when you first tap Record;
if denied, enable microphone access in system settings and retry.
See the repository README for details.
