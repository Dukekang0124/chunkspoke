// R-2：听力缓存 dev/prod 环境隔离的五项行为测试。
//
// 证据口径：
// - 注入的目录不是随手写的临时目录，而是由真实判据
//   `resolveListeningCacheDir(base, AppEnv.dev/prod)` 算出来的；
// - 判据一致性用例在默认 prod 进程与 `--dart-define=APP_ENV=dev` 进程各跑一次，
//   作为跨进程佐证（AppEnvConfig.env 是编译期常量，单进程无法同时取两种值）；
// - 旧缓存兼容直接复用旧目录名 `listening_audio` 下已生成的 index.json + WAV。
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'package:chunkspoke_flutter/models/listening_article.dart';
import 'package:chunkspoke_flutter/services/app_env.dart';
import 'package:chunkspoke_flutter/services/listening_audio.dart';
import 'package:chunkspoke_flutter/services/wav_codec.dart';

/// 最小可播放音色：产物是真实可解析的 WAV，记录高清通道调用次数。
class _Voice implements ListeningVoice {
  _Voice({this.hdMs = 1000});

  final int hdMs;
  int hdCalls = 0;

  @override
  bool get preferHd => true;

  @override
  String get fileExtension => 'wav';

  @override
  String get voiceKey => 'hd:iso-test';

  @override
  String get systemVoiceKey => 'sys:engine|voice|en-US';

  @override
  Future<bool> synthesizeToFile(String text, String fullPath,
      {required bool hd, required double rate}) async {
    if (hd) hdCalls++;
    const hz = 8000;
    final ms = hd ? hdMs : 400;
    await writeWavFile(File(fullPath), Float32List(hz * ms ~/ 1000), hz);
    return true;
  }
}

ListeningArticle _article(String id, List<String> texts) => ListeningArticle(
      id: id,
      title: id,
      scene: 'test',
      sceneLabel: '测试场景',
      summaryCN: '',
      updatedAt: '',
      audioUrl: '',
      collectLimit: 8,
      sentences: [
        for (var i = 0; i < texts.length; i++)
          ListeningSentence(
            id: '${id}_s$i',
            text: texts[i],
            meaningCN: '',
            chunks: const [],
          ),
      ],
    );

List<File> _wavs(String dir) {
  final d = Directory(dir);
  if (!d.existsSync()) return <File>[];
  return d.listSync().whereType<File>().where((f) => f.path.endsWith('.wav')).toList();
}

void main() {
  late Directory base;
  late String prodDir;
  late String devDir;

  setUp(() async {
    base = await Directory.systemTemp.createTemp('cs_cache_iso');
    prodDir = resolveListeningCacheDir(base.path, AppEnv.prod);
    devDir = resolveListeningCacheDir(base.path, AppEnv.dev);
  });

  tearDown(() async {
    if (await base.exists()) await base.delete(recursive: true);
  });

  ListeningAudioPipeline pipelineFor(AppEnv env) => ListeningAudioPipeline(
        cacheDir: () async => Directory(resolveListeningCacheDir(base.path, env)),
        clock: () => DateTime(2026, 10, 23, 9),
      );

  group('判据一致性（跨进程佐证）', () {
    test('目录名派生与 AppEnvConfig.listeningCacheDirName 一致', () {
      expect(resolveListeningCacheDirName(AppEnv.prod), 'listening_audio');
      expect(resolveListeningCacheDirName(AppEnv.dev), 'listening_audio_dev');
      expect(resolveListeningCacheDirName(AppEnv.prod),
          isNot(resolveListeningCacheDirName(AppEnv.dev)));
      // 这条在默认 prod 进程与 --dart-define=APP_ENV=dev 进程都应成立。
      expect(AppEnvConfig.listeningCacheDirName,
          resolveListeningCacheDirName(AppEnvConfig.env));
      expect(p.basename(prodDir), 'listening_audio');
      expect(p.basename(devDir), 'listening_audio_dev');
      expect(prodDir, isNot(devDir));
    });
  });

  group('测试 1/2：Dev 与 Prod 写入隔离', () {
    test('① Dev 环境写入自己的缓存目录', () async {
      final voice = _Voice();
      final plan = await pipelineFor(AppEnv.dev)
          .prepare(_article('L01', ['Hello there.']), voice);

      expect(plan.source, ListeningAudioSource.hd);
      expect(voice.hdCalls, 1);
      expect(_wavs(devDir), hasLength(1));
      expect(_wavs(prodDir), isEmpty, reason: 'dev 不得写入正式缓存目录');
      expect(p.dirname(plan.sentences.single.path!), devDir);
      expect(File(plan.sentences.single.path!).existsSync(), isTrue);
    });

    test('② Prod 环境继续使用正式缓存目录', () async {
      final voice = _Voice();
      final plan = await pipelineFor(AppEnv.prod)
          .prepare(_article('L01', ['Hello there.']), voice);

      expect(plan.source, ListeningAudioSource.hd);
      expect(_wavs(prodDir), hasLength(1));
      expect(p.basename(prodDir), 'listening_audio');
      expect(_wavs(devDir), isEmpty, reason: 'prod 不得写入 dev 缓存目录');
      expect(p.dirname(plan.sentences.single.path!), prodDir);
    });
  });

  group('测试 3：相互隔离', () {
    test('③ Dev 不读 Prod 缓存、Prod 不读 Dev 缓存，且互不清理', () async {
      final article = _article('L01', ['Hello there.']);

      final prodVoice = _Voice();
      await pipelineFor(AppEnv.prod).prepare(article, prodVoice);
      final prodWav = _wavs(prodDir).single.path;
      expect(prodVoice.hdCalls, 1);

      // dev 首次跑同一篇：必须重新合成，不能命中 prod 的缓存。
      final devVoice = _Voice();
      final devPlan = await pipelineFor(AppEnv.dev).prepare(article, devVoice);
      expect(devVoice.hdCalls, 1, reason: 'dev 没有复用 prod 缓存');
      expect(devPlan.reused, 0);
      expect(_wavs(devDir), hasLength(1));
      expect(p.dirname(devPlan.sentences.single.path!), devDir);
      expect(File(prodWav).existsSync(), isTrue,
          reason: 'dev 的 prepare/_pruneOrphans 不得清理 prod 缓存');

      // prod 再跑一次：只应复用自己的缓存，不受 dev 目录影响。
      final prodVoice2 = _Voice();
      final prodPlan2 = await pipelineFor(AppEnv.prod).prepare(article, prodVoice2);
      expect(prodVoice2.hdCalls, 0, reason: 'prod 命中自己的缓存');
      expect(prodPlan2.reused, 1);
      expect(_wavs(prodDir), hasLength(1));
      expect(_wavs(devDir), hasLength(1), reason: 'prod 不得删除 dev 缓存');
    });
  });

  group('测试 4：旧正式缓存兼容', () {
    test('④ 升级后原有 listening_audio 缓存仍可读取，不清空不迁移', () async {
      final article = _article('L01', ['Hello there.']);
      // 升级前：旧规则目录名就是 listening_audio，用旧管线生成缓存与 index.json。
      final oldDir = p.join(base.path, 'listening_audio');
      expect(oldDir, prodDir, reason: 'prod 目录名不变是兼容的根本');
      final oldVoice = _Voice();
      final oldPlan = await ListeningAudioPipeline(
        cacheDir: () async => Directory(oldDir),
        clock: () => DateTime(2026, 10, 23, 9),
      ).prepare(article, oldVoice);
      final oldWavPath = oldPlan.sentences.single.path!;
      final indexBefore =
          jsonDecode(await File(p.join(oldDir, 'index.json')).readAsString())
              as Map<String, dynamic>;

      // 升级后：重新构造管线（新代码 + 环境判据）读同一目录。
      final upgradedVoice = _Voice();
      final upgraded = await pipelineFor(AppEnv.prod).prepare(article, upgradedVoice);
      expect(upgradedVoice.hdCalls, 0, reason: '旧缓存命中，不重新合成');
      expect(upgraded.reused, 1);
      expect(upgraded.sentences.single.path, oldWavPath);
      expect(File(oldWavPath).existsSync(), isTrue,
          reason: '未清空、未迁移用户原有缓存');

      final indexAfter =
          jsonDecode(await File(p.join(oldDir, 'index.json')).readAsString())
              as Map<String, dynamic>;
      expect(indexAfter['version'], indexBefore['version'],
          reason: '索引 schema 未变');
      expect((indexAfter['articles'] as Map).containsKey('L01'), isTrue);
      expect(Directory(devDir).existsSync(), isFalse,
          reason: '读取旧正式缓存不会额外创建 dev 目录');
    });
  });

  group('测试 5：prepare 与播放流程', () {
    test('⑤ 缓存目录变化不破坏 prepare 时间轴与播放所需数据', () async {
      final voice = _Voice(hdMs: 1200);
      final plan = await pipelineFor(AppEnv.prod).prepare(
        _article('L01', ['Hello there.', 'This is a longer sentence.']),
        voice,
      );

      expect(plan.source, ListeningAudioSource.hd);
      expect(plan.precise, isTrue);
      expect(plan.synthesized, 2);
      expect(plan.reused, 0);
      expect(plan.sentences.length, 2);
      expect(plan.items.length, 2);
      expect(plan.totalMs, 2400);
      expect(plan.sentences[0].startMs, 0);
      expect(plan.sentences[0].endMs, 1200);
      expect(plan.sentences[1].startMs, 1200);
      expect(plan.sentences[1].endMs, 2400);
      for (final s in plan.sentences) {
        expect(s.path, isNotNull);
        expect(File(s.path!).existsSync(), isTrue);
        expect(p.dirname(s.path!), prodDir);
      }
      // 播放序列的 path 必须与句级时间轴的 path 一致。
      expect(plan.items.map((e) => e.path).toList(),
          plan.sentences.map((s) => s.path).toList());
      expect(_wavs(prodDir), hasLength(2));
      expect(_wavs(devDir), isEmpty);
    });
  });
}
