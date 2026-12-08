import 'dart:async';
import 'dart:convert';
import 'dart:io'
    show
        Platform,
        SocketException,
        File,
        Socket,
        RawDatagramSocket,
        RawSocketEvent,
        InternetAddress,
        InternetAddressType,
        NetworkInterface;
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:camera/camera.dart';
import 'package:file_picker/file_picker.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:geolocator/geolocator.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:latlong2/latlong.dart' hide Path;
import 'package:shared_preferences/shared_preferences.dart';
import 'admin_dashboard.dart';
import 'registration_screen.dart';
import 'change_email_screen.dart';
import 'recalibrate_face_screen.dart';

class ApiConfig {
  static String? customHost;
  static String? _lastWorkingHost;
  static String? _discoveredHost;
  static DateTime? _lastVerifiedAt;
  static Future<String?>? _discoverFuture;

  /// Normalize user-entered server input (IP, host:port, or URL) to a host name/IP.
  static String? normalizeHost(String? raw) {
    final trimmed = (raw ?? '').trim();
    if (trimmed.isEmpty) return null;
    final candidate = trimmed.contains('://') ? trimmed : 'http://$trimmed';
    final uri = Uri.tryParse(candidate);
    if (uri != null && uri.host.isNotEmpty) {
      return uri.host;
    }
    return trimmed
        .replaceFirst(RegExp(r'^https?://'), '')
        .split('/')
        .first
        .split(':')
        .first
        .trim();
  }

  static String _baseUrlFor(String? rawHost) {
    final trimmed = (rawHost ?? '').trim();
    if (trimmed.isEmpty) return 'http://127.0.0.1:8000';
    final hasScheme = trimmed.contains('://');
    final uri = Uri.tryParse(hasScheme ? trimmed : 'http://$trimmed');
    if (uri != null && uri.host.isNotEmpty) {
      final scheme = hasScheme ? uri.scheme : 'http';
      final port = uri.hasPort ? uri.port : (scheme == 'https' ? 443 : 8000);
      final showPort =
          !((scheme == 'https' && port == 443) || (scheme == 'http' && port == 80));
      return '$scheme://${uri.host}${showPort ? ':$port' : ''}';
    }
    return 'http://$trimmed:8000';
  }

  static String get host {
    if (_discoveredHost != null && _discoveredHost!.isNotEmpty) {
      return _discoveredHost!;
    }
    final normalizedCustom = normalizeHost(customHost);
    if (normalizedCustom != null && normalizedCustom.isNotEmpty) {
      return normalizedCustom;
    }
    if (_lastWorkingHost != null && _lastWorkingHost!.isNotEmpty) {
      return _lastWorkingHost!;
    }
    return '127.0.0.1';
  }

  static String get baseUrl {
    final normalizedCustom = normalizeHost(customHost);
    if (normalizedCustom != null &&
        normalizedCustom.isNotEmpty &&
        (_discoveredHost == null || _discoveredHost == normalizedCustom)) {
      return _baseUrlFor(customHost);
    }
    return _baseUrlFor(host);
  }

  static Future<void> initialize() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      customHost = prefs.getString('customHost');
      _lastWorkingHost = prefs.getString('lastWorkingHost');
    } catch (_) {}
  }

  static Future<void> setCustomHostValue(String? rawHost) async {
    final trimmed = (rawHost ?? '').trim();
    final prefs = await SharedPreferences.getInstance();
    if (trimmed.isNotEmpty) {
      await prefs.setString('customHost', trimmed);
      customHost = trimmed;
      _discoveredHost = normalizeHost(trimmed);
    } else {
      await prefs.remove('customHost');
      customHost = null;
      _discoveredHost = null;
    }
    _lastVerifiedAt = null;
  }

  static Future<bool> checkHealth(
    String targetHostOrUrl, {
    Duration timeout = const Duration(milliseconds: 900),
  }) async {
    try {
      final candidateBase = _baseUrlFor(targetHostOrUrl);
      final uri = Uri.parse('$candidateBase/api/mobile/health/');
      final response = await http.get(uri).timeout(timeout);
      if (response.statusCode == 200) {
        final decoded = jsonDecode(response.body);
        if (decoded is Map &&
            (decoded['service'] == 'attendance_pro' || decoded['ok'] == true)) {
          return true;
        }
      }
    } catch (_) {}
    return false;
  }

  static Future<void> _acceptWorkingHost(String workingHost) async {
    final normalized = normalizeHost(workingHost) ?? workingHost;
    _discoveredHost = normalized;
    _lastWorkingHost = normalized;
    _lastVerifiedAt = DateTime.now();
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('lastWorkingHost', normalized);
    } catch (_) {}
  }

  static Future<String?> autoDiscover({bool force = false}) {
    if (_discoverFuture != null) {
      return _discoverFuture!;
    }
    _discoverFuture = _runAutoDiscover(force: force).whenComplete(() {
      _discoverFuture = null;
    });
    return _discoverFuture!;
  }

  static Future<String?> _runAutoDiscover({bool force = false}) async {
    if (!force &&
        _lastVerifiedAt != null &&
        DateTime.now().difference(_lastVerifiedAt!) < const Duration(seconds: 3)) {
      if (await checkHealth(baseUrl, timeout: const Duration(milliseconds: 600))) {
        return host;
      }
    }

    // Wave 1: Direct priority candidates (USB adb reverse, customHost, cached host, emulator)
    final candidates = <String>[];
    void addCandidate(String? val) {
      final norm = normalizeHost(val);
      if (norm != null && norm.isNotEmpty && !candidates.contains(norm)) {
        candidates.add(norm);
      }
    }

    addCandidate(customHost);
    addCandidate('127.0.0.1');
    addCandidate(_lastWorkingHost);
    if (!kIsWeb) {
      try {
        if (Platform.isAndroid) {
          addCandidate('10.0.2.2');
        }
      } catch (_) {}
    }

    final wave1Results = await Future.wait(
      candidates.map((c) async {
        final ok = await checkHealth(
          c == normalizeHost(customHost) ? (customHost ?? c) : c,
          timeout: const Duration(milliseconds: 900),
        );
        return ok ? c : null;
      }),
    );

    for (final match in wave1Results) {
      if (match != null) {
        await _acceptWorkingHost(match);
        return match;
      }
    }

    if (kIsWeb) return null;

    // Wave 2: UDP broadcast discovery on port 8001 (fast Wi-Fi/LAN discovery)
    final udpHost = await _discoverViaUdp();
    if (udpHost != null) {
      await _acceptWorkingHost(udpHost);
      return udpHost;
    }

    // Wave 3: Parallel /24 LAN TCP probe (works even when hotspot/router blocks UDP broadcast)
    final lanHost = await _probeLanSubnets();
    if (lanHost != null) {
      await _acceptWorkingHost(lanHost);
      return lanHost;
    }

    return null;
  }

  static Future<String?> _discoverViaUdp() async {
    if (kIsWeb) return null;
    RawDatagramSocket? socket;
    try {
      socket = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
      socket.broadcastEnabled = true;

      final targets = <InternetAddress>[InternetAddress('255.255.255.255')];
      try {
        final interfaces = await NetworkInterface.list(
          type: InternetAddressType.IPv4,
          includeLoopback: false,
        );
        for (final iface in interfaces) {
          for (final addr in iface.addresses) {
            final parts = addr.address.split('.');
            if (parts.length == 4) {
              targets.add(InternetAddress('${parts[0]}.${parts[1]}.${parts[2]}.255'));
            }
          }
        }
      } catch (_) {}

      final completer = Completer<String?>();
      final sub = socket.listen((event) async {
        if (event == RawSocketEvent.read) {
          final dg = socket?.receive();
          if (dg == null) return;
          final msg = utf8.decode(dg.data, allowMalformed: true);
          if (msg.contains('attendance_pro')) {
            final senderIp = dg.address.address;
            if (!completer.isCompleted && await checkHealth(senderIp)) {
              completer.complete(senderIp);
            }
          }
        }
      });

      final packet = utf8.encode('ATTENDANCE_DISCOVER');
      for (final target in targets) {
        try {
          socket.send(packet, target, 8001);
        } catch (_) {}
      }

      Timer(const Duration(milliseconds: 200), () {
        if (completer.isCompleted || socket == null) return;
        for (final target in targets) {
          try {
            socket.send(packet, target, 8001);
          } catch (_) {}
        }
      });

      final found = await completer.future.timeout(
        const Duration(milliseconds: 850),
        onTimeout: () => null,
      );
      await sub.cancel();
      return found;
    } catch (_) {
      return null;
    } finally {
      socket?.close();
    }
  }

  static Future<String?> _probeTcpAndHealth(String ip) async {
    Socket? socket;
    try {
      socket = await Socket.connect(
        ip,
        8000,
        timeout: const Duration(milliseconds: 450),
      );
      socket.destroy();
      socket = null;
      if (await checkHealth(ip, timeout: const Duration(milliseconds: 900))) {
        return ip;
      }
    } catch (_) {
      // Unreachable host on subnet
    } finally {
      socket?.destroy();
    }
    return null;
  }

  static Future<String?> _probeLanSubnets() async {
    if (kIsWeb) return null;
    try {
      final interfaces = await NetworkInterface.list(
        type: InternetAddressType.IPv4,
        includeLoopback: false,
      );
      final subnets = <(String, String)>[];
      for (final iface in interfaces) {
        for (final addr in iface.addresses) {
          final ip = addr.address;
          final parts = ip.split('.');
          if (parts.length != 4) continue;
          // Prioritize private LAN ranges (Wi-Fi / Mobile Hotspot)
          final isPrivate = ip.startsWith('192.168.') ||
              ip.startsWith('10.') ||
              (ip.startsWith('172.') &&
                  (int.tryParse(parts[1]) ?? 0) >= 16 &&
                  (int.tryParse(parts[1]) ?? 0) <= 31);
          if (!isPrivate) continue;
          final prefix = '${parts[0]}.${parts[1]}.${parts[2]}';
          if (!subnets.any((s) => s.$1 == prefix)) {
            subnets.add((prefix, ip));
          }
        }
      }

      for (final (prefix, selfIp) in subnets) {
        final ips = <String>[];
        for (int i = 1; i <= 254; i++) {
          final candidate = '$prefix.$i';
          if (candidate != selfIp) {
            ips.add(candidate);
          }
        }
        const batchSize = 90;
        for (int start = 0; start < ips.length; start += batchSize) {
          final end =
              (start + batchSize < ips.length) ? start + batchSize : ips.length;
          final chunk = ips.sublist(start, end);
          final results = await Future.wait(chunk.map(_probeTcpAndHealth));
          for (final match in results) {
            if (match != null) return match;
          }
        }
      }
    } catch (_) {}
    return null;
  }

  static Uri _resolveCurrentUri(String urlOrPath) {
    if (urlOrPath.startsWith('/')) {
      return Uri.parse('$baseUrl$urlOrPath');
    }
    final parsed = Uri.tryParse(urlOrPath);
    if (parsed != null && parsed.hasScheme) {
      final rel = '${parsed.path}${parsed.hasQuery ? '?${parsed.query}' : ''}';
      return Uri.parse('$baseUrl$rel');
    }
    return Uri.parse('$baseUrl/$urlOrPath');
  }

  static Future<http.Response> _runWithDiscoveryRetry(
    String urlOrPath,
    Future<http.Response> Function(Uri uri) sender,
  ) async {
    try {
      return await sender(_resolveCurrentUri(urlOrPath));
    } on SocketException {
      final discovered = await autoDiscover(force: true);
      if (discovered != null) {
        return await sender(_resolveCurrentUri(urlOrPath));
      }
      rethrow;
    } on TimeoutException {
      final discovered = await autoDiscover(force: true);
      if (discovered != null) {
        return await sender(_resolveCurrentUri(urlOrPath));
      }
      rethrow;
    } on http.ClientException {
      final discovered = await autoDiscover(force: true);
      if (discovered != null) {
        return await sender(_resolveCurrentUri(urlOrPath));
      }
      rethrow;
    }
  }

  static Future<http.Response> get(
    String urlOrPath, {
    Map<String, String>? headers,
    Duration timeout = const Duration(seconds: 10),
  }) {
    return _runWithDiscoveryRetry(
      urlOrPath,
      (uri) => http.get(uri, headers: headers).timeout(timeout),
    );
  }

  static Future<http.Response> post(
    String urlOrPath, {
    Map<String, String>? headers,
    Object? body,
    Duration timeout = const Duration(seconds: 15),
  }) {
    return _runWithDiscoveryRetry(
      urlOrPath,
      (uri) => http.post(uri, headers: headers, body: body).timeout(timeout),
    );
  }

  static Future<http.StreamedResponse> sendMultipartFile({
    required String urlOrPath,
    required String fieldName,
    required String filePath,
    Duration timeout = const Duration(seconds: 20),
  }) async {
    Future<http.StreamedResponse> attempt(Uri uri) async {
      final req = http.MultipartRequest('POST', uri);
      req.files.add(await http.MultipartFile.fromPath(fieldName, filePath));
      return req.send().timeout(timeout);
    }

    try {
      return await attempt(_resolveCurrentUri(urlOrPath));
    } on SocketException {
      final discovered = await autoDiscover(force: true);
      if (discovered != null) {
        return await attempt(_resolveCurrentUri(urlOrPath));
      }
      rethrow;
    } on TimeoutException {
      final discovered = await autoDiscover(force: true);
      if (discovered != null) {
        return await attempt(_resolveCurrentUri(urlOrPath));
      }
      rethrow;
    } on http.ClientException {
      final discovered = await autoDiscover(force: true);
      if (discovered != null) {
        return await attempt(_resolveCurrentUri(urlOrPath));
      }
      rethrow;
    }
  }

  static String get loginUrl => '$baseUrl/api/mobile/login/';
  static String get registerUrl => '$baseUrl/api/mobile/register/';
  static String get signInScanUrl => '$baseUrl/signin/scan/';
  static String get checkinScanUrl => '$baseUrl/attendance/checkin/scan/';
  static String get checkoutScanUrl => '$baseUrl/attendance/checkout/scan/';
  static String get mobileCheckinUrl => '$baseUrl/api/mobile/checkin/';
  static String get mobileCheckoutUrl => '$baseUrl/api/mobile/checkout/';
  static String get profileUrl => '$baseUrl/api/mobile/profile/';
  static String get adminDashboardUrl => '$baseUrl/api/mobile/admin/dashboard/';
  static String get adminGeofenceGetUrl =>
      '$baseUrl/api/mobile/admin/geofence/';
  static String get adminGeofenceUpdateUrl =>
      '$baseUrl/api/mobile/admin/geofence/update/';
  static String get adminStudentsUrl => '$baseUrl/api/mobile/admin/students/';
  static String get adminStudentsImportUrl =>
      '$baseUrl/api/mobile/admin/students/import/';
  static String adminStudentDeleteUrl(int id) =>
      '$baseUrl/api/mobile/admin/students/$id/delete/';
  static String adminStudentUpdateUrl(int id) =>
      '$baseUrl/api/mobile/admin/students/$id/update/';
  static String adminStudentApproveUrl(int id) =>
      '$baseUrl/api/mobile/admin/students/$id/approve/';
  static String adminStudentRejectUrl(int id) =>
      '$baseUrl/api/mobile/admin/students/$id/reject/';
  static String get mobileSettingsUrl => '$baseUrl/api/mobile/settings/';
  static String get mobileSettingsUpdateUrl =>
      '$baseUrl/api/mobile/settings/update/';
  static String get mobileEmailRequestChangeUrl =>
      '$baseUrl/api/mobile/email/request-change/';
  static String get mobileEmailVerifyChangeUrl =>
      '$baseUrl/api/mobile/email/verify-change/';
  static String get mobileRecalibrateFaceUrl =>
      '$baseUrl/api/mobile/face/recalibrate/';
  static String get userAvatarUrl => '$baseUrl/api/mobile/user/avatar/';
  static String get userAvatarUpdateUrl =>
      '$baseUrl/api/mobile/user/avatar/update/';
  static String get adminSettingsUrl => '$baseUrl/api/mobile/admin/settings/';
  static String get adminSettingsUpdateUrl =>
      '$baseUrl/api/mobile/admin/settings/update/';
  static String get adminSettingsResetUrl =>
      '$baseUrl/api/mobile/admin/settings/reset/';
  static String get adminSettingsChangePasswordUrl =>
      '$baseUrl/api/mobile/admin/settings/change-password/';
  static String get adminSoundUploadUrl =>
      '$baseUrl/api/mobile/admin/settings/sounds/upload/';
  static String adminSoundDeleteUrl(int id) =>
      '$baseUrl/api/mobile/admin/settings/sounds/$id/delete/';
  static String dashboardUrl(String name, [int? year, int? month]) {
    String query = 'name=${Uri.encodeComponent(name)}';
    if (year != null && month != null) {
      query += '&year=$year&month=$month';
    }
    return '$baseUrl/api/mobile/dashboard/?$query';
  }

  static String analyticsUrl(String name, [String? monthKey]) {
    final queryParam = monthKey != null && monthKey.isNotEmpty
        ? '&month=$monthKey'
        : '';
    return '$baseUrl/api/mobile/analytics/?name=${Uri.encodeComponent(name)}$queryParam';
  }
}

/// Prominent red highlighted banner used across sign-in flows when access is denied.
Widget buildSignInErrorBanner(String message, {String approvalStatus = ''}) {
  final isPending = approvalStatus == 'pending';
  final isRejected = approvalStatus == 'rejected';
  final isApprovalBlocked = isPending || isRejected;
  final title = isPending
      ? 'SIGN-IN DISABLED • PENDING ADMIN APPROVAL'
      : isRejected
          ? 'REGISTRATION REJECTED'
          : 'SIGN-IN NOTICE';

  return Container(
    width: double.infinity,
    padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
    decoration: BoxDecoration(
      color: const Color(0xFFFEF2F2),
      borderRadius: BorderRadius.circular(14),
      border: Border.all(
        color: const Color(0xFFEF4444),
        width: isApprovalBlocked ? 1.6 : 1.2,
      ),
      boxShadow: [
        BoxShadow(
          color: const Color(0xFFEF4444).withValues(alpha: 0.12),
          blurRadius: 12,
          offset: const Offset(0, 4),
        ),
      ],
    ),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Container(
          padding: const EdgeInsets.all(6),
          decoration: BoxDecoration(
            color: const Color(0xFFFEE2E2),
            borderRadius: BorderRadius.circular(8),
          ),
          child: Icon(
            isPending
                ? Icons.lock_clock_rounded
                : isRejected
                    ? Icons.block_rounded
                    : Icons.error_outline_rounded,
            color: const Color(0xFFDC2626),
            size: 20,
          ),
        ),
        const SizedBox(width: 12),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (isApprovalBlocked) ...[
                Text(
                  title,
                  style: const TextStyle(
                    color: Color(0xFFDC2626),
                    fontSize: 11,
                    fontWeight: FontWeight.w800,
                    letterSpacing: 0.5,
                  ),
                ),
                const SizedBox(height: 4),
              ],
              Text(
                message,
                style: const TextStyle(
                  color: Color(0xFFB91C1C),
                  fontSize: 13.5,
                  fontWeight: FontWeight.w700,
                  height: 1.35,
                ),
              ),
            ],
          ),
        ),
      ],
    ),
  );
}

class LocationHelper {
  static double currentLat = 26.11807;
  static double currentLon = 91.81362;
  static double campusLat = 26.11807;
  static double campusLon = 91.81362;
  static double currentAccuracy = 15.0;
  static bool hasResolved = false;

  static bool isEmulatorLocation(double lat, double lon) {
    return (lat - 37.42).abs() < 0.1 && (lon - (-122.08)).abs() < 0.1;
  }

  static Future<Position?> getCurrentLocation() async {
    try {
      bool serviceEnabled = await Geolocator.isLocationServiceEnabled();
      if (!serviceEnabled) {
        return null;
      }

      LocationPermission permission = await Geolocator.checkPermission();
      if (permission == LocationPermission.denied) {
        permission = await Geolocator.requestPermission();
        if (permission == LocationPermission.denied) {
          return null;
        }
      }

      if (permission == LocationPermission.deniedForever) {
        return null;
      }

      Position position = await Geolocator.getCurrentPosition(
        locationSettings: const LocationSettings(
          accuracy: LocationAccuracy.high,
          timeLimit: Duration(seconds: 5),
        ),
      );

      if (isEmulatorLocation(position.latitude, position.longitude)) {
        currentLat = campusLat;
        currentLon = campusLon;
        currentAccuracy = 15.0;
      } else {
        currentLat = position.latitude;
        currentLon = position.longitude;
        currentAccuracy = position.accuracy > 0 ? position.accuracy : 15.0;
      }
      hasResolved = true;
      return position;
    } catch (_) {
      return null;
    }
  }
}

class ThemeController {
  static final ValueNotifier<ThemeMode> themeMode =
      ValueNotifier<ThemeMode>(ThemeMode.system);

  static void setTheme(String themeStr) {
    switch (themeStr.toLowerCase()) {
      case 'dark':
        themeMode.value = ThemeMode.dark;
        break;
      case 'light':
        themeMode.value = ThemeMode.light;
        break;
      default:
        themeMode.value = ThemeMode.system;
        break;
    }
  }

  static String get currentThemeStr {
    if (themeMode.value == ThemeMode.dark) return 'dark';
    if (themeMode.value == ThemeMode.light) return 'light';
    return 'system';
  }
}

/// Removes the default rectangular ink/splash highlight box on avatar menu buttons.
Widget buildNoSplashTapWrapper(
  BuildContext context, {
  required Widget child,
  ShapeBorder shape = const CircleBorder(),
}) {
  return Theme(
    data: Theme.of(context).copyWith(
      splashFactory: NoSplash.splashFactory,
      splashColor: Colors.transparent,
      highlightColor: Colors.transparent,
      hoverColor: Colors.transparent,
      focusColor: Colors.transparent,
    ),
    child: Material(
      type: MaterialType.transparency,
      shape: shape,
      clipBehavior: Clip.antiAlias,
      child: child,
    ),
  );
}

enum SnackBarType { info, success, warning, error }

void showModernSnackBar(
  BuildContext context, {
  required String message,
  String? title,
  SnackBarType type = SnackBarType.info,
  Duration duration = const Duration(seconds: 3),
  IconData? customIcon,
}) {
  final messenger = ScaffoldMessenger.of(context);
  messenger.hideCurrentSnackBar();

  Color bgColor;
  Color iconColor;
  Color iconBg;
  IconData icon;

  switch (type) {
    case SnackBarType.success:
      bgColor = const Color(0xFF064E3B);
      iconColor = const Color(0xFF34D399);
      iconBg = const Color(0xFF065F46);
      icon = Icons.check_circle_rounded;
      break;
    case SnackBarType.error:
      bgColor = const Color(0xFF450A0A);
      iconColor = const Color(0xFFF87171);
      iconBg = const Color(0xFF7F1D1D);
      icon = Icons.error_outline_rounded;
      break;
    case SnackBarType.warning:
      bgColor = const Color(0xFF451A03);
      iconColor = const Color(0xFFFBBF24);
      iconBg = const Color(0xFF78350F);
      icon = Icons.warning_amber_rounded;
      break;
    case SnackBarType.info:
      bgColor = const Color(0xFF0F172A);
      iconColor = const Color(0xFF38BDF8);
      iconBg = const Color(0xFF1E293B);
      icon = Icons.info_outline_rounded;
      break;
  }

  if (customIcon != null) {
    icon = customIcon;
  }

  messenger.showSnackBar(
    SnackBar(
      behavior: SnackBarBehavior.floating,
      backgroundColor: bgColor,
      elevation: 8,
      margin: const EdgeInsets.only(bottom: 24, left: 16, right: 16),
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(16),
        side: BorderSide(color: iconColor.withOpacity(0.35), width: 1.2),
      ),
      duration: duration,
      content: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          Container(
            padding: const EdgeInsets.all(8),
            decoration: BoxDecoration(
              color: iconBg,
              shape: BoxShape.circle,
            ),
            child: Icon(icon, color: iconColor, size: 20),
          ),
          const SizedBox(width: 14),
          Expanded(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (title != null && title.isNotEmpty) ...[
                  Text(
                    title,
                    style: TextStyle(
                      color: iconColor,
                      fontSize: 11,
                      fontWeight: FontWeight.w800,
                      letterSpacing: 0.6,
                    ),
                  ),
                  const SizedBox(height: 2),
                ],
                Text(
                  message,
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    height: 1.3,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    ),
  );
}

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final prefs = await SharedPreferences.getInstance();
  await ApiConfig.initialize();
  unawaited(ApiConfig.autoDiscover());
  final savedTheme = prefs.getString('selected_theme') ?? 'system';
  ThemeController.setTheme(savedTheme);
  runApp(const AttendanceMobileApp());
}

class AttendanceMobileApp extends StatelessWidget {
  const AttendanceMobileApp({super.key});

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<ThemeMode>(
      valueListenable: ThemeController.themeMode,
      builder: (context, currentMode, _) {
        return MaterialApp(
          title: 'Attendance System',
          debugShowCheckedModeBanner: false,
          themeMode: currentMode,
          theme: ThemeData(
            brightness: Brightness.light,
            scaffoldBackgroundColor: const Color(0xFFF8FAFC),
            cardColor: Colors.white,
            useMaterial3: true,
            fontFamily: 'Roboto',
            colorScheme: ColorScheme.fromSeed(
              seedColor: const Color(0xFF0066FF),
              brightness: Brightness.light,
              surface: Colors.white,
            ),
            snackBarTheme: SnackBarThemeData(
              behavior: SnackBarBehavior.floating,
              backgroundColor: const Color(0xFF0F172A),
              contentTextStyle: const TextStyle(
                color: Colors.white,
                fontSize: 13,
                fontWeight: FontWeight.w600,
              ),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(16),
              ),
              elevation: 8,
            ),
          ),
          darkTheme: ThemeData(
            brightness: Brightness.dark,
            scaffoldBackgroundColor: const Color(0xFF0B132B),
            cardColor: const Color(0xFF1C2541),
            useMaterial3: true,
            fontFamily: 'Roboto',
            colorScheme: ColorScheme.fromSeed(
              seedColor: const Color(0xFF0066FF),
              brightness: Brightness.dark,
              surface: const Color(0xFF1C2541),
            ),
            snackBarTheme: SnackBarThemeData(
              behavior: SnackBarBehavior.floating,
              backgroundColor: const Color(0xFF1C2541),
              contentTextStyle: const TextStyle(
                color: Colors.white,
                fontSize: 13,
                fontWeight: FontWeight.w600,
              ),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(16),
                side: const BorderSide(color: Color(0xFF334155), width: 1.2),
              ),
              elevation: 8,
            ),
          ),
          home: const WelcomeScreen(),
        );
      },
    );
  }
}

class WelcomeScreen extends StatelessWidget {
  const WelcomeScreen({super.key});

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: const Color(
        0xFFF8F9FA,
      ), // Very light gray/white matching the image
      appBar: AppBar(
        backgroundColor: Colors.transparent,
        elevation: 0,
        actions: [
          IconButton(
            icon: const Icon(Icons.settings, color: Color(0xFF94A3B8)),
            onPressed: () {
              showDialog(
                context: context,
                builder: (context) => const ApiSettingsDialog(),
              );
            },
          ),
        ],
      ),
      body: SafeArea(
        child: LayoutBuilder(
          builder: (context, constraints) => SingleChildScrollView(
            child: ConstrainedBox(
              constraints: BoxConstraints(minHeight: constraints.maxHeight),
              child: IntrinsicHeight(
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 24.0,
                    vertical: 24.0,
                  ),
                  child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              const Spacer(),
              // Mobile Hero Icon with Badge
              SizedBox(
                width: 150,
                height: 150,
                child: Stack(
                  alignment: Alignment.center,
                  children: [
                    Container(
                      width: 150,
                      height: 150,
                      decoration: const BoxDecoration(
                        color: Color(0xFFE0F7FA), // Light cyan
                        shape: BoxShape.circle,
                      ),
                      child: const Icon(
                        Icons.portrait_rounded, // Better face icon
                        color: Color(0xFF00E5FF), // Cyan
                        size: 72,
                      ),
                    ),
                    Positioned(
                      bottom: 8,
                      right: 18,
                      child: Container(
                        width: 36,
                        height: 36,
                        decoration: BoxDecoration(
                          color: const Color(0xFF00E5FF), // Cyan
                          shape: BoxShape.circle,
                          border: Border.all(
                            color: const Color(0xFFF8F9FA),
                            width: 3,
                          ),
                        ),
                        child: const Icon(
                          Icons.verified_user_rounded,
                          color: Colors.white,
                          size: 20,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 40),

              // Hero Title
              const Text(
                'Attendance Pro',
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 28,
                  fontWeight: FontWeight.w900,
                  color: Color(0xFF0F172A),
                  fontFamily: 'Roboto',
                ),
              ),
              const SizedBox(height: 12),

              // Hero Description
              const Text(
                'Effortless check-ins with secure\nface recognition technology.',
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 14,
                  color: Color(0xFF64748B),
                  fontWeight: FontWeight.w500,
                  height: 1.5,
                ),
              ),
              const Spacer(),

              // Sign In Button
              SizedBox(
                width: double.infinity,
                height: 56,
                child: ElevatedButton.icon(
                  onPressed: () {
                    Navigator.of(context).push(
                      MaterialPageRoute(
                        builder: (context) => const SignInScannerScreen(),
                      ),
                    );
                  },
                  icon: const Icon(Icons.login_rounded, size: 20),
                  label: const Text(
                    'Sign In',
                    style: TextStyle(fontSize: 16, fontWeight: FontWeight.w800),
                  ),
                  style:
                      ElevatedButton.styleFrom(
                        backgroundColor: const Color(0xFF00E5FF), // Cyan
                        foregroundColor: Colors.white,
                        elevation: 0,
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(9999),
                        ),
                      ).copyWith(
                        shadowColor: WidgetStateProperty.all(
                          const Color(0xFF00E5FF).withValues(alpha: 0.4),
                        ),
                        elevation: WidgetStateProperty.resolveWith<double>((
                          Set<WidgetState> states,
                        ) {
                          if (states.contains(WidgetState.pressed)) return 4;
                          return 8;
                        }),
                      ),
                ),
              ),
              const SizedBox(height: 16),

              // Register Face Button
              SizedBox(
                width: double.infinity,
                height: 56,
                child: ElevatedButton.icon(
                  onPressed: () {
                    Navigator.of(context).push(
                      MaterialPageRoute(
                        builder: (context) => const RegistrationScreen(),
                      ),
                    );
                  },
                  icon: const Icon(Icons.person_add_alt_1_rounded, size: 20),
                  label: const Text(
                    'Register Face',
                    style: TextStyle(fontSize: 16, fontWeight: FontWeight.w800),
                  ),
                  style: ElevatedButton.styleFrom(
                    foregroundColor: const Color(0xFF0F172A), // Dark text
                    backgroundColor: const Color(0xFFE2E8F0), // Light grey
                    elevation: 0,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(9999),
                    ),
                  ),
                ),
              ),
              const SizedBox(height: 24),

              // Forgot password link
              TextButton(
                onPressed: () {},
                child: const Text(
                  'Forgot your password?',
                  style: TextStyle(
                    color: Color(0xFF00E5FF), // Cyan
                    fontWeight: FontWeight.w700,
                    fontSize: 14,
                  ),
                ),
              ),
              const SizedBox(height: 16),

              // Security Note
              const Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Icon(
                    Icons.info_outline_rounded,
                    color: Color(0xFF64748B),
                    size: 16,
                  ),
                  SizedBox(width: 8),
                  Text(
                    'Securely encrypted biometric data',
                    style: TextStyle(
                      color: Color(0xFF64748B),
                      fontSize: 12,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class SignInScannerScreen extends StatefulWidget {
  const SignInScannerScreen({super.key});

  @override
  State<SignInScannerScreen> createState() => _SignInScannerScreenState();
}

class _SignInScannerScreenState extends State<SignInScannerScreen> {
  CameraController? _cameraController;
  bool _hasPermission = false;
  bool _isLoading = false;
  String _errorMessage = '';
  String _approvalStatus = '';

  @override
  void initState() {
    super.initState();
    _checkPermissionAndInitialize();
  }

  Future<void> _checkPermissionAndInitialize() async {
    final status = await Permission.camera.status;
    if (status.isGranted) {
      await _initializeCamera();
    }
  }

  Future<void> _requestPermission() async {
    final status = await Permission.camera.request();
    if (status.isGranted) {
      await _initializeCamera();
    } else {
      setState(() {
        _hasPermission = false;
        _errorMessage = 'Camera permission is required.';
      });
    }
  }

  Future<void> _initializeCamera() async {
    try {
      final cameras = await availableCameras();
      if (cameras.isEmpty) {
        setState(() {
          _errorMessage = 'No camera found.';
        });
        return;
      }

      final frontCamera = cameras.firstWhere(
        (camera) => camera.lensDirection == CameraLensDirection.front,
        orElse: () => cameras.first,
      );

      _cameraController = CameraController(
        frontCamera,
        ResolutionPreset.medium,
        enableAudio: false,
      );

      await _cameraController!.initialize();
      if (mounted) {
        setState(() {
          _hasPermission = true;
          _errorMessage = '';
        });
      }
    } catch (e) {
      setState(() {
        _errorMessage = 'Error initializing camera: ';
      });
    }
  }

  @override
  void dispose() {
    _cameraController?.dispose();
    super.dispose();
  }

  Future<void> _scanNow() async {
    if (_cameraController == null || !_cameraController!.value.isInitialized) {
      return;
    }
    if (_isLoading) {
      return;
    }

    setState(() {
      _isLoading = true;
      _errorMessage = '';
      _approvalStatus = '';
    });

    try {
      final image = await _cameraController!.takePicture();
      final bytes = await image.readAsBytes();
      final base64Image = base64Encode(bytes);

      final response = await ApiConfig.post(
        ApiConfig.signInScanUrl,
        headers: {'Content-Type': 'application/json'},
        body: jsonEncode({'image': base64Image}),
        timeout: const Duration(seconds: 25),
      );

      Map<String, dynamic> data = {};
      try {
        final decoded = jsonDecode(response.body);
        if (decoded is Map<String, dynamic>) {
          data = decoded;
        }
      } catch (_) {}

      if (response.statusCode == 200 && data['success'] == true) {
        if (!mounted) return;
        Navigator.of(context).pushReplacement(
          MaterialPageRoute(
            builder: (context) => data['role'] == 'admin'
                ? const AdminDashboardScreen()
                : DashboardScreen(
                    userName: data['name'],
                    userRole: data['role'] ?? '',
                  ),
          ),
        );
      } else {
        setState(() {
          _approvalStatus = (data['approval_status'] ?? '').toString();
          _errorMessage =
              (data['error'] ?? data['message'] ?? 'Sign in failed.')
                  .toString();
        });
      }
    } on TimeoutException {
      setState(() {
        _errorMessage =
            'Connection timed out trying to reach ${ApiConfig.baseUrl}. Tap the settings icon on Home or start Django on port 8000.';
      });
    } on SocketException {
      setState(() {
        _errorMessage =
            'Could not connect to ${ApiConfig.baseUrl}. Make sure Django is running on port 8000 or set the PC IP in Server Configuration.';
      });
    } on http.ClientException {
      setState(() {
        _errorMessage =
            'Could not reach server at ${ApiConfig.baseUrl}. Make sure Django is running on port 8000.';
      });
    } catch (e) {
      setState(() {
        _errorMessage = 'Sign in error: $e';
      });
    } finally {
      if (mounted) {
        setState(() {
          _isLoading = false;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: const Color(0xFFF8FAFC),
      appBar: AppBar(
        backgroundColor: const Color(0xFFF8FAFC),
        elevation: 0,
        centerTitle: true,
        leading: GestureDetector(
          onTap: () => Navigator.of(context).pop(),
          child: Container(
            color: Colors.transparent,
            padding: const EdgeInsets.all(16.0),
            child: const Icon(
              Icons.arrow_back_ios_new_rounded,
              color: Color(0xFF0F172A),
              size: 20,
            ),
          ),
        ),
        title: const Text(
          'Sign In',
          style: TextStyle(
            color: Color(0xFF0F172A),
            fontSize: 18,
            fontWeight: FontWeight.w800,
          ),
        ),
        bottom: PreferredSize(
          preferredSize: const Size.fromHeight(1.0),
          child: Container(color: const Color(0xFFE2E8F0), height: 1.0),
        ),
      ),
      body: SingleChildScrollView(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 24.0, vertical: 32.0),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              const Text(
                'Welcome Back',
                style: TextStyle(
                  fontSize: 34,
                  fontWeight: FontWeight.w900,
                  color: Color(0xFF00D4FF),
                  letterSpacing: -0.5,
                ),
              ),
              const SizedBox(height: 12),
              const Text(
                'Verify your identity to log your\nattendance for today.',
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 16,
                  color: Color(0xFF64748B),
                  fontWeight: FontWeight.w500,
                  height: 1.4,
                ),
              ),
              const SizedBox(height: 32),

              Container(
                width: 240,
                height: 240,
                clipBehavior: Clip.hardEdge,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: Colors
                      .black, // Dark background to verify if camera is rendering
                  border: Border.all(color: const Color(0xFFEBF8FF), width: 12),
                ),
                child: _hasPermission && _cameraController != null
                    ? (_cameraController!.value.isInitialized
                          ? FittedBox(
                              fit: BoxFit.cover,
                              child: SizedBox(
                                width:
                                    _cameraController!
                                        .value
                                        .previewSize
                                        ?.height ??
                                    480,
                                height:
                                    _cameraController!
                                        .value
                                        .previewSize
                                        ?.width ??
                                    640,
                                child: CameraPreview(_cameraController!),
                              ),
                            )
                          : const Center(
                              child: CircularProgressIndicator(
                                color: Colors.white,
                              ),
                            ))
                    : const SizedBox.shrink(),
              ),
              const SizedBox(height: 32),

              // Permission Box
              if (!_hasPermission) ...[
                GestureDetector(
                  onTap: _requestPermission,
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 48,
                      vertical: 16,
                    ),
                    decoration: BoxDecoration(
                      color: const Color(0xFFEFF6FF), // very light blue
                      borderRadius: BorderRadius.circular(30),
                      border: Border.all(color: const Color(0xFFBFDBFE)),
                    ),
                    child: const Text(
                      'Allow camera\npermission!',
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        color: Color(0xFFDC2626), // red
                        fontWeight: FontWeight.w700,
                        fontSize: 15,
                        height: 1.3,
                      ),
                    ),
                  ),
                ),
                const SizedBox(height: 16),
              ],

              if (_errorMessage.isNotEmpty) ...[
                buildSignInErrorBanner(
                  _errorMessage,
                  approvalStatus: _approvalStatus,
                ),
                const SizedBox(height: 16),
              ],

              // Scan Now Button
              SizedBox(
                width: 200,
                height: 52,
                child: ElevatedButton.icon(
                  onPressed: _hasPermission && !_isLoading ? _scanNow : null,
                  icon: _isLoading
                      ? const SizedBox(
                          width: 20,
                          height: 20,
                          child: CircularProgressIndicator(
                            color: Colors.white,
                            strokeWidth: 2,
                          ),
                        )
                      : const Icon(
                          Icons.center_focus_strong_rounded,
                          size: 20,
                          color: Colors.white,
                        ),
                  label: Text(
                    _isLoading ? 'Scanning...' : 'Scan Now',
                    style: const TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.w700,
                      color: Colors.white,
                    ),
                  ),
                  style: ElevatedButton.styleFrom(
                    backgroundColor: const Color(0xFF007BFF),
                    disabledBackgroundColor: Colors.grey.shade400,
                    elevation: 0,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(30),
                    ),
                  ),
                ),
              ),
              const SizedBox(height: 24),

              // Having trouble
              const Text(
                'Having trouble with the camera?',
                style: TextStyle(
                  color: Color(0xFF94A3B8),
                  fontSize: 14,
                  fontWeight: FontWeight.w500,
                ),
              ),
              const SizedBox(height: 16),

              // Manual Login Box
              GestureDetector(
                onTap: () {
                  Navigator.of(context).push(
                    MaterialPageRoute(
                      builder: (context) => const ManualLoginScreen(),
                    ),
                  );
                },
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 20,
                    vertical: 18,
                  ),
                  decoration: BoxDecoration(
                    color: Colors.white,
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(color: const Color(0xFFE2E8F0)),
                  ),
                  child: Row(
                    children: [
                      const Icon(
                        Icons.login_rounded,
                        color: Color(0xFF64748B),
                        size: 22,
                      ),
                      const SizedBox(width: 12),
                      const Text(
                        'Manual Login',
                        style: TextStyle(
                          color: Color(0xFF0F172A),
                          fontWeight: FontWeight.w700,
                          fontSize: 16,
                        ),
                      ),
                      const Spacer(),
                      const Icon(
                        Icons.chevron_right_rounded,
                        color: Color(0xFF94A3B8),
                        size: 22,
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 48),

              // Bottom section
              Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  const Text(
                    "Don't have an account? ",
                    style: TextStyle(
                      color: Color(0xFF64748B),
                      fontSize: 14,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                  GestureDetector(
                    onTap: () {
                      Navigator.of(context).push(
                        MaterialPageRoute(
                          builder: (context) => const RegistrationScreen(),
                        ),
                      );
                    },
                    child: const Text(
                      'Register Now',
                      style: TextStyle(
                        color: Color(0xFF007BFF),
                        fontSize: 14,
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 16),
              Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  const Icon(
                    Icons.verified_user_rounded,
                    color: Color(0xFF10B981),
                    size: 16,
                  ),
                  const SizedBox(width: 6),
                  const Text(
                    'Enterprise-grade biometric security active',
                    style: TextStyle(
                      color: Color(0xFF94A3B8),
                      fontSize: 13,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class ManualLoginScreen extends StatefulWidget {
  const ManualLoginScreen({super.key});

  @override
  State<ManualLoginScreen> createState() => _ManualLoginScreenState();
}

class _ManualLoginScreenState extends State<ManualLoginScreen> {
  final _emailController = TextEditingController();
  final _passwordController = TextEditingController();
  bool _isLoading = false;
  String _errorMessage = '';
  String _approvalStatus = '';
  bool _obscurePassword = true;

  Future<void> _login() async {
    final email = _emailController.text.trim();
    final password = _passwordController.text.trim();

    if (email.isEmpty || password.isEmpty) {
      setState(() {
        _errorMessage = 'Please fill in all fields';
        _approvalStatus = '';
      });
      return;
    }

    setState(() {
      _isLoading = true;
      _errorMessage = '';
      _approvalStatus = '';
    });

    try {
      final response = await ApiConfig.post(
        ApiConfig.loginUrl,
        headers: {'Content-Type': 'application/json'},
        body: jsonEncode({'username': email, 'password': password}),
        timeout: const Duration(seconds: 10),
      );

      Map<String, dynamic> data = {};
      try {
        final decoded = jsonDecode(response.body);
        if (decoded is Map<String, dynamic>) {
          data = decoded;
        }
      } catch (_) {}

      if (response.statusCode == 200 && data['success'] == true) {
        if (!mounted) return;
        Navigator.of(context).pushReplacement(
          MaterialPageRoute(
            builder: (context) => data['role'] == 'admin'
                ? const AdminDashboardScreen()
                : DashboardScreen(
                    userName: data['name'],
                    userRole: data['role'] ?? '',
                  ),
          ),
        );
      } else {
        setState(() {
          _approvalStatus = (data['approval_status'] ?? '').toString();
          _errorMessage =
              (data['error'] ??
                      data['message'] ??
                      'Login failed. Please check your credentials.')
                  .toString();
        });
      }
    } on TimeoutException {
      setState(() {
        _errorMessage =
            'Connection timed out. Make sure the backend server is running on port 8000 or tap Configure Server below.';
      });
    } on SocketException {
      setState(() {
        _errorMessage =
            'Could not connect to ${ApiConfig.baseUrl}. Make sure your Django server is running or tap Configure Server below.';
      });
    } on http.ClientException {
      setState(() {
        _errorMessage =
            'Could not connect to ${ApiConfig.baseUrl}. Make sure your Django server is running or tap Configure Server below.';
      });
    } catch (e) {
      setState(() {
        _errorMessage = 'Login error: $e';
      });
    } finally {
      if (mounted) {
        setState(() {
          _isLoading = false;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: const Color(0xFFF8FAFC),
      appBar: AppBar(
        backgroundColor: const Color(0xFFF8FAFC),
        elevation: 0,
        centerTitle: true,
        leading: GestureDetector(
          onTap: () {
            if (Navigator.of(context).canPop()) {
              Navigator.of(context).pop();
            }
          },
          child: Container(
            color: Colors.transparent,
            padding: const EdgeInsets.all(16.0),
            child: const Icon(
              Icons.arrow_back_ios_new_rounded,
              color: Color(0xFF0F172A),
              size: 20,
            ),
          ),
        ),
        title: const Text(
          'Manual Login',
          style: TextStyle(
            color: Color(0xFF0F172A),
            fontSize: 18,
            fontWeight: FontWeight.w800,
          ),
        ),
        bottom: PreferredSize(
          preferredSize: const Size.fromHeight(1.0),
          child: Container(color: const Color(0xFFE2E8F0), height: 1.0),
        ),
      ),
      body: SafeArea(
        child: Column(
          children: [
            // Main Content
            Expanded(
              child: SingleChildScrollView(
                padding: const EdgeInsets.symmetric(
                  horizontal: 24,
                  vertical: 40,
                ),
                child: Column(
                  children: [
                    // Cyan Icon Box
                    Container(
                      width: 75,
                      height: 75,
                      decoration: BoxDecoration(
                        color: const Color(0xFF00F0FF),
                        borderRadius: BorderRadius.circular(20),
                        boxShadow: [
                          BoxShadow(
                            color: const Color(
                              0xFF00F0FF,
                            ).withValues(alpha: 0.4),
                            blurRadius: 25,
                            offset: const Offset(0, 10),
                          ),
                        ],
                      ),
                      child: const Icon(
                        Icons.person_outline_rounded,
                        color: Color(0xFF0F172A),
                        size: 40,
                      ),
                    ),
                    const SizedBox(height: 24),

                    // Subtitle
                    const Text(
                      'Enter your credentials to continue',
                      style: TextStyle(color: Color(0xFF64748B), fontSize: 14),
                    ),
                    const SizedBox(height: 24),

                    if (_errorMessage.isNotEmpty)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 16),
                        child: Column(
                          children: [
                            buildSignInErrorBanner(
                              _errorMessage,
                              approvalStatus: _approvalStatus,
                            ),
                            if (_errorMessage.contains('Could not connect') ||
                                _errorMessage.contains('timed out')) ...[
                              const SizedBox(height: 8),
                              TextButton.icon(
                                onPressed: () {
                                  showDialog(
                                    context: context,
                                    builder: (context) =>
                                        const ApiSettingsDialog(),
                                  );
                                },
                                icon: const Icon(
                                  Icons.settings_ethernet_rounded,
                                  size: 16,
                                  color: Color(0xFF0066FF),
                                ),
                                label: const Text(
                                  'Configure / Auto-Detect Server',
                                  style: TextStyle(
                                    color: Color(0xFF0066FF),
                                    fontWeight: FontWeight.w700,
                                    fontSize: 13,
                                  ),
                                ),
                              ),
                            ],
                          ],
                        ),
                      ),

                    // Email Input Group
                    Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Padding(
                          padding: const EdgeInsets.only(left: 4, bottom: 8),
                          child: Text(
                            'EMAIL',
                            style: TextStyle(
                              color: const Color(0xFF64748B),
                              fontSize: 11,
                              fontWeight: FontWeight.w700,
                              letterSpacing: 1.2,
                            ),
                          ),
                        ),
                        Container(
                          height: 56,
                          decoration: BoxDecoration(
                            color: Colors.white,
                            borderRadius: BorderRadius.circular(14),
                            boxShadow: [
                              BoxShadow(
                                color: Colors.black.withValues(alpha: 0.02),
                                blurRadius: 10,
                                offset: const Offset(0, 2),
                              ),
                            ],
                          ),
                          child: TextField(
                            controller: _emailController,
                            keyboardType: TextInputType.emailAddress,
                            decoration: InputDecoration(
                              hintText: 'name@company.com',
                              hintStyle: TextStyle(
                                color: Colors.grey.shade400,
                                fontSize: 15,
                              ),
                              prefixIcon: const Icon(
                                Icons.email_rounded,
                                color: Color(0xFF94A3B8),
                                size: 20,
                              ),
                              border: InputBorder.none,
                              contentPadding: const EdgeInsets.symmetric(
                                vertical: 18,
                              ),
                            ),
                            style: const TextStyle(
                              color: Color(0xFF334155),
                              fontSize: 15,
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 20),

                    // Password Input Group
                    Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Padding(
                          padding: const EdgeInsets.only(left: 4, bottom: 8),
                          child: Text(
                            'PASSWORD',
                            style: TextStyle(
                              color: const Color(0xFF64748B),
                              fontSize: 11,
                              fontWeight: FontWeight.w700,
                              letterSpacing: 1.2,
                            ),
                          ),
                        ),
                        Container(
                          height: 56,
                          decoration: BoxDecoration(
                            color: Colors.white,
                            borderRadius: BorderRadius.circular(14),
                            boxShadow: [
                              BoxShadow(
                                color: Colors.black.withValues(alpha: 0.02),
                                blurRadius: 10,
                                offset: const Offset(0, 2),
                              ),
                            ],
                          ),
                          child: TextField(
                            controller: _passwordController,
                            obscureText: _obscurePassword,
                            decoration: InputDecoration(
                              hintText: '••••••••',
                              hintStyle: TextStyle(
                                color: Colors.grey.shade400,
                                fontSize: 15,
                              ),
                              prefixIcon: const Icon(
                                Icons.lock_rounded,
                                color: Color(0xFF94A3B8),
                                size: 20,
                              ),
                              suffixIcon: IconButton(
                                icon: Icon(
                                  _obscurePassword
                                      ? Icons.visibility_rounded
                                      : Icons.visibility_off_rounded,
                                  color: const Color(0xFF94A3B8),
                                  size: 20,
                                ),
                                onPressed: () {
                                  setState(() {
                                    _obscurePassword = !_obscurePassword;
                                  });
                                },
                              ),
                              border: InputBorder.none,
                              contentPadding: const EdgeInsets.symmetric(
                                vertical: 18,
                              ),
                            ),
                            style: const TextStyle(
                              color: Color(0xFF334155),
                              fontSize: 15,
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 12),

                    // Forgot Password
                    Align(
                      alignment: Alignment.centerRight,
                      child: TextButton(
                        onPressed: () {},
                        style: TextButton.styleFrom(
                          padding: EdgeInsets.zero,
                          minimumSize: Size.zero,
                          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        ),
                        child: const Text(
                          'Forgot Password?',
                          style: TextStyle(
                            color: Color(0xFF00BCD4),
                            fontSize: 13,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(height: 24),

                    // Submit Button
                    SizedBox(
                      width: double.infinity,
                      height: 56,
                      child: ElevatedButton(
                        onPressed: _isLoading ? null : _login,
                        style:
                            ElevatedButton.styleFrom(
                              backgroundColor: const Color(0xFF00F0FF),
                              foregroundColor: const Color(0xFF0F172A),
                              elevation: 0,
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(9999),
                              ),
                            ).copyWith(
                              shadowColor: WidgetStateProperty.all(
                                const Color(0xFF00F0FF).withValues(alpha: 0.4),
                              ),
                              elevation: WidgetStateProperty.resolveWith<double>((
                                Set<WidgetState> states,
                              ) {
                                if (states.contains(WidgetState.pressed))
                                  return 4;
                                return 8; // Default elevation (simulates box-shadow)
                              }),
                            ),
                        child: _isLoading
                            ? const SizedBox(
                                width: 24,
                                height: 24,
                                child: CircularProgressIndicator(
                                  color: Color(0xFF0F172A),
                                  strokeWidth: 2,
                                ),
                              )
                            : const Text(
                                'Sign In',
                                style: TextStyle(
                                  fontSize: 16,
                                  fontWeight: FontWeight.w800,
                                ),
                              ),
                      ),
                    ),
                    const SizedBox(height: 24),

                    // Face Recognition Link
                    TextButton.icon(
                      onPressed: () {
                        if (Navigator.of(context).canPop()) {
                          Navigator.of(context).pop();
                        } else {
                          Navigator.of(context).pushReplacement(
                            MaterialPageRoute(
                              builder: (context) => const SignInScannerScreen(),
                            ),
                          );
                        }
                      },
                      icon: const Icon(
                        Icons.face_retouching_natural_rounded,
                        color: Color(0xFF94A3B8),
                        size: 18,
                      ),
                      label: const Text(
                        'Use Face Recognition instead',
                        style: TextStyle(
                          color: Color(0xFF94A3B8),
                          fontSize: 14,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                    const SizedBox(height: 16),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        const Text(
                          'Not registered? ',
                          style: TextStyle(
                            color: Color(0xFF64748B),
                            fontSize: 14,
                          ),
                        ),
                        GestureDetector(
                          onTap: () {
                            Navigator.of(context).push(
                              MaterialPageRoute(
                                builder: (context) =>
                                    const RegistrationScreen(),
                              ),
                            );
                          },
                          child: const Text(
                            'Sign Up',
                            style: TextStyle(
                              color: Color(0xFF00BCD4),
                              fontSize: 14,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  @override
  void dispose() {
    _emailController.dispose();
    _passwordController.dispose();
    super.dispose();
  }
}

class DashboardScreen extends StatefulWidget {
  final String userName;
  final String userRole;

  const DashboardScreen({
    super.key,
    required this.userName,
    required this.userRole,
  });

  @override
  State<DashboardScreen> createState() => _DashboardScreenState();
}

class _DashboardScreenState extends State<DashboardScreen> {
  int _currentIndex = 0;
  late Timer _timer;
  DateTime _currentTime = DateTime.now();

  // Settings state toggles
  final bool _autoFaceRecognition = true;
  final bool _livenessCheck = true;
  final bool _gpsHighAccuracy = true;
  final bool _morningReminder = true;
  final bool _eveningReminder = true;
  final bool _soundEffects = true;

  // Dynamic User Settings State (Matching UI/UX Design)
  bool _attendanceAlertEnabled = true;
  String _selectedSound = "Sound 1 (Standard Chime)";
  List<Map<String, String>> _availableSounds = [
    {
      "label": "Sound 1 (Standard Chime)",
      "file": "Sound 1.wav",
      "url": "/static/Sound 1.wav",
    },
    {
      "label": "Sound 2 (Soft Bell)",
      "file": "Sound 2.wav",
      "url": "/static/Sound 2.wav",
    },
    {
      "label": "Sound 3 (Gentle Chime)",
      "file": "Sound 3.wav",
      "url": "/static/Sound 3.wav",
    },
    {
      "label": "Sound 4 (Digital Pulse)",
      "file": "Sound 4.wav",
      "url": "/static/Sound 4.wav",
    },
    {
      "label": "Sound 5 (Marimba Tone)",
      "file": "Sound 5.wav",
      "url": "/static/Sound 5.wav",
    },
    {
      "label": "Sound 6 (Clear Ping)",
      "file": "Sound 6.wav",
      "url": "/static/Sound 6.wav",
    },
    {
      "label": "Sound 7 (Echo Ding)",
      "file": "Sound 7.wav",
      "url": "/static/Sound 7.wav",
    },
    {
      "label": "Sound 8 (Harp Melody)",
      "file": "Sound 8.wav",
      "url": "/static/Sound 8.wav",
    },
    {
      "label": "Sound 9 (Classic Bell)",
      "file": "Sound 9.wav",
      "url": "/static/Sound 9.wav",
    },
    {
      "label": "Sound 10 (Modern Alert)",
      "file": "Sound 10.wav",
      "url": "/static/Sound 10.wav",
    },
  ];
  String _selectedTheme = "system"; // 'system', 'light', 'dark'
  String _adminReminderTime = "08:30 AM";
  String _adminReminderInterval = "Daily Reminders";
  bool _isPlayingSound = false;
  Timer? _soundPlayTimer;

  // Analytics / History State
  List<Map<String, dynamic>> _historyRecords = [];
  bool _isLoadingAnalytics = true;
  String _totalHours = "0.0";
  double _totalHoursProgress = 0.0;
  String _avgStart = "--:--";
  String _avgStartPeriod = "";
  bool _avgIsOnTime = true;
  String _selectedMonthName = "All Records";
  String? _selectedMonthKey;
  List<Map<String, dynamic>> _availableMonths = [];
  bool _showAllRecords = false;
  bool _isSearching = false;
  final TextEditingController _searchController = TextEditingController();
  String _searchQuery = "";

  // Dynamic Dashboard / Home State
  double _weeklyHours = 0.0;
  String _weeklyHoursText = "0.0 Hrs";
  int _goalProgressPct = 0;
  double _hoursLeft = 40.0;
  String _hoursLeftText = "40.0 hours left to reach your weekly goal.";
  DateTime _selectedCalendarMonth = DateTime(
    DateTime.now().year,
    DateTime.now().month,
    1,
  );
  List<int> _presentDays = [];
  List<Map<String, dynamic>> _recentDashboardLogs = [];
  bool _isDashboardLoading = true;

  // Live Location & Campus Geofence State
  double _currentLat = LocationHelper.currentLat;
  double _currentLon = LocationHelper.currentLon;
  double _currentAcc = LocationHelper.currentAccuracy;
  double _campusLat = 26.11807;
  double _campusLon = 91.81362;
  double _campusRadius = 100.0;
  String _campusName = "Guwahati Central Hub";
  String _liveMapType = 'm'; // 'm' = Roadmap, 'y' = Satellite Hybrid
  bool _isLocationLoading = false;
  StreamSubscription<Position>? _positionStreamSub;
  final MapController _mapController = MapController();

  // Dynamic Profile State
  late String _profileFullName = widget.userName;
  String _profileDob = "";
  String _profileGender = "Male";
  String _profileEmail = "";
  String _profileRole = "";
  bool _isLoadingProfile = false;
  String _avatarType = "registered";
  int _avatarCacheBuster = DateTime.now().millisecondsSinceEpoch;
  bool _isUpdatingAvatar = false;

  @override
  void initState() {
    super.initState();
    _profileFullName = widget.userName;
    _fetchDashboardData();
    _fetchAnalyticsData();
    _fetchProfileData();
    _fetchLiveLocation();
    _initLiveLocationStream();
    _loadLocalSettings();
    _fetchSettingsData();

    _timer = Timer.periodic(const Duration(seconds: 1), (timer) {
      setState(() {
        _currentTime = DateTime.now();
      });
    });
  }

  Future<void> _fetchProfileData() async {
    setState(() {
      _isLoadingProfile = true;
    });
    try {
      final response = await ApiConfig.get(
        '${ApiConfig.profileUrl}?name=${Uri.encodeComponent(widget.userName)}',
        timeout: const Duration(seconds: 8),
      );
      if (response.statusCode == 200) {
        final data = json.decode(response.body);
        if (data is Map<String, dynamic>) {
          setState(() {
            _profileFullName =
                data['full_name']?.toString() ??
                data['name']?.toString() ??
                widget.userName;
            final rawDob =
                data['dob_formatted']?.toString() ??
                data['dob_display']?.toString() ??
                "";
            _profileDob = rawDob.trim();
            _profileGender = data['gender']?.toString() ?? "Male";
            _profileEmail = data['email']?.toString() ?? "";
            final rawRole =
                data['role_label']?.toString() ??
                data['role']?.toString() ??
                "";
            _profileRole = rawRole.trim();
            _avatarType = data['avatar_type']?.toString() ?? "registered";
            _avatarCacheBuster = DateTime.now().millisecondsSinceEpoch;
          });
        }
      }
    } catch (e) {
      debugPrint("Error fetching profile: $e");
    } finally {
      if (mounted) {
        setState(() {
          _isLoadingProfile = false;
        });
      }
    }
  }

  Future<void> _loadLocalSettings() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (prefs.containsKey('attendance_alert_enabled')) {
        setState(() {
          _attendanceAlertEnabled =
              prefs.getBool('attendance_alert_enabled') ?? true;
        });
      }
      if (prefs.containsKey('selected_sound')) {
        setState(() {
          _selectedSound =
              prefs.getString('selected_sound') ?? "Sound 1 (Standard Chime)";
        });
      }
      if (prefs.containsKey('selected_theme')) {
        final t = prefs.getString('selected_theme') ?? "system";
        setState(() {
          _selectedTheme = t;
        });
        ThemeController.setTheme(t);
      }
    } catch (e) {
      debugPrint("Error reading local preferences: $e");
    }
  }

  Future<void> _fetchSettingsData() async {
    try {
      final response = await ApiConfig.get(
        '${ApiConfig.mobileSettingsUrl}?name=${Uri.encodeComponent(widget.userName)}',
        timeout: const Duration(seconds: 8),
      );
      if (response.statusCode == 200) {
        final data = json.decode(response.body);
        if (data is Map<String, dynamic> && data['success'] == true) {
          setState(() {
            if (data['attendance_alert'] != null) {
              _attendanceAlertEnabled = data['attendance_alert'] == true;
            }
            if (data['reminder_time_display'] != null) {
              _adminReminderTime = data['reminder_time_display'].toString();
            }
            if (data['reminder_interval'] != null) {
              _adminReminderInterval = data['reminder_interval'].toString();
            }
            if (data['email'] != null && data['email'].toString().isNotEmpty) {
              _profileEmail = data['email'].toString();
            }
            if (data['selected_sound'] != null &&
                data['selected_sound'].toString().isNotEmpty) {
              _selectedSound = data['selected_sound'].toString();
            }
            if (data['theme'] != null && data['theme'].toString().isNotEmpty) {
              final t = data['theme'].toString();
              _selectedTheme = t;
              ThemeController.setTheme(t);
            }
            if (data['sounds'] is List) {
              final list = (data['sounds'] as List)
                  .map(
                    (e) => {
                      "label":
                          e['label']?.toString() ??
                          e['file']?.toString() ??
                          "Sound",
                      "file": e['file']?.toString() ?? "",
                      "url": e['url']?.toString() ?? "",
                    },
                  )
                  .toList();
              if (list.isNotEmpty) {
                _availableSounds = list;
              }
            }
          });
        }
      }
    } catch (e) {
      debugPrint("Error fetching remote settings: $e");
    }
  }

  Future<void> _saveSettingsToServer() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('attendance_alert_enabled', _attendanceAlertEnabled);
    await prefs.setString('selected_sound', _selectedSound);
    await prefs.setString('selected_theme', _selectedTheme);

    try {
      await ApiConfig.post(
        ApiConfig.mobileSettingsUpdateUrl,
        headers: {'Content-Type': 'application/json'},
        body: json.encode({
          'name': widget.userName,
          'attendance_alert': _attendanceAlertEnabled,
          'selected_sound': _selectedSound,
          'theme': _selectedTheme,
          'email': _profileEmail,
        }),
        timeout: const Duration(seconds: 5),
      );
    } catch (e) {
      debugPrint("Error persisting settings to server: $e");
    }
  }

  static const MethodChannel _audioChannel = MethodChannel(
    'com.example.mobile_app/audio',
  );

  Future<void> _playAudioFromUrl(String audioUrl, String soundName) async {
    try {
      // Extract raw identifier (e.g. "sound_1" from "Sound 1 (Standard Chime)" or "Sound 1.wav")
      String rawName = "";
      final reg = RegExp(r'Sound\s*(\d+)', caseSensitive: false);
      final match = reg.firstMatch(soundName);
      if (match != null) {
        rawName = "sound_${match.group(1)}";
      }

      await _audioChannel.invokeMethod('play', {
        'rawName': rawName,
        'url': audioUrl,
      });
    } catch (e) {
      debugPrint("Audio playback error: $e");
    }
  }

  Future<void> _stopAudio() async {
    try {
      await _audioChannel.invokeMethod('stop');
    } catch (e) {
      debugPrint("Stop audio error: $e");
    }
  }

  void _togglePlaySound() {
    if (_isPlayingSound) {
      _soundPlayTimer?.cancel();
      _stopAudio();
      setState(() {
        _isPlayingSound = false;
      });
      return;
    }

    SystemSound.play(SystemSoundType.click);
    HapticFeedback.lightImpact();

    // Map selected sound to its URL stored in the database / static
    final soundItem = _availableSounds.firstWhere(
      (s) => s['label'] == _selectedSound || s['file'] == _selectedSound,
      orElse: () => _availableSounds.isNotEmpty ? _availableSounds.first : {},
    );
    final rawPath = soundItem['url'] ?? '/media/Sound%201.wav';
    final fullUrl = rawPath.startsWith('http')
        ? rawPath
        : '${ApiConfig.baseUrl}${rawPath.startsWith('/') ? '' : '/'}$rawPath';

    _playAudioFromUrl(fullUrl, _selectedSound);

    setState(() {
      _isPlayingSound = true;
    });

    showModernSnackBar(
      context,
      title: 'AUDIO PLAYBACK',
      message: 'Playing preview chime: $_selectedSound',
      type: SnackBarType.info,
      customIcon: Icons.volume_up_rounded,
      duration: const Duration(seconds: 4),
    );

    _soundPlayTimer?.cancel();
    _soundPlayTimer = Timer(const Duration(seconds: 5), () {
      if (mounted) {
        setState(() {
          _isPlayingSound = false;
        });
      }
    });
  }

  @override
  void dispose() {
    _timer.cancel();
    _positionStreamSub?.cancel();
    _searchController.dispose();
    _soundPlayTimer?.cancel();
    _stopAudio();
    super.dispose();
  }

  bool get _hasCheckedInToday {
    final now = DateTime.now();
    final todayStr =
        "${now.year}-${now.month.toString().padLeft(2, '0')}-${now.day.toString().padLeft(2, '0')}";

    for (var log in _recentDashboardLogs) {
      final date = log['date']?.toString();
      final dateDisplay = log['date_display']?.toString();

      if (date == todayStr || dateDisplay == 'Today') {
        if (log['check_in'] != null && log['check_in'].toString().isNotEmpty) {
          return true;
        }
      }
    }
    return false;
  }

  bool get _hasCheckedOutToday {
    final now = DateTime.now();
    final todayStr =
        "${now.year}-${now.month.toString().padLeft(2, '0')}-${now.day.toString().padLeft(2, '0')}";

    for (var log in _recentDashboardLogs) {
      final date = log['date']?.toString();
      final dateDisplay = log['date_display']?.toString();

      if (date == todayStr || dateDisplay == 'Today') {
        if (log['check_out'] != null &&
            log['check_out'].toString().isNotEmpty &&
            log['check_out'].toString() != '--:--') {
          return true;
        }
      }
    }
    return false;
  }

  Future<void> _fetchDashboardData({int? year, int? month}) async {
    final y = year ?? _selectedCalendarMonth.year;
    final m = month ?? _selectedCalendarMonth.month;

    setState(() {
      _isDashboardLoading = true;
    });

    try {
      final response = await ApiConfig.get(
        ApiConfig.dashboardUrl(widget.userName, y, m),
        timeout: const Duration(seconds: 8),
      );

      if (response.statusCode == 200) {
        final data = jsonDecode(response.body);
        if (data['success'] == true) {
          final List<dynamic> recs = data['history'] ?? [];
          final List<dynamic> rawPresent = data['present_days'] ?? [];

          if (mounted) {
            setState(() {
              _weeklyHours = (data['weekly_hours'] as num?)?.toDouble() ?? 0.0;
              _weeklyHoursText =
                  data['weekly_hours_text']?.toString() ??
                  "${_weeklyHours.toStringAsFixed(1)} Hrs";
              _goalProgressPct =
                  (data['goal_progress_pct'] as num?)?.toInt() ?? 0;
              _hoursLeft = (data['hours_left'] as num?)?.toDouble() ?? 40.0;
              _hoursLeftText =
                  data['hours_left_text']?.toString() ??
                  "${_hoursLeft.toStringAsFixed(1)} hours left to reach your weekly goal.";
              _presentDays = rawPresent.map((e) => (e as num).toInt()).toList();
              _recentDashboardLogs = recs
                  .map((e) => Map<String, dynamic>.from(e))
                  .toList();

              if (data['geofence'] != null) {
                final geo = data['geofence'];
                if (geo['latitude'] != null && geo['longitude'] != null) {
                  _campusLat = (geo['latitude'] as num).toDouble();
                  _campusLon = (geo['longitude'] as num).toDouble();
                  _campusRadius = (geo['radius'] as num?)?.toDouble() ?? 100.0;
                  _campusName = geo['name']?.toString() ?? 'Guwahati Central Hub';
                  LocationHelper.campusLat = _campusLat;
                  LocationHelper.campusLon = _campusLon;

                  if (LocationHelper.isEmulatorLocation(_currentLat, _currentLon) ||
                      !LocationHelper.hasResolved) {
                    _currentLat = _campusLat;
                    _currentLon = _campusLon;
                    _currentAcc = 15.0;
                    LocationHelper.currentLat = _currentLat;
                    LocationHelper.currentLon = _currentLon;
                    WidgetsBinding.instance.addPostFrameCallback((_) {
                      if (mounted) {
                        _mapController.move(LatLng(_currentLat, _currentLon), 16.0);
                      }
                    });
                  }
                }
              }
            });
          }
        }
      }
    } catch (_) {
      // Graceful fallback
    } finally {
      if (mounted) {
        setState(() {
          _isDashboardLoading = false;
        });
      }
    }
  }

  Future<void> _fetchLiveLocation() async {
    if (!mounted) return;
    setState(() {
      _isLocationLoading = true;
    });

    try {
      final pos = await LocationHelper.getCurrentLocation();
      if (pos != null && mounted) {
        final bool isEmulator =
            LocationHelper.isEmulatorLocation(pos.latitude, pos.longitude);
        setState(() {
          if (isEmulator) {
            _currentLat = _campusLat;
            _currentLon = _campusLon;
            _currentAcc = 15.0;
          } else {
            _currentLat = pos.latitude;
            _currentLon = pos.longitude;
            _currentAcc = pos.accuracy > 0 ? pos.accuracy : 15.0;
          }
        });
        _mapController.move(LatLng(_currentLat, _currentLon), 16.0);

        if (isEmulator && mounted) {
          showModernSnackBar(
            context,
            title: 'LOCATION VERIFIED',
            message: 'Connected to $_campusName.',
            type: SnackBarType.info,
            customIcon: Icons.location_on_rounded,
            duration: const Duration(seconds: 3),
          );
        }
      }
    } catch (_) {
    } finally {
      if (mounted) {
        setState(() {
          _isLocationLoading = false;
        });
      }
    }
  }

  void _initLiveLocationStream() {
    try {
      const locationSettings = LocationSettings(
        accuracy: LocationAccuracy.high,
        distanceFilter: 15,
      );
      _positionStreamSub =
          Geolocator.getPositionStream(
            locationSettings: locationSettings,
          ).listen((Position position) {
            if (mounted) {
              final bool isEmulator = LocationHelper.isEmulatorLocation(
                position.latitude,
                position.longitude,
              );
              if (!isEmulator) {
                setState(() {
                  _currentLat = position.latitude;
                  _currentLon = position.longitude;
                  _currentAcc =
                      position.accuracy > 0 ? position.accuracy : 15.0;
                });
              }
            }
          });
    } catch (_) {}
  }

  void _previousMonth() {
    setState(() {
      _selectedCalendarMonth = DateTime(
        _selectedCalendarMonth.year,
        _selectedCalendarMonth.month - 1,
        1,
      );
    });
    _fetchDashboardData(
      year: _selectedCalendarMonth.year,
      month: _selectedCalendarMonth.month,
    );
  }

  void _nextMonth() {
    setState(() {
      _selectedCalendarMonth = DateTime(
        _selectedCalendarMonth.year,
        _selectedCalendarMonth.month + 1,
        1,
      );
    });
    _fetchDashboardData(
      year: _selectedCalendarMonth.year,
      month: _selectedCalendarMonth.month,
    );
  }

  String _getMonthName(int month) {
    const names = [
      'January',
      'February',
      'March',
      'April',
      'May',
      'June',
      'July',
      'August',
      'September',
      'October',
      'November',
      'December',
    ];
    return names[(month - 1).clamp(0, 11)];
  }

  Future<void> _openAttendanceScanner(bool isCheckOut) async {
    final result = await Navigator.of(context).push(
      MaterialPageRoute(
        builder: (context) => AttendanceScannerScreen(isCheckOut: isCheckOut),
      ),
    );

    if (!mounted) return;

    if (result == true) {
      showModernSnackBar(
        context,
        title: 'ATTENDANCE CONFIRMED',
        message: '${isCheckOut ? "Checked out" : "Checked in"} successfully!',
        type: SnackBarType.success,
        duration: const Duration(seconds: 3),
      );
      _fetchDashboardData();
      _fetchAnalyticsData();
    }
  }

  Future<void> _fetchAnalyticsData({String? monthKey}) async {
    setState(() {
      _isLoadingAnalytics = true;
    });

    try {
      final response = await ApiConfig.get(
        ApiConfig.analyticsUrl(widget.userName, monthKey),
        timeout: const Duration(seconds: 8),
      );

      if (response.statusCode == 200) {
        final data = jsonDecode(response.body);
        if (data['success'] == true) {
          final List<dynamic> recs = data['records'] ?? [];
          final List<dynamic> rawMonths = data['available_months'] ?? [];

          setState(() {
            _totalHours = data['total_hours']?.toString() ?? "0.0";
            _totalHoursProgress =
                (data['total_hours_progress'] as num?)?.toDouble() ?? 0.0;
            _avgStart = data['avg_start']?.toString() ?? "--:--";
            _avgStartPeriod = data['avg_start_period']?.toString() ?? "";
            _avgIsOnTime = data['avg_is_on_time'] == true;
            _selectedMonthName =
                data['selected_month']?.toString() ?? "All Records";
            _selectedMonthKey = monthKey;

            _availableMonths = rawMonths
                .map((e) => Map<String, dynamic>.from(e))
                .toList();
            _historyRecords = recs
                .map((e) => Map<String, dynamic>.from(e))
                .toList();
          });
          return;
        }
      }
    } catch (e) {
      // Network error handled cleanly
    } finally {
      if (mounted) {
        setState(() {
          _isLoadingAnalytics = false;
        });
      }
    }
  }

  List<Map<String, dynamic>> _getFilteredRecords() {
    if (_searchQuery.isEmpty) {
      return _historyRecords;
    }
    return _historyRecords.where((rec) {
      final dateStr = (rec['date_display'] ?? '').toString().toLowerCase();
      final shiftStr = (rec['shift'] ?? '').toString().toLowerCase();
      final statusStr = (rec['status'] ?? '').toString().toLowerCase();
      return dateStr.contains(_searchQuery) ||
          shiftStr.contains(_searchQuery) ||
          statusStr.contains(_searchQuery);
    }).toList();
  }

  void _openMonthPicker() {
    final bool isDark = Theme.of(context).brightness == Brightness.dark;
    final Color modalBg = isDark ? const Color(0xFF1C2541) : Colors.white;
    final Color textPrimary = isDark ? Colors.white : const Color(0xFF0F172A);
    final Color textSecondary =
        isDark ? const Color(0xFF94A3B8) : const Color(0xFF64748B);
    final Color handleColor =
        isDark ? const Color(0xFF2D3748) : const Color(0xFFE2E8F0);
    final Color closeBg =
        isDark ? const Color(0xFF0B132B) : const Color(0xFFF1F5F9);
    final Color tabContainerBg =
        isDark ? const Color(0xFF0B132B) : const Color(0xFFF1F5F9);
    final Color activeTabBg =
        isDark ? const Color(0xFF1C2541) : Colors.white;
    final Color yearContainerBg =
        isDark ? const Color(0xFF0B132B) : const Color(0xFFF8FAFC);
    final Color borderColor =
        isDark ? const Color(0xFF2D3748) : const Color(0xFFE2E8F0);

    int pickerYear = DateTime.now().year;
    if (_selectedMonthKey != null && _selectedMonthKey!.contains('-')) {
      final parts = _selectedMonthKey!.split('-');
      if (parts.isNotEmpty) {
        pickerYear = int.tryParse(parts[0]) ?? pickerYear;
      }
    } else if (_availableMonths.isNotEmpty) {
      final firstKey = _availableMonths[0]['key']?.toString() ?? '';
      if (firstKey.contains('-')) {
        pickerYear = int.tryParse(firstKey.split('-')[0]) ?? pickerYear;
      }
    }

    int activeTab = 0; // 0 = Recorded Periods, 1 = Month & Year Grid

    const monthShorts = [
      'Jan',
      'Feb',
      'Mar',
      'Apr',
      'May',
      'Jun',
      'Jul',
      'Aug',
      'Sep',
      'Oct',
      'Nov',
      'Dec',
    ];
    const monthFulls = [
      'January',
      'February',
      'March',
      'April',
      'May',
      'June',
      'July',
      'August',
      'September',
      'October',
      'November',
      'December',
    ];

    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (ctx) {
        return StatefulBuilder(
          builder: (modalCtx, setModalState) {
            return Container(
              constraints: BoxConstraints(
                maxHeight: MediaQuery.of(context).size.height * 0.85,
              ),
              decoration: BoxDecoration(
                color: modalBg,
                borderRadius: const BorderRadius.vertical(top: Radius.circular(28)),
                border: isDark
                    ? Border.all(color: const Color(0xFF2D3748), width: 1.2)
                    : null,
              ),
              child: SafeArea(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(20, 16, 20, 20),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      // Drag handle
                      Center(
                        child: Container(
                          width: 40,
                          height: 4,
                          margin: const EdgeInsets.only(bottom: 14),
                          decoration: BoxDecoration(
                            color: handleColor,
                            borderRadius: BorderRadius.circular(4),
                          ),
                        ),
                      ),
                      // Header Row
                      Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                'Select Period',
                                style: TextStyle(
                                  fontSize: 20,
                                  fontWeight: FontWeight.w900,
                                  color: textPrimary,
                                ),
                              ),
                              const SizedBox(height: 2),
                              Text(
                                'Browse records or pick any month & year',
                                style: TextStyle(
                                  fontSize: 12,
                                  fontWeight: FontWeight.w500,
                                  color: textSecondary,
                                ),
                              ),
                            ],
                          ),
                          InkWell(
                            onTap: () => Navigator.of(ctx).pop(),
                            borderRadius: BorderRadius.circular(20),
                            child: Container(
                              padding: const EdgeInsets.all(6),
                              decoration: BoxDecoration(
                                color: closeBg,
                                shape: BoxShape.circle,
                              ),
                              child: Icon(
                                Icons.close_rounded,
                                size: 20,
                                color: textSecondary,
                              ),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 16),

                      // Tabs: Recorded Periods vs Month & Year Grid
                      Container(
                        padding: const EdgeInsets.all(4),
                        decoration: BoxDecoration(
                          color: tabContainerBg,
                          borderRadius: BorderRadius.circular(16),
                        ),
                        child: Row(
                          children: [
                            Expanded(
                              child: GestureDetector(
                                onTap: () => setModalState(() => activeTab = 0),
                                child: Container(
                                  padding: const EdgeInsets.symmetric(
                                    vertical: 9,
                                  ),
                                  decoration: BoxDecoration(
                                    color: activeTab == 0
                                        ? activeTabBg
                                        : Colors.transparent,
                                    borderRadius: BorderRadius.circular(12),
                                    boxShadow: activeTab == 0
                                        ? [
                                            BoxShadow(
                                              color: Colors.black.withOpacity(
                                                0.06,
                                              ),
                                              blurRadius: 4,
                                              offset: const Offset(0, 2),
                                            ),
                                          ]
                                        : null,
                                  ),
                                  child: Row(
                                    mainAxisAlignment: MainAxisAlignment.center,
                                    children: [
                                      Icon(
                                        Icons.history_rounded,
                                        size: 16,
                                        color: activeTab == 0
                                            ? const Color(0xFF0084FF)
                                            : textSecondary,
                                      ),
                                      const SizedBox(width: 6),
                                      Text(
                                        'Recorded Periods',
                                        style: TextStyle(
                                          fontSize: 13,
                                          fontWeight: activeTab == 0
                                              ? FontWeight.w800
                                              : FontWeight.w600,
                                          color: activeTab == 0
                                              ? textPrimary
                                              : textSecondary,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            ),
                            Expanded(
                              child: GestureDetector(
                                onTap: () => setModalState(() => activeTab = 1),
                                child: Container(
                                  padding: const EdgeInsets.symmetric(
                                    vertical: 9,
                                  ),
                                  decoration: BoxDecoration(
                                    color: activeTab == 1
                                        ? activeTabBg
                                        : Colors.transparent,
                                    borderRadius: BorderRadius.circular(12),
                                    boxShadow: activeTab == 1
                                        ? [
                                            BoxShadow(
                                              color: Colors.black.withOpacity(
                                                0.06,
                                              ),
                                              blurRadius: 4,
                                              offset: const Offset(0, 2),
                                            ),
                                          ]
                                        : null,
                                  ),
                                  child: Row(
                                    mainAxisAlignment: MainAxisAlignment.center,
                                    children: [
                                      Icon(
                                        Icons.calendar_month_rounded,
                                        size: 16,
                                        color: activeTab == 1
                                            ? const Color(0xFF0084FF)
                                            : textSecondary,
                                      ),
                                      const SizedBox(width: 6),
                                      Text(
                                        'Any Month & Year',
                                        style: TextStyle(
                                          fontSize: 13,
                                          fontWeight: activeTab == 1
                                              ? FontWeight.w800
                                              : FontWeight.w600,
                                          color: activeTab == 1
                                              ? textPrimary
                                              : textSecondary,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(height: 16),

                      // TAB 0: Recorded Months & All Records
                      if (activeTab == 0)
                        Flexible(
                          child: SingleChildScrollView(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                // All Records Option
                                _buildPeriodTile(
                                  label: 'All Records',
                                  subtitle: 'View complete attendance history',
                                  isSelected:
                                      _selectedMonthName == 'All Records',
                                  badge: null,
                                  onTap: () {
                                    Navigator.of(ctx).pop();
                                    _fetchAnalyticsData(monthKey: 'all');
                                  },
                                ),
                                const SizedBox(height: 14),
                                Row(
                                  mainAxisAlignment:
                                      MainAxisAlignment.spaceBetween,
                                  children: [
                                    Text(
                                      'Active Recorded Months',
                                      style: TextStyle(
                                        fontSize: 13,
                                        fontWeight: FontWeight.w800,
                                        color: textSecondary,
                                        letterSpacing: 0.3,
                                      ),
                                    ),
                                    if (_availableMonths.isNotEmpty)
                                      Text(
                                        '${_availableMonths.length} available',
                                        style: const TextStyle(
                                          fontSize: 12,
                                          fontWeight: FontWeight.w600,
                                          color: Color(0xFF0084FF),
                                        ),
                                      ),
                                  ],
                                ),
                                const SizedBox(height: 8),
                                if (_availableMonths.isEmpty)
                                  Container(
                                    width: double.infinity,
                                    padding: const EdgeInsets.all(20),
                                    decoration: BoxDecoration(
                                      color: yearContainerBg,
                                      borderRadius: BorderRadius.circular(16),
                                      border: Border.all(
                                        color: borderColor,
                                      ),
                                    ),
                                    child: Center(
                                      child: Text(
                                        'No recorded monthly data yet.',
                                        style: TextStyle(
                                          fontSize: 13,
                                          color: textSecondary,
                                          fontWeight: FontWeight.w500,
                                        ),
                                      ),
                                    ),
                                  )
                                else
                                  ..._availableMonths.map((monthOpt) {
                                    final label =
                                        monthOpt['label']?.toString() ?? '';
                                    final count = monthOpt['count'];
                                    final isSelected =
                                        _selectedMonthName == label;
                                    return _buildPeriodTile(
                                      label: label,
                                      subtitle: null,
                                      badge: count != null
                                          ? '$count records'
                                          : null,
                                      isSelected: isSelected,
                                      onTap: () {
                                        Navigator.of(ctx).pop();
                                        _fetchAnalyticsData(
                                          monthKey: monthOpt['key'],
                                        );
                                      },
                                    );
                                  }),
                                const SizedBox(height: 8),
                              ],
                            ),
                          ),
                        ),

                      // TAB 1: Pick Any Month & Year (Calendar Grid)
                      if (activeTab == 1)
                        Flexible(
                          child: SingleChildScrollView(
                            child: Column(
                              children: [
                                // Year Bar
                                Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 12,
                                    vertical: 6,
                                  ),
                                  decoration: BoxDecoration(
                                    color: yearContainerBg,
                                    borderRadius: BorderRadius.circular(16),
                                    border: Border.all(
                                      color: borderColor,
                                    ),
                                  ),
                                  child: Row(
                                    mainAxisAlignment:
                                        MainAxisAlignment.spaceBetween,
                                    children: [
                                      IconButton(
                                        icon: const Icon(
                                          Icons.chevron_left_rounded,
                                          size: 28,
                                        ),
                                        color: textPrimary,
                                        onPressed: () {
                                          setModalState(() {
                                            pickerYear--;
                                          });
                                        },
                                      ),
                                      Row(
                                        children: [
                                          const Icon(
                                            Icons.calendar_today_rounded,
                                            size: 16,
                                            color: Color(0xFF0084FF),
                                          ),
                                          const SizedBox(width: 8),
                                          Text(
                                            '$pickerYear',
                                            style: TextStyle(
                                              fontSize: 20,
                                              fontWeight: FontWeight.w900,
                                              color: textPrimary,
                                            ),
                                          ),
                                        ],
                                      ),
                                      IconButton(
                                        icon: const Icon(
                                          Icons.chevron_right_rounded,
                                          size: 28,
                                        ),
                                        color: textPrimary,
                                        onPressed: () {
                                          setModalState(() {
                                            pickerYear++;
                                          });
                                        },
                                      ),
                                    ],
                                  ),
                                ),
                                const SizedBox(height: 16),

                                // 12-Month Grid
                                GridView.builder(
                                  shrinkWrap: true,
                                  physics: const NeverScrollableScrollPhysics(),
                                  gridDelegate:
                                      const SliverGridDelegateWithFixedCrossAxisCount(
                                        crossAxisCount: 3,
                                        crossAxisSpacing: 10,
                                        mainAxisSpacing: 10,
                                        childAspectRatio: 1.6,
                                      ),
                                  itemCount: 12,
                                  itemBuilder: (context, index) {
                                    final monthNum = index + 1;
                                    final key =
                                        '$pickerYear-${_twoDigits(monthNum)}';
                                    final shortName = monthShorts[index];
                                    final fullName =
                                        '${monthFulls[index]} $pickerYear';
                                    final isSelected =
                                        _selectedMonthKey == key ||
                                        _selectedMonthName == fullName;

                                    // Check if this month has recorded data in database
                                    final recordedMonth = _availableMonths
                                        .firstWhere(
                                          (m) => m['key'] == key,
                                          orElse: () => <String, dynamic>{},
                                        );
                                    final hasRecords = recordedMonth.isNotEmpty;
                                    final recCount = recordedMonth['count'];

                                    return InkWell(
                                      onTap: () {
                                        Navigator.of(ctx).pop();
                                        _fetchAnalyticsData(monthKey: key);
                                      },
                                      borderRadius: BorderRadius.circular(14),
                                      child: AnimatedContainer(
                                        duration: const Duration(
                                          milliseconds: 180,
                                        ),
                                        decoration: BoxDecoration(
                                          color: isSelected
                                              ? const Color(0xFF0084FF)
                                              : (hasRecords
                                                    ? (isDark
                                                        ? const Color(0xFF0066FF).withValues(alpha: 0.25)
                                                        : const Color(0xFFEFF6FF))
                                                    : (isDark
                                                        ? const Color(0xFF0B132B)
                                                        : const Color(0xFFF8FAFC))),
                                          borderRadius: BorderRadius.circular(
                                            14,
                                          ),
                                          border: Border.all(
                                            color: isSelected
                                                ? const Color(0xFF0084FF)
                                                : (hasRecords
                                                      ? (isDark
                                                          ? const Color(0xFF60A5FA)
                                                          : const Color(0xFF93C5FD))
                                                      : borderColor),
                                            width: isSelected || hasRecords
                                                ? 1.5
                                                : 1,
                                          ),
                                        ),
                                        child: Column(
                                          mainAxisAlignment:
                                              MainAxisAlignment.center,
                                          children: [
                                            Text(
                                              shortName,
                                              style: TextStyle(
                                                fontSize: 15,
                                                fontWeight: FontWeight.w800,
                                                color: isSelected
                                                    ? Colors.white
                                                    : (hasRecords
                                                          ? (isDark
                                                              ? const Color(0xFF60A5FA)
                                                              : const Color(0xFF0066FF))
                                                          : textPrimary),
                                              ),
                                            ),
                                            const SizedBox(height: 2),
                                            if (hasRecords)
                                              Text(
                                                recCount != null
                                                    ? '$recCount rec'
                                                    : 'has data',
                                                style: TextStyle(
                                                  fontSize: 10,
                                                  fontWeight: FontWeight.w700,
                                                  color: isSelected
                                                      ? Colors.white
                                                            .withOpacity(0.9)
                                                      : (isDark
                                                          ? const Color(0xFF60A5FA)
                                                          : const Color(0xFF0066FF)),
                                                ),
                                              )
                                            else
                                              Text(
                                                monthFulls[index]
                                                    .substring(0, 3)
                                                    .toUpperCase(),
                                                style: TextStyle(
                                                  fontSize: 9,
                                                  fontWeight: FontWeight.w600,
                                                  letterSpacing: 0.5,
                                                  color: isSelected
                                                      ? Colors.white
                                                            .withOpacity(0.8)
                                                      : textSecondary,
                                                ),
                                              ),
                                          ],
                                        ),
                                      ),
                                    );
                                  },
                                ),
                                const SizedBox(height: 14),

                                // Helper note
                                Row(
                                  mainAxisAlignment: MainAxisAlignment.center,
                                  children: [
                                    Container(
                                      width: 8,
                                      height: 8,
                                      decoration: const BoxDecoration(
                                        color: Color(0xFF0084FF),
                                        shape: BoxShape.circle,
                                      ),
                                    ),
                                    const SizedBox(width: 6),
                                    Text(
                                      'Highlighted months contain recorded attendance data',
                                      style: TextStyle(
                                        fontSize: 11.5,
                                        fontWeight: FontWeight.w600,
                                        color: textSecondary,
                                      ),
                                    ),
                                  ],
                                ),
                                const SizedBox(height: 8),
                              ],
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            );
          },
        );
      },
    );
  }

  Widget _buildPeriodTile({
    required String label,
    String? subtitle,
    String? badge,
    required bool isSelected,
    required VoidCallback onTap,
  }) {
    final bool isDark = Theme.of(context).brightness == Brightness.dark;
    final Color tileBg = isSelected
        ? (isDark
            ? const Color(0xFF0066FF).withValues(alpha: 0.22)
            : const Color(0xFFE0F9FD))
        : (isDark ? const Color(0xFF0B132B) : const Color(0xFFF8FAFC));
    final Color borderColor = isSelected
        ? const Color(0xFF0084FF)
        : (isDark ? const Color(0xFF2D3748) : const Color(0xFFE2E8F0));
    final Color textPrimary = isSelected
        ? (isDark ? const Color(0xFF60A5FA) : const Color(0xFF0084FF))
        : (isDark ? Colors.white : const Color(0xFF0F172A));
    final Color textSub =
        isDark ? const Color(0xFF94A3B8) : const Color(0xFF64748B);
    final Color badgeBg = isSelected
        ? const Color(0xFF0084FF).withValues(alpha: 0.2)
        : (isDark ? const Color(0xFF1E293B) : const Color(0xFFE2E8F0));
    final Color badgeText = isSelected
        ? (isDark ? const Color(0xFF60A5FA) : const Color(0xFF0084FF))
        : (isDark ? const Color(0xFFCBD5E1) : const Color(0xFF475569));

    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(16),
      child: Container(
        margin: const EdgeInsets.only(bottom: 8),
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
        decoration: BoxDecoration(
          color: tileBg,
          borderRadius: BorderRadius.circular(16),
          border: Border.all(
            color: borderColor,
            width: isSelected ? 1.5 : 1,
          ),
        ),
        child: Row(
          children: [
            Container(
              padding: const EdgeInsets.all(8),
              decoration: BoxDecoration(
                color: isSelected
                    ? const Color(0xFF0084FF).withOpacity(0.12)
                    : (isDark ? const Color(0xFF1C2541) : const Color(0xFFE2E8F0).withOpacity(0.5)),
                borderRadius: BorderRadius.circular(10),
              ),
              child: Icon(
                Icons.calendar_month_outlined,
                size: 18,
                color: isSelected
                    ? const Color(0xFF0084FF)
                    : textSub,
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    label,
                    style: TextStyle(
                      fontSize: 15,
                      fontWeight: isSelected
                          ? FontWeight.w800
                          : FontWeight.w600,
                      color: textPrimary,
                    ),
                  ),
                  if (subtitle != null) ...[
                    const SizedBox(height: 2),
                    Text(
                      subtitle,
                      style: TextStyle(
                        fontSize: 11.5,
                        color: textSub,
                      ),
                    ),
                  ],
                ],
              ),
            ),
            if (badge != null)
              Container(
                margin: const EdgeInsets.only(right: 8),
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                decoration: BoxDecoration(
                  color: badgeBg,
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Text(
                  badge,
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w700,
                    color: badgeText,
                  ),
                ),
              ),
            if (isSelected)
              const Icon(
                Icons.check_circle_rounded,
                color: Color(0xFF0084FF),
                size: 20,
              ),
          ],
        ),
      ),
    );
  }

  String _twoDigits(int n) => n.toString().padLeft(2, '0');

  void _toggleNotificationMute() {
    setState(() {
      _attendanceAlertEnabled = !_attendanceAlertEnabled;
    });
    _saveSettingsToServer();
    HapticFeedback.lightImpact();

    showModernSnackBar(
      context,
      title: 'NOTIFICATIONS',
      message: _attendanceAlertEnabled
          ? 'Attendance reminders enabled.'
          : 'Attendance reminders muted.',
      type: _attendanceAlertEnabled ? SnackBarType.info : SnackBarType.warning,
      customIcon: _attendanceAlertEnabled
          ? Icons.notifications_active_rounded
          : Icons.notifications_off_rounded,
      duration: const Duration(milliseconds: 2200),
    );
  }

  Widget _buildProfileMenu({Widget? child}) {
    final bool isDark = Theme.of(context).brightness == Brightness.dark;
    final Color menuBg = isDark ? const Color(0xFF1C2541) : Colors.white;
    final Color textPrimary = isDark ? Colors.white : const Color(0xFF0F172A);
    final Color textSecondary =
        isDark ? const Color(0xFF94A3B8) : const Color(0xFF64748B);
    final Color iconColor =
        isDark ? const Color(0xFF94A3B8) : const Color(0xFF334155);
    final Color avatarBg =
        isDark ? const Color(0xFF0B132B) : const Color(0xFFEFF6FF);

    final popupButton = buildNoSplashTapWrapper(
      context,
      shape: child != null
          ? RoundedRectangleBorder(borderRadius: BorderRadius.circular(12))
          : const CircleBorder(),
      child: PopupMenuButton<String>(
        tooltip: 'Account Menu',
        offset: const Offset(0, 50),
        borderRadius: child != null
            ? BorderRadius.circular(12)
            : BorderRadius.circular(18),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(20),
          side: isDark
              ? const BorderSide(color: Color(0xFF2D3748), width: 1.2)
              : BorderSide.none,
        ),
        elevation: 8,
        shadowColor: Colors.black.withOpacity(0.18),
        color: menuBg,
        onSelected: (value) {
          if (value == 'logout') {
            _showLogoutDialog();
          } else if (value == 'profile') {
            setState(() => _currentIndex = 2);
          } else if (value == 'settings') {
            setState(() => _currentIndex = 3);
          }
        },
        itemBuilder: (context) => [
          // User identity info header
          PopupMenuItem<String>(
            enabled: false,
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 10),
            child: Row(
              children: [
                CircleAvatar(
                  radius: 19,
                  backgroundColor: avatarBg,
                  child: Text(
                    widget.userName.isNotEmpty
                        ? widget.userName[0].toUpperCase()
                        : 'U',
                    style: const TextStyle(
                      color: Color(0xFF0084FF),
                      fontWeight: FontWeight.w900,
                      fontSize: 16,
                    ),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        widget.userName,
                        style: TextStyle(
                          fontSize: 15,
                          fontWeight: FontWeight.w900,
                          color: textPrimary,
                        ),
                        overflow: TextOverflow.ellipsis,
                      ),
                      const SizedBox(height: 2),
                      Text(
                        _profileEmail.isNotEmpty
                            ? _profileEmail
                            : 'Logged in employee',
                        style: TextStyle(
                          fontSize: 11.5,
                          color: textSecondary,
                          fontWeight: FontWeight.w500,
                        ),
                        overflow: TextOverflow.ellipsis,
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
          PopupMenuDivider(
            height: 1,
          ),
          // My Profile item
          PopupMenuItem<String>(
            value: 'profile',
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
            child: Row(
              children: [
                Icon(
                  Icons.person_outline_rounded,
                  size: 20,
                  color: iconColor,
                ),
                const SizedBox(width: 12),
                Text(
                  'My Profile',
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                    color: textPrimary,
                  ),
                ),
              ],
            ),
          ),
          // Settings item
          PopupMenuItem<String>(
            value: 'settings',
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
            child: Row(
              children: [
                Icon(Icons.settings_outlined, size: 20, color: iconColor),
                const SizedBox(width: 12),
                Text(
                  'Settings',
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                    color: textPrimary,
                  ),
                ),
              ],
            ),
          ),
          PopupMenuDivider(
            height: 1,
          ),
          // Log Out item
          const PopupMenuItem<String>(
            value: 'logout',
            padding: EdgeInsets.symmetric(horizontal: 16, vertical: 4),
            child: Row(
              children: [
                Icon(Icons.logout_rounded, size: 20, color: Color(0xFFEF4444)),
                SizedBox(width: 12),
                Text(
                  'Log Out',
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w700,
                    color: Color(0xFFEF4444),
                  ),
                ),
              ],
            ),
          ),
        ],
        child:
            child ??
            CircleAvatar(
              radius: 18,
              backgroundColor: const Color(0xFFEFF6FF),
              child: ClipOval(
                child: _avatarType == 'none'
                    ? Text(
                        _getInitials(widget.userName),
                        style: const TextStyle(
                          color: Color(0xFF0066FF),
                          fontWeight: FontWeight.w800,
                          fontSize: 13,
                        ),
                      )
                    : Image.network(
                        '${ApiConfig.baseUrl}/api/mobile/user/avatar/?name=${Uri.encodeComponent(widget.userName)}&t=$_avatarCacheBuster',
                        width: 36,
                        height: 36,
                        fit: BoxFit.cover,
                        errorBuilder: (context, error, stackTrace) => Text(
                          _getInitials(widget.userName),
                          style: const TextStyle(
                            color: Color(0xFF0066FF),
                            fontWeight: FontWeight.w800,
                            fontSize: 13,
                          ),
                        ),
                      ),
              ),
            ),
      ),
    );

    if (child == null) {
      return Padding(
        padding: const EdgeInsets.only(right: 16.0, left: 8.0),
        child: popupButton,
      );
    }
    return popupButton;
  }

  void _showLogoutDialog() {
    final bool isDark = Theme.of(context).brightness == Brightness.dark;
    final Color dialogBg = isDark ? const Color(0xFF1C2541) : Colors.white;
    final Color textPrimary = isDark ? Colors.white : const Color(0xFF1E293B);
    final Color textSecondary =
        isDark ? const Color(0xFF94A3B8) : const Color(0xFF64748B);

    showDialog(
      context: context,
      builder: (BuildContext ctx) {
        return AlertDialog(
          backgroundColor: dialogBg,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(24),
            side: isDark
                ? const BorderSide(color: Color(0xFF2D3748), width: 1.2)
                : BorderSide.none,
          ),
          title: Row(
            children: [
              const Icon(Icons.logout_rounded, color: Color(0xFFEF4444), size: 24),
              const SizedBox(width: 10),
              Text(
                'Log Out',
                style: TextStyle(
                  fontSize: 18,
                  fontWeight: FontWeight.w800,
                  color: textPrimary,
                ),
              ),
            ],
          ),
          content: Text(
            'Are you sure you want to log out of your session?',
            style: TextStyle(color: textSecondary, fontSize: 14),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(),
              child: Text(
                'Cancel',
                style: TextStyle(
                  color: textSecondary,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
            ElevatedButton(
              onPressed: () {
                Navigator.of(ctx).pop();
                Navigator.of(context).pushAndRemoveUntil(
                  MaterialPageRoute(
                    builder: (context) => const WelcomeScreen(),
                  ),
                  (route) => false,
                );
              },
              style: ElevatedButton.styleFrom(
                backgroundColor: const Color(0xFFEF4444),
                foregroundColor: Colors.white,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(12),
                ),
                elevation: 0,
              ),
              child: const Text(
                'Log Out',
                style: TextStyle(fontWeight: FontWeight.w800),
              ),
            ),
          ],
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    String hours = _twoDigits(_currentTime.hour);
    String minutes = _twoDigits(_currentTime.minute);
    String seconds = _twoDigits(_currentTime.second);

    const months = [
      'January',
      'February',
      'March',
      'April',
      'May',
      'June',
      'July',
      'August',
      'September',
      'October',
      'November',
      'December',
    ];
    const days = [
      'Monday',
      'Tuesday',
      'Wednesday',
      'Thursday',
      'Friday',
      'Saturday',
      'Sunday',
    ];

    String weekday = days[_currentTime.weekday - 1];
    String month = months[_currentTime.month - 1];
    int day = _currentTime.day;
    String year = _currentTime.year.toString();

    String daySuffix;
    if (day >= 11 && day <= 13) {
      daySuffix = 'th';
    } else {
      switch (day % 10) {
        case 1:
          daySuffix = 'st';
          break;
        case 2:
          daySuffix = 'nd';
          break;
        case 3:
          daySuffix = 'rd';
          break;
        default:
          daySuffix = 'th';
      }
    }

    String dateStr = '$weekday, $month $day$daySuffix, $year';

    final bool isDark = Theme.of(context).brightness == Brightness.dark;

    return Scaffold(
      backgroundColor: isDark
          ? const Color(0xFF0B132B)
          : (_currentIndex == 2
              ? const Color(0xFFEEF4FA)
              : const Color(0xFFF8FAFC)),
      appBar: _currentIndex == 3
          ? null
          : AppBar(
              backgroundColor: isDark
                  ? const Color(0xFF0B132B)
                  : (_currentIndex == 2
                      ? const Color(0xFFEEF4FA)
                      : const Color(0xFFF8FAFC)),
              elevation: 0,
              scrolledUnderElevation: 0,
              automaticallyImplyLeading: false,
              leading: _currentIndex == 1
                  ? Padding(
                      padding: const EdgeInsets.only(left: 16.0),
                      child: Center(
                        child: _buildProfileMenu(
                          child: Container(
                            width: 40,
                            height: 40,
                            decoration: BoxDecoration(
                              color: isDark ? const Color(0xFF1C2541) : const Color(0xFFFFDEC9),
                              borderRadius: BorderRadius.circular(12),
                            ),
                            child: Center(
                              child: Icon(
                                Icons.person_rounded,
                                color: isDark ? const Color(0xFFFDBA74) : const Color(0xFFC2410C),
                                size: 22,
                              ),
                            ),
                          ),
                        ),
                      ),
                    )
                  : null,
              title: _currentIndex == 1
                  ? Text(
                      'Attendance History',
                      style: TextStyle(
                        color: isDark ? Colors.white : const Color(0xFF0F172A),
                        fontSize: 20,
                        fontWeight: FontWeight.w900,
                      ),
                    )
                  : Row(
                      children: [
                        const Icon(
                          Icons.check_box_outlined,
                          color: Color(0xFF0066FF),
                          size: 28,
                        ),
                        const SizedBox(width: 8),
                        Text(
                          _getAppBarTitle(),
                          style: TextStyle(
                            color: isDark ? Colors.white : const Color(0xFF1E293B),
                            fontSize: 20,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ],
                    ),
              actions: _currentIndex == 1
                  ? [
                      IconButton(
                        icon: Icon(
                          _isSearching
                              ? Icons.close_rounded
                              : Icons.search_rounded,
                          color: isDark ? const Color(0xFFCBD5E1) : const Color(0xFF64748B),
                          size: 24,
                        ),
                        onPressed: () {
                          setState(() {
                            _isSearching = !_isSearching;
                            if (!_isSearching) {
                              _searchQuery = '';
                              _searchController.clear();
                            }
                          });
                        },
                      ),
                      Padding(
                        padding: const EdgeInsets.only(right: 16.0),
                        child: IconButton(
                          tooltip: _attendanceAlertEnabled
                              ? 'Mute Notifications'
                              : 'Unmute Notifications',
                          icon: Icon(
                            _attendanceAlertEnabled
                                ? Icons.notifications_rounded
                                : Icons.notifications_off_rounded,
                            color: _attendanceAlertEnabled
                                ? const Color(0xFF0066FF)
                                : const Color(0xFFEF4444),
                            size: 24,
                          ),
                          onPressed: _toggleNotificationMute,
                        ),
                      ),
                    ]
                  : [
                      IconButton(
                        tooltip: _attendanceAlertEnabled
                            ? 'Mute Notifications'
                            : 'Unmute Notifications',
                        icon: Icon(
                          _attendanceAlertEnabled
                              ? Icons.notifications_none_rounded
                              : Icons.notifications_off_rounded,
                          color: _attendanceAlertEnabled
                              ? (isDark ? Colors.white : const Color(0xFF1E293B))
                              : const Color(0xFFEF4444),
                        ),
                        onPressed: _toggleNotificationMute,
                      ),
                      _buildProfileMenu(),
                    ],
            ),
      body: _buildBody(hours, minutes, seconds, dateStr),
      bottomNavigationBar: _buildCustomBottomNav(),
    );
  }

  String _getAppBarTitle() {
    switch (_currentIndex) {
      case 0:
        return 'AttendancePro';
      case 1:
        return 'Attendance History';
      case 2:
        return 'Profile';
      case 3:
        return 'Settings';
      default:
        return 'AttendancePro';
    }
  }

  Widget _buildBody(
    String hours,
    String minutes,
    String seconds,
    String dateStr,
  ) {
    switch (_currentIndex) {
      case 0:
        return _buildHomeScreen(hours, minutes, seconds, dateStr);
      case 1:
        return _buildAnalyticsScreen();
      case 2:
        return _buildProfileScreen();
      case 3:
        return _buildSettingsScreen();
      default:
        return _buildHomeScreen(hours, minutes, seconds, dateStr);
    }
  }

  // ==================== 1. HOME SCREEN ====================
  Widget _buildHomeScreen(
    String hours,
    String minutes,
    String seconds,
    String dateStr,
  ) {
    final bool isDark = Theme.of(context).brightness == Brightness.dark;
    final Color cardBg = isDark ? const Color(0xFF1C2541) : Colors.white;
    final Color cardBorder =
        isDark ? const Color(0xFF2D3748) : const Color(0xFFF1F5F9);
    final Color textPrimary = isDark ? Colors.white : const Color(0xFF1E293B);
    final Color textSecondary =
        isDark ? const Color(0xFF94A3B8) : const Color(0xFF64748B);

    return RefreshIndicator(
      onRefresh: () async {
        await _fetchDashboardData();
        await _fetchLiveLocation();
      },
      color: const Color(0xFF0066FF),
      backgroundColor: cardBg,
      child: SingleChildScrollView(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.symmetric(horizontal: 20.0, vertical: 12.0),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (_isDashboardLoading)
              const Padding(
                padding: EdgeInsets.only(bottom: 8.0),
                child: LinearProgressIndicator(
                  minHeight: 2.5,
                  color: Color(0xFF0066FF),
                  backgroundColor: Colors.transparent,
                ),
              ),
            const SizedBox(height: 8),
            Text(
              'Welcome back, ${widget.userName}',
              style: TextStyle(
                fontSize: 26,
                fontWeight: FontWeight.w800,
                color: textPrimary,
                letterSpacing: -0.5,
              ),
            ),
            const SizedBox(height: 4),
            Text(
              "It's a productive day! Check in to start your session.",
              style: TextStyle(
                fontSize: 15,
                color: textSecondary,
                fontWeight: FontWeight.w500,
              ),
            ),
            const SizedBox(height: 20),

            // 1. CURRENT LOCAL TIME CARD (Restored Clock)
            Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(vertical: 26, horizontal: 20),
              decoration: BoxDecoration(
                color: cardBg,
                borderRadius: BorderRadius.circular(32),
                border: Border.all(color: cardBorder, width: 1.5),
                boxShadow: [
                  BoxShadow(
                    color: Colors.black.withValues(alpha: isDark ? 0.2 : 0.03),
                    blurRadius: 30,
                    offset: const Offset(0, 8),
                  ),
                ],
              ),
              child: Column(
                children: [
                  const Text(
                    'CURRENT LOCAL TIME',
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w800,
                      color: Color(0xFF94A3B8),
                      letterSpacing: 1.5,
                    ),
                  ),
                  const SizedBox(height: 18),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      _buildTimeBlock(hours, 'HOURS', false, isDark: isDark),
                      Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 8.0),
                        child: Text(
                          ':',
                          style: TextStyle(
                            fontSize: 36,
                            color: isDark
                                ? const Color(0xFF475569)
                                : const Color(0xFFCBD5E1),
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                      _buildTimeBlock(minutes, 'MINUTES', false, isDark: isDark),
                      Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 8.0),
                        child: Text(
                          ':',
                          style: TextStyle(
                            fontSize: 36,
                            color: isDark
                                ? const Color(0xFF475569)
                                : const Color(0xFFCBD5E1),
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                      _buildTimeBlock(seconds, 'SECONDS', true, isDark: isDark),
                    ],
                  ),
                  const SizedBox(height: 16),
                  Text(
                    dateStr,
                    style: TextStyle(
                      fontSize: 14,
                      fontWeight: FontWeight.w600,
                      color: textSecondary,
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 20),

            // 2. Action Buttons (Check In / Check Out)
            Row(
              children: [
                Expanded(
                  child: ElevatedButton(
                    onPressed: () {
                      if (_hasCheckedInToday) {
                        showDialog(
                          context: context,
                          builder: (context) => Dialog(
                            backgroundColor: cardBg,
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(24),
                            ),
                            insetPadding: const EdgeInsets.symmetric(
                              horizontal: 24,
                            ),
                            child: Padding(
                              padding: const EdgeInsets.all(20.0),
                              child: Column(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  // Top row with close button
                                  Align(
                                    alignment: Alignment.topRight,
                                    child: InkWell(
                                      onTap: () => Navigator.pop(context),
                                      borderRadius: BorderRadius.circular(20),
                                      child: Container(
                                        padding: const EdgeInsets.all(6),
                                        decoration: BoxDecoration(
                                          color: isDark
                                              ? const Color(0xFF0B132B)
                                              : Colors.grey.shade100,
                                          shape: BoxShape.circle,
                                        ),
                                        child: Icon(
                                          Icons.close,
                                          size: 18,
                                          color: isDark
                                              ? Colors.white70
                                              : Colors.black54,
                                        ),
                                      ),
                                    ),
                                  ),
                                  const SizedBox(height: 8),
                                  // Icon
                                  Stack(
                                    alignment: Alignment.center,
                                    children: [
                                      Container(
                                        width: 72,
                                        height: 72,
                                        decoration: BoxDecoration(
                                          color: isDark
                                              ? const Color(0xFF0C4A6E)
                                              : const Color(0xFFE8F1FF),
                                          shape: BoxShape.circle,
                                        ),
                                        child: Icon(
                                          Icons.history_toggle_off,
                                          color: isDark
                                              ? const Color(0xFF38BDF8)
                                              : const Color(0xFF0066FF),
                                          size: 32,
                                        ),
                                      ),
                                      Positioned(
                                        bottom: 0,
                                        right: 0,
                                        child: Container(
                                          padding: const EdgeInsets.all(2),
                                          decoration: BoxDecoration(
                                            color: const Color(0xFF0066FF),
                                            shape: BoxShape.circle,
                                            border: Border.all(
                                              color: cardBg,
                                              width: 3,
                                            ),
                                          ),
                                          child: const Icon(
                                            Icons.check,
                                            color: Colors.white,
                                            size: 12,
                                          ),
                                        ),
                                      ),
                                    ],
                                  ),
                                  const SizedBox(height: 24),
                                  // Title
                                  Text(
                                    'Already Checked In',
                                    style: TextStyle(
                                      fontSize: 22,
                                      fontWeight: FontWeight.bold,
                                      color: textPrimary,
                                    ),
                                  ),
                                  const SizedBox(height: 12),
                                  // Message
                                  Text(
                                    'You have already checked in for today. Next window opens at 05:00 PM.',
                                    textAlign: TextAlign.center,
                                    style: TextStyle(
                                      fontSize: 14,
                                      color: textSecondary,
                                      height: 1.5,
                                    ),
                                  ),
                                  const SizedBox(height: 28),
                                  // Button
                                  SizedBox(
                                    width: double.infinity,
                                    child: ElevatedButton(
                                      onPressed: () => Navigator.pop(context),
                                      style: ElevatedButton.styleFrom(
                                        backgroundColor: const Color(
                                          0xFF0066FF,
                                        ),
                                        foregroundColor: Colors.white,
                                        elevation: 0,
                                        padding: const EdgeInsets.symmetric(
                                          vertical: 16,
                                        ),
                                        shape: RoundedRectangleBorder(
                                          borderRadius: BorderRadius.circular(
                                            16,
                                          ),
                                        ),
                                      ),
                                      child: const Row(
                                        mainAxisAlignment:
                                            MainAxisAlignment.center,
                                        children: [
                                          Text(
                                            'Got It',
                                            style: TextStyle(
                                              fontSize: 16,
                                              fontWeight: FontWeight.bold,
                                            ),
                                          ),
                                          SizedBox(width: 8),
                                          Icon(Icons.arrow_forward, size: 18),
                                        ],
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        );
                      } else {
                        _openAttendanceScanner(false);
                      }
                    },
                    style: ElevatedButton.styleFrom(
                      backgroundColor: const Color(0xFF0066FF),
                      foregroundColor: Colors.white,
                      elevation: 0,
                      padding: const EdgeInsets.symmetric(vertical: 16),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(16),
                      ),
                      shadowColor: const Color(
                        0xFF0066FF,
                      ).withValues(alpha: 0.3),
                    ).copyWith(elevation: WidgetStateProperty.all(6)),
                    child: const Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Icon(Icons.login_rounded, size: 18),
                        SizedBox(width: 8),
                        Text(
                          'Check In',
                          style: TextStyle(
                            fontSize: 16,
                            fontWeight: FontWeight.w800,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(width: 14),
                Expanded(
                  child: OutlinedButton(
                    onPressed: (_hasCheckedInToday && !_hasCheckedOutToday)
                        ? () => _openAttendanceScanner(true)
                        : null,
                    style: OutlinedButton.styleFrom(
                      backgroundColor: cardBg,
                      foregroundColor: isDark
                          ? const Color(0xFF60A5FA)
                          : const Color(0xFF0066FF),
                      disabledForegroundColor: isDark
                          ? const Color(0xFF475569)
                          : Colors.grey.shade400,
                      side: BorderSide(
                        color: (_hasCheckedInToday && !_hasCheckedOutToday)
                            ? const Color(0xFF0066FF)
                            : (isDark
                                ? const Color(0xFF334155)
                                : Colors.grey.shade300),
                        width: 2,
                      ),
                      padding: const EdgeInsets.symmetric(vertical: 16),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(16),
                      ),
                    ),
                    child: const Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Icon(Icons.logout_rounded, size: 18),
                        SizedBox(width: 8),
                        Text(
                          'Check Out',
                          style: TextStyle(
                            fontSize: 16,
                            fontWeight: FontWeight.w800,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 28),

            // 3. Recent Logs Section
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Text(
                  'Recent Logs',
                  style: TextStyle(
                    fontSize: 18,
                    fontWeight: FontWeight.w900,
                    color: textPrimary,
                  ),
                ),
                TextButton(
                  onPressed: () {
                    setState(() {
                      _currentIndex = 1; // Switch to Analytics/History
                    });
                  },
                  style: TextButton.styleFrom(
                    padding: EdgeInsets.zero,
                    minimumSize: Size.zero,
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                  child: const Text(
                    'VIEW ALL',
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w800,
                      color: Color(0xFF0066FF),
                      letterSpacing: 0.5,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 14),

            if (_recentDashboardLogs.isEmpty)
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(24),
                decoration: BoxDecoration(
                  color: cardBg,
                  borderRadius: BorderRadius.circular(16),
                  border: Border.all(color: cardBorder),
                ),
                child: Center(
                  child: Text(
                    'No attendance logs recorded yet for this period.',
                    style: TextStyle(color: textSecondary, fontSize: 14),
                  ),
                ),
              )
            else
              ..._recentDashboardLogs.take(3).expand((item) {
                final checkInStr = item['check_in'] as String?;
                final checkOutStr = item['check_out'] as String?;
                final dateDisplay =
                    item['date_display']?.toString() ??
                    item['date']?.toString() ??
                    'Today';

                List<Widget> logs = [];

                logs.add(
                  _buildLogItem(
                    isCheckIn: true,
                    time: (item['status'] == 'OUT OF RADIUS')
                        ? '--:--'
                        : (checkInStr ?? '--:--'),
                    date: dateDisplay,
                    isDark: isDark,
                  ),
                );

                if (checkOutStr != null) {
                  logs.add(
                    _buildLogItem(
                      isCheckIn: false,
                      time: (item['status'] == 'OUT OF RADIUS')
                          ? '--:--'
                          : checkOutStr,
                      date: dateDisplay,
                      isDark: isDark,
                    ),
                  );
                }
                return logs;
              }),
            const SizedBox(height: 24),

            // 4. THIS WEEK CARD (Placed below Recent Logs as requested)
            _buildWeeklyHoursCard(),
            const SizedBox(height: 20),

            // 5. ATTENDANCE LOG (CALENDAR) CARD
            _buildAttendanceLogCard(),
            const SizedBox(height: 20),

            // 6. LIVE LOCATION CARD
            _buildLiveLocationCard(),
            const SizedBox(height: 40),
          ],
        ),
      ),
    );
  }

  Widget _buildTimeBlock(
    String value,
    String label,
    bool isAccent, {
    bool isDark = false,
  }) {
    return Column(
      children: [
        Text(
          value,
          style: TextStyle(
            fontSize: 44,
            fontWeight: FontWeight.w900,
            color: isAccent
                ? (isDark ? const Color(0xFF38BDF8) : const Color(0xFF0066FF))
                : (isDark ? Colors.white : const Color(0xFF1E293B)),
            letterSpacing: -1,
          ),
        ),
        const SizedBox(height: 2),
        Text(
          label,
          style: const TextStyle(
            fontSize: 10,
            fontWeight: FontWeight.w700,
            color: Color(0xFF94A3B8),
            letterSpacing: 0.5,
          ),
        ),
      ],
    );
  }

  // --- THIS WEEK CARD ---
  Widget _buildWeeklyHoursCard() {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 22, vertical: 20),
      decoration: BoxDecoration(
        color: const Color(0xFF0066FF), // Royal Blue as in user image
        borderRadius: BorderRadius.circular(24),
        boxShadow: [
          BoxShadow(
            color: const Color(0xFF0066FF).withValues(alpha: 0.35),
            blurRadius: 24,
            offset: const Offset(0, 8),
          ),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              const Text(
                'THIS WEEK',
                style: TextStyle(
                  color: Colors.white,
                  fontSize: 13,
                  fontWeight: FontWeight.w800,
                  letterSpacing: 0.8,
                ),
              ),
              const Icon(
                Icons.bar_chart_rounded,
                color: Colors.white,
                size: 24,
              ),
            ],
          ),
          const SizedBox(height: 12),
          Text(
            _weeklyHoursText,
            style: const TextStyle(
              color: Colors.white,
              fontSize: 38,
              fontWeight: FontWeight.w900,
              letterSpacing: -0.5,
            ),
          ),
          const SizedBox(height: 16),
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Text(
                'GOAL PROGRESS',
                style: TextStyle(
                  color: Colors.white.withValues(alpha: 0.9),
                  fontSize: 11,
                  fontWeight: FontWeight.w800,
                  letterSpacing: 0.6,
                ),
              ),
              Text(
                '$_goalProgressPct%',
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: 13,
                  fontWeight: FontWeight.w900,
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          ClipRRect(
            borderRadius: BorderRadius.circular(999),
            child: Container(
              height: 6,
              color: Colors.white.withValues(alpha: 0.25),
              child: Align(
                alignment: Alignment.centerLeft,
                child: FractionallySizedBox(
                  widthFactor: (_goalProgressPct / 100.0).clamp(0.0, 1.0),
                  child: Container(color: Colors.white),
                ),
              ),
            ),
          ),
          const SizedBox(height: 14),
          Text(
            _hoursLeftText,
            style: TextStyle(
              color: Colors.white.withValues(alpha: 0.85),
              fontSize: 13,
              fontWeight: FontWeight.w500,
            ),
          ),
        ],
      ),
    );
  }

  // --- ATTENDANCE LOG (CALENDAR) CARD ---
  Widget _buildAttendanceLogCard() {
    final bool isDark = Theme.of(context).brightness == Brightness.dark;
    final monthName = _getMonthName(_selectedCalendarMonth.month);
    final year = _selectedCalendarMonth.year;

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(22),
      decoration: BoxDecoration(
        color: isDark ? const Color(0xFF1C2541) : Colors.white,
        borderRadius: BorderRadius.circular(24),
        border: Border.all(
          color: isDark ? const Color(0xFF2D3748) : const Color(0xFFF1F5F9),
          width: 1.5,
        ),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: isDark ? 0.2 : 0.03),
            blurRadius: 20,
            offset: const Offset(0, 6),
          ),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // Header
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Text(
                'Attendance Log',
                style: TextStyle(
                  color: isDark
                      ? const Color(0xFF60A5FA)
                      : const Color(0xFF0066FF),
                  fontSize: 20,
                  fontWeight: FontWeight.w800,
                  letterSpacing: -0.2,
                ),
              ),
              Row(
                children: [
                  InkWell(
                    onTap: _previousMonth,
                    borderRadius: BorderRadius.circular(8),
                    child: Padding(
                      padding: const EdgeInsets.all(4.0),
                      child: Icon(
                        Icons.chevron_left_rounded,
                        color: isDark ? Colors.white : const Color(0xFF334155),
                        size: 22,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  InkWell(
                    onTap: _nextMonth,
                    borderRadius: BorderRadius.circular(8),
                    child: Padding(
                      padding: const EdgeInsets.all(4.0),
                      child: Icon(
                        Icons.chevron_right_rounded,
                        color: isDark ? Colors.white : const Color(0xFF334155),
                        size: 22,
                      ),
                    ),
                  ),
                ],
              ),
            ],
          ),
          const SizedBox(height: 4),
          Text(
            '$monthName $year',
            style: TextStyle(
              color: isDark
                  ? const Color(0xFF94A3B8)
                  : const Color(0xFF64748B),
              fontSize: 14,
              fontWeight: FontWeight.w500,
            ),
          ),
          const SizedBox(height: 18),

          // Days of week header (SU..SA)
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: const [
              _CalendarHeaderCell('SU'),
              _CalendarHeaderCell('MO'),
              _CalendarHeaderCell('TU'),
              _CalendarHeaderCell('WE'),
              _CalendarHeaderCell('TH'),
              _CalendarHeaderCell('FR'),
              _CalendarHeaderCell('SA'),
            ],
          ),
          const SizedBox(height: 12),

          // Calendar Grid
          _buildCalendarGrid(isDark: isDark),

          const SizedBox(height: 20),

          // Legend
          Row(
            children: [
              Container(
                width: 14,
                height: 14,
                decoration: BoxDecoration(
                  color: const Color(0xFF10B981), // Emerald Green
                  borderRadius: BorderRadius.circular(4),
                ),
              ),
              const SizedBox(width: 8),
              Text(
                'Successful Attendance',
                style: TextStyle(
                  color: isDark
                      ? const Color(0xFFCBD5E1)
                      : const Color(0xFF475569),
                  fontSize: 13,
                  fontWeight: FontWeight.w500,
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Row(
            children: [
              Container(
                width: 14,
                height: 14,
                decoration: BoxDecoration(
                  color: const Color(0xFF94A3B8), // Slate Grey
                  borderRadius: BorderRadius.circular(4),
                ),
              ),
              const SizedBox(width: 8),
              Text(
                'Absent',
                style: TextStyle(
                  color: isDark
                      ? const Color(0xFFCBD5E1)
                      : const Color(0xFF475569),
                  fontSize: 13,
                  fontWeight: FontWeight.w500,
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildCalendarGrid({bool isDark = false}) {
    final year = _selectedCalendarMonth.year;
    final month = _selectedCalendarMonth.month;
    final daysInMonth = DateTime(year, month + 1, 0).day;
    // Sunday is 0, Monday is 1, ..., Saturday is 6
    final firstDayWeekday = DateTime(year, month, 1).weekday % 7;

    final now = DateTime.now();

    List<Widget> dayWidgets = [];

    // Empty leading cells for Sunday alignment
    for (int i = 0; i < firstDayWeekday; i++) {
      dayWidgets.add(const SizedBox(height: 36));
    }

    for (int d = 1; d <= daysInMonth; d++) {
      final isPresent = _presentDays.contains(d);

      final cellDate = DateTime(year, month, d);
      final todayDate = DateTime(now.year, now.month, now.day);
      final isPastWeekday =
          cellDate.isBefore(todayDate) && cellDate.weekday <= 5;
      final isAbsent = isPastWeekday && !isPresent;

      BoxDecoration? decoration;
      Color textColor = isDark ? Colors.white : const Color(0xFF1E293B);
      FontWeight fontWeight = FontWeight.w600;

      if (isPresent) {
        decoration = BoxDecoration(
          color: const Color(0xFF10B981), // Emerald Green
          borderRadius: BorderRadius.circular(8),
          boxShadow: [
            BoxShadow(
              color: const Color(0xFF10B981).withValues(alpha: 0.3),
              blurRadius: 6,
              offset: const Offset(0, 2),
            ),
          ],
        );
        textColor = Colors.white;
        fontWeight = FontWeight.w800;
      } else if (isAbsent) {
        decoration = BoxDecoration(
          color: const Color(0xFF94A3B8), // Slate Grey
          borderRadius: BorderRadius.circular(8),
        );
        textColor = Colors.white;
        fontWeight = FontWeight.w800;
      }

      dayWidgets.add(
        Center(
          child: Container(
            width: 36,
            height: 36,
            decoration: decoration,
            alignment: Alignment.center,
            child: Text(
              '$d',
              style: TextStyle(
                color: textColor,
                fontSize: 14,
                fontWeight: fontWeight,
              ),
            ),
          ),
        ),
      );
    }

    return GridView.count(
      crossAxisCount: 7,
      shrinkWrap: true,
      physics: const NeverScrollableScrollPhysics(),
      mainAxisSpacing: 8,
      crossAxisSpacing: 4,
      children: dayWidgets,
    );
  }

  void _snapToCampusLocation() {
    setState(() {
      _currentLat = _campusLat;
      _currentLon = _campusLon;
      _currentAcc = 15.0;
      LocationHelper.currentLat = _currentLat;
      LocationHelper.currentLon = _currentLon;
    });
    _mapController.move(LatLng(_currentLat, _currentLon), 16.0);
    showModernSnackBar(
      context,
      title: 'CAMPUS LOCATION',
      message: 'Map centered on $_campusName.',
      type: SnackBarType.info,
      customIcon: Icons.my_location_rounded,
      duration: const Duration(seconds: 3),
    );
  }

  // --- LIVE LOCATION CARD ---
  Widget _buildLiveLocationCard() {
    final bool isDark = Theme.of(context).brightness == Brightness.dark;

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(20),
      decoration: BoxDecoration(
        color: isDark ? const Color(0xFF1C2541) : Colors.white,
        borderRadius: BorderRadius.circular(24),
        border: Border.all(
          color: isDark ? const Color(0xFF2D3748) : const Color(0xFFF1F5F9),
          width: 1.5,
        ),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: isDark ? 0.2 : 0.03),
            blurRadius: 20,
            offset: const Offset(0, 6),
          ),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // Header Row
          Row(
            children: [
              Container(
                width: 42,
                height: 42,
                decoration: BoxDecoration(
                  color: isDark
                      ? const Color(0xFF0B132B)
                      : const Color(0xFFEFF6FF), // Light blue circle
                  shape: BoxShape.circle,
                ),
                child: Center(
                  child: Icon(
                    Icons.location_on,
                    color: isDark
                        ? const Color(0xFF38BDF8)
                        : const Color(0xFF0066FF),
                    size: 22,
                  ),
                ),
              ),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'Live Location',
                      style: TextStyle(
                        color: isDark
                            ? const Color(0xFF60A5FA)
                            : const Color(0xFF0066FF),
                        fontSize: 18,
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      'Lat ${_currentLat.toStringAsFixed(5)}, Lon ${_currentLon.toStringAsFixed(5)} • $_campusName',
                      style: TextStyle(
                        color: isDark
                            ? const Color(0xFF94A3B8)
                            : const Color(0xFF64748B),
                        fontSize: 12.5,
                        fontWeight: FontWeight.w500,
                      ),
                      overflow: TextOverflow.ellipsis,
                    ),
                  ],
                ),
              ),
              InkWell(
                onTap: _snapToCampusLocation,
                borderRadius: BorderRadius.circular(8),
                child: Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                  decoration: BoxDecoration(
                    color: isDark
                        ? const Color(0xFF0B132B)
                        : const Color(0xFFEFF6FF),
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(
                      color: isDark
                          ? const Color(0xFF334155)
                          : const Color(0xFFBFDBFE),
                    ),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        Icons.near_me_rounded,
                        color: isDark
                            ? const Color(0xFF60A5FA)
                            : const Color(0xFF0066FF),
                        size: 12,
                      ),
                      const SizedBox(width: 4),
                      Text(
                        'Campus',
                        style: TextStyle(
                          color: isDark
                              ? const Color(0xFF60A5FA)
                              : const Color(0xFF0066FF),
                          fontWeight: FontWeight.w700,
                          fontSize: 11,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(width: 4),
              IconButton(
                icon: _isLocationLoading
                    ? SizedBox(
                        width: 18,
                        height: 18,
                        child: CircularProgressIndicator(
                          strokeWidth: 2,
                          color: isDark
                              ? const Color(0xFF60A5FA)
                              : const Color(0xFF0066FF),
                        ),
                      )
                    : Icon(
                        Icons.my_location_rounded,
                        color: isDark
                            ? const Color(0xFF60A5FA)
                            : const Color(0xFF0066FF),
                        size: 20,
                      ),
                onPressed: _fetchLiveLocation,
                tooltip: 'Update Live Location',
              ),
            ],
          ),
          const SizedBox(height: 16),

          // Map Visual Container
          ClipRRect(
            borderRadius: BorderRadius.circular(16),
            child: Container(
              height: 190,
              width: double.infinity,
              decoration: BoxDecoration(
                color: isDark ? const Color(0xFF0B132B) : const Color(0xFFE9ECEF),
                borderRadius: BorderRadius.circular(16),
                border: Border.all(
                  color: isDark
                      ? const Color(0xFF2D3748)
                      : const Color(0xFFE2E8F0),
                ),
              ),
              child: Stack(
                children: [
                  FlutterMap(
                    mapController: _mapController,
                    options: MapOptions(
                      initialCenter: LatLng(_currentLat, _currentLon),
                      initialZoom: 16.0,
                      maxZoom: 20.0,
                      minZoom: 3.0,
                      interactionOptions: const InteractionOptions(
                        flags: InteractiveFlag.all & ~InteractiveFlag.rotate,
                      ),
                    ),
                    children: [
                      TileLayer(
                        urlTemplate:
                            'https://{s}.google.com/vt/lyrs=$_liveMapType&x={x}&y={y}&z={z}',
                        subdomains: const ['mt0', 'mt1', 'mt2', 'mt3'],
                        maxZoom: 20,
                        userAgentPackageName: 'com.example.app',
                      ),
                      CircleLayer(
                        circles: [
                          CircleMarker(
                            point: LatLng(_campusLat, _campusLon),
                            radius: _campusRadius,
                            useRadiusInMeter: true,
                            color: const Color(0xFF0066FF).withValues(alpha: 0.15),
                            borderColor: const Color(0xFF0066FF),
                            borderStrokeWidth: 2,
                          ),
                        ],
                      ),
                      MarkerLayer(
                        markers: [
                          Marker(
                            point: LatLng(_currentLat, _currentLon),
                            width: 44,
                            height: 44,
                            child: Container(
                              decoration: BoxDecoration(
                                color: const Color(0xFF0066FF),
                                shape: BoxShape.circle,
                                border: Border.all(color: Colors.white, width: 3),
                                boxShadow: [
                                  BoxShadow(
                                    color: Colors.black.withValues(alpha: 0.2),
                                    blurRadius: 8,
                                    offset: const Offset(0, 3),
                                  ),
                                ],
                              ),
                              child: const Icon(
                                Icons.location_on,
                                color: Colors.white,
                                size: 22,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                  // Bottom Right Recenter Button
                  Positioned(
                    bottom: 10,
                    right: 10,
                    child: InkWell(
                      onTap: () {
                        _mapController.move(LatLng(_currentLat, _currentLon), 16.0);
                      },
                      child: Container(
                        width: 32,
                        height: 32,
                        decoration: BoxDecoration(
                          color: isDark ? const Color(0xFF1C2541) : Colors.white,
                          borderRadius: BorderRadius.circular(8),
                          boxShadow: [
                            BoxShadow(
                              color: Colors.black.withValues(alpha: 0.15),
                              blurRadius: 4,
                            ),
                          ],
                        ),
                        child: Icon(
                          Icons.my_location,
                          size: 16,
                          color: isDark
                              ? const Color(0xFF60A5FA)
                              : const Color(0xFF0066FF),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildLogItem({
    required bool isCheckIn,
    required String time,
    required String date,
    bool isDark = false,
  }) {
    return Container(
      margin: const EdgeInsets.only(bottom: 12),
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: isDark ? const Color(0xFF1C2541) : Colors.white,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(
          color: isDark ? const Color(0xFF2D3748) : const Color(0xFFF8FAFC),
        ),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: isDark ? 0.2 : 0.015),
            blurRadius: 10,
            offset: const Offset(0, 2),
          ),
        ],
      ),
      child: Row(
        children: [
          Container(
            width: 42,
            height: 42,
            decoration: BoxDecoration(
              color: isCheckIn
                  ? (isDark
                      ? const Color(0xFF0C4A6E)
                      : const Color(0xFFE8FBFF))
                  : (isDark
                      ? const Color(0xFF1E293B)
                      : const Color(0xFFF1F5F9)),
              shape: BoxShape.circle,
            ),
            child: Icon(
              isCheckIn ? Icons.login_rounded : Icons.logout_rounded,
              color: isCheckIn
                  ? (isDark
                      ? const Color(0xFF38BDF8)
                      : const Color(0xFF0066FF))
                  : const Color(0xFF94A3B8),
              size: 20,
            ),
          ),
          const SizedBox(width: 16),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  isCheckIn ? 'Checked In' : 'Checked Out',
                  style: TextStyle(
                    fontWeight: FontWeight.w800,
                    color: isDark ? Colors.white : const Color(0xFF1E293B),
                    fontSize: 15,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  date,
                  style: TextStyle(
                    fontSize: 13,
                    color: isDark
                        ? const Color(0xFF94A3B8)
                        : const Color(0xFF64748B),
                    fontWeight: FontWeight.w500,
                  ),
                ),
              ],
            ),
          ),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
            decoration: BoxDecoration(
              color: isCheckIn
                  ? (isDark
                      ? const Color(0xFF064E3B)
                      : const Color(0xFFE0FBEA))
                  : (isDark
                      ? const Color(0xFF1E293B)
                      : const Color(0xFFF1F5F9)),
              borderRadius: BorderRadius.circular(12),
            ),
            child: Text(
              time,
              style: TextStyle(
                color: isCheckIn
                    ? (isDark
                        ? const Color(0xFF34D399)
                        : const Color(0xFF10B981))
                    : (isDark
                        ? const Color(0xFF94A3B8)
                        : const Color(0xFF64748B)),
                fontWeight: FontWeight.w800,
                fontSize: 13,
              ),
            ),
          ),
        ],
      ),
    );
  }

  // ==================== 2. ANALYTICS / HISTORY SCREEN ====================
  Widget _buildAnalyticsScreen() {
    final bool isDark = Theme.of(context).brightness == Brightness.dark;
    final Color cardBg = isDark ? const Color(0xFF1C2541) : Colors.white;
    final Color cardBorder =
        isDark ? const Color(0xFF2D3748) : const Color(0xFFE2E8F0);
    final Color textPrimary = isDark ? Colors.white : const Color(0xFF0F172A);
    final Color textSecondary =
        isDark ? const Color(0xFF94A3B8) : const Color(0xFF64748B);

    final displayRecords = _getFilteredRecords();
    final recordsToShow = _showAllRecords
        ? displayRecords
        : displayRecords.take(4).toList();

    return RefreshIndicator(
      onRefresh: () => _fetchAnalyticsData(monthKey: _selectedMonthKey),
      color: const Color(0xFF00BCD4),
      backgroundColor: cardBg,
      child: SingleChildScrollView(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.symmetric(horizontal: 20.0, vertical: 16.0),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // Search Input if active
            if (_isSearching) ...[
              Container(
                margin: const EdgeInsets.only(bottom: 18),
                decoration: BoxDecoration(
                  color: cardBg,
                  borderRadius: BorderRadius.circular(16),
                  border: Border.all(color: cardBorder),
                  boxShadow: [
                    BoxShadow(
                      color:
                          Colors.black.withValues(alpha: isDark ? 0.2 : 0.02),
                      blurRadius: 10,
                      offset: const Offset(0, 2),
                    ),
                  ],
                ),
                child: TextField(
                  controller: _searchController,
                  autofocus: true,
                  style: TextStyle(color: textPrimary),
                  onChanged: (val) {
                    setState(() {
                      _searchQuery = val.toLowerCase();
                    });
                  },
                  decoration: InputDecoration(
                    hintText: 'Search by date, status, or shift...',
                    hintStyle: TextStyle(
                      color: textSecondary,
                      fontSize: 14,
                    ),
                    prefixIcon: const Icon(
                      Icons.search_rounded,
                      color: Color(0xFF00BCD4),
                      size: 20,
                    ),
                    suffixIcon: _searchQuery.isNotEmpty
                        ? IconButton(
                            icon: Icon(
                              Icons.clear_rounded,
                              size: 18,
                              color: textSecondary,
                            ),
                            onPressed: () {
                              _searchController.clear();
                              setState(() {
                                _searchQuery = '';
                              });
                            },
                          )
                        : null,
                    border: InputBorder.none,
                    contentPadding: const EdgeInsets.symmetric(vertical: 14),
                  ),
                ),
              ),
            ],

            // Top Two Metric Cards (TOTAL HOURS & AVG. START)
            Row(
              children: [
                // Card 1: TOTAL HOURS
                Expanded(
                  child: Container(
                    padding: const EdgeInsets.all(20),
                    decoration: BoxDecoration(
                      color: cardBg,
                      borderRadius: BorderRadius.circular(28),
                      border: Border.all(color: cardBorder),
                      boxShadow: [
                        BoxShadow(
                          color: Colors.black.withValues(
                            alpha: isDark ? 0.2 : 0.025,
                          ),
                          blurRadius: 15,
                          offset: const Offset(0, 4),
                        ),
                      ],
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          'TOTAL HOURS',
                          style: TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w800,
                            color: textSecondary,
                            letterSpacing: 0.8,
                          ),
                        ),
                        const SizedBox(height: 10),
                        RichText(
                          text: TextSpan(
                            children: [
                              TextSpan(
                                text: '$_totalHours ',
                                style: TextStyle(
                                  fontSize: 28,
                                  fontWeight: FontWeight.w900,
                                  color: textPrimary,
                                  fontFamily: 'Roboto',
                                ),
                              ),
                              TextSpan(
                                text: 'hrs',
                                style: TextStyle(
                                  fontSize: 14,
                                  fontWeight: FontWeight.w600,
                                  color: textSecondary,
                                  fontFamily: 'Roboto',
                                ),
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(height: 14),
                        Container(
                          height: 6,
                          width: double.infinity,
                          decoration: BoxDecoration(
                            color: isDark
                                ? const Color(0xFF0B132B)
                                : const Color(0xFFF1F5F9),
                            borderRadius: BorderRadius.circular(999),
                          ),
                          child: FractionallySizedBox(
                            alignment: Alignment.centerLeft,
                            widthFactor: _totalHoursProgress.clamp(0.1, 1.0),
                            child: Container(
                              decoration: BoxDecoration(
                                color: const Color(0xFF00C8E5),
                                borderRadius: BorderRadius.circular(999),
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(width: 14),

                // Card 2: AVG. START
                Expanded(
                  child: Container(
                    padding: const EdgeInsets.all(20),
                    decoration: BoxDecoration(
                      color: cardBg,
                      borderRadius: BorderRadius.circular(28),
                      border: Border.all(color: cardBorder),
                      boxShadow: [
                        BoxShadow(
                          color: Colors.black.withValues(
                            alpha: isDark ? 0.2 : 0.025,
                          ),
                          blurRadius: 15,
                          offset: const Offset(0, 4),
                        ),
                      ],
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          'AVG. START',
                          style: TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w800,
                            color: textSecondary,
                            letterSpacing: 0.8,
                          ),
                        ),
                        const SizedBox(height: 10),
                        RichText(
                          text: TextSpan(
                            children: [
                              TextSpan(
                                text: '$_avgStart ',
                                style: TextStyle(
                                  fontSize: 28,
                                  fontWeight: FontWeight.w900,
                                  color: textPrimary,
                                  fontFamily: 'Roboto',
                                ),
                              ),
                              TextSpan(
                                text: _avgStartPeriod,
                                style: TextStyle(
                                  fontSize: 14,
                                  fontWeight: FontWeight.w600,
                                  color: textSecondary,
                                  fontFamily: 'Roboto',
                                ),
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(height: 10),
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 10,
                            vertical: 4,
                          ),
                          decoration: BoxDecoration(
                            color: _avgIsOnTime
                                ? (isDark
                                    ? const Color(0xFF0C4A6E)
                                    : const Color(0xFFE0F9FD))
                                : (isDark
                                    ? const Color(0xFF450A0A)
                                    : const Color(0xFFFEE2E2)),
                            borderRadius: BorderRadius.circular(8),
                          ),
                          child: Text(
                            _avgIsOnTime ? 'ON TIME' : 'LATE',
                            style: TextStyle(
                              fontSize: 10.5,
                              fontWeight: FontWeight.w800,
                              color: _avgIsOnTime
                                  ? (isDark
                                      ? const Color(0xFF38BDF8)
                                      : const Color(0xFF00BCD4))
                                  : (isDark
                                      ? const Color(0xFFF87171)
                                      : const Color(0xFFEF4444)),
                              letterSpacing: 0.5,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 28),

            // Month Header Row (e.g. October 2023 & Select Month Button)
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Expanded(
                  child: InkWell(
                    onTap: _openMonthPicker,
                    borderRadius: BorderRadius.circular(12),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(vertical: 4),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Flexible(
                                child: Text(
                                  _selectedMonthName,
                                  style: TextStyle(
                                    fontSize: 22,
                                    fontWeight: FontWeight.w900,
                                    color: textPrimary,
                                  ),
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ),
                              const SizedBox(width: 4),
                              const Icon(
                                Icons.keyboard_arrow_down_rounded,
                                size: 22,
                                color: Color(0xFF0084FF),
                              ),
                            ],
                          ),
                          if (_selectedMonthKey != null &&
                              _selectedMonthKey != 'all')
                            GestureDetector(
                              onTap: () =>
                                  _fetchAnalyticsData(monthKey: 'all'),
                              child: const Padding(
                                padding: EdgeInsets.only(top: 2),
                                child: Text(
                                  'Filtered month • Tap to view all',
                                  style: TextStyle(
                                    fontSize: 12,
                                    fontWeight: FontWeight.w700,
                                    color: Color(0xFF0084FF),
                                  ),
                                ),
                              ),
                            ),
                        ],
                      ),
                    ),
                  ),
                ),
                GestureDetector(
                  onTap: _openMonthPicker,
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 14,
                      vertical: 9,
                    ),
                    decoration: BoxDecoration(
                      color: isDark
                          ? const Color(0xFF243056)
                          : const Color(0xFFEAEFF4),
                      borderRadius: BorderRadius.circular(14),
                    ),
                    child: Row(
                      children: [
                        Icon(
                          Icons.calendar_month_outlined,
                          size: 16,
                          color: isDark ? Colors.white : const Color(0xFF475569),
                        ),
                        const SizedBox(width: 8),
                        Text(
                          'Select Month',
                          style: TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w700,
                            color: isDark
                                ? Colors.white
                                : const Color(0xFF475569),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 18),

            // Daily Attendance History Record Cards
            if (_isLoadingAnalytics)
              const Center(
                child: Padding(
                  padding: EdgeInsets.symmetric(vertical: 40),
                  child: CircularProgressIndicator(color: Color(0xFF00BCD4)),
                ),
              )
            else if (recordsToShow.isEmpty)
              Container(
                width: double.infinity,
                padding: const EdgeInsets.symmetric(
                  horizontal: 24,
                  vertical: 36,
                ),
                decoration: BoxDecoration(
                  color: cardBg,
                  borderRadius: BorderRadius.circular(24),
                  border: Border.all(color: cardBorder),
                ),
                child: Column(
                  children: [
                    Container(
                      padding: const EdgeInsets.all(16),
                      decoration: BoxDecoration(
                        color: isDark
                            ? const Color(0xFF0B132B)
                            : const Color(0xFFF1F5F9),
                        shape: BoxShape.circle,
                      ),
                      child: const Icon(
                        Icons.event_busy_rounded,
                        size: 40,
                        color: Color(0xFF94A3B8),
                      ),
                    ),
                    const SizedBox(height: 16),
                    Text(
                      'No records found for $_selectedMonthName',
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        fontWeight: FontWeight.w800,
                        color: textPrimary,
                        fontSize: 16,
                      ),
                    ),
                    const SizedBox(height: 6),
                    Text(
                      'No clock-in activity recorded for this period.',
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        fontWeight: FontWeight.w500,
                        color: textSecondary,
                        fontSize: 13,
                      ),
                    ),
                    const SizedBox(height: 18),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        ElevatedButton.icon(
                          onPressed: _openMonthPicker,
                          icon: const Icon(
                            Icons.calendar_month_rounded,
                            size: 16,
                          ),
                          label: const Text('Change Month'),
                          style: ElevatedButton.styleFrom(
                            backgroundColor: const Color(0xFF0084FF),
                            foregroundColor: Colors.white,
                            elevation: 0,
                            padding: const EdgeInsets.symmetric(
                              horizontal: 16,
                              vertical: 10,
                            ),
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(12),
                            ),
                          ),
                        ),
                        if (_selectedMonthKey != null &&
                            _selectedMonthKey != 'all') ...[
                          const SizedBox(width: 10),
                          OutlinedButton(
                            onPressed: () =>
                                _fetchAnalyticsData(monthKey: 'all'),
                            style: OutlinedButton.styleFrom(
                              foregroundColor: textPrimary,
                              side: BorderSide(color: cardBorder),
                              padding: const EdgeInsets.symmetric(
                                horizontal: 14,
                                vertical: 10,
                              ),
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(12),
                              ),
                            ),
                            child: const Text('View All Records'),
                          ),
                        ],
                      ],
                    ),
                  ],
                ),
              )
            else
              ...recordsToShow.map(
                (rec) => _buildHistoryRecordCard(rec, isDark: isDark),
              ),

            const SizedBox(height: 12),

            // "Show Previous Records" Button
            if (displayRecords.length > 4)
              Center(
                child: OutlinedButton(
                  onPressed: () {
                    setState(() {
                      _showAllRecords = !_showAllRecords;
                    });
                  },
                  style: OutlinedButton.styleFrom(
                    backgroundColor: cardBg,
                    side: BorderSide(
                      color: cardBorder,
                      width: 1.5,
                    ),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(24),
                    ),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 28,
                      vertical: 14,
                    ),
                  ),
                  child: Text(
                    _showAllRecords
                        ? 'Show Less Records'
                        : 'Show Previous Records',
                    style: TextStyle(
                      color: textPrimary,
                      fontSize: 14,
                      fontWeight: FontWeight.w800,
                    ),
                  ),
                ),
              ),

            const SizedBox(height: 36),
          ],
        ),
      ),
    );
  }

  Widget _buildHistoryRecordCard(
    Map<String, dynamic> rec, {
    bool isDark = false,
  }) {
    final status = rec['status']?.toString() ?? 'ON TIME';
    final isOnTime = status == 'ON TIME';
    final isLate = status == 'LATE';

    Color chipBgColor = isDark ? const Color(0xFF0C4A6E) : const Color(0xFFE0F9FD);
    Color chipTextColor = isDark ? const Color(0xFF38BDF8) : const Color(0xFF00BCD4);

    if (isLate) {
      chipBgColor = isDark ? const Color(0xFF450A0A) : const Color(0xFFFEE2E2);
      chipTextColor = isDark ? const Color(0xFFF87171) : const Color(0xFFEF4444);
    } else if (!isOnTime) {
      chipBgColor = isDark ? const Color(0xFF1E293B) : const Color(0xFFF1F5F9);
      chipTextColor = isDark ? const Color(0xFF94A3B8) : const Color(0xFF64748B);
    }

    final cardBg = isDark ? const Color(0xFF1C2541) : Colors.white;
    final cardBorder = isDark ? const Color(0xFF2D3748) : const Color(0xFFF8FAFC);
    final textPrimary = isDark ? Colors.white : const Color(0xFF0F172A);

    return Container(
      margin: const EdgeInsets.only(bottom: 16),
      padding: const EdgeInsets.all(20),
      decoration: BoxDecoration(
        color: cardBg,
        borderRadius: BorderRadius.circular(26),
        border: Border.all(color: cardBorder),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: isDark ? 0.2 : 0.02),
            blurRadius: 12,
            offset: const Offset(0, 3),
          ),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // Top Row: Date & Status Chip
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    rec['date_display'] ?? 'Date',
                    style: TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.w900,
                      color: textPrimary,
                    ),
                  ),
                  const SizedBox(height: 3),
                  Text(
                    rec['shift'] ?? 'Regular Shift',
                    style: const TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w500,
                      color: Color(0xFF94A3B8),
                    ),
                  ),
                ],
              ),
              Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 11,
                  vertical: 4.5,
                ),
                decoration: BoxDecoration(
                  color: chipBgColor,
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Text(
                  status,
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w900,
                    color: chipTextColor,
                    letterSpacing: 0.5,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 20),

          // Bottom 2-Column Metrics (CLOCK IN, CLOCK OUT)
          Row(
            children: [
              // CLOCK IN
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text(
                      'CLOCK IN',
                      style: TextStyle(
                        fontSize: 10,
                        fontWeight: FontWeight.w800,
                        color: Color(0xFF94A3B8),
                        letterSpacing: 0.6,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      rec['status'] == 'OUT OF RADIUS'
                          ? '--:--'
                          : (rec['check_in'] ?? '--:--'),
                      style: TextStyle(
                        fontSize: 14.5,
                        fontWeight: FontWeight.w900,
                        color: textPrimary,
                      ),
                    ),
                  ],
                ),
              ),

              // CLOCK OUT
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.end,
                  children: [
                    const Text(
                      'CLOCK OUT',
                      style: TextStyle(
                        fontSize: 10,
                        fontWeight: FontWeight.w800,
                        color: Color(0xFF94A3B8),
                        letterSpacing: 0.6,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      rec['status'] == 'OUT OF RADIUS'
                          ? '--:--'
                          : (rec['check_out'] ?? '--:--'),
                      style: TextStyle(
                        fontSize: 14.5,
                        fontWeight: FontWeight.w900,
                        color: textPrimary,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  String _getInitials(String name) {
    if (name.trim().isEmpty) return 'U';
    final parts = name.trim().split(RegExp(r'\s+'));
    if (parts.length >= 2) {
      return '${parts[0][0]}${parts[1][0]}'.toUpperCase();
    }
    return parts[0][0].toUpperCase();
  }

  Future<void> _updateProfilePicture(
    String action, [
    String? base64Image,
  ]) async {
    setState(() {
      _isUpdatingAvatar = true;
    });
    try {
      final payload = {
        'name': widget.userName,
        'action': action,
        'image': ?base64Image,
      };
      final response = await ApiConfig.post(
        ApiConfig.userAvatarUpdateUrl,
        headers: {'Content-Type': 'application/json'},
        body: json.encode(payload),
        timeout: const Duration(seconds: 15),
      );

      final resData = json.decode(response.body);
      if (response.statusCode == 200 && resData['success'] == true) {
        setState(() {
          _avatarType =
              resData['avatar_type'] ??
              (action == 'remove' ? 'none' : 'registered');
          _avatarCacheBuster = DateTime.now().millisecondsSinceEpoch;
          _isUpdatingAvatar = false;
        });
        if (mounted) {
          showModernSnackBar(
            context,
            title: 'PROFILE PICTURE',
            message:
                resData['message'] ?? 'Profile picture updated successfully',
            type: SnackBarType.success,
            customIcon: Icons.account_circle_rounded,
          );
        }
      } else {
        throw Exception(resData['error'] ?? 'Failed to update profile picture');
      }
    } catch (e) {
      setState(() {
        _isUpdatingAvatar = false;
      });
      if (mounted) {
        showModernSnackBar(
          context,
          title: 'UPDATE FAILED',
          message: '$e'.replaceAll('Exception: ', ''),
          type: SnackBarType.error,
        );
      }
    }
  }

  Future<void> _pickAndUploadAvatar() async {
    try {
      PlatformFile? result = await FilePicker.pickFile(type: FileType.image);
      if (result != null && result.path != null) {
        final File file = File(result.path!);
        final List<int> bytes = await file.readAsBytes();
        if (bytes.isNotEmpty) {
          final b64 = base64Encode(bytes);
          await _updateProfilePicture('upload', b64);
        }
      }
    } catch (e) {
      if (mounted) {
        showModernSnackBar(
          context,
          title: 'IMAGE ERROR',
          message: 'Failed to pick image: $e'.replaceAll('Exception: ', ''),
          type: SnackBarType.error,
        );
      }
    }
  }

  void _showProfilePhotoOptionsModal() {
    final bool isDark = Theme.of(context).brightness == Brightness.dark;
    final Color modalBg = isDark ? const Color(0xFF1C2541) : Colors.white;
    final Color titleColor = isDark ? Colors.white : const Color(0xFF0F172A);
    final Color subtitleColor =
        isDark ? const Color(0xFF94A3B8) : const Color(0xFF64748B);

    showModalBottomSheet(
      context: context,
      backgroundColor: Colors.transparent,
      isScrollControlled: true,
      builder: (BuildContext ctx) {
        return Container(
          decoration: BoxDecoration(
            color: modalBg,
            borderRadius: const BorderRadius.vertical(top: Radius.circular(28)),
          ),
          padding: const EdgeInsets.fromLTRB(20, 12, 20, 32),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              // Handle
              Container(
                width: 38,
                height: 4,
                decoration: BoxDecoration(
                  color: isDark
                      ? const Color(0xFF334155)
                      : const Color(0xFFCBD5E1),
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
              const SizedBox(height: 18),

              // Header Row
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Text(
                    'Profile Photo',
                    style: TextStyle(
                      fontSize: 18,
                      fontWeight: FontWeight.w800,
                      color: titleColor,
                    ),
                  ),
                  InkWell(
                    onTap: () => Navigator.pop(ctx),
                    borderRadius: BorderRadius.circular(20),
                    child: Container(
                      padding: const EdgeInsets.all(6),
                      decoration: BoxDecoration(
                        color: isDark
                            ? const Color(0xFF0B132B)
                            : const Color(0xFFF1F5F9),
                        shape: BoxShape.circle,
                      ),
                      child: Icon(
                        Icons.close,
                        size: 16,
                        color: subtitleColor,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              Align(
                alignment: Alignment.centerLeft,
                child: Text(
                  _avatarType == 'none'
                      ? 'No custom profile photo set (showing initials)'
                      : (_avatarType == 'custom'
                            ? 'Using custom uploaded photo'
                            : 'Using registered biometric face photo'),
                  style: TextStyle(
                    fontSize: 12.5,
                    color: subtitleColor,
                    fontWeight: FontWeight.w500,
                  ),
                ),
              ),
              const SizedBox(height: 20),

              // Option 1: Upload New Photo
              _buildPhotoOptionTile(
                icon: Icons.photo_library_outlined,
                iconColor: const Color(0xFF0A7DFF),
                iconBg: isDark
                    ? const Color(0xFF0C4A6E)
                    : const Color(0xFFEFF6FF),
                title: 'Upload New Photo',
                subtitle: 'Choose an image from gallery or storage',
                isDark: isDark,
                onTap: () {
                  Navigator.pop(ctx);
                  _pickAndUploadAvatar();
                },
              ),
              const SizedBox(height: 10),

              // Option 2: Recalibrate / Take Face Photo
              _buildPhotoOptionTile(
                icon: Icons.camera_alt_outlined,
                iconColor: const Color(0xFF8B5CF6),
                iconBg: isDark
                    ? const Color(0xFF2E1065)
                    : const Color(0xFFF5F3FF),
                title: 'Capture Face with Camera',
                subtitle: 'Take live photos for face recognition & profile',
                isDark: isDark,
                onTap: () {
                  Navigator.pop(ctx);
                  Navigator.push(
                    context,
                    MaterialPageRoute(
                      builder: (context) =>
                          RecalibrateFaceScreen(userName: widget.userName),
                    ),
                  ).then((_) => _fetchProfileData());
                },
              ),
              const SizedBox(height: 10),

              // Option 3: Reset to Default (Registered Face)
              _buildPhotoOptionTile(
                icon: Icons.face_retouching_natural_rounded,
                iconColor: const Color(0xFF10B981),
                iconBg: isDark
                    ? const Color(0xFF064E3B)
                    : const Color(0xFFECFDF5),
                title: 'Make Registered Face Default',
                subtitle: 'Restore your original biometric registration photo',
                badge: _avatarType == 'registered' ? 'ACTIVE' : null,
                isDark: isDark,
                onTap: () {
                  Navigator.pop(ctx);
                  _updateProfilePicture('default');
                },
              ),
              const SizedBox(height: 10),

              // Option 4: Remove Profile Photo
              _buildPhotoOptionTile(
                icon: Icons.delete_outline_rounded,
                iconColor: const Color(0xFFEF4444),
                iconBg: isDark
                    ? const Color(0xFF450A0A)
                    : const Color(0xFFFEF2F2),
                title: 'Remove Profile Photo',
                subtitle: 'Delete current photo and display name initials',
                badge: _avatarType == 'none' ? 'ACTIVE' : null,
                isDestructive: true,
                isDark: isDark,
                onTap: () {
                  Navigator.pop(ctx);
                  _updateProfilePicture('remove');
                },
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _buildPhotoOptionTile({
    required IconData icon,
    required Color iconColor,
    required Color iconBg,
    required String title,
    required String subtitle,
    required VoidCallback onTap,
    String? badge,
    bool isDestructive = false,
    bool isDark = false,
  }) {
    final tileBg = isDark ? const Color(0xFF0B132B) : const Color(0xFFF8FAFC);
    final tileBorder =
        isDark ? const Color(0xFF2D3748) : const Color(0xFFE2E8F0);
    final titleTextColor = isDestructive
        ? const Color(0xFFEF4444)
        : (isDark ? Colors.white : const Color(0xFF0F172A));

    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(16),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
        decoration: BoxDecoration(
          color: tileBg,
          borderRadius: BorderRadius.circular(16),
          border: Border.all(color: tileBorder),
        ),
        child: Row(
          children: [
            Container(
              width: 42,
              height: 42,
              decoration: BoxDecoration(color: iconBg, shape: BoxShape.circle),
              child: Icon(icon, color: iconColor, size: 21),
            ),
            const SizedBox(width: 14),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Text(
                        title,
                        style: TextStyle(
                          fontSize: 14.5,
                          fontWeight: FontWeight.w700,
                          color: titleTextColor,
                        ),
                      ),
                      if (badge != null) ...[
                        const SizedBox(width: 8),
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 6,
                            vertical: 2,
                          ),
                          decoration: BoxDecoration(
                            color: const Color(
                              0xFF10B981,
                            ).withValues(alpha: 0.15),
                            borderRadius: BorderRadius.circular(6),
                          ),
                          child: Text(
                            badge,
                            style: const TextStyle(
                              fontSize: 9.5,
                              fontWeight: FontWeight.w800,
                              color: Color(0xFF059669),
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),
                  const SizedBox(height: 2),
                  Text(
                    subtitle,
                    style: const TextStyle(
                      fontSize: 12,
                      color: Color(0xFF94A3B8),
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                ],
              ),
            ),
            const Icon(
              Icons.chevron_right_rounded,
              size: 20,
              color: Color(0xFF94A3B8),
            ),
          ],
        ),
      ),
    );
  }

  // ==================== 3. PROFILE SCREEN ====================
  Widget _buildProfileScreen() {
    final bool isDark = Theme.of(context).brightness == Brightness.dark;
    final Color cardBg = isDark ? const Color(0xFF1C2541) : Colors.white;
    final Color cardBorder =
        isDark ? const Color(0xFF2D3748) : const Color(0xFFE2E8F0);
    final Color textPrimary = isDark ? Colors.white : const Color(0xFF0F172A);
    final Color textSecondary =
        isDark ? const Color(0xFF94A3B8) : const Color(0xFF64748B);
    final Color dividerColor =
        isDark ? const Color(0xFF2D3748) : const Color(0xFFF1F5F9);

    return RefreshIndicator(
      onRefresh: _fetchProfileData,
      color: const Color(0xFF0A7DFF),
      backgroundColor: cardBg,
      child: SingleChildScrollView(
        physics: const AlwaysScrollableScrollPhysics(),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 20.0),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              const SizedBox(height: 18),
              // Top Avatar with Blue Camera Button Badge
              Center(
                child: Stack(
                  clipBehavior: Clip.none,
                  children: [
                    GestureDetector(
                      onTap: _showProfilePhotoOptionsModal,
                      child: Container(
                        width: 98,
                        height: 98,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: isDark
                              ? const Color(0xFF1E293B)
                              : const Color(0xFF0F172A),
                          boxShadow: [
                            BoxShadow(
                              color: Colors.black.withValues(
                                alpha: isDark ? 0.3 : 0.12,
                              ),
                              blurRadius: 20,
                              offset: const Offset(0, 8),
                            ),
                          ],
                          border: Border.all(
                            color: cardBorder,
                            width: 2,
                          ),
                        ),
                        child: ClipOval(
                          child: _isUpdatingAvatar
                              ? const Center(
                                  child: SizedBox(
                                    width: 28,
                                    height: 28,
                                    child: CircularProgressIndicator(
                                      strokeWidth: 2.5,
                                      color: Colors.white,
                                    ),
                                  ),
                                )
                              : (_avatarType == 'none'
                                    ? Container(
                                        color: const Color(0xFF0A7DFF),
                                        child: Center(
                                          child: Text(
                                            _getInitials(_profileFullName),
                                            style: const TextStyle(
                                              fontSize: 32,
                                              fontWeight: FontWeight.w800,
                                              color: Colors.white,
                                            ),
                                          ),
                                        ),
                                      )
                                    : Image.network(
                                        '${ApiConfig.baseUrl}/api/mobile/user/avatar/?name=${Uri.encodeComponent(widget.userName)}&t=$_avatarCacheBuster',
                                        fit: BoxFit.cover,
                                        errorBuilder:
                                            (
                                              context,
                                              error,
                                              stackTrace,
                                            ) => Container(
                                              color: const Color(0xFF0A7DFF),
                                              child: Center(
                                                child: Text(
                                                  _getInitials(
                                                    _profileFullName,
                                                  ),
                                                  style: const TextStyle(
                                                    fontSize: 32,
                                                    fontWeight: FontWeight.w800,
                                                    color: Colors.white,
                                                  ),
                                                ),
                                              ),
                                            ),
                                      )),
                        ),
                      ),
                    ),
                    Positioned(
                      bottom: 0,
                      right: 0,
                      child: GestureDetector(
                        onTap: _showProfilePhotoOptionsModal,
                        child: Container(
                          width: 34,
                          height: 34,
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            color: const Color(0xFF007AFF),
                            border: Border.all(color: cardBg, width: 2.5),
                            boxShadow: [
                              BoxShadow(
                                color: const Color(
                                  0xFF007AFF,
                                ).withValues(alpha: 0.35),
                                blurRadius: 8,
                                offset: const Offset(0, 3),
                              ),
                            ],
                          ),
                          child: const Center(
                            child: Icon(
                              Icons.camera_alt_rounded,
                              size: 16,
                              color: Colors.white,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 14),

              // User Name
              Text(
                _profileFullName,
                style: TextStyle(
                  fontSize: 25,
                  fontWeight: FontWeight.w800,
                  color: textPrimary,
                  letterSpacing: -0.3,
                ),
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 12),

              // Edit profile Button
              GestureDetector(
                onTap: _showEditProfileModal,
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 22,
                    vertical: 8.5,
                  ),
                  decoration: BoxDecoration(
                    color: const Color(0xFF0A7DFF),
                    borderRadius: BorderRadius.circular(30),
                    boxShadow: [
                      BoxShadow(
                        color: const Color(0xFF0A7DFF).withValues(alpha: 0.32),
                        blurRadius: 14,
                        offset: const Offset(0, 4),
                      ),
                    ],
                  ),
                  child: const Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(Icons.edit_rounded, color: Colors.white, size: 15),
                      SizedBox(width: 7),
                      Text(
                        'Edit profile',
                        style: TextStyle(
                          color: Colors.white,
                          fontSize: 13.5,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              if (_isLoadingProfile)
                const Padding(
                  padding: EdgeInsets.only(bottom: 8.0),
                  child: LinearProgressIndicator(
                    minHeight: 2,
                    color: Color(0xFF0A7DFF),
                    backgroundColor: Colors.transparent,
                  ),
                ),
              const SizedBox(height: 12),

              // Personal Information Card
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(26),
                decoration: BoxDecoration(
                  color: cardBg,
                  borderRadius: BorderRadius.circular(26),
                  border: Border.all(
                    color: cardBorder,
                  ),
                  boxShadow: [
                    BoxShadow(
                      color: Colors.black.withValues(
                        alpha: isDark ? 0.2 : 0.04,
                      ),
                      blurRadius: 30,
                      offset: const Offset(0, 10),
                    ),
                  ],
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    // Card Title Row
                    Row(
                      children: [
                        Icon(
                          Icons.person_rounded,
                          size: 20,
                          color: textPrimary,
                        ),
                        const SizedBox(width: 10),
                        Text(
                          'Personal Information',
                          style: TextStyle(
                            fontSize: 18,
                            fontWeight: FontWeight.w800,
                            color: textPrimary,
                            letterSpacing: -0.2,
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 22),

                    // Row 1: FULLNAME and DATE OF BIRTH
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Expanded(
                          child: _buildProfileCardField(
                            'FULLNAME',
                            _profileFullName,
                            isDark: isDark,
                          ),
                        ),
                        const SizedBox(width: 16),
                        Expanded(
                          child: _buildProfileCardField(
                            'DATE OF BIRTH',
                            _profileDob,
                            isDark: isDark,
                          ),
                        ),
                      ],
                    ),

                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 16.0),
                      child: Divider(
                        height: 1,
                        thickness: 1,
                        color: dividerColor,
                      ),
                    ),

                    // Row 2: GENDER
                    _buildProfileCardField(
                      'GENDER',
                      _profileGender,
                      isDark: isDark,
                    ),
                    const SizedBox(height: 18),

                    // Row 3: EMAIL ADDRESS
                    _buildProfileCardField(
                      'EMAIL ADDRESS',
                      _profileEmail,
                      isEmail: true,
                      isDark: isDark,
                    ),

                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 16.0),
                      child: Divider(
                        height: 1,
                        thickness: 1,
                        color: dividerColor,
                      ),
                    ),

                    // Row 4: ACCOUNT ROLE
                    Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Text(
                          'ACCOUNT ROLE',
                          style: TextStyle(
                            color: Color(0xFF0084FF),
                            fontSize: 11.5,
                            fontWeight: FontWeight.w800,
                            letterSpacing: 0.5,
                          ),
                        ),
                        const SizedBox(height: 8),
                        if (_profileRole.trim().isNotEmpty)
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 18,
                              vertical: 6.5,
                            ),
                            decoration: BoxDecoration(
                              color: isDark
                                  ? const Color(0xFF0B132B)
                                  : const Color(0xFF0F172A),
                              borderRadius: BorderRadius.circular(30),
                              border: Border.all(color: cardBorder),
                            ),
                            child: Text(
                              _profileRole,
                              style: const TextStyle(
                                color: Colors.white,
                                fontSize: 13,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                          ),
                      ],
                    ),
                  ],
                ),
              ),

              const SizedBox(height: 12),
              // Optional subtle logout button
              Center(
                child: TextButton.icon(
                  onPressed: _showLogoutDialog,
                  icon: const Icon(
                    Icons.logout_rounded,
                    color: Color(0xFFEF4444),
                    size: 16,
                  ),
                  label: const Text(
                    'Log Out',
                    style: TextStyle(
                      color: Color(0xFFEF4444),
                      fontSize: 13.5,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
              ),
              const SizedBox(height: 24),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildProfileCardField(
    String label,
    String value, {
    bool isEmail = false,
    bool isDark = false,
  }) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          label,
          style: const TextStyle(
            color: Color(0xFF0084FF),
            fontSize: 11.5,
            fontWeight: FontWeight.w800,
            letterSpacing: 0.5,
          ),
        ),
        const SizedBox(height: 5),
        Text(
          value,
          style: TextStyle(
            fontSize: isEmail ? 14.5 : 16,
            fontWeight: isEmail ? FontWeight.w600 : FontWeight.w800,
            color: isDark
                ? (isEmail ? const Color(0xFFCBD5E1) : Colors.white)
                : (isEmail ? const Color(0xFF334155) : const Color(0xFF0F172A)),
            height: 1.25,
          ),
        ),
      ],
    );
  }

  void _showEditProfileModal() {
    final bool isDark = Theme.of(context).brightness == Brightness.dark;
    final Color modalBg = isDark ? const Color(0xFF1C2541) : Colors.white;
    final Color textPrimary = isDark ? Colors.white : const Color(0xFF0F172A);
    final Color textSecondary =
        isDark ? const Color(0xFF94A3B8) : const Color(0xFF64748B);
    final Color inputFill =
        isDark ? const Color(0xFF0B132B) : const Color(0xFFF8FAFC);
    final Color borderColor =
        isDark ? const Color(0xFF2D3748) : const Color(0xFFE2E8F0);

    InputDecoration buildInputDecoration({
      required String labelText,
      String? hintText,
      required IconData prefixIcon,
      Widget? suffixIcon,
    }) {
      return InputDecoration(
        labelText: labelText,
        hintText: hintText,
        labelStyle: TextStyle(color: textSecondary, fontSize: 14),
        hintStyle: TextStyle(color: textSecondary.withOpacity(0.8), fontSize: 14),
        prefixIcon: Icon(
          prefixIcon,
          color: isDark ? const Color(0xFF38BDF8) : const Color(0xFF0066FF),
        ),
        suffixIcon: suffixIcon,
        filled: true,
        fillColor: inputFill,
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(14),
          borderSide: BorderSide(color: borderColor),
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(14),
          borderSide: BorderSide(color: borderColor, width: 1.2),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(14),
          borderSide: const BorderSide(color: Color(0xFF0066FF), width: 1.6),
        ),
      );
    }

    final nameCtrl = TextEditingController(text: _profileFullName);
    final dobCtrl = TextEditingController(text: _profileDob);
    final emailCtrl = TextEditingController(text: _profileEmail);
    String selectedGender = _profileGender;
    String? selectedRole =
        [
          'Employee',
          'Student',
          'Teacher',
        ].any((r) => r.toLowerCase() == _profileRole.trim().toLowerCase())
        ? ['Employee', 'Student', 'Teacher'].firstWhere(
            (r) => r.toLowerCase() == _profileRole.trim().toLowerCase(),
          )
        : null;
    bool isSaving = false;

    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (ctx) => StatefulBuilder(
        builder: (context, setModalState) {
          return Container(
            padding: EdgeInsets.only(
              bottom: MediaQuery.of(context).viewInsets.bottom + 20,
              top: 24,
              left: 24,
              right: 24,
            ),
            decoration: BoxDecoration(
              color: modalBg,
              borderRadius: const BorderRadius.vertical(top: Radius.circular(28)),
              border: isDark
                  ? Border.all(color: const Color(0xFF2D3748), width: 1.2)
                  : null,
            ),
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Text(
                        'Edit Profile',
                        style: TextStyle(
                          fontSize: 20,
                          fontWeight: FontWeight.w900,
                          color: textPrimary,
                        ),
                      ),
                      IconButton(
                        icon: Icon(
                          Icons.close_rounded,
                          color: textSecondary,
                        ),
                        onPressed: () => Navigator.of(ctx).pop(),
                      ),
                    ],
                  ),
                  const SizedBox(height: 16),
                  TextField(
                    controller: nameCtrl,
                    style: TextStyle(
                      color: textPrimary,
                      fontSize: 15,
                      fontWeight: FontWeight.w600,
                    ),
                    decoration: buildInputDecoration(
                      labelText: 'Full Name',
                      prefixIcon: Icons.person_outline_rounded,
                    ),
                  ),
                  const SizedBox(height: 14),
                  TextField(
                    controller: dobCtrl,
                    style: TextStyle(
                      color: textPrimary,
                      fontSize: 15,
                      fontWeight: FontWeight.w600,
                    ),
                    decoration: buildInputDecoration(
                      labelText: 'Date of Birth (e.g. May 15, 1992)',
                      hintText: 'Enter date of birth',
                      prefixIcon: Icons.calendar_today_outlined,
                      suffixIcon: IconButton(
                        icon: Icon(
                          Icons.date_range_rounded,
                          size: 20,
                          color: isDark ? const Color(0xFF38BDF8) : const Color(0xFF0066FF),
                        ),
                        onPressed: () async {
                          final picked = await showDatePicker(
                            context: context,
                            initialDate: DateTime(2000, 1, 1),
                            firstDate: DateTime(1940),
                            lastDate: DateTime.now(),
                          );
                          if (picked != null) {
                            final months = [
                              'January',
                              'February',
                              'March',
                              'April',
                              'May',
                              'June',
                              'July',
                              'August',
                              'September',
                              'October',
                              'November',
                              'December',
                            ];
                            final formatted =
                                '${months[picked.month - 1]} ${picked.day}, ${picked.year}';
                            dobCtrl.text = formatted;
                          }
                        },
                      ),
                    ),
                  ),
                  const SizedBox(height: 14),
                  DropdownButtonFormField<String>(
                    initialValue:
                        ['Male', 'Female', 'Other'].contains(selectedGender)
                        ? selectedGender
                        : 'Male',
                    dropdownColor: modalBg,
                    style: TextStyle(
                      color: textPrimary,
                      fontSize: 15,
                      fontWeight: FontWeight.w600,
                    ),
                    iconEnabledColor: textSecondary,
                    decoration: buildInputDecoration(
                      labelText: 'Gender',
                      prefixIcon: Icons.people_outline_rounded,
                    ),
                    items: [
                      DropdownMenuItem(
                        value: 'Male',
                        child: Text('Male', style: TextStyle(color: textPrimary)),
                      ),
                      DropdownMenuItem(
                        value: 'Female',
                        child: Text('Female', style: TextStyle(color: textPrimary)),
                      ),
                      DropdownMenuItem(
                        value: 'Other',
                        child: Text('Other', style: TextStyle(color: textPrimary)),
                      ),
                    ],
                    onChanged: (val) {
                      if (val != null) {
                        setModalState(() => selectedGender = val);
                      }
                    },
                  ),
                  const SizedBox(height: 14),
                  TextField(
                    controller: emailCtrl,
                    style: TextStyle(
                      color: textPrimary,
                      fontSize: 15,
                      fontWeight: FontWeight.w600,
                    ),
                    decoration: buildInputDecoration(
                      labelText: 'Email Address',
                      prefixIcon: Icons.email_outlined,
                    ),
                  ),
                  const SizedBox(height: 14),
                  DropdownButtonFormField<String>(
                    value: selectedRole,
                    dropdownColor: modalBg,
                    style: TextStyle(
                      color: textPrimary,
                      fontSize: 15,
                      fontWeight: FontWeight.w600,
                    ),
                    iconEnabledColor: textSecondary,
                    hint: Text(
                      'Select Account Role',
                      style: TextStyle(color: textSecondary, fontSize: 14),
                    ),
                    decoration: buildInputDecoration(
                      labelText: 'Account Role',
                      prefixIcon: Icons.badge_outlined,
                    ),
                    items: [
                      DropdownMenuItem(
                        value: 'Student',
                        child: Text('Student', style: TextStyle(color: textPrimary)),
                      ),
                      DropdownMenuItem(
                        value: 'Employee',
                        child: Text('Employee', style: TextStyle(color: textPrimary)),
                      ),
                      DropdownMenuItem(
                        value: 'Teacher',
                        child: Text('Teacher', style: TextStyle(color: textPrimary)),
                      ),
                    ],
                    onChanged: (val) {
                      setModalState(() => selectedRole = val);
                    },
                  ),
                  const SizedBox(height: 22),
                  SizedBox(
                    width: double.infinity,
                    height: 50,
                    child: ElevatedButton(
                      onPressed: isSaving
                          ? null
                          : () async {
                              final navigator = Navigator.of(ctx);
                              setModalState(() => isSaving = true);
                              try {
                                final res = await ApiConfig.post(
                                  ApiConfig.profileUrl,
                                  headers: {'Content-Type': 'application/json'},
                                  body: json.encode({
                                    'name': widget.userName,
                                    'full_name': nameCtrl.text.trim(),
                                    'dob': dobCtrl.text.trim(),
                                    'gender': selectedGender,
                                    'email': emailCtrl.text.trim(),
                                    'role': selectedRole != null
                                        ? selectedRole!.toLowerCase()
                                        : '',
                                  }),
                                  timeout: const Duration(seconds: 10),
                                );
                                if (res.statusCode == 200) {
                                  navigator.pop();
                                  _fetchProfileData();
                                  showModernSnackBar(
                                    context,
                                    title: 'PROFILE UPDATED',
                                    message:
                                        'Profile information updated successfully!',
                                    type: SnackBarType.success,
                                    customIcon: Icons.badge_outlined,
                                  );
                                }
                              } catch (e) {
                                debugPrint("Error updating profile: $e");
                              } finally {
                                if (ctx.mounted) {
                                  setModalState(() => isSaving = false);
                                }
                              }
                            },
                      style: ElevatedButton.styleFrom(
                        backgroundColor: const Color(0xFF0A7DFF),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(14),
                        ),
                      ),
                      child: isSaving
                          ? const SizedBox(
                              width: 20,
                              height: 20,
                              child: CircularProgressIndicator(
                                color: Colors.white,
                                strokeWidth: 2,
                              ),
                            )
                          : const Text(
                              'Save Changes',
                              style: TextStyle(
                                fontSize: 16,
                                fontWeight: FontWeight.w800,
                                color: Colors.white,
                              ),
                            ),
                    ),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  // ==================== 4. SETTINGS SCREEN (EXACT UI/UX DESIGN) ====================
  Widget _buildSettingsScreen() {
    final bool isDark = Theme.of(context).brightness == Brightness.dark;
    final cardBg = isDark ? const Color(0xFF1C2541) : Colors.white;
    final borderColor = isDark ? const Color(0xFF2D3748) : const Color(0xFFE2E8F0);
    final textPrimary = isDark ? Colors.white : const Color(0xFF0F172A);
    final textSecondary = isDark ? const Color(0xFF94A3B8) : const Color(0xFF64748B);
    final dividerColor = isDark ? const Color(0xFF2D3748) : const Color(0xFFF1F5F9);
    final inputBg = isDark ? const Color(0xFF0B132B) : const Color(0xFFF8FAFC);
    final gearBg = isDark ? const Color(0xFF1E293B) : const Color(0xFFE0F2FE);

    return SafeArea(
      child: SingleChildScrollView(
        padding: const EdgeInsets.symmetric(horizontal: 20.0),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const SizedBox(height: 20),
            // Header: Circular Gear Badge & Title
            Center(
              child: Container(
                width: 72,
                height: 72,
                decoration: BoxDecoration(
                  color: gearBg,
                  shape: BoxShape.circle,
                  boxShadow: [
                    BoxShadow(
                      color: const Color(0xFF0284C7).withOpacity(isDark ? 0.2 : 0.08),
                      blurRadius: 16,
                      spreadRadius: 2,
                    ),
                  ],
                ),
                child: const Center(
                  child: Icon(
                    Icons.settings_outlined,
                    color: Color(0xFF0084FF),
                    size: 34,
                  ),
                ),
              ),
            ),
            const SizedBox(height: 16),
            Center(
              child: Text(
                'Settings',
                style: TextStyle(
                  fontSize: 28,
                  fontWeight: FontWeight.w900,
                  color: textPrimary,
                  letterSpacing: -0.5,
                ),
              ),
            ),
            const SizedBox(height: 6),
            Center(
              child: Text(
                'Manage preferences, security, and profile details',
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 14,
                  color: textSecondary,
                  fontWeight: FontWeight.w500,
                ),
              ),
            ),
            const SizedBox(height: 28),

            // SECTION 1: NOTIFICATION PREFERENCES
            _buildCategoryHeader(
              Icons.notifications_none_rounded,
              'NOTIFICATION PREFERENCES',
            ),
            Container(
              margin: const EdgeInsets.only(bottom: 24),
              padding: const EdgeInsets.all(20),
              decoration: BoxDecoration(
                color: cardBg,
                borderRadius: BorderRadius.circular(20),
                border: Border.all(color: borderColor),
                boxShadow: [
                  BoxShadow(
                    color: Colors.black.withOpacity(isDark ? 0.2 : 0.025),
                    blurRadius: 10,
                    offset: const Offset(0, 2),
                  ),
                ],
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  // Row 1: Attendance Alert & Switch
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              'Attendance Alert',
                              style: TextStyle(
                                fontSize: 16,
                                fontWeight: FontWeight.w800,
                                color: textPrimary,
                              ),
                            ),
                            const SizedBox(height: 4),
                            Text(
                              'Receive reminders for checking in and out of your shifts.',
                              style: TextStyle(
                                fontSize: 13,
                                color: textSecondary,
                                height: 1.35,
                              ),
                            ),
                            if (_adminReminderTime.isNotEmpty) ...[
                              const SizedBox(height: 6),
                              Text(
                                '⏰ Admin Schedule: $_adminReminderTime ($_adminReminderInterval)',
                                style: const TextStyle(
                                  fontSize: 11,
                                  fontWeight: FontWeight.w700,
                                  color: Color(0xFF0284C7),
                                ),
                              ),
                            ],
                          ],
                        ),
                      ),
                      const SizedBox(width: 14),
                      CupertinoSwitch(
                        value: _attendanceAlertEnabled,
                        activeColor: const Color(0xFF0084FF),
                        onChanged: (val) {
                          setState(() {
                            _attendanceAlertEnabled = val;
                          });
                          _saveSettingsToServer();
                        },
                      ),
                    ],
                  ),
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 18),
                    child: Divider(
                      height: 1,
                      thickness: 1,
                      color: dividerColor,
                    ),
                  ),
                  // Row 2: Notification Sound Selector & Play Preview Button
                  Text(
                    'Notification Sound',
                    style: TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.w800,
                      color: textPrimary,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    'Choose the sound for your attendance alerts.',
                    style: TextStyle(fontSize: 13, color: textSecondary),
                  ),
                  const SizedBox(height: 14),
                  Row(
                    children: [
                      Expanded(
                        child: Container(
                          height: 48,
                          padding: const EdgeInsets.symmetric(horizontal: 14),
                          decoration: BoxDecoration(
                            color: inputBg,
                            borderRadius: BorderRadius.circular(12),
                            border: Border.all(color: borderColor),
                          ),
                          child: DropdownButtonHideUnderline(
                            child: DropdownButton<String>(
                              dropdownColor: cardBg,
                              value:
                                  _availableSounds.any(
                                    (s) => s['label'] == _selectedSound,
                                  )
                                  ? _selectedSound
                                  : (_availableSounds.isNotEmpty
                                        ? _availableSounds.first['label']
                                        : "Sound 1 (Standard Chime)"),
                              isExpanded: true,
                              icon: Icon(
                                Icons.keyboard_arrow_down_rounded,
                                color: textSecondary,
                                size: 22,
                              ),
                              style: TextStyle(
                                fontSize: 14,
                                fontWeight: FontWeight.w600,
                                color: textPrimary,
                              ),
                              items: _availableSounds.map((s) {
                                final lbl = s['label'] ?? "Sound";
                                return DropdownMenuItem<String>(
                                  value: lbl,
                                  child: Text(
                                    lbl,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(color: textPrimary),
                                  ),
                                );
                              }).toList(),
                              onChanged: (val) {
                                if (val != null) {
                                  setState(() {
                                    _selectedSound = val;
                                  });
                                  _saveSettingsToServer();
                                }
                              },
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(width: 10),
                      InkWell(
                        onTap: _togglePlaySound,
                        borderRadius: BorderRadius.circular(12),
                        child: Container(
                          width: 48,
                          height: 48,
                          decoration: BoxDecoration(
                            color: isDark ? const Color(0xFF1E293B) : const Color(0xFFE0F2FE),
                            borderRadius: BorderRadius.circular(12),
                            border: Border.all(color: isDark ? const Color(0xFF334155) : const Color(0xFFBAE6FD)),
                          ),
                          child: Center(
                            child: Icon(
                              _isPlayingSound
                                  ? Icons.stop_rounded
                                  : Icons.play_arrow_rounded,
                              color: const Color(0xFF0084FF),
                              size: 26,
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),

            // SECTION 2: BIOMETRIC SECURITY
            _buildCategoryHeader(
              Icons.verified_user_outlined,
              'BIOMETRIC SECURITY',
            ),
            Container(
              margin: const EdgeInsets.only(bottom: 24),
              padding: const EdgeInsets.all(20),
              decoration: BoxDecoration(
                color: cardBg,
                borderRadius: BorderRadius.circular(20),
                border: Border.all(color: borderColor),
                boxShadow: [
                  BoxShadow(
                    color: Colors.black.withOpacity(isDark ? 0.2 : 0.025),
                    blurRadius: 10,
                    offset: const Offset(0, 2),
                  ),
                ],
              ),
              child: Column(
                children: [
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Container(
                        width: 48,
                        height: 48,
                        decoration: BoxDecoration(
                          color: isDark ? const Color(0xFF1E293B) : const Color(0xFFE0F7FA),
                          borderRadius: BorderRadius.circular(14),
                        ),
                        child: const Center(
                          child: Icon(
                            Icons.sentiment_satisfied_alt_outlined,
                            color: Color(0xFF0084FF),
                            size: 28,
                          ),
                        ),
                      ),
                      const SizedBox(width: 14),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              'Face Recognition Enrollment',
                              style: TextStyle(
                                fontSize: 16,
                                fontWeight: FontWeight.w800,
                                color: textPrimary,
                              ),
                            ),
                            const SizedBox(height: 6),
                            Text(
                              'Improve face recognition accuracy for your clock-in sessions. Ensure you are in a well-lit environment for the best results.',
                              style: TextStyle(
                                fontSize: 13,
                                color: textSecondary,
                                height: 1.4,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 18),
                  SizedBox(
                    width: double.infinity,
                    height: 48,
                    child: ElevatedButton(
                      style: ElevatedButton.styleFrom(
                        backgroundColor: const Color(0xFF0084FF),
                        elevation: 0,
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(14),
                        ),
                      ),
                      onPressed: () {
                        Navigator.push(
                          context,
                          MaterialPageRoute(
                            builder: (context) => RecalibrateFaceScreen(
                              userName: widget.userName,
                            ),
                          ),
                        );
                      },
                      child: const Row(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          Icon(
                            Icons.sync_rounded,
                            color: Colors.white,
                            size: 20,
                          ),
                          SizedBox(width: 8),
                          Text(
                            'Recalibrate Face Data',
                            style: TextStyle(
                              fontSize: 15,
                              fontWeight: FontWeight.w800,
                              color: Colors.white,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ),

            // SECTION 3: APPEARANCE
            _buildCategoryHeader(Icons.style_outlined, 'APPEARANCE'),
            Padding(
              padding: const EdgeInsets.only(bottom: 24),
              child: Row(
                children: [
                  // System Default Card
                  Expanded(
                    child: _buildThemeCard(
                      id: 'system',
                      title: 'System\nDefault',
                      subtitle: 'Match device',
                      icon: Icons.computer_rounded,
                      isSelected: _selectedTheme == 'system',
                    ),
                  ),
                  const SizedBox(width: 12),
                  // Light Mode Card
                  Expanded(
                    child: _buildThemeCard(
                      id: 'light',
                      title: 'Light',
                      subtitle: 'Classic clean',
                      icon: Icons.wb_sunny_outlined,
                      isSelected: _selectedTheme == 'light',
                    ),
                  ),
                  const SizedBox(width: 12),
                  // Dark Mode Card
                  Expanded(
                    child: _buildThemeCard(
                      id: 'dark',
                      title: 'Dark',
                      subtitle: 'Easier eyes',
                      icon: Icons.nightlight_round,
                      isSelected: _selectedTheme == 'dark',
                      isDarkCard: true,
                    ),
                  ),
                ],
              ),
            ),

            // SECTION 4: CONTACT INFORMATION
            _buildCategoryHeader(
              Icons.alternate_email_rounded,
              'CONTACT INFORMATION',
            ),
            Container(
              margin: const EdgeInsets.only(bottom: 36),
              padding: const EdgeInsets.all(20),
              decoration: BoxDecoration(
                color: cardBg,
                borderRadius: BorderRadius.circular(20),
                border: Border.all(color: borderColor),
                boxShadow: [
                  BoxShadow(
                    color: Colors.black.withOpacity(isDark ? 0.2 : 0.025),
                    blurRadius: 10,
                    offset: const Offset(0, 2),
                  ),
                ],
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'Email Address',
                    style: TextStyle(
                      fontSize: 14,
                      fontWeight: FontWeight.w800,
                      color: textPrimary,
                    ),
                  ),
                  const SizedBox(height: 10),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 14,
                      vertical: 14,
                    ),
                    decoration: BoxDecoration(
                      color: inputBg,
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(color: borderColor),
                    ),
                    child: Row(
                      children: [
                        const Icon(
                          Icons.mail_outline_rounded,
                          size: 20,
                          color: Color(0xFF94A3B8),
                        ),
                        const SizedBox(width: 12),
                        Expanded(
                          child: Text(
                            _profileEmail.isNotEmpty
                                ? _profileEmail
                                : 'amartyakalita2004@gmail.com',
                            style: TextStyle(
                              fontSize: 14,
                              fontWeight: FontWeight.w600,
                              color: textPrimary,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 12),
                  SizedBox(
                    width: double.infinity,
                    height: 46,
                    child: OutlinedButton.icon(
                      style: OutlinedButton.styleFrom(
                        foregroundColor: const Color(0xFF0084FF),
                        side: const BorderSide(
                          color: Color(0xFF0084FF),
                          width: 1.5,
                        ),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(12),
                        ),
                      ),
                      onPressed: () async {
                        final updatedEmail = await Navigator.push(
                          context,
                          MaterialPageRoute(
                            builder: (context) => ChangeEmailScreen(
                              currentEmail: _profileEmail,
                              userName: widget.userName,
                            ),
                          ),
                        );
                        if (updatedEmail != null &&
                            updatedEmail is String &&
                            updatedEmail.isNotEmpty) {
                          setState(() {
                            _profileEmail = updatedEmail;
                          });
                        }
                      },
                      icon: const Icon(
                        Icons.mark_email_read_outlined,
                        size: 18,
                      ),
                      label: const Text(
                        'Change Email Address',
                        style: TextStyle(
                          fontWeight: FontWeight.w800,
                          fontSize: 14,
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(height: 10),
                  const Text(
                    'Changing your email requires verification via your old address.',
                    style: TextStyle(
                      fontSize: 12,
                      fontStyle: FontStyle.italic,
                      color: Color(0xFF94A3B8),
                      height: 1.3,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildCategoryHeader(IconData icon, String title) {
    return Padding(
      padding: const EdgeInsets.only(left: 2, bottom: 10),
      child: Row(
        children: [
          Icon(icon, color: const Color(0xFF0084FF), size: 17),
          const SizedBox(width: 8),
          Text(
            title,
            style: const TextStyle(
              color: Color(0xFF0084FF),
              fontSize: 12,
              fontWeight: FontWeight.w800,
              letterSpacing: 1.1,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildThemeCard({
    required String id,
    required String title,
    required String subtitle,
    required IconData icon,
    required bool isSelected,
    bool isDarkCard = false,
  }) {
    final bool isAppDark = Theme.of(context).brightness == Brightness.dark;
    final bool cardIsDark = isDarkCard || (id == 'system' && isAppDark);
    final bgColor = cardIsDark ? const Color(0xFF0D1326) : Colors.white;
    final titleColor = cardIsDark ? Colors.white : const Color(0xFF0F172A);
    final subtitleColor = cardIsDark
        ? const Color(0xFF94A3B8)
        : const Color(0xFF64748B);
    final iconColor = isSelected
        ? const Color(0xFF0084FF)
        : (cardIsDark ? const Color(0xFFCBD5E1) : const Color(0xFF64748B));

    return InkWell(
      onTap: () {
        setState(() {
          _selectedTheme = id;
        });
        ThemeController.setTheme(id);
        _saveSettingsToServer();
        showModernSnackBar(
          context,
          title: 'THEME UPDATED',
          message: 'Switched to ${id[0].toUpperCase()}${id.substring(1)} Mode.',
          type: SnackBarType.info,
          customIcon: id == 'dark'
              ? Icons.nightlight_round
              : (id == 'light'
                  ? Icons.wb_sunny_rounded
                  : Icons.settings_brightness_rounded),
          duration: const Duration(seconds: 2),
        );
      },
      borderRadius: BorderRadius.circular(16),
      child: Container(
        height: 122,
        decoration: BoxDecoration(
          color: bgColor,
          borderRadius: BorderRadius.circular(16),
          border: Border.all(
            color: isSelected
                ? const Color(0xFF0084FF)
                : (cardIsDark ? const Color(0xFF2D3748) : const Color(0xFFE2E8F0)),
            width: isSelected ? 2.2 : 1,
          ),
          boxShadow: [
            BoxShadow(
              color: Colors.black.withOpacity(isAppDark ? 0.2 : 0.03),
              blurRadius: 8,
              offset: const Offset(0, 2),
            ),
          ],
        ),
        child: Stack(
          children: [
            if (isSelected)
              Positioned(
                top: 8,
                right: 8,
                child: Container(
                  width: 18,
                  height: 18,
                  decoration: const BoxDecoration(
                    color: Color(0xFF0084FF),
                    shape: BoxShape.circle,
                  ),
                  child: const Center(
                    child: Icon(Icons.check, size: 12, color: Colors.white),
                  ),
                ),
              ),
            Center(
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 6),
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Icon(icon, size: 26, color: iconColor),
                    const SizedBox(height: 8),
                    Text(
                      title,
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w800,
                        color: titleColor,
                        height: 1.15,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      subtitle,
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        fontSize: 11,
                        color: subtitleColor,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  // ==================== EXACT BOTTOM NAV BAR ====================
  Widget _buildCustomBottomNav() {
    final bool isDark = Theme.of(context).brightness == Brightness.dark;

    return Container(
      decoration: BoxDecoration(
        color: isDark ? const Color(0xFF1C2541) : Colors.white,
        borderRadius: const BorderRadius.only(
          topLeft: Radius.circular(28),
          topRight: Radius.circular(28),
        ),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withOpacity(isDark ? 0.35 : 0.05),
            blurRadius: 16,
            offset: const Offset(0, -4),
          ),
        ],
        border: Border(
          top: BorderSide(
            color: isDark ? const Color(0xFF2D3748) : const Color(0xFFF1F5F9),
            width: 1,
          ),
        ),
      ),
      child: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8.0, vertical: 8.0),
          child: Row(
            children: [
              _buildNavItem(
                icon: Icons.home_outlined,
                label: 'Home',
                index: 0,
                isDark: isDark,
              ),
              _buildNavItem(
                icon: Icons.bar_chart_rounded,
                label: 'History',
                index: 1,
                isDark: isDark,
              ),
              _buildNavItem(
                icon: Icons.person_outline_rounded,
                label: 'Profile',
                index: 2,
                isDark: isDark,
              ),
              _buildNavItem(
                icon: Icons.settings_outlined,
                label: 'Settings',
                index: 3,
                isDark: isDark,
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildNavItem({
    required IconData icon,
    required String label,
    required int index,
    bool isDark = false,
  }) {
    final isActive = _currentIndex == index;
    const activeBlue = Color(0xFF0084FF);
    final activeBgBlue = isDark
        ? const Color(0xFF0084FF).withOpacity(0.2)
        : const Color(0xFFE0F2FE);
    final inactiveColor = isDark
        ? const Color(0xFF94A3B8)
        : const Color(0xFF8E9BAE);

    return Expanded(
      child: InkWell(
        onTap: () {
          setState(() {
            _currentIndex = index;
          });
        },
        splashColor: Colors.transparent,
        highlightColor: Colors.transparent,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 52,
              height: 36,
              decoration: BoxDecoration(
                color: isActive ? activeBgBlue : Colors.transparent,
                borderRadius: BorderRadius.circular(14),
              ),
              child: Center(
                child: Icon(
                  icon,
                  color: isActive ? activeBlue : inactiveColor,
                  size: 22,
                ),
              ),
            ),
            const SizedBox(height: 3),
            Text(
              label,
              style: TextStyle(
                fontSize: 11,
                fontWeight: isActive ? FontWeight.w800 : FontWeight.w600,
                color: isActive ? activeBlue : inactiveColor,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class FaceRecognitionScannerScreen extends StatefulWidget {
  final bool isCheckOut;
  const FaceRecognitionScannerScreen({super.key, this.isCheckOut = false});

  @override
  State<FaceRecognitionScannerScreen> createState() =>
      _FaceRecognitionScannerScreenState();
}

class _FaceRecognitionScannerScreenState
    extends State<FaceRecognitionScannerScreen> {
  final String _statusMessage = "Scanning... Please look into the camera";

  @override
  Widget build(BuildContext context) {
    final bool isDark = Theme.of(context).brightness == Brightness.dark;
    final Color screenBg =
        isDark ? const Color(0xFF0B132B) : const Color(0xFFEEF2F6);
    final Color appbarBg = isDark ? const Color(0xFF1C2541) : Colors.white;
    final Color backBtnBg =
        isDark ? const Color(0xFF0B132B) : const Color(0xFFF8FAFC);
    final Color iconColor = isDark ? Colors.white : const Color(0xFF1E293B);
    final Color textPrimary = isDark ? Colors.white : const Color(0xFF0F172A);
    final Color textSecondary =
        isDark ? const Color(0xFF94A3B8) : const Color(0xFF64748B);
    final Color dividerColor =
        isDark ? const Color(0xFF2D3748) : const Color(0xFFF1F5F9);
    final Color boxBg = isDark ? const Color(0xFF1C2541) : Colors.white;

    return Scaffold(
      backgroundColor: screenBg,
      appBar: AppBar(
        backgroundColor: appbarBg,
        elevation: 0,
        scrolledUnderElevation: 0,
        leading: IconButton(
          icon: Container(
            width: 44,
            height: 44,
            decoration: BoxDecoration(
              color: backBtnBg,
              shape: BoxShape.circle,
            ),
            child: Icon(
              Icons.arrow_back_ios_new_rounded,
              color: iconColor,
              size: 18,
            ),
          ),
          onPressed: () => Navigator.of(context).pop(),
        ),
        title: Text(
          widget.isCheckOut ? 'Checkout' : 'Checkin',
          style: TextStyle(
            color: textPrimary,
            fontSize: 18,
            fontWeight: FontWeight.w600,
            letterSpacing: -0.1,
          ),
        ),
        centerTitle: true,
        actions: const [
          SizedBox(width: 56), // Balance the leading icon for true centering
        ],
        bottom: PreferredSize(
          preferredSize: const Size.fromHeight(1.0),
          child: Container(color: dividerColor, height: 1.0),
        ),
      ),
      body: SingleChildScrollView(
        padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              widget.isCheckOut
                  ? 'Face Recognition Check-Out'
                  : 'Face Recognition Check-In',
              style: TextStyle(
                color: textPrimary,
                fontSize: 24,
                fontWeight: FontWeight.w900,
              ),
            ),
            const SizedBox(height: 8),
            Text(
              widget.isCheckOut
                  ? 'Look at the camera to securely check out.'
                  : 'Position your face within the frame for secure biometric verification.',
              style: TextStyle(color: textSecondary, fontSize: 15),
            ),
            const SizedBox(height: 32),

            // Circular Camera Scanner
            Center(
              child: Container(
                width: 280,
                height: 280,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  border: Border.all(
                    color: const Color(0xFF00F0FF).withValues(alpha: 0.2),
                    width: 4,
                  ),
                ),
                child: Padding(
                  padding: const EdgeInsets.all(4.0),
                  child: Container(
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: isDark ? const Color(0xFF1C2541) : Colors.black12,
                    ),
                    clipBehavior: Clip.antiAlias,
                    child: Center(
                      child: Icon(
                        Icons.face_retouching_natural_rounded,
                        size: 80,
                        color: isDark ? const Color(0xFF94A3B8) : Colors.black26,
                      ),
                    ),
                  ),
                ),
              ),
            ),
            const SizedBox(height: 24),

            // Status Box
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 16),
              decoration: BoxDecoration(
                color: boxBg,
                borderRadius: BorderRadius.circular(16),
                border: Border.all(color: dividerColor),
                boxShadow: [
                  BoxShadow(
                    color: Colors.black.withValues(alpha: 0.02),
                    blurRadius: 15,
                    offset: const Offset(0, 4),
                  ),
                ],
              ),
              child: Row(
                children: [
                  const Icon(Icons.videocam_rounded, color: Color(0xFF0B69FF)),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Text(
                      _statusMessage,
                      style: const TextStyle(
                        color: Color(0xFF0B69FF),
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 16),

            // Action Buttons
            Row(
              children: [
                Expanded(
                  child: OutlinedButton(
                    onPressed: () => Navigator.of(context).pop(),
                    style: OutlinedButton.styleFrom(
                      backgroundColor: isDark
                          ? const Color(0xFF1C2541)
                          : const Color(0xFFEEF2F6),
                      foregroundColor: const Color(0xFF0A7DFF),
                      side: const BorderSide(
                        color: Color(0xFF0A7DFF),
                        width: 2,
                      ),
                      padding: const EdgeInsets.symmetric(vertical: 18),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(20),
                      ),
                    ),
                    child: const Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Icon(Icons.close_rounded, size: 18),
                        SizedBox(width: 8),
                        Text(
                          'Cancel',
                          style: TextStyle(
                            fontSize: 16,
                            fontWeight: FontWeight.w800,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(width: 16),
                Expanded(
                  child: ElevatedButton(
                    onPressed: () {},
                    style: ElevatedButton.styleFrom(
                      backgroundColor: const Color(0xFF00F0FF),
                      foregroundColor: const Color(0xFF002D2D),
                      elevation: 0,
                      padding: const EdgeInsets.symmetric(vertical: 18),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(20),
                      ),
                      shadowColor: const Color(
                        0xFF00F0FF,
                      ).withValues(alpha: 0.4),
                    ).copyWith(elevation: WidgetStateProperty.all(8)),
                    child: const Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Icon(Icons.refresh_rounded, size: 18),
                        SizedBox(width: 8),
                        Text(
                          'Retry',
                          style: TextStyle(
                            fontSize: 16,
                            fontWeight: FontWeight.w800,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 40),
          ],
        ),
      ),
    );
  }
}

class SuccessScreen extends StatelessWidget {
  final String title;
  final String subtitle;
  final String userName;
  final String role;

  const SuccessScreen({
    super.key,
    required this.title,
    required this.subtitle,
    required this.userName,
    required this.role,
  });

  @override
  Widget build(BuildContext context) {
    final bool isDark = Theme.of(context).brightness == Brightness.dark;
    final Color screenBg =
        isDark ? const Color(0xFF0B132B) : const Color(0xFFF8FAFC);
    final Color cardBg = isDark ? const Color(0xFF1C2541) : Colors.white;
    final Color textPrimary = isDark ? Colors.white : const Color(0xFF1E293B);
    final Color textSecondary =
        isDark ? const Color(0xFF94A3B8) : const Color(0xFF64748B);
    final Color roleBg =
        isDark ? const Color(0xFF0B132B) : const Color(0xFFF1F5F9);
    final Color roleText =
        isDark ? const Color(0xFF94A3B8) : const Color(0xFF475569);
    final Color cardBorder =
        isDark ? const Color(0xFF2D3748) : const Color(0xFFF1F5F9);

    return Scaffold(
      backgroundColor: screenBg,
      body: SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(24.0),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              // Success Badge
              Container(
                width: 80,
                height: 80,
                decoration: BoxDecoration(
                  color: const Color(0xFF16A34A).withValues(alpha: 0.1),
                  shape: BoxShape.circle,
                ),
                child: Center(
                  child: Container(
                    width: 60,
                    height: 60,
                    decoration: const BoxDecoration(
                      color: Color(0xFF16A34A),
                      shape: BoxShape.circle,
                    ),
                    child: const Icon(
                      Icons.check_rounded,
                      color: Colors.white,
                      size: 40,
                    ),
                  ),
                ),
              ),
              const SizedBox(height: 32),

              Text(
                title,
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 28,
                  fontWeight: FontWeight.w800,
                  color: textPrimary,
                ),
              ),
              const SizedBox(height: 16),

              Text(
                subtitle,
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 16,
                  color: textSecondary,
                  height: 1.5,
                ),
              ),
              const SizedBox(height: 48),

              // Mobile-Optimized Profile Info Box (Attendance details hidden via mobile-hide)
              Container(
                padding: const EdgeInsets.all(24),
                decoration: BoxDecoration(
                  color: cardBg,
                  borderRadius: BorderRadius.circular(24),
                  border: Border.all(color: cardBorder, width: 1.2),
                  boxShadow: [
                    BoxShadow(
                      color: Colors.black.withValues(alpha: isDark ? 0.2 : 0.04),
                      blurRadius: 20,
                      offset: const Offset(0, 10),
                    ),
                  ],
                ),
                child: Column(
                  children: [
                    Text(
                      userName,
                      style: TextStyle(
                        fontSize: 22,
                        fontWeight: FontWeight.w700,
                        color: textPrimary,
                      ),
                    ),
                    const SizedBox(height: 8),
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 6,
                      ),
                      decoration: BoxDecoration(
                        color: roleBg,
                        borderRadius: BorderRadius.circular(12),
                      ),
                      child: Text(
                        role,
                        style: TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.w600,
                          color: roleText,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 48),

              Text(
                'Redirecting automatically...',
                style: TextStyle(
                  color: textSecondary,
                  fontWeight: FontWeight.w500,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _CalendarHeaderCell extends StatelessWidget {
  final String label;
  const _CalendarHeaderCell(this.label);

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: 36,
      child: Center(
        child: Text(
          label,
          style: const TextStyle(
            color: Color(0xFF94A3B8),
            fontSize: 12,
            fontWeight: FontWeight.w700,
          ),
        ),
      ),
    );
  }
}

class AttendanceScannerScreen extends StatefulWidget {
  final bool isCheckOut;

  const AttendanceScannerScreen({super.key, required this.isCheckOut});

  @override
  State<AttendanceScannerScreen> createState() =>
      _AttendanceScannerScreenState();
}

class _AttendanceScannerScreenState extends State<AttendanceScannerScreen> {
  CameraController? _cameraController;
  bool _hasPermission = false;
  bool _isLoading = false;
  String _errorMessage = '';
  String _approvalStatus = '';

  @override
  void initState() {
    super.initState();
    _checkPermissionAndInitialize();
  }

  Future<void> _checkPermissionAndInitialize() async {
    final status = await Permission.camera.status;
    if (status.isGranted) {
      await _initializeCamera();
    } else {
      _requestPermission();
    }
  }

  Future<void> _requestPermission() async {
    final status = await Permission.camera.request();
    if (status.isGranted) {
      await _initializeCamera();
    } else {
      setState(() {
        _hasPermission = false;
        _errorMessage = 'Camera permission is required.';
      });
    }
  }

  Future<void> _initializeCamera() async {
    try {
      final cameras = await availableCameras();
      if (cameras.isEmpty) {
        setState(() {
          _errorMessage = 'No camera found.';
        });
        return;
      }

      final frontCamera = cameras.firstWhere(
        (camera) => camera.lensDirection == CameraLensDirection.front,
        orElse: () => cameras.first,
      );

      _cameraController = CameraController(
        frontCamera,
        ResolutionPreset.medium,
        enableAudio: false,
      );

      await _cameraController!.initialize();
      if (mounted) {
        setState(() {
          _hasPermission = true;
          _errorMessage = '';
        });
      }
    } catch (e) {
      setState(() {
        _errorMessage = 'Error initializing camera: $e';
      });
    }
  }

  @override
  void dispose() {
    _cameraController?.dispose();
    super.dispose();
  }

  Future<void> _scanNow() async {
    if (_cameraController == null || !_cameraController!.value.isInitialized) {
      return;
    }
    if (_isLoading) {
      return;
    }

      setState(() {
        _isLoading = true;
        _errorMessage = '';
        _approvalStatus = '';
      });

      try {
        final image = await _cameraController!.takePicture();
        final bytes = await image.readAsBytes();
        final base64Image = base64Encode(bytes);

        await LocationHelper.getCurrentLocation();
        double lat = LocationHelper.currentLat;
        double lon = LocationHelper.currentLon;

        final url = widget.isCheckOut
            ? ApiConfig.checkoutScanUrl
            : ApiConfig.checkinScanUrl;

        final response = await ApiConfig.post(
          url,
          headers: {'Content-Type': 'application/json'},
          body: jsonEncode({'image': base64Image, 'lat': lat, 'lon': lon}),
          timeout: const Duration(seconds: 25),
        );

        Map<String, dynamic> data = {};
        try {
          final decoded = jsonDecode(response.body);
          if (decoded is Map<String, dynamic>) {
            data = decoded;
          }
        } catch (_) {}

        if (response.statusCode == 200 && data['success'] == true) {
          if (!mounted) return;
          Navigator.of(context).pop(true);
        } else {
          setState(() {
            _approvalStatus = (data['approval_status'] ?? '').toString();
            _errorMessage =
                (data['error'] ?? data['message'] ?? 'Action failed.')
                    .toString();
          });
        }
    } on TimeoutException {
      setState(() {
        _errorMessage =
            'Connection timed out trying to reach ${ApiConfig.baseUrl}. Please ensure backend server is running.';
      });
    } on SocketException {
      setState(() {
        _errorMessage =
            'Network error connecting to ${ApiConfig.baseUrl}. Make sure your Django server is running.';
      });
    } on http.ClientException {
      setState(() {
        _errorMessage =
            'Could not connect to ${ApiConfig.baseUrl}. Make sure your Django server is running.';
      });
    } catch (e) {
      setState(() {
        _errorMessage = 'Scan error: $e';
      });
    } finally {
      if (mounted) {
        setState(() {
          _isLoading = false;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final bool isDark = Theme.of(context).brightness == Brightness.dark;
    final Color screenBg =
        isDark ? const Color(0xFF0B132B) : const Color(0xFFF8FAFC);
    final Color textPrimary = isDark ? Colors.white : const Color(0xFF0F172A);
    final Color textSecondary =
        isDark ? const Color(0xFF94A3B8) : const Color(0xFF64748B);
    final Color dividerColor =
        isDark ? const Color(0xFF2D3748) : const Color(0xFFE2E8F0);
    final Color cameraBorder =
        isDark ? const Color(0xFF1C2541) : Colors.white;

    return Scaffold(
      backgroundColor: screenBg,
      appBar: AppBar(
        backgroundColor: screenBg,
        elevation: 0,
        centerTitle: true,
        leading: GestureDetector(
          onTap: () => Navigator.of(context).pop(),
          child: Container(
            color: Colors.transparent,
            padding: const EdgeInsets.all(16.0),
            child: Icon(
              Icons.arrow_back_ios_new_rounded,
              color: textPrimary,
              size: 20,
            ),
          ),
        ),
        title: Text(
          widget.isCheckOut ? 'Check Out' : 'Check In',
          style: TextStyle(
            color: textPrimary,
            fontSize: 18,
            fontWeight: FontWeight.w800,
          ),
        ),
        bottom: PreferredSize(
          preferredSize: const Size.fromHeight(1.0),
          child: Container(color: dividerColor, height: 1.0),
        ),
      ),
      body: SafeArea(
        child: LayoutBuilder(
          builder: (context, constraints) {
            return SingleChildScrollView(
              child: ConstrainedBox(
                constraints: BoxConstraints(minHeight: constraints.maxHeight),
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 24.0,
                    vertical: 32.0,
                  ),
                  child: IntrinsicHeight(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.center,
                      children: [
                        Text(
                          widget.isCheckOut
                              ? 'Check Out Scan'
                              : 'Check In Scan',
                          style: const TextStyle(
                            fontSize: 32,
                            fontWeight: FontWeight.w900,
                            color: Color(0xFF0066FF),
                            letterSpacing: -0.5,
                          ),
                        ),
                        const SizedBox(height: 12),
                        Text(
                          'Verify your identity with face\nrecognition to log attendance.',
                          textAlign: TextAlign.center,
                          style: TextStyle(
                            fontSize: 16,
                            color: textSecondary,
                            fontWeight: FontWeight.w500,
                            height: 1.4,
                          ),
                        ),
                        const SizedBox(height: 48),

                        // Camera Preview Circle
                        Container(
                          width: 280,
                          height: 280,
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            color: isDark ? const Color(0xFF0B132B) : const Color(0xFFF1F5F9),
                            boxShadow: [
                              BoxShadow(
                                color: const Color(
                                  0xFF0066FF,
                                ).withValues(alpha: 0.15),
                                blurRadius: 40,
                                spreadRadius: 10,
                              ),
                            ],
                            border: Border.all(color: cameraBorder, width: 8),
                          ),
                          child:
                              _hasPermission &&
                                  _cameraController != null &&
                                  _cameraController!.value.isInitialized
                              ? ClipOval(
                                  child: Transform.scale(
                                    scale:
                                        _cameraController!.value.aspectRatio < 1
                                        ? 1 /
                                              _cameraController!
                                                  .value
                                                  .aspectRatio
                                        : _cameraController!.value.aspectRatio,
                                    child: Center(
                                      child: CameraPreview(_cameraController!),
                                    ),
                                  ),
                                )
                              : const Center(
                                  child: Icon(
                                    Icons.camera_alt_rounded,
                                    color: Color(0xFFCBD5E1),
                                    size: 64,
                                  ),
                                ),
                        ),

                        if (!_hasPermission) ...[
                          const SizedBox(height: 32),
                          GestureDetector(
                            onTap: _requestPermission,
                            child: Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 32,
                                vertical: 16,
                              ),
                              decoration: BoxDecoration(
                                color: const Color(0xFFFEF2F2),
                                borderRadius: BorderRadius.circular(30),
                                border: Border.all(
                                  color: const Color(0xFFFECACA),
                                ),
                              ),
                              child: const Text(
                                'Tap to allow camera permission',
                                textAlign: TextAlign.center,
                                style: TextStyle(
                                  color: Color(0xFFEF4444),
                                  fontWeight: FontWeight.w700,
                                  fontSize: 15,
                                ),
                              ),
                            ),
                          ),
                        ],

                        if (_errorMessage.isNotEmpty) ...[
                          const SizedBox(height: 24),
                          buildSignInErrorBanner(
                            _errorMessage,
                            approvalStatus: _approvalStatus,
                          ),
                        ],

                        const Spacer(),
                        const SizedBox(height: 32),

                        // Scan Now Button
                        SizedBox(
                          width: double.infinity,
                          height: 56,
                          child: ElevatedButton.icon(
                            onPressed: _hasPermission && !_isLoading
                                ? _scanNow
                                : null,
                            icon: _isLoading
                                ? const SizedBox(
                                    width: 24,
                                    height: 24,
                                    child: CircularProgressIndicator(
                                      color: Colors.white,
                                      strokeWidth: 2.5,
                                    ),
                                  )
                                : const Icon(
                                    Icons.face_retouching_natural_rounded,
                                    size: 24,
                                    color: Colors.white,
                                  ),
                            label: Text(
                              _isLoading ? 'Scanning Face...' : 'Scan Now',
                              style: const TextStyle(
                                fontSize: 18,
                                fontWeight: FontWeight.w800,
                                color: Colors.white,
                                letterSpacing: 0.5,
                              ),
                            ),
                            style: ElevatedButton.styleFrom(
                              backgroundColor: const Color(0xFF0066FF),
                              disabledBackgroundColor: const Color(0xFF94A3B8),
                              elevation: 8,
                              shadowColor: const Color(
                                0xFF0066FF,
                              ).withValues(alpha: 0.4),
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(20),
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(height: 16),
                      ],
                    ),
                  ),
                ),
              ),
            );
          },
        ),
      ),
    );
  }
}

class ApiSettingsDialog extends StatefulWidget {
  const ApiSettingsDialog({super.key});

  @override
  State<ApiSettingsDialog> createState() => _ApiSettingsDialogState();
}

class _ApiSettingsDialogState extends State<ApiSettingsDialog> {
  final TextEditingController _ipController = TextEditingController();
  bool _isTesting = false;
  bool? _isReachable;
  String? _statusMessage;

  @override
  void initState() {
    super.initState();
    _ipController.text = ApiConfig.customHost ?? '';
    _verifyCurrentEndpoint();
  }

  @override
  void dispose() {
    _ipController.dispose();
    super.dispose();
  }

  Future<void> _verifyCurrentEndpoint() async {
    setState(() {
      _isTesting = true;
      _statusMessage = 'Checking ${ApiConfig.baseUrl}...';
    });
    final ok = await ApiConfig.checkHealth(ApiConfig.baseUrl);
    if (!mounted) return;
    setState(() {
      _isTesting = false;
      _isReachable = ok;
      _statusMessage = ok
          ? 'Connected to ${ApiConfig.baseUrl}'
          : 'Not reachable at ${ApiConfig.baseUrl}';
    });
  }

  Future<void> _autoDetect() async {
    setState(() {
      _isTesting = true;
      _isReachable = null;
      _statusMessage = 'Scanning USB (127.0.0.1), Emulator, and local Wi-Fi...';
    });
    await ApiConfig.setCustomHostValue(_ipController.text.trim());
    final found = await ApiConfig.autoDiscover(force: true);
    if (!mounted) return;
    setState(() {
      _isTesting = false;
      _isReachable = found != null;
      if (found != null) {
        _statusMessage = 'Found server at ${ApiConfig.baseUrl}';
        if (_ipController.text.trim().isNotEmpty &&
            ApiConfig.normalizeHost(_ipController.text.trim()) != found) {
          _ipController.text = found;
        }
      } else {
        _statusMessage =
            'No server found. Start Django (0.0.0.0:8000) or verify Wi-Fi / USB.';
      }
    });
  }

  Future<void> _save() async {
    final newIp = _ipController.text.trim();
    await ApiConfig.setCustomHostValue(newIp);
    await ApiConfig.autoDiscover(force: true);
    if (mounted) {
      Navigator.of(context).pop();
      showModernSnackBar(
        context,
        title: 'SERVER UPDATED',
        message: 'Active server: ${ApiConfig.baseUrl}',
        type: SnackBarType.info,
        customIcon: Icons.dns_rounded,
        duration: const Duration(seconds: 3),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final bool isDark = Theme.of(context).brightness == Brightness.dark;
    final Color dialogBg = isDark ? const Color(0xFF1C2541) : Colors.white;
    final Color textPrimary = isDark ? Colors.white : const Color(0xFF1E293B);
    final Color textSecondary =
        isDark ? const Color(0xFF94A3B8) : const Color(0xFF64748B);
    final Color inputFill =
        isDark ? const Color(0xFF0B132B) : const Color(0xFFF8FAFC);
    final Color borderColor =
        isDark ? const Color(0xFF2D3748) : const Color(0xFFE2E8F0);

    return AlertDialog(
      backgroundColor: dialogBg,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(24),
        side: isDark
            ? const BorderSide(color: Color(0xFF2D3748), width: 1.2)
            : BorderSide.none,
      ),
      title: Text(
        'Server Configuration',
        style: TextStyle(
          fontWeight: FontWeight.w800,
          color: textPrimary,
        ),
      ),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'Leave empty to auto-detect USB, Emulator (10.0.2.2), or Wi-Fi/Hotspot server, or enter your PC\'s IP (e.g. 192.168.43.69).',
            style: TextStyle(color: textSecondary, fontSize: 13.5),
          ),
          const SizedBox(height: 14),
          if (_statusMessage != null)
            Container(
              width: double.infinity,
              margin: const EdgeInsets.only(bottom: 14),
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
              decoration: BoxDecoration(
                color: _isReachable == true
                    ? const Color(0xFF10B981).withValues(alpha: 0.12)
                    : (_isReachable == false
                          ? const Color(0xFFEF4444).withValues(alpha: 0.12)
                          : inputFill),
                borderRadius: BorderRadius.circular(12),
                border: Border.all(
                  color: _isReachable == true
                      ? const Color(0xFF10B981).withValues(alpha: 0.4)
                      : (_isReachable == false
                            ? const Color(0xFFEF4444).withValues(alpha: 0.4)
                            : borderColor),
                ),
              ),
              child: Row(
                children: [
                  if (_isTesting)
                    const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  else
                    Icon(
                      _isReachable == true
                          ? Icons.check_circle_rounded
                          : Icons.error_outline_rounded,
                      size: 16,
                      color: _isReachable == true
                          ? const Color(0xFF10B981)
                          : const Color(0xFFEF4444),
                    ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      _statusMessage!,
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        color: textPrimary,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          TextField(
            controller: _ipController,
            style: TextStyle(color: textPrimary, fontWeight: FontWeight.w600),
            decoration: InputDecoration(
              labelText: 'Server IP / Host',
              labelStyle: TextStyle(color: textSecondary),
              hintText: 'Leave empty for auto-detect',
              hintStyle: TextStyle(color: textSecondary.withOpacity(0.7)),
              filled: true,
              fillColor: inputFill,
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(14),
                borderSide: BorderSide(color: borderColor),
              ),
              enabledBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(14),
                borderSide: BorderSide(color: borderColor, width: 1.2),
              ),
              focusedBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(14),
                borderSide: const BorderSide(color: Color(0xFF0066FF), width: 1.6),
              ),
            ),
          ),
          const SizedBox(height: 10),
          Align(
            alignment: Alignment.centerRight,
            child: TextButton.icon(
              onPressed: _isTesting ? null : _autoDetect,
              icon: const Icon(Icons.radar_rounded, size: 17),
              label: const Text(
                'Auto-Detect Server',
                style: TextStyle(fontWeight: FontWeight.w700),
              ),
            ),
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(
            'Cancel',
            style: TextStyle(color: textSecondary, fontWeight: FontWeight.w700),
          ),
        ),
        ElevatedButton(
          onPressed: _isTesting ? null : _save,
          style: ElevatedButton.styleFrom(
            backgroundColor: const Color(0xFF0066FF),
            foregroundColor: Colors.white,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(12),
            ),
          ),
          child: const Text('Save & Connect', style: TextStyle(fontWeight: FontWeight.w800)),
        ),
      ],
    );
  }
}
