/// 推理模式（设置页端云开关）。
enum InferenceMode {
  /// M1 已有：优先走云端 FastAPI SSE。
  cloudFirst,

  /// M2 新增：强制仅本地端侧模型，绝不发云端请求。
  localOnly,

  /// M3 预留：端云智能自动路由。
  auto,
}

enum ModelDownloadStatus {
  notDownloaded,
  downloading,
  ready,
  error,
}

enum LocalModelKind {
  chat,
  embedding,
}

/// 预置的端侧 GGUF 量化模型描述。
class LocalModelSpec {
  const LocalModelSpec({
    required this.id,
    required this.displayName,
    required this.fileName,
    required this.downloadUrl,
    required this.estimatedBytes,
    required this.nCtx,
    required this.badge,
    required this.description,
    this.kind = LocalModelKind.chat,
    this.isRecommended = false,
  });

  final String id;
  final String displayName;
  final String fileName;
  final String downloadUrl;
  final int estimatedBytes;
  final int nCtx;
  final String badge;
  final String description;
  final LocalModelKind kind;
  final bool isRecommended;

  String get formattedSize {
    if (estimatedBytes < 100 * 1024 * 1024) {
      final mb = estimatedBytes / (1024 * 1024);
      return '${mb.toStringAsFixed(1)} MB';
    }
    final gb = estimatedBytes / (1024 * 1024 * 1024);
    return '${gb.toStringAsFixed(2)} GB';
  }
}

/// M2/M3.5 内置端侧 GGUF 模型目录：两档中文对话模型 + 1 档超轻中文神经 Embedding 模型。
class LocalModelCatalog {
  const LocalModelCatalog._();

  static const LocalModelSpec qwen25_1_5b = LocalModelSpec(
    id: 'qwen2.5-1.5b-q4',
    displayName: 'Qwen2.5 1.5B (Q4_K_M)',
    fileName: 'qwen2.5-1.5b-instruct-q4_k_m.gguf',
    downloadUrl:
        'https://modelscope.cn/models/Qwen/Qwen2.5-1.5B-Instruct-GGUF/resolve/master/qwen2.5-1.5b-instruct-q4_k_m.gguf',
    estimatedBytes: 1117320736, // 精确 1.04 GB
    nCtx: 2048,
    badge: '轻量推荐',
    description: '约 1.04 GB，内存占用 ~1.4 GB，6GB/8GB 机型稳跑且首字极快。',
    kind: LocalModelKind.chat,
    isRecommended: true,
  );

  static const LocalModelSpec qwen25_3b = LocalModelSpec(
    id: 'qwen2.5-3b-q4',
    displayName: 'Qwen2.5 3B (Q4_K_M)',
    fileName: 'qwen2.5-3b-instruct-q4_k_m.gguf',
    downloadUrl:
        'https://modelscope.cn/models/Qwen/Qwen2.5-3B-Instruct-GGUF/resolve/master/qwen2.5-3b-instruct-q4_k_m.gguf',
    estimatedBytes: 2104932768, // 精确 1.96 GB
    nCtx: 2048,
    badge: '进阶高配',
    description: '约 1.96 GB，中文理解与结构化备忘提取更准，建议 8GB+ 内存机型使用。',
    kind: LocalModelKind.chat,
  );

  static const LocalModelSpec bgeSmallZhQ8 = LocalModelSpec(
    id: 'bge-small-zh-v1.5-q8',
    displayName: 'BGE-Small-ZH v1.5 (Q8_0)',
    fileName: 'bge-small-q8-zh-v1.5.gguf',
    downloadUrl:
        'https://modelscope.cn/models/fuyuantech/bge-small-q8-zh-v1.5/resolve/master/bge-small-q8-zh-v1.5.gguf',
    estimatedBytes: 26472640, // 精确 25.2 MB
    nCtx: 512,
    badge: 'RAG 向量引擎',
    description: '仅 25.2 MB，512 维中文神经句向量；下载后自动开启真端侧语义向量检索与 SQLite 缓存。',
    kind: LocalModelKind.embedding,
    isRecommended: true,
  );

  static const List<LocalModelSpec> chatModels = [qwen25_1_5b, qwen25_3b];
  static const List<LocalModelSpec> embeddingModels = [bgeSmallZhQ8];
  static const List<LocalModelSpec> all = [qwen25_1_5b, qwen25_3b, bgeSmallZhQ8];

  static LocalModelSpec byId(String id) {
    return all.firstWhere((m) => m.id == id, orElse: () => qwen25_1_5b);
  }
}

/// 单个模型在本地磁盘上的运行态信息。
class LocalModelRecord {
  const LocalModelRecord({
    required this.spec,
    this.status = ModelDownloadStatus.notDownloaded,
    this.downloadedBytes = 0,
    this.totalBytes = 0,
    this.localPath,
    this.errorMessage,
  });

  final LocalModelSpec spec;
  final ModelDownloadStatus status;
  final int downloadedBytes;
  final int totalBytes;
  final String? localPath;
  final String? errorMessage;

  double get progress {
    final denom = totalBytes > 0 ? totalBytes : spec.estimatedBytes;
    if (denom <= 0) return 0;
    return (downloadedBytes / denom).clamp(0.0, 1.0);
  }

  LocalModelRecord copyWith({
    ModelDownloadStatus? status,
    int? downloadedBytes,
    int? totalBytes,
    String? localPath,
    bool clearLocalPath = false,
    String? errorMessage,
    bool clearError = false,
  }) {
    return LocalModelRecord(
      spec: spec,
      status: status ?? this.status,
      downloadedBytes: downloadedBytes ?? this.downloadedBytes,
      totalBytes: totalBytes ?? this.totalBytes,
      localPath: clearLocalPath ? null : (localPath ?? this.localPath),
      errorMessage: clearError ? null : (errorMessage ?? this.errorMessage),
    );
  }
}
