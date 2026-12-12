/// 媒体标签处理：MEDIA:/path/to/file 标签解析、安全校验、远程文件打开。

/// 处理 MEDIA:/path/to/file 标签：解析、安全校验、远程文件元信息查询。
class MediaTagHandler {
  static final RegExp _mediaTagRegex = RegExp(r'MEDIA:([^\s]+)');

  static List<MediaTag> extractTags(String text) {
    final tags = <MediaTag>[];
    for (final match in _mediaTagRegex.allMatches(text)) {
      final path = match.group(1);
      tags.add(MediaTag(original: match.group(0)!, path: path!));
    }
    return tags;
  }

  static bool hasTags(String text) => _mediaTagRegex.hasMatch(text);

  static bool isPathSafe(String path) {
    if (path.isEmpty) return false;
    if (!path.startsWith('/') && !path.startsWith(String.fromCharCode(92))) return false;
    if (path.contains('..') || path.contains('~')) return false;
    const sensitive = ['/etc/', '/proc/', '/sys/', '/boot/', '/root/'];
    for (final p in sensitive) {
      if (path.startsWith(p)) return false;
    }
    return true;
  }

  static String fileName(String path) {
    final normalized = path.replaceAll(String.fromCharCode(92), '/');
    final parts = normalized.split('/');
    return parts.last.isEmpty ? path : parts.last;
  }

  static String mimeForPath(String path) {
    final lower = path.toLowerCase();
    if (lower.endsWith('.pdf')) return 'application/pdf';
    if (lower.endsWith('.md')) return 'text/markdown';
    if (lower.endsWith('.txt')) return 'text/plain';
    if (lower.endsWith('.html')) return 'text/html';
    if (lower.endsWith('.json')) return 'application/json';
    if (lower.endsWith('.png')) return 'image/png';
    if (lower.endsWith('.jpg') || lower.endsWith('.jpeg')) return 'image/jpeg';
    if (lower.endsWith('.apk')) return 'application/vnd.android.package-archive';
    return 'application/octet-stream';
  }
}

class MediaTag {
  final String original;
  final String path;
  const MediaTag({required this.original, required this.path});
}
