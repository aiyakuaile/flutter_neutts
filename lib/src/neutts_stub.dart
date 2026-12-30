import 'dart:typed_data';

import 'neutts_common.dart';

/// Fallback for platforms with neither dart:io nor JS interop.
class NeuTts {
  static const int sampleRate = 24000;
  bool get threaded => false;
  static String get version => throw UnsupportedError('unsupported platform');
  static Future<String> bundledDataDir() =>
      throw UnsupportedError('unsupported platform');
  static NeuTts open(
          {required String backbonePath,
          required String decoderPath,
          String? dataDir,
          int nThreads = 0}) =>
      throw UnsupportedError('unsupported platform');
  static Future<NeuTts> openAsync(
          {required String backbonePath,
          required String decoderPath,
          String? dataDir,
          int nThreads = 0}) =>
      throw UnsupportedError('unsupported platform');
  static Future<NeuTts> openWeb(
          {String? backboneUrl,
          Uint8List? backboneBytes,
          String? decoderUrl,
          Uint8List? decoderBytes,
          String? wasmBaseUrl,
          NeuTtsDownloadProgress? onProgress}) =>
      throw UnsupportedError('unsupported platform');
  bool supportsLanguage(String language) =>
      throw UnsupportedError('unsupported platform');
  Future<bool> supportsLanguageAsync(String language) =>
      throw UnsupportedError('unsupported platform');
  void voiceOpen(
          {required String name,
          required String voicePath,
          required String transcript,
          required String language}) =>
      throw UnsupportedError('unsupported platform');
  Future<void> voiceOpenAsync(
          {required String name,
          required String voicePath,
          required String transcript,
          required String language}) =>
      throw UnsupportedError('unsupported platform');
  Future<void> voiceOpenWeb(
          {required String name,
          String? voiceUrl,
          Uint8List? voiceBytes,
          required String transcript,
          required String language,
          NeuTtsDownloadProgress? onProgress}) =>
      throw UnsupportedError('unsupported platform');
  static Future<void> cacheWebFile(String url,
          {NeuTtsDownloadProgress? onProgress}) =>
      throw UnsupportedError('unsupported platform');
  Float32List synthesize(String text,
          {required String voice, required String language, int seed = 0}) =>
      throw UnsupportedError('unsupported platform');
  Future<Float32List> synthesizeAsync(String text,
          {required String voice, required String language, int seed = 0}) =>
      throw UnsupportedError('unsupported platform');
  Stream<Float32List> synthesizeStream(String text,
          {required String voicePath,
          required String voiceTranscript,
          required String language,
          int seed = 0}) =>
      throw UnsupportedError('unsupported platform');
  Stream<Float32List> synthesizeStreamByVoice(String text,
          {required String voice, required String language, int seed = 0}) =>
      throw UnsupportedError('unsupported platform');
  int createVoice(
          {required String name,
          required String encoderPath,
          required Float32List samples,
          required int sampleRate,
          required String transcript,
          required String language,
          required String outVoicePath}) =>
      throw UnsupportedError('unsupported platform');
  Future<int> createVoiceAsync(
          {required String name,
          required String encoderPath,
          required Float32List samples,
          required int sampleRate,
          required String transcript,
          required String language,
          required String outVoicePath}) =>
      throw UnsupportedError('unsupported platform');
  Future<({int warnings, Uint8List voiceBytes})> createVoiceWeb(
          {required String name,
          String? encoderUrl,
          Uint8List? encoderBytes,
          required Float32List samples,
          required int sampleRate,
          required String transcript,
          required String language,
          NeuTtsDownloadProgress? onProgress}) =>
      throw UnsupportedError('unsupported platform');
  SynthesisResult synthesizeWithWords(String text,
          {required String voice, required String language, int seed = 0}) =>
      throw UnsupportedError('unsupported platform');
  Future<SynthesisResult> synthesizeWithWordsAsync(String text,
          {required String voice, required String language, int seed = 0}) =>
      throw UnsupportedError('unsupported platform');
  Stream<Float32List> synthesizeStreamWithWords(String text,
          {required String voice,
          required String language,
          int seed = 0,
          required void Function(WordTiming) onWord}) =>
      throw UnsupportedError('unsupported platform');
  void close() {}
}
