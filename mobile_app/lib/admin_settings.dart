import 'dart:convert';
import 'dart:io';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;

import 'admin_dashboard.dart';
import 'admin_geofencing.dart';
import 'admin_students.dart';
import 'main.dart';

class AdminSettingsScreen extends StatefulWidget {
  const AdminSettingsScreen({super.key});

  @override
  State<AdminSettingsScreen> createState() => _AdminSettingsScreenState();
}

class _AdminSettingsScreenState extends State<AdminSettingsScreen> {
  static const MethodChannel _audioChannel = MethodChannel('com.example.mobile_app/audio');

  bool _isLoading = true;
  bool _isSaving = false;
  bool _isUploadingSound = false;
  bool _isMuted = false;

  // General Settings
  String _sessionTimeout = '1 Minute';
  final TextEditingController _maxLoginAttemptsController = TextEditingController(text: '5');
  bool _maintenanceMode = false;

  // Data Retention
  final TextEditingController _retentionDaysController = TextEditingController(text: '90');

  // Admin Account Security
  final TextEditingController _adminEmailController = TextEditingController(text: 'admin@gmail.com');

  // Attendance Reminders
  String _reminderInterval = 'Daily Reminders';
  String _reminderTime = '14:26';
  String _reminderTimeDisplay = '02:26 PM';
  bool _enableReminderSound = true;

  // Sound Library
  List<Map<String, dynamic>> _sounds = [];
  int? _playingSoundId;

  final List<String> _sessionTimeoutOptions = [
    '1 Minute',
    '5 Minutes',
    '15 Minutes',
    '30 Minutes',
    '1 Hour',
    '2 Hours',
    '4 Hours',
    '8 Hours',
  ];

  final List<String> _reminderIntervalOptions = [
    'Daily Reminders',
    'Weekdays Only',
    'Twice Daily',
    'Weekly Reminders',
  ];

  @override
  void initState() {
    super.initState();
    _fetchSettings();
  }

  @override
  void dispose() {
    _maxLoginAttemptsController.dispose();
    _retentionDaysController.dispose();
    _adminEmailController.dispose();
    _stopAudio();
    super.dispose();
  }

  // -------------------------------------------------------------
  // Audio Player via native channel
  // -------------------------------------------------------------
  Future<void> _playAudio(Map<String, dynamic> sound) async {
    final int soundId = sound['id'] ?? 0;
    if (_playingSoundId == soundId) {
      await _stopAudio();
      setState(() => _playingSoundId = null);
      return;
    }

    try {
      HapticFeedback.lightImpact();
      String rawName = '';
      final soundName = sound['name']?.toString() ?? '';
      final reg = RegExp(r'Sound\s*(\d+)', caseSensitive: false);
      final match = reg.firstMatch(soundName);
      if (match != null) {
        rawName = 'sound_${match.group(1)}';
      }

      String audioUrl = sound['url']?.toString() ?? '';
      if (audioUrl.startsWith('/')) {
        audioUrl = '${ApiConfig.baseUrl}$audioUrl';
      }

      await _audioChannel.invokeMethod('play', {
        'rawName': rawName,
        'url': audioUrl,
      });

      setState(() => _playingSoundId = soundId);
    } catch (e) {
      debugPrint('Error playing sound: $e');
    }
  }

  Future<void> _stopAudio() async {
    try {
      await _audioChannel.invokeMethod('stop');
    } catch (e) {
      debugPrint('Error stopping audio: $e');
    }
  }

  // -------------------------------------------------------------
  // Data Fetching & Sync
  // -------------------------------------------------------------
  Future<void> _fetchSettings() async {
    setState(() => _isLoading = true);
    try {
      final res = await ApiConfig.get(
        ApiConfig.adminSettingsUrl,
        timeout: const Duration(seconds: 10),
      );
      if (res.statusCode == 200) {
        final data = json.decode(res.body);
        if (data['success'] == true) {
          final sLabel = data['session_timeout_label']?.toString() ?? '1 Minute';
          if (_sessionTimeoutOptions.contains(sLabel)) {
            _sessionTimeout = sLabel;
          }
          _maxLoginAttemptsController.text = (data['max_login_attempts'] ?? 5).toString();
          _maintenanceMode = data['maintenance_mode'] == true;
          _retentionDaysController.text = (data['retention_days'] ?? 90).toString();
          _adminEmailController.text = data['admin_email']?.toString() ?? 'admin@gmail.com';

          final interval = data['reminder_interval']?.toString() ?? 'Daily Reminders';
          if (_reminderIntervalOptions.contains(interval)) {
            _reminderInterval = interval;
          }
          _reminderTime = data['reminder_time']?.toString() ?? '14:26';
          _reminderTimeDisplay = data['reminder_time_display']?.toString() ?? '02:26 PM';
          _enableReminderSound = data['enable_reminder_sound'] == true;
          _isMuted = data['is_muted'] == true;

          final rawSounds = data['sounds'] as List? ?? [];
          _sounds = rawSounds.map((s) => Map<String, dynamic>.from(s)).toList();
        }
      }
    } catch (e) {
      debugPrint('Error fetching admin settings: $e');
    } finally {
      if (mounted) {
        setState(() => _isLoading = false);
      }
    }
  }

  Future<void> _saveConfiguration() async {
    setState(() => _isSaving = true);
    try {
      final payload = {
        'session_timeout': _sessionTimeout,
        'max_login_attempts': int.tryParse(_maxLoginAttemptsController.text.trim()) ?? 5,
        'maintenance_mode': _maintenanceMode,
        'retention_days': int.tryParse(_retentionDaysController.text.trim()) ?? 90,
        'admin_email': _adminEmailController.text.trim(),
        'reminder_interval': _reminderInterval,
        'reminder_time': _reminderTime,
        'enable_reminder_sound': _enableReminderSound,
        'is_muted': _isMuted,
      };

      final res = await ApiConfig.post(
        ApiConfig.adminSettingsUpdateUrl,
        headers: {'Content-Type': 'application/json'},
        body: json.encode(payload),
        timeout: const Duration(seconds: 10),
      );

      if (res.statusCode == 200) {
        final data = json.decode(res.body);
        if (data['success'] == true) {
          if (mounted) {
            _showSuccessSnackBar('Configuration saved successfully!');
          }
          return;
        }
      }
      if (mounted) {
        _showErrorSnackBar('Failed to save settings. Please try again.');
      }
    } catch (e) {
      if (mounted) {
        _showErrorSnackBar('Network error: $e');
      }
    } finally {
      if (mounted) {
        setState(() => _isSaving = false);
      }
    }
  }

  Future<void> _resetToDefaults() async {
    final confirm = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        title: const Text('Reset to Defaults', style: TextStyle(fontWeight: FontWeight.w800, fontSize: 18, color: Color(0xFF0F172A))),
        content: const Text(
          'Are you sure you want to reset all system parameters and reminder preferences to their default factory settings?',
          style: TextStyle(fontSize: 13.5, color: Color(0xFF475569)),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Cancel', style: TextStyle(color: Color(0xFF64748B), fontWeight: FontWeight.w600)),
          ),
          ElevatedButton(
            style: ElevatedButton.styleFrom(
              backgroundColor: const Color(0xFFEF4444),
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
            ),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Reset', style: TextStyle(color: Colors.white, fontWeight: FontWeight.w700)),
          ),
        ],
      ),
    );

    if (confirm != true) return;

    setState(() => _isSaving = true);
    try {
      final res = await ApiConfig.post(
        ApiConfig.adminSettingsResetUrl,
        timeout: const Duration(seconds: 10),
      );
      if (res.statusCode == 200) {
        final data = json.decode(res.body);
        if (data['success'] == true) {
          await _fetchSettings();
          if (mounted) {
            _showSuccessSnackBar('Settings have been reset to default values.');
          }
          return;
        }
      }
      if (mounted) {
        _showErrorSnackBar('Failed to reset settings.');
      }
    } catch (e) {
      if (mounted) {
        _showErrorSnackBar('Network error: $e');
      }
    } finally {
      if (mounted) {
        setState(() => _isSaving = false);
      }
    }
  }

  // -------------------------------------------------------------
  // Sound Library Actions (Upload & Delete)
  // -------------------------------------------------------------
  Future<void> _pickAndUploadSound() async {
    try {
      final PlatformFile? result = await FilePicker.pickFile(
        type: FileType.custom,
        allowedExtensions: ['mp3', 'wav'],
      );

      if (result == null || result.path == null) return;

      final f = File(result.path!);
      if (f.lengthSync() > 3 * 1024 * 1024) {
        _showErrorSnackBar('File size exceeds the 3MB limit.');
        return;
      }

      setState(() => _isUploadingSound = true);

      final streamedRes = await ApiConfig.sendMultipartFile(
        urlOrPath: ApiConfig.adminSoundUploadUrl,
        fieldName: 'sound_upload',
        filePath: f.path,
        timeout: const Duration(seconds: 20),
      );
      final res = await http.Response.fromStream(streamedRes);

      if (res.statusCode == 200) {
        final data = json.decode(res.body);
        if (data['success'] == true && data['sound'] != null) {
          setState(() {
            _sounds.insert(0, Map<String, dynamic>.from(data['sound']));
          });
          _showSuccessSnackBar('Sound uploaded successfully!');
          return;
        }
      }
      _showErrorSnackBar('Failed to upload sound. Ensure it is MP3 or WAV.');
    } catch (e) {
      _showErrorSnackBar('Error uploading sound: $e');
    } finally {
      if (mounted) {
        setState(() => _isUploadingSound = false);
      }
    }
  }

  Future<void> _deleteSound(Map<String, dynamic> sound) async {
    final int soundId = sound['id'] ?? 0;
    final soundName = sound['name'] ?? 'this sound';

    final confirm = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        title: const Text('Delete Sound', style: TextStyle(fontWeight: FontWeight.w800, fontSize: 18, color: Color(0xFF0F172A))),
        content: Text(
          'Are you sure you want to delete "$soundName" from your reminder sound library?',
          style: const TextStyle(fontSize: 13.5, color: Color(0xFF475569)),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Cancel', style: TextStyle(color: Color(0xFF64748B), fontWeight: FontWeight.w600)),
          ),
          ElevatedButton(
            style: ElevatedButton.styleFrom(
              backgroundColor: const Color(0xFFEF4444),
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
            ),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Delete', style: TextStyle(color: Colors.white, fontWeight: FontWeight.w700)),
          ),
        ],
      ),
    );

    if (confirm != true) return;

    if (_playingSoundId == soundId) {
      await _stopAudio();
      setState(() => _playingSoundId = null);
    }

    try {
      final res = await ApiConfig.post(
        ApiConfig.adminSoundDeleteUrl(soundId),
        timeout: const Duration(seconds: 10),
      );
      if (res.statusCode == 200) {
        final data = json.decode(res.body);
        if (data['success'] == true) {
          setState(() {
            _sounds.removeWhere((s) => s['id'] == soundId);
          });
          _showSuccessSnackBar('Sound deleted.');
          return;
        }
      }
      _showErrorSnackBar('Could not delete sound.');
    } catch (e) {
      _showErrorSnackBar('Error deleting sound: $e');
    }
  }

  // -------------------------------------------------------------
  // Change Password Dialog
  // -------------------------------------------------------------
  void _openChangePasswordDialog() {
    final currentPwController = TextEditingController();
    final newPwController = TextEditingController();
    final confirmPwController = TextEditingController();

    bool obscureCurrent = true;
    bool obscureNew = true;
    bool obscureConfirm = true;
    bool isSubmitting = false;
    String errorText = '';

    showDialog(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (context, setDialogState) {
          return AlertDialog(
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
            title: Row(
              children: const [
                Icon(Icons.lock_reset_rounded, color: Color(0xFF0084FF), size: 24),
                SizedBox(width: 10),
                Text('Change Admin Password', style: TextStyle(fontSize: 17, fontWeight: FontWeight.w800, color: Color(0xFF0F172A))),
              ],
            ),
            content: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text('Enter your current administrator password and your new password.', style: TextStyle(fontSize: 12.5, color: Color(0xFF64748B))),
                  const SizedBox(height: 16),
                  if (errorText.isNotEmpty) ...[
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                      decoration: BoxDecoration(color: const Color(0xFFFEF2F2), borderRadius: BorderRadius.circular(8), border: Border.all(color: const Color(0xFFFCA5A5))),
                      child: Row(
                        children: [
                          const Icon(Icons.error_outline_rounded, color: Color(0xFFDC2626), size: 16),
                          const SizedBox(width: 8),
                          Expanded(child: Text(errorText, style: const TextStyle(fontSize: 12, color: Color(0xFFDC2626), fontWeight: FontWeight.w600))),
                        ],
                      ),
                    ),
                    const SizedBox(height: 12),
                  ],
                  const Text('CURRENT PASSWORD', style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w700, color: Color(0xFF64748B))),
                  const SizedBox(height: 6),
                  TextField(
                    controller: currentPwController,
                    obscureText: obscureCurrent,
                    decoration: InputDecoration(
                      hintText: 'Enter current password',
                      hintStyle: const TextStyle(fontSize: 13, color: Color(0xFF94A3B8)),
                      filled: true,
                      fillColor: const Color(0xFFF8FAFC),
                      contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                      border: OutlineInputBorder(borderRadius: BorderRadius.circular(10), borderSide: const BorderSide(color: Color(0xFFE2E8F0))),
                      enabledBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(10), borderSide: const BorderSide(color: Color(0xFFE2E8F0))),
                      suffixIcon: IconButton(
                        icon: Icon(obscureCurrent ? Icons.visibility_off_outlined : Icons.visibility_outlined, size: 18, color: const Color(0xFF64748B)),
                        onPressed: () => setDialogState(() => obscureCurrent = !obscureCurrent),
                      ),
                    ),
                  ),
                  const SizedBox(height: 12),
                  const Text('NEW PASSWORD', style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w700, color: Color(0xFF64748B))),
                  const SizedBox(height: 6),
                  TextField(
                    controller: newPwController,
                    obscureText: obscureNew,
                    decoration: InputDecoration(
                      hintText: 'Min 6 characters',
                      hintStyle: const TextStyle(fontSize: 13, color: Color(0xFF94A3B8)),
                      filled: true,
                      fillColor: const Color(0xFFF8FAFC),
                      contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                      border: OutlineInputBorder(borderRadius: BorderRadius.circular(10), borderSide: const BorderSide(color: Color(0xFFE2E8F0))),
                      enabledBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(10), borderSide: const BorderSide(color: Color(0xFFE2E8F0))),
                      suffixIcon: IconButton(
                        icon: Icon(obscureNew ? Icons.visibility_off_outlined : Icons.visibility_outlined, size: 18, color: const Color(0xFF64748B)),
                        onPressed: () => setDialogState(() => obscureNew = !obscureNew),
                      ),
                    ),
                  ),
                  const SizedBox(height: 12),
                  const Text('CONFIRM NEW PASSWORD', style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w700, color: Color(0xFF64748B))),
                  const SizedBox(height: 6),
                  TextField(
                    controller: confirmPwController,
                    obscureText: obscureConfirm,
                    decoration: InputDecoration(
                      hintText: 'Re-enter new password',
                      hintStyle: const TextStyle(fontSize: 13, color: Color(0xFF94A3B8)),
                      filled: true,
                      fillColor: const Color(0xFFF8FAFC),
                      contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                      border: OutlineInputBorder(borderRadius: BorderRadius.circular(10), borderSide: const BorderSide(color: Color(0xFFE2E8F0))),
                      enabledBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(10), borderSide: const BorderSide(color: Color(0xFFE2E8F0))),
                      suffixIcon: IconButton(
                        icon: Icon(obscureConfirm ? Icons.visibility_off_outlined : Icons.visibility_outlined, size: 18, color: const Color(0xFF64748B)),
                        onPressed: () => setDialogState(() => obscureConfirm = !obscureConfirm),
                      ),
                    ),
                  ),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx),
                child: const Text('Cancel', style: TextStyle(color: Color(0xFF64748B), fontWeight: FontWeight.w600)),
              ),
              ElevatedButton(
                style: ElevatedButton.styleFrom(
                  backgroundColor: const Color(0xFF0084FF),
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                  padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 10),
                ),
                onPressed: isSubmitting
                    ? null
                    : () async {
                        final current = currentPwController.text.trim();
                        final newPw = newPwController.text.trim();
                        final confirm = confirmPwController.text.trim();

                        if (current.isEmpty || newPw.isEmpty || confirm.isEmpty) {
                          setDialogState(() => errorText = 'All fields are required.');
                          return;
                        }
                        if (newPw != confirm) {
                          setDialogState(() => errorText = 'New passwords do not match.');
                          return;
                        }
                        if (newPw.length < 6) {
                          setDialogState(() => errorText = 'Password must be at least 6 characters.');
                          return;
                        }

                        setDialogState(() {
                          isSubmitting = true;
                          errorText = '';
                        });

                        try {
                          final res = await ApiConfig.post(
                            ApiConfig.adminSettingsChangePasswordUrl,
                            headers: {'Content-Type': 'application/json'},
                            body: json.encode({
                              'current_password': current,
                              'new_password': newPw,
                              'confirm_password': confirm,
                            }),
                            timeout: const Duration(seconds: 10),
                          );

                          final resData = json.decode(res.body);
                          if (res.statusCode == 200 && resData['success'] == true) {
                            if (mounted) {
                              Navigator.pop(ctx);
                              _showSuccessSnackBar('Admin password updated successfully!');
                            }
                          } else {
                            setDialogState(() {
                              isSubmitting = false;
                              errorText = resData['error']?.toString() ?? 'Failed to update password.';
                            });
                          }
                        } catch (e) {
                          setDialogState(() {
                            isSubmitting = false;
                            errorText = 'Network error: $e';
                          });
                        }
                      },
                child: isSubmitting
                    ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white))
                    : const Text('Update Password', style: TextStyle(color: Colors.white, fontWeight: FontWeight.w700)),
              ),
            ],
          );
        },
      ),
    );
  }

  // -------------------------------------------------------------
  // Time Picker
  // -------------------------------------------------------------
  Future<void> _pickReminderTime() async {
    int initialHour = 14;
    int initialMinute = 26;
    try {
      final parts = _reminderTime.split(':');
      if (parts.length >= 2) {
        initialHour = int.parse(parts[0]);
        initialMinute = int.parse(parts[1]);
      }
    } catch (_) {}

    final picked = await showTimePicker(
      context: context,
      initialTime: TimeOfDay(hour: initialHour, minute: initialMinute),
      builder: (context, child) {
        return Theme(
          data: Theme.of(context).copyWith(
            colorScheme: const ColorScheme.light(
              primary: Color(0xFF0084FF),
              onPrimary: Colors.white,
              onSurface: Color(0xFF0F172A),
            ),
          ),
          child: child!,
        );
      },
    );

    if (picked != null) {
      final hourStr = picked.hour.toString().padLeft(2, '0');
      final minuteStr = picked.minute.toString().padLeft(2, '0');
      final new24Time = '$hourStr:$minuteStr';

      final period = picked.period == DayPeriod.am ? 'AM' : 'PM';
      final hour12 = picked.hourOfPeriod == 0 ? 12 : picked.hourOfPeriod;
      final newDisplay = '${hour12.toString().padLeft(2, '0')} : $minuteStr $period';

      setState(() {
        _reminderTime = new24Time;
        _reminderTimeDisplay = newDisplay;
      });
    }
  }

  void _showSuccessSnackBar(String msg) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Row(
          children: [
            const Icon(Icons.check_circle_outline_rounded, color: Colors.white, size: 20),
            const SizedBox(width: 10),
            Expanded(child: Text(msg, style: const TextStyle(fontWeight: FontWeight.w600))),
          ],
        ),
        backgroundColor: const Color(0xFF10B981),
        behavior: SnackBarBehavior.floating,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
        margin: const EdgeInsets.all(16),
        duration: const Duration(seconds: 3),
      ),
    );
  }

  void _showErrorSnackBar(String msg) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Row(
          children: [
            const Icon(Icons.error_outline_rounded, color: Colors.white, size: 20),
            const SizedBox(width: 10),
            Expanded(child: Text(msg, style: const TextStyle(fontWeight: FontWeight.w600))),
          ],
        ),
        backgroundColor: const Color(0xFFEF4444),
        behavior: SnackBarBehavior.floating,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
        margin: const EdgeInsets.all(16),
        duration: const Duration(seconds: 4),
      ),
    );
  }

  // -------------------------------------------------------------
  // Main Build
  // -------------------------------------------------------------
  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: const Color(0xFFF8FAFC),
      body: SafeArea(
        child: _isLoading
            ? const Center(
                child: CircularProgressIndicator(color: Color(0xFF0084FF)),
              )
            : SingleChildScrollView(
                physics: const BouncingScrollPhysics(),
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 28),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    _buildTopBar(),
                    const SizedBox(height: 18),
                    _buildHeader(),
                    const SizedBox(height: 16),
                    _buildGeneralSettingsCard(),
                    const SizedBox(height: 16),
                    _buildDataRetentionCard(),
                    const SizedBox(height: 16),
                    _buildAdminSecurityCard(),
                    const SizedBox(height: 16),
                    _buildAttendanceRemindersCard(),
                    const SizedBox(height: 16),
                    _buildReminderSoundLibraryCard(),
                    const SizedBox(height: 24),
                    _buildActionButtons(),
                  ],
                ),
              ),
      ),
      bottomNavigationBar: _buildBottomNav(),
    );
  }

  // -------------------------------------------------------------
  // 1. Top App Bar
  // -------------------------------------------------------------
  Widget _buildTopBar() {
    return Row(
      children: [
        Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: const [
            Text(
              'ADMIN CONSOLE',
              style: TextStyle(
                color: Color(0xFF0084FF),
                fontWeight: FontWeight.w800,
                fontSize: 10,
                letterSpacing: 0.6,
              ),
            ),
            SizedBox(height: 2),
            Text(
              'Attendance Portal',
              style: TextStyle(
                color: Color(0xFF0F172A),
                fontWeight: FontWeight.w800,
                fontSize: 18,
              ),
            ),
          ],
        ),
        const Spacer(),
        // Notification mute/unmute bell
        IconButton(
          splashRadius: 22,
          icon: Icon(
            _isMuted ? Icons.notifications_off_outlined : Icons.notifications_none_rounded,
            color: const Color(0xFF0F172A),
            size: 24,
          ),
          onPressed: () {
            setState(() => _isMuted = !_isMuted);
            ApiConfig.post(
              ApiConfig.adminSettingsUpdateUrl,
              headers: {'Content-Type': 'application/json'},
              body: json.encode({'is_muted': _isMuted}),
            ).catchError((_) => http.Response('', 500));
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(
                content: Text(
                  _isMuted ? 'Portal notifications muted' : 'Portal notifications enabled',
                  style: const TextStyle(fontWeight: FontWeight.w600),
                ),
                backgroundColor: const Color(0xFF0F172A),
                duration: const Duration(seconds: 2),
                behavior: SnackBarBehavior.floating,
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
              ),
            );
          },
        ),
        const SizedBox(width: 4),
        // Profile dropdown menu
        buildNoSplashTapWrapper(
          context,
          child: PopupMenuButton<String>(
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
            offset: const Offset(0, 42),
            borderRadius: BorderRadius.circular(18),
            onSelected: (value) {
              if (value == 'logout') {
                _showLogoutDialog();
              }
            },
            itemBuilder: (context) => [
              PopupMenuItem(
                enabled: false,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(_adminEmailController.text.trim(), style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 13, color: Color(0xFF0F172A))),
                    const Text('System Administrator', style: TextStyle(fontSize: 11, color: Color(0xFF64748B))),
                    const SizedBox(height: 6),
                    const Divider(height: 1),
                  ],
                ),
              ),
              const PopupMenuItem(
                value: 'logout',
                child: Row(
                  children: [
                    Icon(Icons.logout_rounded, color: Color(0xFFEF4444), size: 18),
                    SizedBox(width: 10),
                    Text('Logout', style: TextStyle(color: Color(0xFFEF4444), fontWeight: FontWeight.w700, fontSize: 13)),
                  ],
                ),
              ),
            ],
            child: Container(
              width: 36,
              height: 36,
              decoration: const BoxDecoration(
                color: Color(0xFF0084FF),
                shape: BoxShape.circle,
              ),
              child: const Icon(Icons.person, color: Colors.white, size: 20),
            ),
          ),
        ),
      ],
    );
  }

  void _showLogoutDialog() {
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        title: const Text('Sign Out', style: TextStyle(fontWeight: FontWeight.w800, fontSize: 18, color: Color(0xFF0F172A))),
        content: const Text('Are you sure you want to sign out from the Admin Console?'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Cancel', style: TextStyle(color: Color(0xFF64748B), fontWeight: FontWeight.w600)),
          ),
          ElevatedButton(
            style: ElevatedButton.styleFrom(
              backgroundColor: const Color(0xFFEF4444),
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
            ),
            onPressed: () {
              Navigator.pop(ctx);
              Navigator.of(context).pushAndRemoveUntil(
                MaterialPageRoute(builder: (context) => const ManualLoginScreen()),
                (route) => false,
              );
            },
            child: const Text('Sign Out', style: TextStyle(color: Colors.white, fontWeight: FontWeight.w700)),
          ),
        ],
      ),
    );
  }

  // -------------------------------------------------------------
  // 2. Header & Title
  // -------------------------------------------------------------
  Widget _buildHeader() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
          decoration: BoxDecoration(
            color: const Color(0xFFE0F2FE),
            borderRadius: BorderRadius.circular(20),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: const [
              Icon(Icons.tune_rounded, size: 14, color: Color(0xFF0084FF)),
              SizedBox(width: 6),
              Text(
                'System Configuration',
                style: TextStyle(
                  color: Color(0xFF0084FF),
                  fontSize: 11,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 10),
        const Text(
          'System Settings',
          style: TextStyle(
            fontSize: 22,
            fontWeight: FontWeight.w900,
            color: Color(0xFF0F172A),
            letterSpacing: -0.5,
          ),
        ),
        const SizedBox(height: 6),
        const Text(
          'Configure global application parameters, security protocols, and notification triggers.',
          style: TextStyle(
            fontSize: 12.5,
            color: Color(0xFF64748B),
            height: 1.35,
          ),
        ),
      ],
    );
  }

  // -------------------------------------------------------------
  // Card Helper
  // -------------------------------------------------------------
  Widget _buildCardContainer({required Widget child}) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: const Color(0xFFF1F5F9)),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.03),
            blurRadius: 10,
            offset: const Offset(0, 4),
          ),
        ],
      ),
      child: child,
    );
  }

  // -------------------------------------------------------------
  // Card 1: General Settings
  // -------------------------------------------------------------
  Widget _buildGeneralSettingsCard() {
    return _buildCardContainer(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: const [
              Icon(Icons.space_dashboard_outlined, size: 19, color: Color(0xFF0084FF)),
              SizedBox(width: 8),
              Text(
                'General Settings',
                style: TextStyle(
                  fontSize: 15,
                  fontWeight: FontWeight.w800,
                  color: Color(0xFF0F172A),
                ),
              ),
            ],
          ),
          const SizedBox(height: 16),
          // Session timeout
          const Text(
            'SESSION TIMEOUT',
            style: TextStyle(
              fontSize: 10.5,
              fontWeight: FontWeight.w700,
              color: Color(0xFF64748B),
              letterSpacing: 0.5,
            ),
          ),
          const SizedBox(height: 6),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 2),
            decoration: BoxDecoration(
              color: const Color(0xFFF8FAFC),
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: const Color(0xFFE2E8F0)),
            ),
            child: DropdownButtonHideUnderline(
              child: DropdownButton<String>(
                isExpanded: true,
                value: _sessionTimeout,
                icon: const Icon(Icons.keyboard_arrow_down_rounded, color: Color(0xFF64748B)),
                style: const TextStyle(
                  color: Color(0xFF0F172A),
                  fontSize: 13.5,
                  fontWeight: FontWeight.w600,
                ),
                items: _sessionTimeoutOptions.map((opt) {
                  return DropdownMenuItem<String>(
                    value: opt,
                    child: Text(opt),
                  );
                }).toList(),
                onChanged: (val) {
                  if (val != null) {
                    setState(() => _sessionTimeout = val);
                  }
                },
              ),
            ),
          ),
          const SizedBox(height: 14),
          // Max login attempts
          const Text(
            'MAX LOGIN ATTEMPTS',
            style: TextStyle(
              fontSize: 10.5,
              fontWeight: FontWeight.w700,
              color: Color(0xFF64748B),
              letterSpacing: 0.5,
            ),
          ),
          const SizedBox(height: 6),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 14),
            decoration: BoxDecoration(
              color: const Color(0xFFF8FAFC),
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: const Color(0xFFE2E8F0)),
            ),
            child: Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _maxLoginAttemptsController,
                    keyboardType: TextInputType.number,
                    style: const TextStyle(
                      fontSize: 13.5,
                      fontWeight: FontWeight.w600,
                      color: Color(0xFF0F172A),
                    ),
                    decoration: const InputDecoration(
                      border: InputBorder.none,
                      contentPadding: EdgeInsets.symmetric(vertical: 12),
                    ),
                  ),
                ),
                const Text(
                  'attempts',
                  style: TextStyle(
                    fontSize: 12.5,
                    color: Color(0xFF64748B),
                    fontWeight: FontWeight.w500,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 14),
          // Maintenance Mode alert card
          Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: const Color(0xFFFFFBEB),
              borderRadius: BorderRadius.circular(14),
              border: Border.all(color: const Color(0xFFFED7AA)),
            ),
            child: Row(
              children: [
                Container(
                  padding: const EdgeInsets.all(6),
                  decoration: BoxDecoration(
                    color: const Color(0xFFFEF3C7),
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: const Icon(Icons.build_rounded, color: Color(0xFFD97706), size: 16),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: const [
                      Text(
                        'Maintenance Mode',
                        style: TextStyle(
                          fontSize: 12.5,
                          fontWeight: FontWeight.w700,
                          color: Color(0xFF92400E),
                        ),
                      ),
                      SizedBox(height: 2),
                      Text(
                        'Only administrators can access the portal during scheduled maintenance.',
                        style: TextStyle(
                          fontSize: 11,
                          color: Color(0xFFB45309),
                          height: 1.3,
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                Switch(
                  value: _maintenanceMode,
                  activeColor: const Color(0xFF0084FF),
                  inactiveTrackColor: const Color(0xFFCBD5E1),
                  onChanged: (val) {
                    setState(() => _maintenanceMode = val);
                  },
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  // -------------------------------------------------------------
  // Card 2: Data Retention
  // -------------------------------------------------------------
  Widget _buildDataRetentionCard() {
    return _buildCardContainer(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: const [
              Icon(Icons.storage_rounded, size: 19, color: Color(0xFF0084FF)),
              SizedBox(width: 8),
              Text(
                'Data Retention',
                style: TextStyle(
                  fontSize: 15,
                  fontWeight: FontWeight.w800,
                  color: Color(0xFF0F172A),
                ),
              ),
            ],
          ),
          const SizedBox(height: 16),
          const Text(
            'AUTO-DELETE ACTIVITY LOGS AFTER',
            style: TextStyle(
              fontSize: 10.5,
              fontWeight: FontWeight.w700,
              color: Color(0xFF64748B),
              letterSpacing: 0.5,
            ),
          ),
          const SizedBox(height: 6),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 14),
            decoration: BoxDecoration(
              color: const Color(0xFFF8FAFC),
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: const Color(0xFFE2E8F0)),
            ),
            child: Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _retentionDaysController,
                    keyboardType: TextInputType.number,
                    style: const TextStyle(
                      fontSize: 13.5,
                      fontWeight: FontWeight.w600,
                      color: Color(0xFF0F172A),
                    ),
                    decoration: const InputDecoration(
                      border: InputBorder.none,
                      contentPadding: EdgeInsets.symmetric(vertical: 12),
                    ),
                  ),
                ),
                const Text(
                  'Days',
                  style: TextStyle(
                    fontSize: 12.5,
                    color: Color(0xFF64748B),
                    fontWeight: FontWeight.w500,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 10),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: const [
              Icon(Icons.info_outline_rounded, size: 14, color: Color(0xFF94A3B8)),
              SizedBox(width: 6),
              Expanded(
                child: Text(
                  'Note: Attendance records are excluded from auto-deletion and are archived at the end of every academic year.',
                  style: TextStyle(
                    fontSize: 11,
                    color: Color(0xFF64748B),
                    height: 1.35,
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  // -------------------------------------------------------------
  // Card 3: Admin Account Security
  // -------------------------------------------------------------
  Widget _buildAdminSecurityCard() {
    return _buildCardContainer(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: const [
              Icon(Icons.shield_outlined, size: 19, color: Color(0xFF0084FF)),
              SizedBox(width: 8),
              Text(
                'Admin Account Security',
                style: TextStyle(
                  fontSize: 15,
                  fontWeight: FontWeight.w800,
                  color: Color(0xFF0F172A),
                ),
              ),
            ],
          ),
          const SizedBox(height: 16),
          const Text(
            'ADMIN EMAIL',
            style: TextStyle(
              fontSize: 10.5,
              fontWeight: FontWeight.w700,
              color: Color(0xFF64748B),
              letterSpacing: 0.5,
            ),
          ),
          const SizedBox(height: 6),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 12),
            decoration: BoxDecoration(
              color: const Color(0xFFF1F5F9),
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: const Color(0xFFE2E8F0)),
            ),
            child: Row(
              children: [
                const Icon(Icons.mail_outline_rounded, size: 18, color: Color(0xFF64748B)),
                const SizedBox(width: 10),
                Expanded(
                  child: TextField(
                    controller: _adminEmailController,
                    style: const TextStyle(
                      fontSize: 13.5,
                      fontWeight: FontWeight.w600,
                      color: Color(0xFF0F172A),
                    ),
                    decoration: const InputDecoration(
                      border: InputBorder.none,
                      contentPadding: EdgeInsets.symmetric(vertical: 12),
                    ),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 14),
          const Text(
            'SECURITY ACTIONS',
            style: TextStyle(
              fontSize: 10.5,
              fontWeight: FontWeight.w700,
              color: Color(0xFF64748B),
              letterSpacing: 0.5,
            ),
          ),
          const SizedBox(height: 8),
          Material(
            color: Colors.transparent,
            child: InkWell(
              onTap: _openChangePasswordDialog,
              borderRadius: BorderRadius.circular(12),
              child: Container(
                width: double.infinity,
                padding: const EdgeInsets.symmetric(vertical: 12),
                decoration: BoxDecoration(
                  color: const Color(0xFFEFF6FF),
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: const Color(0xFFDBEAFE)),
                ),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: const [
                    Icon(Icons.sync_lock_rounded, size: 18, color: Color(0xFF0084FF)),
                    SizedBox(width: 8),
                    Text(
                      'CHANGE ADMIN PASSWORD',
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w800,
                        color: Color(0xFF0084FF),
                        letterSpacing: 0.5,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  // -------------------------------------------------------------
  // Card 4: Attendance Reminders
  // -------------------------------------------------------------
  Widget _buildAttendanceRemindersCard() {
    return _buildCardContainer(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: const [
              Icon(Icons.notifications_active_outlined, size: 19, color: Color(0xFF0084FF)),
              SizedBox(width: 8),
              Text(
                'Attendance Reminders',
                style: TextStyle(
                  fontSize: 15,
                  fontWeight: FontWeight.w800,
                  color: Color(0xFF0F172A),
                ),
              ),
            ],
          ),
          const SizedBox(height: 16),
          // Reminder Interval
          const Text(
            'REMINDER INTERVAL',
            style: TextStyle(
              fontSize: 10.5,
              fontWeight: FontWeight.w700,
              color: Color(0xFF64748B),
              letterSpacing: 0.5,
            ),
          ),
          const SizedBox(height: 6),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 2),
            decoration: BoxDecoration(
              color: const Color(0xFFF8FAFC),
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: const Color(0xFFE2E8F0)),
            ),
            child: DropdownButtonHideUnderline(
              child: DropdownButton<String>(
                isExpanded: true,
                value: _reminderInterval,
                icon: const Icon(Icons.keyboard_arrow_down_rounded, color: Color(0xFF64748B)),
                style: const TextStyle(
                  color: Color(0xFF0F172A),
                  fontSize: 13.5,
                  fontWeight: FontWeight.w600,
                ),
                items: _reminderIntervalOptions.map((opt) {
                  return DropdownMenuItem<String>(
                    value: opt,
                    child: Text(opt),
                  );
                }).toList(),
                onChanged: (val) {
                  if (val != null) {
                    setState(() => _reminderInterval = val);
                  }
                },
              ),
            ),
          ),
          const SizedBox(height: 14),
          // Scheduled Time
          const Text(
            'SCHEDULED TIME',
            style: TextStyle(
              fontSize: 10.5,
              fontWeight: FontWeight.w700,
              color: Color(0xFF64748B),
              letterSpacing: 0.5,
            ),
          ),
          const SizedBox(height: 6),
          InkWell(
            onTap: _pickReminderTime,
            borderRadius: BorderRadius.circular(12),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 13),
              decoration: BoxDecoration(
                color: const Color(0xFFF8FAFC),
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: const Color(0xFFE2E8F0)),
              ),
              child: Row(
                children: [
                  Text(
                    _reminderTimeDisplay,
                    style: const TextStyle(
                      fontSize: 13.5,
                      fontWeight: FontWeight.w700,
                      color: Color(0xFF0F172A),
                    ),
                  ),
                  const Spacer(),
                  const Icon(Icons.access_time_rounded, size: 18, color: Color(0xFF64748B)),
                ],
              ),
            ),
          ),
          const SizedBox(height: 12),
          // Push notification callout box
          Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: const Color(0xFFEFF6FF),
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: const Color(0xFFDBEAFE)),
            ),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: const [
                Icon(Icons.info_outline_rounded, size: 16, color: Color(0xFF0084FF)),
                SizedBox(width: 8),
                Expanded(
                  child: Text(
                    'This will send an automated push notification to all active users at the specified time based on the server\'s timezone.',
                    style: TextStyle(
                      fontSize: 11,
                      color: Color(0xFF475569),
                      height: 1.35,
                    ),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 14),
          // Enable Reminder Sound Switch
          Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: const [
                    Text(
                      'Enable Reminder Sound',
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w700,
                        color: Color(0xFF0F172A),
                      ),
                    ),
                    SizedBox(height: 2),
                    Text(
                      'Play a chime notification sound when a reminder is triggered.',
                      style: TextStyle(
                        fontSize: 11,
                        color: Color(0xFF64748B),
                      ),
                    ),
                  ],
                ),
              ),
              Switch(
                value: _enableReminderSound,
                activeColor: const Color(0xFF0084FF),
                inactiveTrackColor: const Color(0xFFCBD5E1),
                onChanged: (val) {
                  setState(() => _enableReminderSound = val);
                },
              ),
            ],
          ),
        ],
      ),
    );
  }

  // -------------------------------------------------------------
  // Card 5: Reminder Sound Library
  // -------------------------------------------------------------
  Widget _buildReminderSoundLibraryCard() {
    return _buildCardContainer(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: const [
              Icon(Icons.library_music_outlined, size: 19, color: Color(0xFF0084FF)),
              SizedBox(width: 8),
              Text(
                'Reminder Sound Library',
                style: TextStyle(
                  fontSize: 15,
                  fontWeight: FontWeight.w800,
                  color: Color(0xFF0F172A),
                ),
              ),
            ],
          ),
          const SizedBox(height: 16),
          // Upload dropzone
          InkWell(
            onTap: _isUploadingSound ? null : _pickAndUploadSound,
            borderRadius: BorderRadius.circular(14),
            child: Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(vertical: 22, horizontal: 16),
              decoration: BoxDecoration(
                color: const Color(0xFFF8FAFC),
                borderRadius: BorderRadius.circular(14),
                border: Border.all(color: const Color(0xFFE2E8F0)),
              ),
              child: Column(
                children: [
                  Container(
                    width: 44,
                    height: 44,
                    decoration: const BoxDecoration(
                      color: Color(0xFFEFF6FF),
                      shape: BoxShape.circle,
                    ),
                    child: _isUploadingSound
                        ? const Center(
                            child: SizedBox(
                              width: 20,
                              height: 20,
                              child: CircularProgressIndicator(strokeWidth: 2, color: Color(0xFF0084FF)),
                            ),
                          )
                        : const Icon(Icons.cloud_upload_outlined, size: 22, color: Color(0xFF0084FF)),
                  ),
                  const SizedBox(height: 10),
                  const Text(
                    'Click to upload',
                    style: TextStyle(
                      color: Color(0xFF0084FF),
                      fontSize: 13,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  const SizedBox(height: 3),
                  const Text(
                    'MP3, WAV (max. 3MB)',
                    style: TextStyle(
                      color: Color(0xFF94A3B8),
                      fontSize: 11,
                    ),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 18),
          // Active sounds header row
          Row(
            children: [
              const Text(
                'ACTIVE REMINDER SOUNDS',
                style: TextStyle(
                  fontSize: 10.5,
                  fontWeight: FontWeight.w700,
                  color: Color(0xFF64748B),
                  letterSpacing: 0.5,
                ),
              ),
              const Spacer(),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                decoration: BoxDecoration(
                  color: const Color(0xFFEFF6FF),
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Text(
                  '${_sounds.length} Sounds',
                  style: const TextStyle(
                    color: Color(0xFF0084FF),
                    fontSize: 10.5,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          // List of sounds
          if (_sounds.isEmpty)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 12),
              child: Center(
                child: Text('No custom sounds added yet.', style: TextStyle(color: Color(0xFF94A3B8), fontSize: 12)),
              ),
            )
          else
            ..._sounds.map((sound) {
              final isPlaying = _playingSoundId == sound['id'];
              return Container(
                margin: const EdgeInsets.only(bottom: 8),
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                decoration: BoxDecoration(
                  color: const Color(0xFFF8FAFC),
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(
                    color: isPlaying ? const Color(0xFF0084FF).withValues(alpha: 0.4) : const Color(0xFFE2E8F0),
                  ),
                ),
                child: Row(
                  children: [
                    Container(
                      width: 36,
                      height: 36,
                      decoration: BoxDecoration(
                        color: const Color(0xFFE6F7F2),
                        borderRadius: BorderRadius.circular(10),
                      ),
                      child: const Icon(Icons.graphic_eq_rounded, color: Color(0xFF0D9488), size: 18),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            sound['name']?.toString() ?? '',
                            style: const TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.w700,
                              color: Color(0xFF0F172A),
                            ),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            sound['description']?.toString() ?? '128 kbps',
                            style: const TextStyle(
                              fontSize: 11,
                              color: Color(0xFF64748B),
                            ),
                          ),
                        ],
                      ),
                    ),
                    IconButton(
                      splashRadius: 18,
                      icon: Icon(
                        isPlaying ? Icons.pause_circle_outline_rounded : Icons.play_circle_outline_rounded,
                        color: isPlaying ? const Color(0xFF0084FF) : const Color(0xFF475569),
                        size: 22,
                      ),
                      onPressed: () => _playAudio(sound),
                    ),
                    IconButton(
                      splashRadius: 18,
                      icon: const Icon(Icons.delete_outline_rounded, color: Color(0xFF94A3B8), size: 20),
                      onPressed: () => _deleteSound(sound),
                    ),
                  ],
                ),
              );
            }),
        ],
      ),
    );
  }

  // -------------------------------------------------------------
  // Action Buttons
  // -------------------------------------------------------------
  Widget _buildActionButtons() {
    return Column(
      children: [
        SizedBox(
          width: double.infinity,
          height: 50,
          child: ElevatedButton(
            style: ElevatedButton.styleFrom(
              backgroundColor: const Color(0xFF0084FF),
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
              elevation: 2,
              shadowColor: const Color(0xFF0084FF).withValues(alpha: 0.3),
            ),
            onPressed: _isSaving ? null : _saveConfiguration,
            child: _isSaving
                ? const SizedBox(
                    width: 20,
                    height: 20,
                    child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white),
                  )
                : Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: const [
                      Icon(Icons.check_rounded, color: Colors.white, size: 20),
                      SizedBox(width: 8),
                      Text(
                        'SAVE CONFIGURATION',
                        style: TextStyle(
                          color: Colors.white,
                          fontSize: 13,
                          fontWeight: FontWeight.w800,
                          letterSpacing: 0.5,
                        ),
                      ),
                    ],
                  ),
          ),
        ),
        const SizedBox(height: 12),
        Center(
          child: TextButton(
            onPressed: _isSaving ? null : _resetToDefaults,
            child: const Text(
              'RESET TO DEFAULTS',
              style: TextStyle(
                color: Color(0xFF64748B),
                fontSize: 12,
                fontWeight: FontWeight.w800,
                letterSpacing: 0.6,
              ),
            ),
          ),
        ),
      ],
    );
  }

  // -------------------------------------------------------------
  // Bottom Navigation Bar
  // -------------------------------------------------------------
  Widget _buildBottomNav() {
    return Container(
      decoration: BoxDecoration(
        color: Colors.white,
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.05),
            offset: const Offset(0, -4),
            blurRadius: 10,
          ),
        ],
      ),
      child: BottomNavigationBar(
        currentIndex: 3, // Settings active
        onTap: (index) {
          if (index == 0) {
            Navigator.of(context).pushReplacement(
              MaterialPageRoute(builder: (context) => const AdminDashboardScreen()),
            );
          } else if (index == 1) {
            Navigator.of(context).pushReplacement(
              MaterialPageRoute(builder: (context) => const AdminGeofencingScreen()),
            );
          } else if (index == 2) {
            Navigator.of(context).pushReplacement(
              MaterialPageRoute(builder: (context) => const AdminStudentsScreen()),
            );
          }
        },
        type: BottomNavigationBarType.fixed,
        backgroundColor: Colors.white,
        selectedItemColor: const Color(0xFF0084FF),
        unselectedItemColor: const Color(0xFF94A3B8),
        selectedLabelStyle: const TextStyle(fontWeight: FontWeight.w700, fontSize: 11),
        unselectedLabelStyle: const TextStyle(fontWeight: FontWeight.w600, fontSize: 11),
        elevation: 0,
        items: const [
          BottomNavigationBarItem(
            icon: Icon(Icons.grid_view_rounded),
            label: 'DASHBOARD',
          ),
          BottomNavigationBarItem(
            icon: Icon(Icons.location_on_outlined),
            label: 'GEOFENCING',
          ),
          BottomNavigationBarItem(
            icon: Icon(Icons.people_alt_outlined),
            label: 'STUDENTS',
          ),
          BottomNavigationBarItem(
            icon: Icon(Icons.settings_outlined),
            label: 'SETTINGS',
          ),
        ],
      ),
    );
  }
}
