// 临时验证脚本：测试 MediaTagHandler.extractTags 对模板变量的过滤
// 运行: cd D:/projects/hermes-go && dart run test/verify_media_tag.dart
import 'package:hermes_go/core/media_tag.dart';

void main() {
  var pass = 0;
  var fail = 0;

  // 测试1: MEDIA:{safe_path} 应被过滤，不返回任何 tag
  {
    final tags = MediaTagHandler.extractTags('MEDIA:{safe_path}');
    if (tags.isEmpty) {
      print('✓ 测试1: MEDIA:{safe_path} 被正确过滤，不产生文件卡片');
      pass++;
    } else {
      print('✗ 测试1: MEDIA:{safe_path} 未被过滤，返回 ${tags.length} 个 tag');
      fail++;
    }
  }

  // 测试2: MEDIA:{path} 应被过滤
  {
    final tags = MediaTagHandler.extractTags('**Presented file: test.txt** (100 bytes)\nsome caption\nMEDIA:{path}');
    if (tags.isEmpty) {
      print('✓ 测试2: MEDIA:{path} 被正确过滤');
      pass++;
    } else {
      print('✗ 测试2: MEDIA:{path} 未被过滤');
      fail++;
    }
  }

  // 测试3: 真实路径应正常提取
  {
    final tags = MediaTagHandler.extractTags(
        '**Presented file: test.pdf** (1234 bytes)\n报告\nMEDIA:/home/user/docs/test.pdf');
    if (tags.length == 1 && tags[0].path == '/home/user/docs/test.pdf') {
      print('✓ 测试3: 真实路径 MEDIA:/home/user/docs/test.pdf 正确提取');
      pass++;
    } else {
      print('✗ 测试3: 真实路径未正确提取，tags=$tags');
      fail++;
    }
  }

  // 测试4: Windows 路径应正常提取
  {
    final tags = MediaTagHandler.extractTags('MEDIA:C:\\Users\\admin\\test.txt');
    if (tags.length == 1 && tags[0].path == 'C:\\Users\\admin\\test.txt') {
      print('✓ 测试4: Windows 路径 MEDIA:C:\\Users\\admin\\test.txt 正确提取');
      pass++;
    } else {
      print('✗ 测试4: Windows 路径未正确提取，tags=$tags');
      fail++;
    }
  }

  // 测试5: isPathSafe 拒绝 {safe_path}
  {
    if (!MediaTagHandler.isPathSafe('{safe_path}')) {
      print('✓ 测试5: isPathSafe 正确拒绝 {safe_path}');
      pass++;
    } else {
      print('✗ 测试5: isPathSafe 未拒绝 {safe_path}');
      fail++;
    }
  }

  // 测试6: isPathSafe 接受真实路径
  {
    if (MediaTagHandler.isPathSafe('/home/user/docs/test.pdf')) {
      print('✓ 测试6: isPathSafe 正确接受 /home/user/docs/test.pdf');
      pass++;
    } else {
      print('✗ 测试6: isPathSafe 未接受真实路径');
      fail++;
    }
  }

  // 测试7: 混合内容 - 模板变量被过滤，真实路径保留
  {
    final tags = MediaTagHandler.extractTags(
        'MEDIA:{safe_path}\nMEDIA:/real/path/file.pdf');
    if (tags.length == 1 && tags[0].path == '/real/path/file.pdf') {
      print('✓ 测试7: 混合内容中模板变量被过滤，真实路径保留');
      pass++;
    } else {
      print('✗ 测试7: 混合内容处理错误，tags=$tags');
      fail++;
    }
  }

  // 测试8: 内联代码中的 `MEDIA:` 不应被匹配（行首锚定）
  {
    final tags = MediaTagHandler.extractTags(
        '直接在回复中输出 `MEDIA:` 标签——客户端会检测到。');
    if (tags.isEmpty) {
      print('✓ 测试8: 内联代码 `MEDIA:` 不被误匹配');
      pass++;
    } else {
      print('✗ 测试8: 内联代码 `MEDIA:` 被误匹配，返回 ${tags.length} 个 tag');
      fail++;
    }
  }

  // 测试9: 内联 MEDIA: + 真实标签混合，只匹配行首的真实标签
  {
    final tags = MediaTagHandler.extractTags(
        '输出 `MEDIA:` 标签即可。\nMEDIA:C:\\Users\\admin\\test.txt');
    if (tags.length == 1 && tags[0].path == 'C:\\Users\\admin\\test.txt') {
      print('✓ 测试9: 内联 MEDIA: 不误匹配，行首真实标签正确提取');
      pass++;
    } else {
      print('✗ 测试9: 混合内容处理错误，tags=$tags');
      fail++;
    }
  }

  print('\n结果: ${pass} 通过, ${fail} 失败');
  if (fail > 0) {
    print('\n*** 测试未全部通过 ***');
  } else {
    print('\n*** 全部测试通过 ***');
  }
}
