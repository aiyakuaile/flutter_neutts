// Shared model/voice definitions for the example (all platforms).

/// Per-file download progress. [fraction] is this file's own 0..1
/// (never a multi-file aggregate); [note] explains non-obvious states
/// such as resuming, switching source, or verifying, so the row can
/// show why the bar is holding instead of silently jumping around.
class DlProgress {
  const DlProgress(this.fraction, [this.note]);
  final double fraction;
  final String? note;
}

typedef DlProgressCallback = void Function(DlProgress progress);

/// A download that exhausted every source/attempt. [attempts] lists
/// each source and why it failed, so the UI can show an actionable
/// summary instead of a raw socket error.
class DownloadFailure implements Exception {
  DownloadFailure(this.fileName, this.attempts);
  final String fileName;
  final List<String> attempts;
  @override
  String toString() => '下载 $fileName 失败（共尝试 ${attempts.length} 次）：\n'
      '${attempts.join('\n')}\n'
      '请检查网络后点重试；已下载的部分会保留并断点续传。';
}

class RemoteFile {
  const RemoteFile(this.remotePath, this.localName, this.sha256, this.bytes);
  final String remotePath;
  final String localName;
  final String sha256;
  final int bytes;
}

/// Community ungated mirror (byte-identical to the gated upstream repo).
/// Native: hf-mirror first for mainland-China networks, official host
/// as fallback; swap the order if you are elsewhere.
const mirrorHosts = ['https://hf-mirror.com', 'https://huggingface.co'];

/// Web: official host only. hf-mirror sends no CORS headers (its
/// redirect has no Access-Control-Allow-Origin), so browsers block the
/// download; huggingface.co and its CDN do send them.
const webMirrorHosts = ['https://huggingface.co'];

/// ModelScope mirror of the three GGUF files (backbone/decoder/encoder,
/// SHA256 identical to the pinned digests below; no voice .mtv files,
/// voices still come from the HF mirror). Fast in mainland China.
/// Note: large-file responses were observed without
/// Access-Control-Allow-Origin, so web tries ModelScope first and
/// falls back to huggingface.co if the browser blocks it.
const modelScopeBase =
    'https://modelscope.cn/models/oddmeta/neutts-mini-1-q8-0/resolve/master';

String? modelScopeUrl(RemoteFile f) =>
    f.localName.endsWith('.gguf') ? '$modelScopeBase/${f.localName}' : null;
const mirrorRepo = 'Kiyowwu/neuvoice-models';

const modelFiles = [
  RemoteFile(
      'core/neutts-backbone-q8_0.gguf',
      'neutts-backbone-q8_0.gguf',
      '03385d49ed39ff33cb560cb996b4d687c2bd504d9f9cc4bc1e829ee6deb7c119',
      54083840),
  RemoteFile(
      'core/neutts-decoder-q8_0.gguf',
      'neutts-decoder-q8_0.gguf',
      '3d08dd4dc9ba827b15aa14dc6e3f84bf5fee78d72f4e70ceb204090025bdc72d',
      24452704),
];

/// Built-in voices available on the mirror, with the transcript of each
/// voice recording (from upstream `voices.json`). A voice speaks best in
/// its own language but can read other languages.
class VoiceDef {
  const VoiceDef(
      this.name, this.language, this.transcript, this.sha256, this.bytes);
  final String name;
  final String language;
  final String transcript;
  final String sha256;

  /// .mtv size on the mirror (for download progress totals).
  final int bytes;
}

const voiceDefs = [
  VoiceDef(
      'wei',
      'zh',
      '原子如此微小,以至于这句话末尾的句号处可以',
      'cc5b07399c4ed3b24f3c9be91e3d8d4f5c045bae2b9ea690cff7417f5181c1f8',
      88508),
  VoiceDef(
      'mei',
      'zh',
      '薄墙不可能长时间抵抗得住一次坚决的',
      'e590e90b3300548838bf66dbe6608e39f7bdaa089818bafce715e20631640819',
      92596),
  VoiceDef(
      'hao',
      'zh',
      '土耳其三面环海：西面是爱琴海，北面是黑海',
      'e1fb0ef28716c666ef4045e305dd881201281306b2199ef347f812a3a5d45b00',
      98748),
  VoiceDef(
      'amelia',
      'en',
      'It is part of the National Underground Railroad Network',
      '70269ae8443989c559e65ff56c9d2e30bc9dd5f64bd411f4cc375f782011a48e',
      88376),
  VoiceDef(
      'camille',
      'fr',
      'Il peut être tiré en fil fin, qui peut être tordu',
      '40803ece455a4b124c60212cee381cecb121b52a790bd5ebd4b898ee49b962a0',
      80180),
  VoiceDef(
      'haruka',
      'ja',
      'この共鳴では、磁場と電波の作用で',
      'a36b4389780693d10860b75aa97248b5e6412c4f551c194b96542c496ab1165d',
      96592),
  VoiceDef(
      'minji',
      'ko',
      '잠수함은 물밑에서 움직이도록 설계된 배이며,',
      '1a80ca5b32a7c29dd18b892be07ab21c6abacbcdab50291b67402de67fdfa1b7',
      90376),
];

/// Voice-cloning encoder (~49 MB), only needed to create a voice;
/// speaking with a cloned .mtv does not need it.
const encoderFile = RemoteFile(
    'encoder/neutts-voice-encoder-q8_0.gguf',
    'neutts-voice-encoder-q8_0.gguf',
    '716fae94ff76eabd4dca162e6b07f37f4c8b020478bf67ee84dc0b7f9a7a4f08',
    49207712);

const languageCodes = ['zh', 'en', 'fr', 'de', 'es', 'pt', 'it', 'ko', 'ja'];
