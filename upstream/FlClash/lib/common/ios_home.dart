import 'dart:io';

import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'path.dart';

/// Points the app's Core home at the App Group container on iOS, the one both this process
/// and the packet-tunnel extension's Core must share to see the same profiles.
Future<void> configureIosHome() async {
  if (!Platform.isIOS) {
    return;
  }
  const channel = MethodChannel('com.follow.clash/service');
  final String? groupPath;
  try {
    groupPath = await channel.invokeMethod<String>('appGroupPath');
  } catch (_) {
    return;
  }
  if (groupPath == null || groupPath.isEmpty) {
    return;
  }
  final groupDir = Directory(groupPath);
  final legacyDir = await getApplicationSupportDirectory();
  await _migrateLegacyHome(legacyDir, groupDir);
  AppPath.useSupportDirectory(() async => groupDir);
}

Future<void> _migrateLegacyHome(Directory legacy, Directory target) async {
  if (legacy.path == target.path) {
    return;
  }
  try {
    if (!await legacy.exists()) {
      return;
    }
    await target.create(recursive: true);
    await for (final entity in legacy.list()) {
      final destination = '${target.path}/${p.basename(entity.path)}';
      if (await FileSystemEntity.type(destination) !=
          FileSystemEntityType.notFound) {
        continue;
      }
      if (entity is Directory) {
        await _copyDirectory(entity, Directory(destination));
      } else if (entity is File) {
        await entity.copy(destination);
      }
    }
  } catch (_) {
    return;
  }
}

Future<void> _copyDirectory(Directory source, Directory destination) async {
  await destination.create(recursive: true);
  await for (final entity in source.list(followLinks: false)) {
    final dest = '${destination.path}/${p.basename(entity.path)}';
    if (entity is Directory) {
      await _copyDirectory(entity, Directory(dest));
    } else if (entity is File) {
      await entity.copy(dest);
    }
  }
}
