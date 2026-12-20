import 'package:xml/xml.dart';
import 'package:proxypin/utils/lang.dart' show stripLeadingBom;

class XML {
  /// 格式化 XML
  static String pretty(String xmlString) {
    if (xmlString.trim().isEmpty || !xmlString.contains('<')) {
      return xmlString;
    }

    try {
      final document = XmlDocument.parse(stripLeadingBom(xmlString));
      return document.toXmlString(pretty: true, indent: '  ');
    } catch (_) {
      return xmlString;
    }
  }
}

