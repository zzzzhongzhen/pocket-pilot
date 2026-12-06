import 'dart:async';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../models/local_model_info.dart';

typedef DownloadProgressCallback = void Function(int receivedBytes, int totalBytes);

/// 离线 GGUF 模型下载与本地存储管理（支持 HTTP Range 断点续传）：
/// 1. 存入 `ApplicationSupportDirectory/models/`，避免被系统当临时缓存清理；
/// 2. 下载先写 `.part` 临时文件，完整落盘后原子重命名为 `.gguf`，防止半残文件损坏模型；
/// 3. 网络中断报错时**保留 `.part`**，再次下载自动带 `Range: bytes=<offset>-` 断点续传；
/// 4. 仅在用户主动取消或删除时清理 `.part`。
class ModelDownloadService {
  ModelDownloadService({
    Future<Directory> Function()? baseDirProvider,
    http.Client Function()? clientFactory,
  }) : _baseDirProvider = baseDirProvider ?? getApplicationSupportDirectory,
       _clientFactory = clientFactory ?? http.Client.new;

  final Future<Directory> Function() _baseDirProvider;
  final http.Client Function() _clientFactory;
  final Map<String, http.Client> _activeClients = {};
  final Set<String> _cancelledIds = {};

  Future<Directory> _modelsDir() async {
    final base = await _baseDirProvider();
    final dir = Directory(p.join(base.path, 'models'));
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    return dir;
  }

  Future<File> _modelFile(LocalModelSpec spec) async {
    final dir = await _modelsDir();
    return File(p.join(dir.path, spec.fileName));
  }

  Future<File> _partFile(LocalModelSpec spec) async {
    final target = await _modelFile(spec);
    return File('${target.path}.part');
  }

  /// 检查某模型是否已完整下载到本地，已存在则返回路径与文件字节数。
  Future<({String path, int sizeBytes})?> inspectLocalModel(LocalModelSpec spec) async {
    final file = await _modelFile(spec);
    if (!await file.exists()) return null;
    final length = await file.length();
    if (length <= 0) return null;
    return (path: file.path, sizeBytes: length);
  }

  /// 检查是否存在未下完的 `.part` 断点文件，返回已下载字节数。
  Future<int> inspectPartialBytes(LocalModelSpec spec) async {
    final part = await _partFile(spec);
    if (!await part.exists()) return 0;
    return part.length();
  }

  /// 流式下载模型到本地沙盒（支持 HTTP Range 断点续传），完成后原子重命名并返回最终路径。
  Future<String> downloadModel(
    LocalModelSpec spec, {
    required DownloadProgressCallback onProgress,
  }) async {
    // 清理可能残留的旧连接（不删除 .part，保留断点）
    _activeClients.remove(spec.id)?.close();
    _cancelledIds.remove(spec.id);

    final targetFile = await _modelFile(spec);
    final partFile = await _partFile(spec);
    var existingBytes = await partFile.exists() ? await partFile.length() : 0;

    final client = _clientFactory();
    _activeClients[spec.id] = client;
    IOSink? sink;

    try {
      final request = http.Request('GET', Uri.parse(spec.downloadUrl));
      if (existingBytes > 0) {
        request.headers['Range'] = 'bytes=$existingBytes-';
      }

      var response = await client.send(request);

      // 416 Range Not Satisfiable：说明本地 .part 长度越界或异常，清零重下一次
      if (response.statusCode == 416 && existingBytes > 0) {
        await response.stream.drain<void>();
        if (await partFile.exists()) {
          await partFile.delete();
        }
        existingBytes = 0;
        final retryReq = http.Request('GET', Uri.parse(spec.downloadUrl));
        response = await client.send(retryReq);
      }

      if (response.statusCode != 200 && response.statusCode != 206) {
        throw HttpException('下载失败，HTTP 状态码 ${response.statusCode}');
      }

      final isResuming = response.statusCode == 206 && existingBytes > 0;
      if (!isResuming) {
        // 服务端不支持 Range（返回 200），安全降级为从头覆写
        existingBytes = 0;
      }

      final contentLength = response.contentLength;
      final totalBytes = contentLength != null && contentLength > 0
          ? existingBytes + contentLength
          : spec.estimatedBytes;

      var receivedBytes = existingBytes;
      if (receivedBytes > 0) {
        onProgress(receivedBytes, totalBytes);
      }

      sink = partFile.openWrite(
        mode: isResuming ? FileMode.append : FileMode.write,
      );

      await for (final chunk in response.stream) {
        sink.add(chunk);
        receivedBytes += chunk.length;
        onProgress(receivedBytes, totalBytes);
      }

      await sink.flush();
      await sink.close();
      sink = null;

      if (await targetFile.exists()) {
        await targetFile.delete();
      }
      await partFile.rename(targetFile.path);
      return targetFile.path;
    } catch (_) {
      await sink?.flush();
      await sink?.close();
      // 仅当用户主动取消时才删 .part；网络异常保留 .part 供下次断点续传
      if (_cancelledIds.contains(spec.id) && await partFile.exists()) {
        await partFile.delete();
      }
      rethrow;
    } finally {
      _activeClients.remove(spec.id);
      _cancelledIds.remove(spec.id);
      client.close();
    }
  }

  /// 主动取消下载（关闭连接并清理 .part 断点文件）。
  Future<void> cancelDownload(String modelId, {LocalModelSpec? spec}) async {
    _cancelledIds.add(modelId);
    final client = _activeClients.remove(modelId);
    client?.close();
    if (spec != null) {
      final part = await _partFile(spec);
      if (await part.exists()) {
        await part.delete();
      }
    }
  }

  /// 删除已下载的模型及任何 `.part` 残留，释放磁盘空间。
  Future<void> deleteModel(LocalModelSpec spec) async {
    await cancelDownload(spec.id, spec: spec);
    final targetFile = await _modelFile(spec);
    if (await targetFile.exists()) {
      await targetFile.delete();
    }
  }
}
