class BrowserTab {
  BrowserTab({
    required this.id,
    required this.url,
    this.title = 'New tab',
    this.windowId,
  });
  final String id;
  final int? windowId;
  String url;
  String title;
  int progress = 0;
  bool isLoading = true;
  bool canGoBack = false;
  bool canGoForward = false;
  String? error;
  String get displayTitle => title.trim().isEmpty ? url : title;
}
