// Web stub: the example's web path downloads via NeuTts.openWeb and the
// browser Cache API instead of files (see main.dart).
import 'dart:typed_data';

import 'package:flutter_neutts/flutter_neutts.dart';

import 'model_defs.dart';

class ExampleFiles {
  String? modelDir;
  Future<void> init() async {}
  List<RemoteFile> get allFiles => modelFiles;
  Future<bool> checkModel() async => false;
  Future<bool> checkFile(RemoteFile f) async => false;
  Future<void> downloadOne(
          RemoteFile f, void Function(double progress) onProgress) =>
      throw UnsupportedError('web downloads via openWeb/voiceOpenWeb');
  Future<void> download(
          void Function(double? progress, String label) onProgress) =>
      throw UnsupportedError('web downloads via openWeb');
  Future<NeuTts> openTts() => throw UnsupportedError('web uses openWeb');
  Future<void> openVoice(NeuTts tts, VoiceDef voice) =>
      throw UnsupportedError('web uses voiceOpenWeb');
  Future<Float32List> synthWhole(
          VoiceDef voice, String language, String text) =>
      throw UnsupportedError('web uses synthesizeAsync');
  Future<bool> checkEncoder() async => false;
  Future<void> downloadEncoder(
          void Function(double? progress, String label) onProgress) =>
      throw UnsupportedError('web downloads via createVoiceWeb');
  String get clonedVoicePath => '';
  Future<int> cloneVoice({
    required Float32List samples,
    required int sampleRate,
    required String transcript,
    required String language,
  }) =>
      throw UnsupportedError('web uses createVoiceWeb');
  Future<SynthesisResult> synthWithWords({
    required String voiceName,
    required String voicePath,
    required String voiceTranscript,
    required String language,
    required String text,
  }) =>
      throw UnsupportedError('web uses synthesizeWithWordsAsync');
}
