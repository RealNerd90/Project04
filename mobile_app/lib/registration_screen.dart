import 'dart:async';
import 'dart:convert';
import 'dart:io' show SocketException;
import 'package:flutter/material.dart';
import 'package:camera/camera.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:http/http.dart' as http;
import 'main.dart'; // For ApiConfig and ApiSettingsDialog

class RegistrationScreen extends StatefulWidget {
  const RegistrationScreen({super.key});

  @override
  State<RegistrationScreen> createState() => _RegistrationScreenState();
}

class _RegistrationScreenState extends State<RegistrationScreen> {
  CameraController? _cameraController;
  bool _hasPermission = false;
  bool _isInitializing = true;
  bool _isCapturing = false;
  String? _submitError;
  
  // Registration data
  final TextEditingController _nameController = TextEditingController();
  final TextEditingController _passwordController = TextEditingController();
  final TextEditingController _emailController = TextEditingController();
  bool _obscurePassword = true;
  
  int _captureCount = 0;
  final int _maxCaptures = 5;
  final List<String> _capturedImagesBase64 = [];
  bool _isSubmitting = false;

  final List<String> _instructions = [
    "Look straight at the camera",
    "Turn slightly to the left",
    "Turn slightly to the right",
    "Look slightly up",
    "Look slightly down"
  ];

  @override
  void initState() {
    super.initState();
    _checkPermissionAndInit();
  }

  Future<void> _checkPermissionAndInit() async {
    final status = await Permission.camera.status;
    if (status.isGranted) {
      setState(() { _hasPermission = true; });
      await _initializeCamera();
    } else {
      final requestStatus = await Permission.camera.request();
      if (requestStatus.isGranted) {
        setState(() { _hasPermission = true; });
        await _initializeCamera();
      } else {
        setState(() {
          _hasPermission = false;
          _isInitializing = false;
        });
      }
    }
  }

  Future<void> _initializeCamera() async {
    try {
      final cameras = await availableCameras();
      if (cameras.isEmpty) {
        setState(() {
          _isInitializing = false;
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
        setState(() { _isInitializing = false; });
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _isInitializing = false;
        });
      }
    }
  }

  @override
  void dispose() {
    _cameraController?.dispose();
    _nameController.dispose();
    _passwordController.dispose();
    _emailController.dispose();
    super.dispose();
  }

  Future<void> _captureImage() async {
    if (_isCapturing || _isSubmitting) return;
    if (_captureCount >= _maxCaptures) {
      await _submitRegistration();
      return;
    }
    if (_cameraController == null || !_cameraController!.value.isInitialized) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Camera is not ready. Please allow camera permission and try again.'),
          backgroundColor: Colors.red,
        ),
      );
      return;
    }
    final name = _nameController.text.trim();
    final email = _emailController.text.trim();
    final password = _passwordController.text.trim();
    if (name.isEmpty || email.isEmpty || password.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Please fill all fields first.'), backgroundColor: Colors.red),
      );
      return;
    }
    if (!email.contains('@') || !email.contains('.')) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Please enter a valid email address.'), backgroundColor: Colors.red),
      );
      return;
    }

    setState(() {
      _isCapturing = true;
      _submitError = null;
    });

    try {
      final image = await _cameraController!.takePicture();
      final bytes = await image.readAsBytes();
      final base64Str = base64Encode(bytes);

      if (!mounted) return;
      setState(() {
        _capturedImagesBase64.add(base64Str);
        _captureCount++;
      });

      if (_captureCount >= _maxCaptures) {
        _submitRegistration();
      }
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Capture failed: $e'), backgroundColor: Colors.red),
      );
    } finally {
      if (mounted) {
        setState(() {
          _isCapturing = false;
        });
      }
    }
  }

  Future<void> _submitRegistration() async {
    final name = _nameController.text.trim();
    final email = _emailController.text.trim();
    final password = _passwordController.text.trim();
    if (name.isEmpty || email.isEmpty || password.isEmpty) {
      _handleError('Name, email, and password are required.');
      return;
    }

    setState(() {
      _isSubmitting = true;
      _submitError = null;
    });

    try {
      final response = await ApiConfig.post(
        ApiConfig.registerUrl,
        headers: {'Content-Type': 'application/json'},
        body: json.encode({
          'name': name,
          'email': email,
          'password': password,
          'images': _capturedImagesBase64,
        }),
        timeout: const Duration(seconds: 45),
      );

      Map<String, dynamic> data = {};
      try {
        final decoded = json.decode(response.body);
        if (decoded is Map<String, dynamic>) {
          data = decoded;
        }
      } catch (_) {}

      if (response.statusCode == 200 && data['success'] == true) {
        if (mounted) {
          final isPending = data['approval_status'] != 'approved';
          if (isPending) {
            await showDialog<void>(
              context: context,
              barrierDismissible: false,
              builder: (ctx) => AlertDialog(
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(20),
                ),
                title: Row(
                  children: [
                    Container(
                      padding: const EdgeInsets.all(8),
                      decoration: BoxDecoration(
                        color: const Color(0xFFFEF3C7),
                        borderRadius: BorderRadius.circular(10),
                      ),
                      child: const Icon(
                        Icons.hourglass_top_rounded,
                        color: Color(0xFFD97706),
                        size: 22,
                      ),
                    ),
                    const SizedBox(width: 12),
                    const Expanded(
                      child: Text(
                        'Approval Required',
                        style: TextStyle(
                          fontWeight: FontWeight.w800,
                          fontSize: 18,
                          color: Color(0xFF0F172A),
                        ),
                      ),
                    ),
                  ],
                ),
                content: Text(
                  'Your registration request for "$name" has been sent to the administrator.\n\nSign-in is currently disabled until your request is reviewed and approved by an admin.',
                  style: const TextStyle(
                    fontSize: 14,
                    color: Color(0xFF475569),
                    height: 1.45,
                  ),
                ),
                actions: [
                  SizedBox(
                    width: double.infinity,
                    child: ElevatedButton(
                      onPressed: () => Navigator.of(ctx).pop(),
                      style: ElevatedButton.styleFrom(
                        backgroundColor: const Color(0xFF0066FF),
                        foregroundColor: Colors.white,
                        padding: const EdgeInsets.symmetric(vertical: 12),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(12),
                        ),
                      ),
                      child: const Text(
                        'Understood',
                        style: TextStyle(fontWeight: FontWeight.w700),
                      ),
                    ),
                  ),
                ],
              ),
            );
          } else {
            showModernSnackBar(
              context,
              title: 'WELCOME',
              message: 'Registration successful! You can now sign in.',
              type: SnackBarType.success,
              customIcon: Icons.verified_user_rounded,
            );
          }
          if (mounted) {
            Navigator.of(context).pop();
          }
        }
      } else {
        _handleError(
          data['error']?.toString() ??
              data['message']?.toString() ??
              'Registration failed (HTTP ${response.statusCode})',
        );
      }
    } on TimeoutException {
      _handleError(
        'Connection timed out trying to reach ${ApiConfig.baseUrl}. Tap Configure Server or make sure Django is running.',
      );
    } on SocketException {
      _handleError(
        'Could not connect to ${ApiConfig.baseUrl}. Make sure Django is running on port 8000 or tap Configure Server.',
      );
    } on http.ClientException {
      _handleError(
        'Could not reach server at ${ApiConfig.baseUrl}. Make sure Django is running on port 8000 or tap Configure Server.',
      );
    } catch (e) {
      _handleError('Registration error: $e');
    } finally {
      if (mounted) {
        setState(() {
          _isSubmitting = false;
        });
      }
    }
  }

  void _handleError(String err) {
    if (mounted) {
      setState(() {
        _submitError = err;
      });
      showModernSnackBar(
        context,
        title: 'REGISTRATION ISSUE',
        message: err,
        type: SnackBarType.error,
      );
    }
  }

  void _resetCaptures() {
    setState(() {
      _captureCount = 0;
      _capturedImagesBase64.clear();
      _submitError = null;
    });
  }

  @override
  Widget build(BuildContext context) {
    int currentStep = _captureCount < _maxCaptures ? _captureCount + 1 : _maxCaptures;
    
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
            child: const Icon(Icons.arrow_back_ios_new_rounded, color: Color(0xFF0F172A), size: 20),
          ),
        ),
        title: const Text(
          'Registration',
          style: TextStyle(
            color: Color(0xFF0F172A),
            fontSize: 18,
            fontWeight: FontWeight.w800,
          ),
        ),
        actions: [
          IconButton(
            tooltip: 'Server Configuration',
            icon: const Icon(Icons.settings_ethernet_rounded, color: Color(0xFF64748B)),
            onPressed: () {
              showDialog(
                context: context,
                builder: (context) => const ApiSettingsDialog(),
              );
            },
          ),
        ],
        bottom: PreferredSize(
          preferredSize: const Size.fromHeight(1.0),
          child: Container(color: const Color(0xFFE2E8F0), height: 1.0),
        ),
      ),
      body: SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 24),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              const Text(
                'Face Recognition Enrollment',
                style: TextStyle(fontSize: 22, fontWeight: FontWeight.w900, color: Color(0xFF0F172A)),
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 8),
              const Text(
                'Please position your face within the frame.',
                style: TextStyle(fontSize: 14, color: Color(0xFF64748B)),
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 24),
              
              // Camera Card
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(24),
                decoration: BoxDecoration(
                  color: Colors.white,
                  borderRadius: BorderRadius.circular(24),
                  border: Border.all(color: const Color(0xFFF1F5F9), width: 2),
                ),
                child: Column(
                  children: [
                    // Camera Circle
                    Container(
                      width: 200,
                      height: 200,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: const Color(0xFF0F172A),
                        boxShadow: [
                          BoxShadow(
                            color: Colors.black.withValues(alpha: 0.1),
                            blurRadius: 10,
                            offset: const Offset(0, 4),
                          )
                        ]
                      ),
                      child: ClipOval(
                        child: _isInitializing 
                            ? const Center(child: CircularProgressIndicator(color: Colors.white))
                            : (_hasPermission && _cameraController != null && _cameraController!.value.isInitialized)
                                ? Transform.scale(
                                    scale: _cameraController!.value.aspectRatio < 1 
                                        ? 1 / _cameraController!.value.aspectRatio 
                                        : _cameraController!.value.aspectRatio,
                                    child: Center(child: CameraPreview(_cameraController!)),
                                  )
                                : const Center(child: Icon(Icons.person, size: 80, color: Colors.white24)),
                      ),
                    ),
                    const SizedBox(height: 20),
                    
                    if (!_hasPermission)
                      GestureDetector(
                        onTap: _checkPermissionAndInit,
                        child: Container(
                          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                          decoration: BoxDecoration(
                            color: const Color(0xFFFEF2F2),
                            borderRadius: BorderRadius.circular(12),
                            border: Border.all(color: const Color(0xFFFEE2E2)),
                          ),
                          child: Row(
                            children: const [
                              Icon(Icons.warning_amber_rounded, color: Color(0xFFEF4444), size: 20),
                              SizedBox(width: 12),
                              Expanded(
                                child: Text(
                                  'Camera access required. Tap here to allow camera permission.',
                                  style: TextStyle(color: Color(0xFFDC2626), fontSize: 13, fontWeight: FontWeight.w500),
                                ),
                              ),
                            ],
                          ),
                        ),
                      )
                    else
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                        decoration: BoxDecoration(
                          color: const Color(0xFFEFF6FF),
                          borderRadius: BorderRadius.circular(24),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Container(
                              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                              decoration: BoxDecoration(
                                color: const Color(0xFF2563EB),
                                borderRadius: BorderRadius.circular(12),
                              ),
                              child: Text(
                                '$currentStep/$_maxCaptures',
                                style: const TextStyle(color: Colors.white, fontSize: 12, fontWeight: FontWeight.w800),
                              ),
                            ),
                            const SizedBox(width: 8),
                            Text(
                              _instructions[currentStep - 1],
                              style: const TextStyle(color: Color(0xFF1E3A8A), fontSize: 13, fontWeight: FontWeight.w600),
                            ),
                          ],
                        ),
                      ),
                  ],
                ),
              ),
              const SizedBox(height: 16),
              
              // Form Card
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(24),
                decoration: BoxDecoration(
                  color: Colors.white,
                  borderRadius: BorderRadius.circular(24),
                  border: Border.all(color: const Color(0xFFF1F5F9), width: 2),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    _buildInputField('Full Name', 'Enter full name', Icons.person_outline, false, _nameController),
                    const SizedBox(height: 16),
                    _buildInputField('Password', 'Create a password', Icons.lock_outline, true, _passwordController),
                    const SizedBox(height: 16),
                    _buildInputField('Email Address', 'name@example.com', Icons.mail_outline, false, _emailController),
                    if (_submitError != null) ...[
                      const SizedBox(height: 16),
                      Container(
                        width: double.infinity,
                        padding: const EdgeInsets.all(12),
                        decoration: BoxDecoration(
                          color: const Color(0xFFFEF2F2),
                          borderRadius: BorderRadius.circular(12),
                          border: Border.all(color: const Color(0xFFFECACA)),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              _submitError!,
                              style: const TextStyle(color: Color(0xFFDC2626), fontSize: 13, fontWeight: FontWeight.w600),
                            ),
                            if (_submitError!.contains('connect') ||
                                _submitError!.contains('timed out') ||
                                _submitError!.contains('server'))
                              TextButton.icon(
                                onPressed: () {
                                  showDialog(
                                    context: context,
                                    builder: (context) => const ApiSettingsDialog(),
                                  );
                                },
                                icon: const Icon(Icons.settings_ethernet_rounded, size: 16, color: Color(0xFF2563EB)),
                                label: const Text(
                                  'Configure / Auto-Detect Server',
                                  style: TextStyle(color: Color(0xFF2563EB), fontWeight: FontWeight.w700, fontSize: 12.5),
                                ),
                                style: TextButton.styleFrom(padding: EdgeInsets.zero, minimumSize: const Size(0, 32)),
                              ),
                          ],
                        ),
                      ),
                    ],
                    const SizedBox(height: 24),
                    
                    SizedBox(
                      width: double.infinity,
                      height: 52,
                      child: ElevatedButton.icon(
                        onPressed: (_captureCount >= _maxCaptures
                                ? !_isSubmitting
                                : (_hasPermission && !_isSubmitting && !_isCapturing))
                            ? _captureImage
                            : null,
                        style: ElevatedButton.styleFrom(
                          backgroundColor: const Color(0xFF2563EB),
                          foregroundColor: Colors.white,
                          disabledBackgroundColor: const Color(0xFF94A3B8),
                          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                          elevation: 0,
                        ),
                        icon: (_isSubmitting || _isCapturing)
                            ? const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white))
                            : Icon(_captureCount >= _maxCaptures ? Icons.cloud_upload_rounded : Icons.camera_alt, size: 20),
                        label: Text(
                          _isSubmitting
                              ? 'Registering...'
                              : (_captureCount >= _maxCaptures
                                  ? 'Retry Registration'
                                  : 'Capture $currentStep/$_maxCaptures'),
                          style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w700),
                        ),
                      ),
                    ),
                    if (_captureCount > 0 && !_isSubmitting) ...[
                      const SizedBox(height: 8),
                      Center(
                        child: TextButton(
                          onPressed: _resetCaptures,
                          child: const Text(
                            'Retake Photos',
                            style: TextStyle(color: Color(0xFF64748B), fontSize: 13, fontWeight: FontWeight.w600),
                          ),
                        ),
                      ),
                    ],
                    const SizedBox(height: 24),
                    
                    Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: List.generate(_maxCaptures, (index) {
                        bool isActive = index == (currentStep - 1);
                        return Container(
                          margin: const EdgeInsets.symmetric(horizontal: 4),
                          width: 8,
                          height: 8,
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            color: isActive ? const Color(0xFF2563EB) : const Color(0xFFE2E8F0),
                          ),
                        );
                      }),
                    )
                  ],
                ),
              ),
              const SizedBox(height: 32),
              
              Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  const Text('Already registered? ', style: TextStyle(color: Color(0xFF64748B), fontSize: 14)),
                  GestureDetector(
                    onTap: () {
                      Navigator.of(context).pop(); // Assuming we came from login
                    },
                    child: const Text('Sign In', style: TextStyle(color: Color(0xFF2563EB), fontSize: 14, fontWeight: FontWeight.w700)),
                  ),
                ],
              ),
              const SizedBox(height: 16),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildInputField(String label, String hint, IconData icon, bool isPassword, TextEditingController controller) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          label,
          style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: Color(0xFF475569)),
        ),
        const SizedBox(height: 6),
        TextField(
          controller: controller,
          obscureText: isPassword && _obscurePassword,
          decoration: InputDecoration(
            hintText: hint,
            hintStyle: const TextStyle(color: Color(0xFF94A3B8), fontSize: 14),
            prefixIcon: Icon(icon, color: const Color(0xFF94A3B8), size: 20),
            suffixIcon: isPassword 
                ? IconButton(
                    icon: Icon(_obscurePassword ? Icons.visibility_off_outlined : Icons.visibility_outlined, color: const Color(0xFF94A3B8), size: 20),
                    onPressed: () {
                      setState(() { _obscurePassword = !_obscurePassword; });
                    },
                  ) 
                : null,
            filled: true,
            fillColor: Colors.white,
            contentPadding: const EdgeInsets.symmetric(vertical: 14),
            enabledBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(12),
              borderSide: const BorderSide(color: Color(0xFFCBD5E1)),
            ),
            focusedBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(12),
              borderSide: const BorderSide(color: Color(0xFF2563EB), width: 1.5),
            ),
          ),
        ),
      ],
    );
  }
}
