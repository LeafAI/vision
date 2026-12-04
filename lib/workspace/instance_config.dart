import 'package:flutter/services.dart';

const _workspaceChannel = MethodChannel('ai.leaf.vision/workspace');

class VisionInstanceConfig {
  const VisionInstanceConfig({
    required this.profileId,
    required this.profileName,
    required this.webContainerId,
    required this.webStorageIsolationSupported,
    required this.nativeWorkspaceSupported,
    this.launchWorkspacePath,
  });

  final String profileId;
  final String profileName;
  final String? webContainerId;
  final bool webStorageIsolationSupported;
  final bool nativeWorkspaceSupported;
  final String? launchWorkspacePath;

  factory VisionInstanceConfig.fromMap(Map<Object?, Object?> map) =>
      VisionInstanceConfig(
        profileId: map['profileId'] as String? ?? 'default',
        profileName: map['profileName'] as String? ?? 'Default',
        webContainerId: map['webContainerId'] as String?,
        webStorageIsolationSupported:
            map['webStorageIsolationSupported'] as bool? ?? false,
        nativeWorkspaceSupported:
            map['nativeWorkspaceSupported'] as bool? ?? false,
        launchWorkspacePath: map['launchWorkspacePath'] as String?,
      );
}

class WorkspaceService {
  const WorkspaceService();

  static Future<VisionInstanceConfig> loadInstanceConfig() async {
    try {
      final result = await _workspaceChannel.invokeMapMethod<Object?, Object?>(
        'getInstanceConfig',
      );
      return VisionInstanceConfig.fromMap(result ?? const {});
    } on MissingPluginException {
      // Non-macOS builds keep their existing browser behavior.
      return const VisionInstanceConfig(
        profileId: 'default',
        profileName: 'Default',
        webContainerId: null,
        webStorageIsolationSupported: false,
        nativeWorkspaceSupported: false,
      );
    }
  }

  Future<String?> chooseWorkspace({
    required String tabId,
    String? initialPath,
  }) async {
    final result = await _workspaceChannel.invokeMapMethod<Object?, Object?>(
      'chooseWorkspace',
      {'tabId': tabId, 'initialPath': initialPath},
    );
    return result?['path'] as String?;
  }

  Future<String?> restoreWorkspace(String tabId) async {
    final result = await _workspaceChannel.invokeMapMethod<Object?, Object?>(
      'restoreWorkspace',
      {'tabId': tabId},
    );
    return result?['path'] as String?;
  }

  Future<void> clearWorkspace(String tabId) =>
      _workspaceChannel.invokeMethod<void>('clearWorkspace', {'tabId': tabId});
}
