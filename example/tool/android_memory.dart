import 'dart:io';

// 仅长播诊断使用。保留内核口径，避免用 RSS - PSS 推算共享页。
Map<String, int> parseMemoryRollup(String text) {
  const fields = {
    'Rss',
    'Pss',
    'Pss_Anon',
    'Pss_File',
    'Pss_Shmem',
    'Private_Clean',
    'Private_Dirty',
    'Shared_Clean',
    'Shared_Dirty',
    'SwapPss',
  };
  final result = <String, int>{};
  for (final line in text.split('\n')) {
    final separator = line.indexOf(':');
    if (separator < 0) continue;
    final field = line.substring(0, separator);
    if (!fields.contains(field)) continue;
    final parts = line.substring(field.length + 1).trim().split(RegExp(r'\s+'));
    if (parts.length != 2 || parts.last != 'kB') continue;
    final kb = int.tryParse(parts.first);
    if (kb != null && kb >= 0) result[field] = kb * 1024;
  }
  return result;
}

Future<Map<String, int>?> readMemoryRollup() async {
  try {
    final fields = parseMemoryRollup(
      await File('/proc/self/smaps_rollup').readAsString(),
    );
    return fields.isEmpty ? null : fields;
  } on FileSystemException {
    // 旧内核可能没有 rollup，或宿主没有读取权限。仍保留原有资源采样。
    return null;
  }
}
