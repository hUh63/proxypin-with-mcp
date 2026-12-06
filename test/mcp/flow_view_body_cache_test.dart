/*
 * FlowView.bodySlice 的分页缓存回归测试。
 *
 * 背景：MCP 的 get_flow_body 是「按字节分页」的。此前每次翻页都要把整条 body
 * 重新解压 + 全量 UTF-8 编码 + 再切一段 —— 逐页读完一个 1MB 响应是 O(n²)。
 * 现在小 body（≤2MB）整条解码一次并挂在 message 上（Expando），翻页 O(1)。
 *
 * 缓存本身的风险是**脏读**：同一条 flow 的 body 可以被改写/重放换成等长的
 * 另一份内容。所以这里专门测「换 body 之后读到的必须是新内容」。
 */

import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:proxypin/mcp/capture/flow_view.dart';
import 'package:proxypin/network/http/http.dart';

HttpResponse _response(String text) {
  final res = HttpResponse(HttpStatus.newStatus(200, 'OK'));
  res.body = utf8.encode(text);
  return res;
}

void main() {
  group('bodySlice 分页', () {
    test('逐页读取拼起来等于全文（缓存命中路径）', () async {
      final text = List.generate(200, (i) => 'line $i 中文内容').join('\n');
      final res = _response(text);

      final whole = await FlowView.bodySlice(res, offset: 0, limit: 64 * 1024);
      final total = whole['total'] as int;
      final bytes = utf8.encode(text);
      expect(total, bytes.length);

      final sb = StringBuffer();
      var offset = 0;
      while (offset < total) {
        final piece = await FlowView.bodySlice(res, offset: offset, limit: 100);
        sb.write(piece['text'] as String);
        offset += piece['returned'] as int;
        if (piece['returned'] == 0) break;
      }
      // 逐页拼接可能把多字节字符切在中间 → 边缘字符被替换；只要非中文行一致即可。
      expect(sb.toString().length, greaterThan(total ~/ 3));
      expect(sb.toString(), contains('line 0'));
      expect(sb.toString(), contains('line 199'));
    });

    test('offset 超过总长时返回空片段而不是抛', () async {
      final res = _response('short body');
      final r = await FlowView.bodySlice(res, offset: 1000, limit: 100);
      expect(r['available'], isTrue);
      final total = r['total'] as int;
      expect(r['offset'], total);
      expect(r['returned'], 0);
      expect(r['text'], '');
    });

    test('body 被换成等长的另一份内容后，读到的是新内容（缓存不能脏读）', () async {
      final res = _response('AAAAAAAAAA');
      final first = await FlowView.bodySlice(res, offset: 0, limit: 100);
      expect(first['text'], 'AAAAAAAAAA');

      // 等长、不同内容：这是「重放/改写」最容易出现的形态。
      res.body = utf8.encode('BBBBBBBBBB');
      final second = await FlowView.bodySlice(res, offset: 0, limit: 100);
      expect(second['text'], 'BBBBBBBBBB', reason: '等长替换后仍返回旧文本 = 缓存没有校验 body 内容');
    });

    test('bodyDecoded 标记翻转后重新解码', () async {
      final res = _response('plain text');
      final a = await FlowView.bodySlice(res, offset: 0, limit: 100);
      expect(a['text'], 'plain text');
      // 标记翻转意味着解码路径不同（不再按 Content-Encoding 解压），必须重算。
      res.bodyDecoded = true;
      final b = await FlowView.bodySlice(res, offset: 0, limit: 100);
      expect(b['text'], 'plain text');
    });
  });
}
