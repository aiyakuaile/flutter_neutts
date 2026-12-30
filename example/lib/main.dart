// Minimal example: expects model files already downloaded into the app
// documents directory under neutts/ (see README for mirror URLs).
import 'dart:io';

// ignore: deprecated_member_use -- material_ui split not in older Flutter
import 'package:flutter/material.dart';
import 'package:flutter_neutts/flutter_neutts.dart';
import 'package:path_provider/path_provider.dart';

void main() => runApp(const MaterialApp(home: HomePage()));

class HomePage extends StatefulWidget {
  const HomePage({super.key});
  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  String _status = 'idle';

  Future<void> _speak() async {
    setState(() => _status = 'synthesizing...');
    try {
      final docs = await getApplicationDocumentsDirectory();
      final dir = '${docs.path}/neutts';
      final tts = NeuTts.open(
        backbonePath: '$dir/neutts-backbone-q8_0.gguf',
        decoderPath: '$dir/neutts-decoder-q8_0.gguf',
        dataDir: await NeuTts.bundledDataDir(),
      );
      tts.voiceOpen(
        name: 'lin',
        voicePath: '$dir/voices/lin.mtv',
        transcript: File('$dir/voices/lin.txt').readAsStringSync().trim(),
        language: 'zh',
      );
      final pcm =
          tts.synthesize('你好，我是 V仔。', voice: 'lin', language: 'zh');
      tts.close();
      setState(() => _status =
          'got ${pcm.length} samples (${(pcm.length / NeuTts.sampleRate).toStringAsFixed(2)}s)');
    } catch (e) {
      setState(() => _status = 'error: $e');
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('flutter_neutts example')),
      body: Center(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          Text(_status),
          const SizedBox(height: 16),
          FilledButton(onPressed: _speak, child: const Text('Synthesize')),
        ]),
      ),
    );
  }
}
