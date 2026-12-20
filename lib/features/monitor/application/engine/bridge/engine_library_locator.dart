enum EngineHostPlatform { android, linux, windows, macos, ios, fuchsia }

abstract final class EngineLibraryLocator {
  static const String androidLibrary = 'librtsp_ffi.so';
  static const String linuxLibrary = 'librtsp_ffi.so';
  static const String windowsLibrary = 'rtsp_ffi.dll';
  static const String macosLibrary = 'librtsp_ffi.dylib';

  static List<String> candidates(
    EngineHostPlatform platform,
    String executable,
  ) {
    switch (platform) {
      case EngineHostPlatform.android:
        return const [androidLibrary];
      case EngineHostPlatform.linux:
        final directory = _parent(executable, '/');
        if (!isAbsolute(platform, executable) || directory == null) return [];
        return ['$directory/lib/$linuxLibrary', '$directory/$linuxLibrary'];
      case EngineHostPlatform.windows:
        final directory = _parent(executable, r'\');
        if (!isAbsolute(platform, executable) || directory == null) return [];
        return ['$directory\\$windowsLibrary'];
      case EngineHostPlatform.macos:
        final contents = _parent(_parent(executable, '/') ?? '', '/');
        if (!isAbsolute(platform, executable) || contents == null) return [];
        return ['$contents/Frameworks/$macosLibrary'];
      case EngineHostPlatform.ios:
      case EngineHostPlatform.fuchsia:
        return const [];
    }
  }

  static bool isAbsolute(EngineHostPlatform platform, String path) {
    if (path.split(RegExp(r'[\\/]')).contains('..')) return false;
    return switch (platform) {
      EngineHostPlatform.windows => RegExp(r'^[A-Za-z]:\\').hasMatch(path),
      _ => path.startsWith('/'),
    };
  }

  static bool allowsSystemLookup(EngineHostPlatform platform, String path) =>
      platform == EngineHostPlatform.android && path == androidLibrary;

  static String? _parent(String path, String separator) {
    final index = path.lastIndexOf(separator);
    if (index <= 0) return null;
    return path.substring(0, index);
  }
}
