/// 媒体标签处理：MEDIA:/path/to/file 标签解析、安全校验、远程文件打开。
///
/// 处理 MEDIA:/path/to/file 标签：解析、安全校验、远程文件元信息查询。
/// MIME 类型映射参考 dsh-go 的 `_mimes` 实现，覆盖 50+ 种常见扩展名。
class MediaTagHandler {
  // 行首锚定：只匹配独立成行的 MEDIA: 标签，避免匹配正文中内联代码
  // 提到的 `MEDIA:`（如反引号包裹的 `MEDIA:` 标签），否则会把 `MEDIA:`
  // 后紧跟的非空白字符（如反引号）误提取为路径，渲染出无效文件卡片。
  static final RegExp _mediaTagRegex = RegExp(r'^MEDIA:([^\s]+)', multiLine: true);

  static List<MediaTag> extractTags(String text) {
    final tags = <MediaTag>[];
    for (final match in _mediaTagRegex.allMatches(text)) {
      final path = match.group(1)!;
      // 过滤模板变量占位符（如 {safe_path}、{path}）：LLM 可能在回复文本中
      // 直接写出 MEDIA:{safe_path} 作为说明/模板，这不是真实文件路径，
      // 不应渲染为文件卡片（否则会与 desktop 不一致且点击报 404）。
      if (path.contains('{') || path.contains('}')) continue;
      tags.add(MediaTag(original: match.group(0)!, path: path));
    }
    return tags;
  }

  static bool hasTags(String text) => _mediaTagRegex.hasMatch(text);

  /// 从 present_file 工具输出中提取 caption 和 size。
  ///
  /// 输出格式（见 tools/present_file_tool.py）：
  /// ```
  /// **Presented file: {name}** ({size} bytes)
  /// {caption}
  /// MEDIA:{safe_path}
  /// ```
  static Map<String, dynamic>? extractCaptionAndSize(String text) {
    // 格式: **Presented file: {name}** ({size} bytes)\n{caption}\nMEDIA:{path}
    // 使用非原始字符串以正确解释 \n 为实际换行符
    final pattern = RegExp(
        r'\*\*Presented file: (.+?)\*\s*\((\d+)\s*bytes\)\n(.+?)\nMEDIA:');
    final match = pattern.firstMatch(text);
    if (match != null) {
      return {
        'caption': match.group(1)!.trim(),
        'size': int.parse(match.group(2)!),
      };
    }
    return null;
  }

  static bool isPathSafe(String path) {
    if (path.isEmpty) return false;
    // 拒绝包含模板语法的路径（如 {safe_path}）：不是真实文件路径
    if (path.contains('{') || path.contains('}')) return false;
    if (!path.startsWith('/') && !path.startsWith(String.fromCharCode(92))) {
      return false;
    }

    // 按路径分段检查，只拒绝包含 .. 作为独立路径段的路径
    // 避免误杀含 .. 的合法文件名（如 test..file.txt）
    final segments = path.replaceAll(String.fromCharCode(92), '/').split('/');
    for (final segment in segments) {
      if (segment == '..') return false;
      if (segment.contains('~')) return false;
    }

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

  /// 完整的 MIME 类型映射，参考 dsh-go 的 _mimes 实现。
  static final Map<String, String> _mimeMap = {
    // 图片
    '.png': 'image/png',
    '.jpg': 'image/jpeg',
    '.jpeg': 'image/jpeg',
    '.gif': 'image/gif',
    '.webp': 'image/webp',
    '.bmp': 'image/bmp',
    '.svg': 'image/svg+xml',
    '.heic': 'image/heic',
    '.avif': 'image/avif',
    '.ico': 'image/x-icon',
    '.tif': 'image/tiff',
    '.tiff': 'image/tiff',
    // 文档
    '.pdf': 'application/pdf',
    '.md': 'text/markdown',
    '.markdown': 'text/markdown',
    '.txt': 'text/plain',
    '.html': 'text/html',
    '.htm': 'text/html',
    '.mhtml': 'text/html',
    '.json': 'application/json',
    '.xml': 'application/xml',
    '.doc': 'application/msword',
    '.docx':
        'application/vnd.openxmlformats-officedocument.wordprocessingml.document',
    '.odt': 'application/vnd.oasis.opendocument.text',
    '.rtf': 'application/rtf',
    '.epub': 'application/epub+zip',
    // 表格
    '.xls': 'application/vnd.ms-excel',
    '.xlsx':
        'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
    '.ods': 'application/vnd.oasis.opendocument.spreadsheet',
    '.csv': 'text/csv',
    '.tsv': 'text/tab-separated-values',
    // 幻灯片
    '.ppt': 'application/vnd.ms-powerpoint',
    '.pptx':
        'application/vnd.openxmlformats-officedocument.presentationml.presentation',
    '.odp': 'application/vnd.oasis.opendocument.presentation',
    '.key': 'application/vnd.apple.keynote',
    // 压缩
    '.zip': 'application/zip',
    '.tar': 'application/x-tar',
    '.gz': 'application/gzip',
    '.tgz': 'application/gzip',
    '.bz2': 'application/x-bzip2',
    '.xz': 'application/x-xz',
    '.7z': 'application/x-7z-compressed',
    '.rar': 'application/vnd.rar',
    // 音频
    '.mp3': 'audio/mpeg',
    '.wav': 'audio/wav',
    '.m4a': 'audio/mp4',
    '.aac': 'audio/aac',
    '.flac': 'audio/flac',
    '.ogg': 'audio/ogg',
    '.opus': 'audio/opus',
    // 视频
    '.mp4': 'video/mp4',
    '.mov': 'video/quicktime',
    '.webm': 'video/webm',
    '.mkv': 'video/x-matroska',
    '.avi': 'video/x-msvideo',
    '.m4v': 'video/x-m4v',
    '.3gp': 'video/3gpp',
    '.3gpp': 'video/3gpp',
    // 其他
    '.apk': 'application/vnd.android.package-archive',
    '.ics': 'text/calendar',
    '.vcf': 'text/vcard',
  };

  static String mimeForPath(String path) {
    final lower = path.toLowerCase();
    for (final entry in _mimeMap.entries) {
      if (lower.endsWith(entry.key)) return entry.value;
    }
    return 'application/octet-stream';
  }

  /// MIME 分类，用于图标/预览策略选择。
  ///
  /// 返回值：'image' | 'document' | 'spreadsheet' | 'presentation' |
  /// 'archive' | 'audio' | 'video' | 'code' | 'web' | 'other'
  static String getMimeCategory(String mime) {
    if (mime.startsWith('image/')) return 'image';
    if (mime.startsWith('audio/')) return 'audio';
    if (mime.startsWith('video/')) return 'video';
    if (mime.startsWith('text/')) return 'text';
    if (mime.contains('html')) return 'web';
    if (mime == 'application/pdf') return 'document';
    if (mime.contains('word') || mime.contains('text')) return 'document';
    if (mime.contains('excel') || mime.contains('spreadsheet') ||
        mime.contains('csv') || mime.contains('tsv')) {
      return 'spreadsheet';
    }
    if (mime.contains('powerpoint') || mime.contains('presentation') ||
        mime.contains('key')) {
      return 'presentation';
    }
    if (mime.contains('zip') || mime.contains('tar') || mime.contains('gzip') ||
        mime.contains('bzip') || mime.contains('xz') || mime.contains('7z') ||
        mime.contains('rar')) {
      return 'archive';
    }
    if (mime.contains('json') || mime.contains('xml')) return 'code';
    if (mime == 'application/vnd.android.package-archive') return 'apk';
    return 'other';
  }
}

class MediaTag {
  final String original;
  final String path;
  const MediaTag({required this.original, required this.path});
}
