import 'dart:typed_data';

/// SQLite `BLOB` (`Uint8List`) 与神经向量 (`Float32List`) 之间的编解码工具。
/// 注意处理子切片 `offsetInBytes` 非 4 字节对齐的情况，避免 `Float32List.view` 抛 AlignmentError。
class VectorCodec {
  const VectorCodec._();

  static Uint8List encode(Float32List vector) {
    return Uint8List.fromList(
      vector.buffer.asUint8List(vector.offsetInBytes, vector.lengthInBytes),
    );
  }

  static Float32List? decode(Object? raw) {
    if (raw == null) return null;
    if (raw is Float32List) return raw;
    if (raw is Uint8List) {
      if (raw.isEmpty || raw.lengthInBytes % Float32List.bytesPerElement != 0) {
        return null;
      }
      if (raw.offsetInBytes % Float32List.bytesPerElement == 0) {
        return Float32List.fromList(
          raw.buffer.asFloat32List(
            raw.offsetInBytes,
            raw.lengthInBytes ~/ Float32List.bytesPerElement,
          ),
        );
      }
      // 非对齐子视图：先拷贝到新对齐缓冲区再转 Float32List
      final aligned = Uint8List.fromList(raw);
      return Float32List.fromList(
        aligned.buffer.asFloat32List(
          0,
          aligned.lengthInBytes ~/ Float32List.bytesPerElement,
        ),
      );
    }
    if (raw is List<int>) {
      return decode(Uint8List.fromList(raw));
    }
    return null;
  }
}
