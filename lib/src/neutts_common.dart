import 'dart:typed_data';

/// Error thrown when a NeuTTS call fails. [message] carries the native
/// `neutts_last_error()` text where available.
class NeuTtsException implements Exception {
  NeuTtsException(this.status, this.message);
  final int status;
  final String message;
  @override
  String toString() => 'NeuTtsException(status=$status): $message';
}

/// Progress callback for web downloads: [fraction] is the 0..1
/// progress of the single file named by [label] (never an aggregate
/// across files, so a per-file progress bar only moves forward; a
/// whole-file retry restarts that file's fraction from 0).
typedef NeuTtsDownloadProgress = void Function(double fraction, String label);

/// One spoken word and when it is heard, in seconds from the start of
/// the utterance. [text] is the word as spoken (numbers/dates are read
/// out, so "$5" becomes "five", "dollars").
class WordTiming {
  const WordTiming(this.text, this.start, this.end);
  final String text;
  final double start;
  final double end;
  @override
  String toString() => 'WordTiming($text, $start, $end)';
}

/// Whole-utterance synthesis result with per-word timings.
class SynthesisResult {
  const SynthesisResult(this.pcm, this.words);
  final Float32List pcm;
  final List<WordTiming> words;
}

/// Warning bits returned by voice cloning (upstream NEUTTS_VOICE_WARN_*).
/// The voice is created either way; bits say what may be off about the
/// recording.
abstract final class VoiceCloneWarning {
  static const int short = 1 << 0; // under 3 s of speech
  static const int long = 1 << 1; // over 15 s: every request slower
  static const int edgeNoise = 1 << 2; // sound before/after the speech
  static const int timing = 1 << 3; // word times may be off
  static const int transcript = 1 << 4; // transcript may not match
  static const int noisy = 1 << 5; // steady background noise
  static const int phone = 1 << 6; // phone-call quality
  static const int echo = 1 << 7;

  static List<String> describe(int warnings) => [
        if (warnings & short != 0) 'recording under 3 s of speech',
        if (warnings & long != 0) 'recording over 15 s of speech',
        if (warnings & edgeNoise != 0) 'possible noise at the edges',
        if (warnings & timing != 0) 'word timings may be off',
        if (warnings & transcript != 0) 'transcript may not match audio',
        if (warnings & noisy != 0) 'steady background noise',
        if (warnings & phone != 0) 'phone-call audio quality',
        if (warnings & echo != 0) 'echo in the recording',
      ];
}
