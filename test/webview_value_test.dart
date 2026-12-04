import 'package:flutter_test/flutter_test.dart';
import 'package:vision/automation/webview_value.dart';

void main() {
  group('webViewInteger', () {
    test('accepts integer values', () {
      expect(webViewInteger(3), 3);
    });

    test('converts WKWebView JavaScript numbers represented as doubles', () {
      expect(webViewInteger(3.0), 3);
      expect(webViewInteger(3.75), 3);
    });

    test('uses the fallback for null and unsupported values', () {
      expect(webViewInteger(null), 0);
      expect(webViewInteger(false), 0);
      expect(webViewInteger(null, fallback: -1), -1);
    });

    test('parses numeric strings without throwing', () {
      expect(webViewInteger('12'), 12);
      expect(webViewInteger('invalid', fallback: 4), 4);
    });
  });
}
