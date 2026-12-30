/// Error thrown when a NeuTTS call fails. [message] carries the native
/// `neutts_last_error()` text where available.
class NeuTtsException implements Exception {
  NeuTtsException(this.status, this.message);
  final int status;
  final String message;
  @override
  String toString() => 'NeuTtsException(status=$status): $message';
}

/// Progress callback for web downloads: [fraction] is 0..1 across all
/// files being fetched, [label] names the current file.
typedef NeuTtsDownloadProgress = void Function(double fraction, String label);
