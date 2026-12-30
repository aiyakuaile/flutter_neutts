// Hand-written FFI bindings for the NeuTTS C API (runtime/include/neutts.h,
// upstream neuphonic/neutts v2.1.0, commit dfd1c3c).
import 'dart:ffi';

import 'package:ffi/ffi.dart';

final class NeuttsOptions extends Struct {
  @Int()
  external int nThreads;
  external Pointer<Utf8> dataDir;
  @Int()
  external int neuralEngine;
  @Int()
  external int telemetry;
  @Array(4)
  external Array<Int> reserved;
}

typedef NeuttsAudioCallbackNative = Int Function(
    Pointer<Float> samples, Size nSamples, Pointer<Void> user);

typedef _VersionNative = Pointer<Utf8> Function();
typedef _LastErrorNative = Pointer<Utf8> Function();
typedef _OptionsDefaultNative = NeuttsOptions Function();
typedef _ModelOpenNative = Int Function(Pointer<Utf8> backbone,
    Pointer<Utf8> decoder, Pointer<NeuttsOptions> options, Pointer<Pointer<Void>> outModel);
typedef _ModelCloseNative = Void Function(Pointer<Void> model);
typedef _SupportsLanguageNative = Int Function(
    Pointer<Void> model, Pointer<Utf8> language);
typedef _VoiceOpenNative = Int Function(Pointer<Void> model,
    Pointer<Utf8> voicePath, Pointer<Utf8> transcript, Pointer<Utf8> language,
    Pointer<Pointer<Void>> outVoice);
typedef _VoiceCloseNative = Void Function(Pointer<Void> voice);
typedef _SynthesizeNative = Int Function(Pointer<Void> model,
    Pointer<Void> voice, Pointer<Utf8> text, Pointer<Utf8> language,
    Uint64 seed, Pointer<Pointer<Void>> outAudio);
typedef _SynthesizeStreamNative = Int Function(
    Pointer<Void> model,
    Pointer<Void> voice,
    Pointer<Utf8> text,
    Pointer<Utf8> language,
    Uint64 seed,
    Pointer<NativeFunction<NeuttsAudioCallbackNative>> onAudio,
    Pointer<Void> user,
    Pointer<Pointer<Void>> outAudio);
typedef _AudioSamplesNative = Pointer<Float> Function(
    Pointer<Void> audio, Pointer<Size> outNSamples);
typedef _AudioFreeNative = Void Function(Pointer<Void> audio);

class NeuttsBindings {
  NeuttsBindings(DynamicLibrary lib)
      : version = lib.lookupFunction<_VersionNative, Pointer<Utf8> Function()>(
            'neutts_version'),
        lastError = lib.lookupFunction<_LastErrorNative,
            Pointer<Utf8> Function()>('neutts_last_error'),
        optionsDefault = lib.lookupFunction<_OptionsDefaultNative,
            NeuttsOptions Function()>('neutts_options_default'),
        modelOpen = lib.lookupFunction<
            _ModelOpenNative,
            int Function(Pointer<Utf8>, Pointer<Utf8>, Pointer<NeuttsOptions>,
                Pointer<Pointer<Void>>)>('neutts_model_open'),
        modelClose = lib.lookupFunction<_ModelCloseNative,
            void Function(Pointer<Void>)>('neutts_model_close'),
        supportsLanguage = lib.lookupFunction<_SupportsLanguageNative,
            int Function(Pointer<Void>, Pointer<Utf8>)>(
            'neutts_supports_language'),
        voiceOpen = lib.lookupFunction<
            _VoiceOpenNative,
            int Function(Pointer<Void>, Pointer<Utf8>, Pointer<Utf8>,
                Pointer<Utf8>, Pointer<Pointer<Void>>)>('neutts_voice_open'),
        voiceClose = lib.lookupFunction<_VoiceCloseNative,
            void Function(Pointer<Void>)>('neutts_voice_close'),
        synthesize = lib.lookupFunction<
            _SynthesizeNative,
            int Function(Pointer<Void>, Pointer<Void>, Pointer<Utf8>,
                Pointer<Utf8>, int, Pointer<Pointer<Void>>)>('neutts_synthesize'),
        synthesizeStream = lib.lookupFunction<
            _SynthesizeStreamNative,
            int Function(
                Pointer<Void>,
                Pointer<Void>,
                Pointer<Utf8>,
                Pointer<Utf8>,
                int,
                Pointer<NativeFunction<NeuttsAudioCallbackNative>>,
                Pointer<Void>,
                Pointer<Pointer<Void>>)>('neutts_synthesize_stream'),
        audioSamples = lib.lookupFunction<_AudioSamplesNative,
            Pointer<Float> Function(Pointer<Void>, Pointer<Size>)>(
            'neutts_audio_samples'),
        audioFree = lib.lookupFunction<_AudioFreeNative,
            void Function(Pointer<Void>)>('neutts_audio_free');

  final Pointer<Utf8> Function() version;
  final Pointer<Utf8> Function() lastError;
  final NeuttsOptions Function() optionsDefault;
  final int Function(Pointer<Utf8>, Pointer<Utf8>, Pointer<NeuttsOptions>,
      Pointer<Pointer<Void>>) modelOpen;
  final void Function(Pointer<Void>) modelClose;
  final int Function(Pointer<Void>, Pointer<Utf8>) supportsLanguage;
  final int Function(Pointer<Void>, Pointer<Utf8>, Pointer<Utf8>, Pointer<Utf8>,
      Pointer<Pointer<Void>>) voiceOpen;
  final void Function(Pointer<Void>) voiceClose;
  final int Function(Pointer<Void>, Pointer<Void>, Pointer<Utf8>, Pointer<Utf8>,
      int, Pointer<Pointer<Void>>) synthesize;
  final int Function(
      Pointer<Void>,
      Pointer<Void>,
      Pointer<Utf8>,
      Pointer<Utf8>,
      int,
      Pointer<NativeFunction<NeuttsAudioCallbackNative>>,
      Pointer<Void>,
      Pointer<Pointer<Void>>) synthesizeStream;
  final Pointer<Float> Function(Pointer<Void>, Pointer<Size>) audioSamples;
  final void Function(Pointer<Void>) audioFree;
}
