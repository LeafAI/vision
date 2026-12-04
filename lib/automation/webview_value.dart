/// Converts numeric values returned by WKWebView JavaScript evaluation.
///
/// JavaScript numbers are bridged through Foundation/Flutter on macOS and may
/// arrive as `double`, even when the JavaScript value is an integer count.
int webViewInteger(dynamic value, {int fallback = 0}) {
  if (value is num) return value.toInt();
  if (value is String) return int.tryParse(value) ?? fallback;
  return fallback;
}
