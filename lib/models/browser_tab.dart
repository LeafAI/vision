class BrowserTab {
  BrowserTab({
    required this.id,
    required this.url,
    this.title = 'New tab',
    this.windowId,
    this.workspacePath,
  });

  final String id;
  final int? windowId;
  String? workspacePath;
  String url;
  String title;
  int progress = 0;
  bool isLoading = true;
  bool canGoBack = false;
  bool canGoForward = false;
  String? error;

  String get displayTitle => title.trim().isEmpty ? url : title;

  Map<String, dynamic> toSessionJson() => {
    'id': id,
    'url': _urlForSession(url),
    'title': title,
    if (workspacePath != null) 'workspacePath': workspacePath,
  };

  factory BrowserTab.fromSessionJson(Map<String, dynamic> json) {
    final id = json['id'];
    final rawUrl = json['url'];
    final title = json['title'];
    if (id is! String || !RegExp(r'^tab-[0-9]+$').hasMatch(id)) {
      throw const FormatException('Invalid browser tab identifier.');
    }
    if (rawUrl is! String) {
      throw const FormatException('Invalid browser tab URL.');
    }
    final url = rawUrl == 'about:blank' ? rawUrl : _urlForSession(rawUrl);
    return BrowserTab(
      id: id,
      url: url,
      title: title is String && title.isNotEmpty ? title : 'New tab',
      workspacePath: json['workspacePath'] is String
          ? json['workspacePath'] as String
          : null,
    );
  }

  static String _urlForSession(String value) {
    final uri = Uri.tryParse(value);
    if (uri == null ||
        !uri.hasAuthority ||
        (uri.scheme != 'http' && uri.scheme != 'https') ||
        uri.host.isEmpty) {
      if (value == 'about:blank') return value;
      throw const FormatException('Unsupported URL in browser session.');
    }
    // Do not persist URL-embedded credentials in the browser session file.
    if (uri.userInfo.isEmpty) return uri.toString();
    return uri.replace(userInfo: '').toString();
  }
}
