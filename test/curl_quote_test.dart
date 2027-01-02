/*
 * 「复制为 cURL」的 shell 引号回归。
 *
 * 背景：生成的命令是直接粘进终端执行的，所以任何一处「值里的特殊字符没转义」
 * 都是真实的命令注入。header 与 --data 早就统一走 _shQuote（单引号 + `'\''`），
 * 但 multipart 的 `-F` 分支还留着老写法：文件字段是 `-F "name=@filename"`，
 * 双引号里的 `$(...)` / 反引号会被 shell 求值 —— 一个带 `$(whoami).txt`
 * 文件名的上传请求，复制出来的命令会在本机执行 whoami。
 */
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:proxypin/network/http/http.dart';
import 'package:proxypin/utils/curl.dart';

HttpRequest _multipart(String body, {String boundary = 'bnd'}) {
  final request = HttpRequest(HttpMethod.post, 'https://example.com/upload');
  request.headers.contentType = 'multipart/form-data; boundary=$boundary';
  request.body = utf8.encode(body);
  return request;
}

void main() {
  group('curlRequest shell 引号', () {
    test('multipart 文件名字段整体走单引号，美元括号不会被 shell 展开', () {
      const body = '--bnd\r\n'
          'Content-Disposition: form-data; name="file1"; filename="\$(whoami).txt"\r\n'
          'Content-Type: text/plain\r\n'
          '\r\n'
          'hello\r\n'
          '--bnd--\r\n';
      final curl = curlRequest(_multipart(body));

      expect(curl, contains("-F 'file1=@\$(whoami).txt'"));
      // 不能再用双引号包文件字段（旧写法的注入点）
      expect(curl, isNot(contains('-F "')));
    });

    test('没有 body 的 part（空文件字段）同样走单引号', () {
      const body = '--bnd\r\n'
          'Content-Disposition: form-data; name="file2"; filename="\$(id).bin"\r\n'
          '--bnd--\r\n';
      final curl = curlRequest(_multipart(body));

      expect(curl, contains("-F 'file2=@\$(id).bin'"));
      expect(curl, isNot(contains('-F "')));
    });

    test('普通文本字段里的反引号不会被执行', () {
      const body = '--bnd\r\n'
          'Content-Disposition: form-data; name="q"\r\n'
          '\r\n'
          '`whoami`\r\n'
          '--bnd--\r\n';
      final curl = curlRequest(_multipart(body));

      expect(curl, contains("-F 'q=`whoami`'"));
    });

    test("文件名里的单引号被替换成 '\\'' 而不是提前闭合引号", () {
      const body = '--bnd\r\n'
          'Content-Disposition: form-data; name="file1"; filename="it\'s.txt"\r\n'
          'Content-Type: text/plain\r\n'
          '\r\n'
          'hello\r\n'
          '--bnd--\r\n';
      final curl = curlRequest(_multipart(body));

      expect(curl, contains("-F 'file1=@it'\\''s.txt'"));
    });

    test('--data 与 header 的行为保持不变（单引号 + 转义）', () {
      final request = HttpRequest(HttpMethod.post, 'https://example.com/api');
      request.headers.contentType = 'application/json';
      request.headers.set('X-Quote', "a'b");
      request.body = utf8.encode('{"name":"O\'Brien"}');
      final curl = curlRequest(request);

      expect(curl, contains("--data '{"));
      expect(curl, contains("O'\\''Brien"));
      expect(curl, contains("-H 'X-Quote: a'\\''b'"));
    });
  });
}
