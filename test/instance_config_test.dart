import 'package:flutter_test/flutter_test.dart';
import 'package:vision/workspace/instance_config.dart';

void main() {
  group('VisionInstanceConfig', () {
    test('parses a named isolated profile and startup workspace', () {
      final config = VisionInstanceConfig.fromMap({
        'profileId': 'apexes',
        'profileName': 'Apexes',
        'webContainerId': 'D4C3AB8B-DB75-4CA5-8B6D-49B41B9B03A8',
        'webStorageIsolationSupported': true,
        'nativeWorkspaceSupported': true,
        'launchWorkspacePath': '/work/apexes',
      });

      expect(config.profileId, 'apexes');
      expect(config.profileName, 'Apexes');
      expect(config.webContainerId, isNotNull);
      expect(config.webStorageIsolationSupported, isTrue);
      expect(config.nativeWorkspaceSupported, isTrue);
      expect(config.launchWorkspacePath, '/work/apexes');
    });

    test('uses safe defaults when native configuration is unavailable', () {
      final config = VisionInstanceConfig.fromMap(const {});

      expect(config.profileId, 'default');
      expect(config.profileName, 'Default');
      expect(config.webContainerId, isNull);
      expect(config.webStorageIsolationSupported, isFalse);
      expect(config.nativeWorkspaceSupported, isFalse);
      expect(config.launchWorkspacePath, isNull);
    });
  });
}
