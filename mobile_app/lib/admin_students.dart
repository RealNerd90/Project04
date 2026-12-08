import 'dart:convert';
import 'dart:io';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'main.dart'; // For ApiConfig
import 'admin_dashboard.dart';
import 'admin_geofencing.dart';
import 'admin_add_student.dart';
import 'admin_settings.dart';

class AdminStudentsScreen extends StatefulWidget {
  final String initialFilter;

  const AdminStudentsScreen({super.key, this.initialFilter = 'All'});

  @override
  State<AdminStudentsScreen> createState() => _AdminStudentsScreenState();
}

class _AdminStudentsScreenState extends State<AdminStudentsScreen> {
  int _currentIndex = 2; // Bottom nav index for Students is 2
  bool _isLoading = true;
  String _errorMessage = '';
  bool _isMuted = false;
  
  int _totalActive = 0;
  int _pendingCount = 0;
  int _rejectedCount = 0;
  int _checkedInCount = 0;
  int _onLeaveCount = 0;
  final Set<int> _updatingApprovalIds = {};
  List<dynamic> _students = [];
  List<dynamic> _filteredStudents = [];
  
  String _searchQuery = '';
  String _activeFilter = 'All'; // All, Pending, Checked-in, On Leave, Rejected

  @override
  void initState() {
    super.initState();
    _activeFilter = widget.initialFilter;
    _fetchStudents();
  }

  Future<void> _fetchStudents() async {
    setState(() {
      _isLoading = true;
      _errorMessage = '';
    });
    
    try {
      final response = await ApiConfig.get(
        ApiConfig.adminStudentsUrl,
        timeout: const Duration(seconds: 15),
      );
      if (response.statusCode == 200) {
        final data = json.decode(response.body);
        if (data['success'] == true) {
          setState(() {
            _totalActive = data['total_active'] ?? 0;
            _pendingCount = data['pending_count'] ?? 0;
            _rejectedCount = data['rejected_count'] ?? 0;
            _checkedInCount = data['checked_in_count'] ?? 0;
            _onLeaveCount = data['on_leave_count'] ?? 0;
            _students = data['students'] ?? [];
            _applyFilters();
            _isLoading = false;
          });
        } else {
          setState(() {
            _errorMessage = data['error'] ?? 'Failed to load students';
            _isLoading = false;
          });
        }
      } else {
        setState(() {
          _errorMessage = 'Server error: ${response.statusCode}';
          _isLoading = false;
        });
      }
    } catch (e) {
      setState(() {
        _errorMessage = 'Network error: $e';
        _isLoading = false;
      });
    }
  }

  Future<void> _importStudents() async {
    try {
      PlatformFile? result = await FilePicker.pickFile(
        type: FileType.custom,
        allowedExtensions: ['json'],
      );

      if (result != null && result.path != null) {
        setState(() {
          _isLoading = true;
        });
        
        File file = File(result.path!);
        String contents = await file.readAsString();
        
        final decoded = json.decode(contents);
        List<dynamic> studentsList;
        if (decoded is List) {
          studentsList = decoded;
        } else if (decoded is Map && decoded.containsKey('students')) {
          studentsList = decoded['students'];
        } else {
          throw const FormatException("Invalid JSON structure. Expected a list of students.");
        }

        final response = await ApiConfig.post(
          ApiConfig.adminStudentsImportUrl,
          headers: {'Content-Type': 'application/json'},
          body: json.encode({"students": studentsList}),
          timeout: const Duration(seconds: 45),
        );

        final data = json.decode(response.body);

        if (!mounted) return;

        if (response.statusCode == 200 && data['success'] == true) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text(data['message'] ?? 'Import successful'), backgroundColor: Colors.green),
          );
          if (data['errors'] != null && (data['errors'] as List).isNotEmpty) {
            showDialog(
              context: context,
              builder: (ctx) => AlertDialog(
                title: const Text("Import Details"),
                content: SizedBox(
                  width: double.maxFinite,
                  child: ListView(
                    shrinkWrap: true,
                    children: (data['errors'] as List).map((e) => Text("• $e")).toList(),
                  ),
                ),
                actions: [
                  TextButton(onPressed: () => Navigator.pop(ctx), child: const Text("OK"))
                ],
              )
            );
          }
          _fetchStudents();
        } else {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text(data['error'] ?? 'Import failed'), backgroundColor: Colors.red),
          );
          setState(() { _isLoading = false; });
        }
      }
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Error: $e'), backgroundColor: Colors.red),
      );
      setState(() { _isLoading = false; });
    }
  }

  Future<void> _deleteStudent(int id) async {
    // Show confirmation dialog first
    final bool? confirm = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Delete Student'),
        content: const Text('Are you sure you want to delete this student?'),
        actions: [
          TextButton(onPressed: () => Navigator.of(context).pop(false), child: const Text('Cancel')),
          TextButton(
            onPressed: () => Navigator.of(context).pop(true), 
            child: const Text('Delete', style: TextStyle(color: Colors.red)),
          ),
        ],
      ),
    );
    
    if (confirm != true) return;
    
    try {
      final response = await ApiConfig.post(
        ApiConfig.adminStudentDeleteUrl(id),
        timeout: const Duration(seconds: 10),
      );
      
      if (!mounted) return;
      
      final data = json.decode(response.body);
      if (response.statusCode == 200 && data['success'] == true) {
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Student deleted successfully')));
        _fetchStudents(); // Refresh
      } else {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Delete failed: ${data['error'] ?? 'Unknown error'}')));
      }
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Error: $e')));
    }
  }

  void _applyFilters() {
    setState(() {
      final searchedStudents = _students.where((student) {
        final searchLower = _searchQuery.toLowerCase();
        return student['name'].toString().toLowerCase().contains(searchLower) || 
               student['email'].toString().toLowerCase().contains(searchLower) ||
               student['id'].toString().contains(searchLower);
      }).toList();
      
      _totalActive = searchedStudents.length;
      _pendingCount = searchedStudents.where((s) => s['approval_status'] == 'pending').length;
      _rejectedCount = searchedStudents.where((s) => s['approval_status'] == 'rejected').length;
      _checkedInCount = searchedStudents.where((s) => s['status'] == 'Checked-in').length;
      _onLeaveCount = searchedStudents.where((s) => s['status'] == 'On Leave').length;
      
      _filteredStudents = searchedStudents.where((student) {
        if (_activeFilter == 'Pending') return student['approval_status'] == 'pending';
        if (_activeFilter == 'Rejected') return student['approval_status'] == 'rejected';
        if (_activeFilter == 'Checked-in') return student['status'] == 'Checked-in';
        if (_activeFilter == 'On Leave') return student['status'] == 'On Leave';
        return true;
      }).toList();
    });
  }

  Future<void> _setStudentApproval(dynamic student, {required bool approve}) async {
    final int? userId = student['id'] is int ? student['id'] : int.tryParse(student['id'].toString());
    if (userId == null) return;
    final String name = (student['name'] ?? 'User').toString();

    if (!approve) {
      final bool? confirm = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
          title: const Text('Reject Registration', style: TextStyle(fontWeight: FontWeight.w800, color: Color(0xFF0F172A))),
          content: Text('Reject registration request for $name? Sign-in will stay disabled until approved by an administrator.'),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: const Text('Cancel', style: TextStyle(color: Color(0xFF64748B))),
            ),
            ElevatedButton(
              style: ElevatedButton.styleFrom(
                backgroundColor: const Color(0xFFDC2626),
                foregroundColor: Colors.white,
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
              ),
              onPressed: () => Navigator.of(ctx).pop(true),
              child: const Text('Reject', style: TextStyle(fontWeight: FontWeight.w700)),
            ),
          ],
        ),
      );
      if (confirm != true) return;
    }

    if (!mounted) return;
    setState(() {
      _updatingApprovalIds.add(userId);
    });

    try {
      final url = approve
          ? ApiConfig.adminStudentApproveUrl(userId)
          : ApiConfig.adminStudentRejectUrl(userId);
      final response = await ApiConfig.post(
        url,
        timeout: const Duration(seconds: 15),
      );
      Map<String, dynamic> data = {};
      try {
        final decoded = json.decode(response.body);
        if (decoded is Map<String, dynamic>) {
          data = decoded;
        }
      } catch (_) {}

      if (!mounted) return;
      if (response.statusCode == 200 && data['success'] == true) {
        ScaffoldMessenger.of(context).clearSnackBars();
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(data['message']?.toString() ?? (approve ? '$name approved.' : '$name rejected.')),
            backgroundColor: approve ? const Color(0xFF16A34A) : const Color(0xFFDC2626),
          ),
        );
        await _fetchStudents();
      } else {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(data['error']?.toString() ?? 'Action failed.'),
            backgroundColor: Colors.red,
          ),
        );
      }
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Network error: $e'), backgroundColor: Colors.red),
      );
    } finally {
      if (mounted) {
        setState(() {
          _updatingApprovalIds.remove(userId);
        });
      }
    }
  }

  Future<void> _editStudent(dynamic student) async {
    final nameController = TextEditingController(text: student['name']);
    final emailController = TextEditingController(text: student['email']);
    final phoneController = TextEditingController(text: student['phone'] ?? '');
    final dobController = TextEditingController(text: student['dob'] ?? '');
    
    String selectedRole = (student['account_role'] ?? '').toString().trim();
    if (selectedRole.isEmpty || !['Student', 'Employee', 'Teacher'].contains(selectedRole)) {
      selectedRole = 'Student';
    }
    
    String selectedGender = (student['gender'] ?? '').toString().trim();
    if (selectedGender.isEmpty || !['Male', 'Female', 'Other'].contains(selectedGender)) {
      selectedGender = 'Male';
    }

    final bool? confirm = await showDialog<bool>(
      context: context,
      builder: (ctx) {
        return StatefulBuilder(
          builder: (context, setDialogState) {
            return AlertDialog(
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
              title: const Text('Edit Student Profile', style: TextStyle(fontWeight: FontWeight.w800, fontSize: 18, color: Color(0xFF0F172A))),
              content: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    TextField(
                      controller: nameController,
                      decoration: const InputDecoration(labelText: 'Full Name', prefixIcon: Icon(Icons.person_outline, size: 20)),
                    ),
                    const SizedBox(height: 12),
                    TextField(
                      controller: emailController,
                      decoration: const InputDecoration(labelText: 'Email Address', prefixIcon: Icon(Icons.email_outlined, size: 20)),
                    ),
                    const SizedBox(height: 12),
                    TextField(
                      controller: phoneController,
                      decoration: const InputDecoration(labelText: 'Phone Number', prefixIcon: Icon(Icons.phone_outlined, size: 20)),
                    ),
                    const SizedBox(height: 12),
                    TextField(
                      controller: dobController,
                      readOnly: true,
                      decoration: InputDecoration(
                        labelText: 'Date of Birth',
                        prefixIcon: const Icon(Icons.calendar_today_outlined, size: 20),
                        suffixIcon: IconButton(
                          icon: const Icon(Icons.date_range_rounded, size: 20),
                          onPressed: () async {
                            final picked = await showDatePicker(
                              context: context,
                              initialDate: DateTime(2002, 1, 1),
                              firstDate: DateTime(1950),
                              lastDate: DateTime.now(),
                            );
                            if (picked != null) {
                              final months = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];
                              setDialogState(() {
                                dobController.text = '${months[picked.month - 1]} ${picked.day}, ${picked.year}';
                              });
                            }
                          },
                        ),
                      ),
                    ),
                    const SizedBox(height: 12),
                    DropdownButtonFormField<String>(
                      value: selectedRole,
                      decoration: const InputDecoration(labelText: 'Account Role', prefixIcon: Icon(Icons.badge_outlined, size: 20)),
                      items: const [
                        DropdownMenuItem(value: 'Student', child: Text('Student')),
                        DropdownMenuItem(value: 'Employee', child: Text('Employee')),
                        DropdownMenuItem(value: 'Teacher', child: Text('Teacher')),
                      ],
                      onChanged: (val) {
                        if (val != null) setDialogState(() => selectedRole = val);
                      },
                    ),
                    const SizedBox(height: 12),
                    DropdownButtonFormField<String>(
                      value: selectedGender,
                      decoration: const InputDecoration(labelText: 'Gender', prefixIcon: Icon(Icons.transgender_outlined, size: 20)),
                      items: const [
                        DropdownMenuItem(value: 'Male', child: Text('Male')),
                        DropdownMenuItem(value: 'Female', child: Text('Female')),
                        DropdownMenuItem(value: 'Other', child: Text('Other')),
                      ],
                      onChanged: (val) {
                        if (val != null) setDialogState(() => selectedGender = val);
                      },
                    ),
                  ],
                ),
              ),
              actions: [
                TextButton(onPressed: () => Navigator.of(ctx).pop(false), child: const Text('Cancel', style: TextStyle(color: Color(0xFF64748B)))),
                ElevatedButton(
                  style: ElevatedButton.styleFrom(
                    backgroundColor: const Color(0xFF1E88E5),
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                  ),
                  onPressed: () => Navigator.of(ctx).pop(true), 
                  child: const Text('Save Changes', style: TextStyle(color: Colors.white, fontWeight: FontWeight.w700)),
                ),
              ],
            );
          },
        );
      },
    );
    
    if (confirm != true) return;
    
    try {
      final response = await ApiConfig.post(
        ApiConfig.adminStudentUpdateUrl(student['id']),
        headers: {'Content-Type': 'application/json'},
        body: json.encode({
          'name': nameController.text.trim(),
          'email': emailController.text.trim(),
          'phone': phoneController.text.trim(),
          'dob': dobController.text.trim(),
          'role': selectedRole,
          'gender': selectedGender,
        }),
        timeout: const Duration(seconds: 10),
      );
      
      if (!mounted) return;
      
      final data = json.decode(response.body);
      if (response.statusCode == 200 && data['success'] == true) {
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Student updated successfully')));
        _fetchStudents();
      } else {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Update failed: ${data['error'] ?? 'Unknown error'}')));
      }
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Error: $e')));
    }
  }

  void _viewStudentDetails(dynamic student) {
    showDialog(
      context: context,
      builder: (context) => Dialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        child: Container(
          width: MediaQuery.of(context).size.width * 0.9,
          padding: const EdgeInsets.all(24.0),
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Expanded(
                      child: Row(
                        children: const [
                          Icon(Icons.person, color: Colors.black, size: 28),
                          SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              'Personal Information',
                              style: TextStyle(fontSize: 22, fontWeight: FontWeight.bold, color: Colors.black),
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                        ],
                      ),
                    ),
                    IconButton(
                      icon: const Icon(Icons.close),
                      onPressed: () => Navigator.of(context).pop(),
                      padding: EdgeInsets.zero,
                      constraints: const BoxConstraints(),
                    ),
                  ],
                ),
                const SizedBox(height: 32),
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(child: _buildProfileField('FULLNAME', student['name']?.toString() ?? 'N/A')),
                    Expanded(child: _buildProfileField('DATE OF BIRTH', student['dob']?.toString() ?? 'N/A')),
                  ],
                ),
                const SizedBox(height: 24),
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(child: _buildProfileField('GENDER', student['gender']?.toString() ?? 'N/A')),
                    Expanded(child: _buildProfileField('EMAIL ADDRESS', student['email']?.toString() ?? 'N/A')),
                  ],
                ),
                const SizedBox(height: 24),
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(child: _buildAccountRole(student['account_role']?.toString() ?? 'N/A')),
                    Expanded(child: _buildProfileField('PASSWORD', student['password']?.toString() ?? 'N/A')),
                  ],
                ),
                const SizedBox(height: 24),
                const Divider(),
                const SizedBox(height: 16),
                const Text('System Information', style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold, color: Colors.black)),
                const SizedBox(height: 16),
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(child: _buildProfileField('STATUS', student['status']?.toString() ?? 'N/A')),
                    Expanded(child: _buildProfileField('BIOMETRICS', student['bio_status']?.toString() ?? 'N/A')),
                  ],
                ),
                const SizedBox(height: 24),
                _buildProfileField('REGISTERED', student['created_at']?.toString() ?? 'N/A'),
                const SizedBox(height: 20),
                Row(
                  children: [
                    if (student['approval_status'] != 'rejected')
                      Expanded(
                        child: OutlinedButton.icon(
                          onPressed: () {
                            Navigator.of(context).pop();
                            _setStudentApproval(student, approve: false);
                          },
                          icon: const Icon(Icons.close_rounded, size: 18),
                          label: const Text('Reject', style: TextStyle(fontWeight: FontWeight.w700)),
                          style: OutlinedButton.styleFrom(
                            foregroundColor: const Color(0xFFDC2626),
                            side: const BorderSide(color: Color(0xFFFCA5A5)),
                            padding: const EdgeInsets.symmetric(vertical: 12),
                            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                          ),
                        ),
                      ),
                    if (student['approval_status'] != 'rejected' && student['approval_status'] != 'approved')
                      const SizedBox(width: 12),
                    if (student['approval_status'] != 'approved')
                      Expanded(
                        child: ElevatedButton.icon(
                          onPressed: () {
                            Navigator.of(context).pop();
                            _setStudentApproval(student, approve: true);
                          },
                          icon: const Icon(Icons.check_rounded, size: 18),
                          label: const Text('Approve', style: TextStyle(fontWeight: FontWeight.w700)),
                          style: ElevatedButton.styleFrom(
                            backgroundColor: const Color(0xFF16A34A),
                            foregroundColor: Colors.white,
                            padding: const EdgeInsets.symmetric(vertical: 12),
                            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                          ),
                        ),
                      ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildProfileField(String label, String value) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          label,
          style: const TextStyle(
            fontSize: 13,
            fontWeight: FontWeight.w900,
            color: Color(0xFF1E88E5),
            letterSpacing: 0.5,
          ),
        ),
        const SizedBox(height: 8),
        Text(
          value.isEmpty ? 'N/A' : value,
          style: const TextStyle(
            fontSize: 15,
            color: Color(0xFF0F172A),
            fontWeight: FontWeight.w600,
          ),
        ),
      ],
    );
  }

  Widget _buildAccountRole(String role) {
    String displayRole = role.isEmpty ? 'N/A' : role;
    if (displayRole != 'N/A' && displayRole.isNotEmpty) {
      displayRole = displayRole[0].toUpperCase() + displayRole.substring(1);
    }
    
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Text(
          'ACCOUNT ROLE',
          style: TextStyle(
            fontSize: 13,
            fontWeight: FontWeight.w900,
            color: Color(0xFF1E88E5),
            letterSpacing: 0.5,
          ),
        ),
        const SizedBox(height: 8),
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
          decoration: BoxDecoration(
            color: const Color(0xFF0F172A),
            borderRadius: BorderRadius.circular(16),
          ),
          child: Text(
            displayRole,
            style: const TextStyle(
              color: Colors.white,
              fontWeight: FontWeight.bold,
              fontSize: 13,
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildFilterChip(String label, String count, bool isActive) {
    return GestureDetector(
      onTap: () {
        setState(() {
          _activeFilter = label;
          _applyFilters();
        });
      },
      child: Container(
        margin: const EdgeInsets.only(right: 8),
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
        decoration: BoxDecoration(
          color: isActive ? const Color(0xFF1E88E5) : Colors.white,
          borderRadius: BorderRadius.circular(20),
          border: Border.all(color: isActive ? const Color(0xFF1E88E5) : const Color(0xFFE2E8F0)),
        ),
        child: Row(
          children: [
            if (isActive && label != 'All') ...[
              Container(
                width: 6,
                height: 6,
                decoration: const BoxDecoration(color: Colors.white, shape: BoxShape.circle),
              ),
              const SizedBox(width: 6),
            ] else if (!isActive && label != 'All') ...[
              Container(
                width: 6,
                height: 6,
                decoration: BoxDecoration(
                  color: label == 'Pending'
                      ? const Color(0xFFD97706)
                      : label == 'Rejected'
                          ? const Color(0xFFDC2626)
                          : const Color(0xFF1E88E5),
                  shape: BoxShape.circle,
                ),
              ),
              const SizedBox(width: 6),
            ],
            Text(
              label,
              style: TextStyle(
                color: isActive ? Colors.white : const Color(0xFF475569),
                fontWeight: isActive ? FontWeight.bold : FontWeight.w500,
                fontSize: 14,
              ),
            ),
            const SizedBox(width: 8),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
              decoration: BoxDecoration(
                color: isActive ? Colors.white.withValues(alpha: 0.2) : const Color(0xFFF1F5F9),
                borderRadius: BorderRadius.circular(10),
              ),
              child: Text(
                count,
                style: TextStyle(
                  color: isActive ? Colors.white : const Color(0xFF64748B),
                  fontSize: 12,
                  fontWeight: FontWeight.bold,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Color _getStatusColor(String status) {
    switch (status) {
      case 'Pending Approval': return const Color(0xFFD97706);
      case 'Rejected': return const Color(0xFFDC2626);
      case 'Checked-in': return const Color(0xFF1E88E5);
      case 'Checked-out': return const Color(0xFF059669);
      case 'On Leave': return const Color(0xFF64748B);
      case 'Incomplete Data': return const Color(0xFF0288D1);
      default: return const Color(0xFF64748B);
    }
  }
  
  Color _getStatusBgColor(String status) {
    switch (status) {
      case 'Pending Approval': return const Color(0xFFFEF3C7);
      case 'Rejected': return const Color(0xFFFEE2E2);
      case 'Checked-in': return const Color(0xFFE3F2FD);
      case 'Checked-out': return const Color(0xFFD1FAE5);
      case 'On Leave': return const Color(0xFFF1F5F9);
      case 'Incomplete Data': return const Color(0xFFE1F5FE);
      default: return const Color(0xFFF1F5F9);
    }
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

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: const Color(0xFFF8FAFC),
      appBar: AppBar(
        backgroundColor: Colors.white,
        elevation: 0,
        leading: null,
        automaticallyImplyLeading: false,
        title: Row(
          children: [
            Container(
              padding: const EdgeInsets.all(6),
              decoration: BoxDecoration(
                color: const Color(0xFFEFF6FF),
                borderRadius: BorderRadius.circular(8),
              ),
              child: const Icon(Icons.security_rounded, color: Color(0xFF3B82F6), size: 20),
            ),
            const SizedBox(width: 12),
            Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisAlignment: MainAxisAlignment.center,
              children: const [
                Text(
                  'Attendance Portal',
                  style: TextStyle(fontSize: 16, fontWeight: FontWeight.w800, color: Color(0xFF0F172A)),
                ),
                Text(
                  'ADMIN CONSOLE',
                  style: TextStyle(fontSize: 10, fontWeight: FontWeight.w700, color: Color(0xFF3B82F6), letterSpacing: 0.5),
                ),
              ],
            ),
          ],
        ),
        actions: [
          IconButton(
            splashRadius: 22,
            icon: Icon(
              _isMuted ? Icons.notifications_off_outlined : Icons.notifications_none_rounded,
              color: _isMuted ? const Color(0xFF94A3B8) : const Color(0xFF0F172A),
              size: 24,
            ),
            onPressed: () {
              setState(() => _isMuted = !_isMuted);
              ScaffoldMessenger.of(context).clearSnackBars();
              ScaffoldMessenger.of(context).showSnackBar(
                SnackBar(
                  content: Text(
                    _isMuted ? 'Admin portal notifications muted' : 'Admin portal notifications unmuted',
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
          buildNoSplashTapWrapper(
            context,
            child: PopupMenuButton<String>(
              tooltip: 'Admin Account Menu',
              offset: const Offset(0, 48),
              borderRadius: BorderRadius.circular(16),
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
              onSelected: (val) {
                if (val == 'settings') {
                  Navigator.of(context).push(MaterialPageRoute(builder: (context) => const AdminSettingsScreen()));
                } else if (val == 'logout') {
                  _showLogoutDialog();
                }
              },
              itemBuilder: (context) => [
                const PopupMenuItem(
                  enabled: false,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text('admin@gmail.com', style: TextStyle(fontWeight: FontWeight.w700, fontSize: 13, color: Color(0xFF0F172A))),
                      Text('System Administrator', style: TextStyle(fontSize: 11, color: Color(0xFF64748B))),
                      SizedBox(height: 6),
                      Divider(height: 1),
                    ],
                  ),
                ),
                const PopupMenuItem(
                  value: 'settings',
                  child: Row(
                    children: [
                      Icon(Icons.settings_outlined, color: Color(0xFF0F172A), size: 18),
                      SizedBox(width: 10),
                      Text('System Settings', style: TextStyle(fontWeight: FontWeight.w600, fontSize: 13)),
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
                width: 32,
                height: 32,
                decoration: const BoxDecoration(
                  color: Color(0xFF3B82F6),
                  shape: BoxShape.circle,
                ),
                child: const Icon(Icons.person_outline_rounded, color: Colors.white, size: 18),
              ),
            ),
          ),
          const SizedBox(width: 16),
        ],
      ),
      body: _isLoading 
        ? const Center(child: CircularProgressIndicator())
        : RefreshIndicator(
            onRefresh: _fetchStudents,
            child: SingleChildScrollView(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 20),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                        decoration: BoxDecoration(
                          color: const Color(0xFFEFF6FF),
                          borderRadius: BorderRadius.circular(20),
                        ),
                        child: Row(
                          children: const [
                            Icon(Icons.school_outlined, size: 14, color: Color(0xFF3B82F6)),
                            SizedBox(width: 6),
                            Text('STUDENT MANAGEMENT', style: TextStyle(color: Color(0xFF3B82F6), fontSize: 11, fontWeight: FontWeight.w700)),
                          ],
                        ),
                      ),
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                        decoration: BoxDecoration(
                          color: Colors.white,
                          borderRadius: BorderRadius.circular(20),
                          border: Border.all(color: const Color(0xFFE2E8F0)),
                        ),
                        child: Row(
                          children: [
                            Container(
                              width: 6,
                              height: 6,
                              decoration: const BoxDecoration(color: Color(0xFF1E88E5), shape: BoxShape.circle),
                            ),
                            const SizedBox(width: 6),
                            Text('$_totalActive Total Active', style: const TextStyle(color: Color(0xFF475569), fontSize: 11, fontWeight: FontWeight.w600)),
                          ],
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 16),
                  const Text('Student Directory', style: TextStyle(fontSize: 26, fontWeight: FontWeight.w900, color: Color(0xFF0F172A))),
                  const SizedBox(height: 8),
                  const Text(
                    'Manage enrollment, biometrics compliance, and real-time campus presence.',
                    style: TextStyle(fontSize: 14, color: Color(0xFF64748B), height: 1.4),
                  ),
                  const SizedBox(height: 20),
                  Row(
                    children: [
                      Expanded(
                        flex: 2,
                        child: ElevatedButton.icon(
                          onPressed: () {
                            Navigator.push(context, MaterialPageRoute(builder: (context) => const AdminAddStudentScreen())).then((_) => _fetchStudents());
                          },
                          icon: const Icon(Icons.person_add_alt_1, size: 18),
                          label: const Text('Add Student', style: TextStyle(fontWeight: FontWeight.bold)),
                          style: ElevatedButton.styleFrom(
                            backgroundColor: const Color(0xFF1E88E5),
                            foregroundColor: Colors.white,
                            padding: const EdgeInsets.symmetric(vertical: 14),
                            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                            elevation: 0,
                          ),
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        flex: 1,
                        child: OutlinedButton.icon(
                          onPressed: _importStudents,
                          icon: const Icon(Icons.upload_file, size: 18),
                          label: const Text('Import', style: TextStyle(fontWeight: FontWeight.bold)),
                          style: OutlinedButton.styleFrom(
                            backgroundColor: Colors.white,
                            foregroundColor: const Color(0xFF475569),
                            side: const BorderSide(color: Color(0xFFE2E8F0)),
                            padding: const EdgeInsets.symmetric(vertical: 14),
                            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 20),
                  // Search
                  Container(
                    decoration: BoxDecoration(
                      color: Colors.white,
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(color: const Color(0xFFE2E8F0)),
                    ),
                    child: TextField(
                      onChanged: (val) {
                        _searchQuery = val;
                        _applyFilters();
                      },
                      decoration: InputDecoration(
                        hintText: 'Search students, IDs, or emails...',
                        hintStyle: const TextStyle(color: Color(0xFF94A3B8), fontSize: 14),
                        prefixIcon: const Icon(Icons.search, color: Color(0xFF94A3B8)),
                        suffixIcon: Container(
                          margin: const EdgeInsets.all(8),
                          padding: const EdgeInsets.all(6),
                          decoration: BoxDecoration(
                            color: const Color(0xFFF1F5F9),
                            borderRadius: BorderRadius.circular(8),
                          ),
                          child: const Icon(Icons.tune, color: Color(0xFF475569), size: 18),
                        ),
                        border: InputBorder.none,
                        contentPadding: const EdgeInsets.symmetric(vertical: 14),
                      ),
                    ),
                  ),
                  const SizedBox(height: 16),
                  // Filters
                  SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: Row(
                      children: [
                        _buildFilterChip('All', '$_totalActive', _activeFilter == 'All'),
                        _buildFilterChip('Pending', '$_pendingCount', _activeFilter == 'Pending'),
                        _buildFilterChip('Checked-in', '$_checkedInCount', _activeFilter == 'Checked-in'),
                        _buildFilterChip('On Leave', '$_onLeaveCount', _activeFilter == 'On Leave'),
                        _buildFilterChip('Rejected', '$_rejectedCount', _activeFilter == 'Rejected'),
                      ],
                    ),
                  ),
                  if (_pendingCount > 0 && _activeFilter != 'Pending') ...[
                    const SizedBox(height: 14),
                    GestureDetector(
                      onTap: () {
                        setState(() {
                          _activeFilter = 'Pending';
                          _applyFilters();
                        });
                      },
                      child: Container(
                        width: double.infinity,
                        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                        decoration: BoxDecoration(
                          color: const Color(0xFFFFFBEB),
                          borderRadius: BorderRadius.circular(14),
                          border: Border.all(color: const Color(0xFFF59E0B), width: 1.2),
                        ),
                        child: Row(
                          children: [
                            const Icon(Icons.pending_actions_rounded, color: Color(0xFFD97706), size: 20),
                            const SizedBox(width: 10),
                            Expanded(
                              child: Text(
                                '$_pendingCount registration request${_pendingCount == 1 ? '' : 's'} waiting for approval',
                                style: const TextStyle(
                                  color: Color(0xFF92400E),
                                  fontWeight: FontWeight.w700,
                                  fontSize: 13,
                                ),
                              ),
                            ),
                            const Text(
                              'Review',
                              style: TextStyle(
                                color: Color(0xFFD97706),
                                fontWeight: FontWeight.w800,
                                fontSize: 13,
                              ),
                            ),
                            const SizedBox(width: 2),
                            const Icon(Icons.chevron_right_rounded, color: Color(0xFFD97706), size: 18),
                          ],
                        ),
                      ),
                    ),
                  ],
                  const SizedBox(height: 20),
                  
                  if (_errorMessage.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 16),
                      child: Text(_errorMessage, style: const TextStyle(color: Colors.red)),
                    ),
                    
                  // Student List
                  if (_filteredStudents.isEmpty)
                    Container(
                      width: double.infinity,
                      padding: const EdgeInsets.symmetric(vertical: 36, horizontal: 20),
                      decoration: BoxDecoration(
                        color: Colors.white,
                        borderRadius: BorderRadius.circular(16),
                        border: Border.all(color: const Color(0xFFE2E8F0)),
                      ),
                      child: Column(
                        children: const [
                          Icon(Icons.people_outline_rounded, size: 40, color: Color(0xFF94A3B8)),
                          SizedBox(height: 10),
                          Text(
                            'No matching records found',
                            style: TextStyle(
                              fontSize: 15,
                              fontWeight: FontWeight.w700,
                              color: Color(0xFF475569),
                            ),
                          ),
                        ],
                      ),
                    )
                  else
                  ListView.builder(
                    shrinkWrap: true,
                    physics: const NeverScrollableScrollPhysics(),
                    itemCount: _filteredStudents.length,
                    itemBuilder: (context, index) {
                      final student = _filteredStudents[index];
                      final approvalStatus = (student['approval_status'] ?? 'approved').toString();
                      final isPending = approvalStatus == 'pending';
                      final isRejected = approvalStatus == 'rejected';
                      final int? studentId = student['id'] is int
                          ? student['id']
                          : int.tryParse(student['id'].toString());
                      final isUpdating = studentId != null && _updatingApprovalIds.contains(studentId);
                      return Container(
                        margin: const EdgeInsets.only(bottom: 12),
                        padding: const EdgeInsets.all(16),
                        decoration: BoxDecoration(
                          color: Colors.white,
                          borderRadius: BorderRadius.circular(16),
                          border: Border.all(
                            color: isPending
                                ? const Color(0xFFF59E0B)
                                : isRejected
                                    ? const Color(0xFFFCA5A5)
                                    : const Color(0xFFF1F5F9),
                            width: isPending ? 1.4 : 1,
                          ),
                          boxShadow: [
                            BoxShadow(
                              color: Colors.black.withValues(alpha: 0.02),
                              blurRadius: 10,
                              offset: const Offset(0, 4),
                            )
                          ]
                        ),
                        child: Column(
                          children: [
                            Row(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Stack(
                                  children: [
                                    ClipOval(
                                      child: Container(
                                        width: 48,
                                        height: 48,
                                        color: const Color(0xFFF1F5F9),
                                        child: Image.network(
                                          '${ApiConfig.baseUrl}/api/mobile/user/avatar/?name=${Uri.encodeComponent(student['name'].toString())}',
                                          fit: BoxFit.cover,
                                          errorBuilder: (context, error, stackTrace) => Center(
                                            child: Text(
                                              student['name'].toString().isNotEmpty ? student['name'].toString().substring(0, 1).toUpperCase() : 'U',
                                              style: const TextStyle(fontWeight: FontWeight.bold, color: Color(0xFF475569), fontSize: 16),
                                            ),
                                          ),
                                        ),
                                      ),
                                    ),
                                    Positioned(
                                      right: 0,
                                      bottom: 0,
                                      child: Container(
                                        width: 14,
                                        height: 14,
                                        decoration: BoxDecoration(
                                          color: _getStatusColor(student['status']),
                                          shape: BoxShape.circle,
                                          border: Border.all(color: Colors.white, width: 2),
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                                const SizedBox(width: 12),
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment: CrossAxisAlignment.start,
                                    children: [
                                      Row(
                                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                                        children: [
                                          Expanded(
                                            child: Text(
                                              student['name'],
                                              style: const TextStyle(fontSize: 16, fontWeight: FontWeight.bold, color: Color(0xFF0F172A)),
                                              overflow: TextOverflow.ellipsis,
                                            ),
                                          ),
                                          Container(
                                            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                                            decoration: BoxDecoration(
                                              color: _getStatusBgColor(student['status']),
                                              borderRadius: BorderRadius.circular(12),
                                            ),
                                            child: Row(
                                              mainAxisSize: MainAxisSize.min,
                                              children: [
                                                if (student['status'] == 'Incomplete Data') ...[
                                                  const Icon(Icons.info_outline, size: 12, color: Color(0xFF0288D1)),
                                                  const SizedBox(width: 4),
                                                  Text(student['status'], style: TextStyle(color: _getStatusColor(student['status']), fontSize: 11, fontWeight: FontWeight.w600)),
                                                ] else ...[
                                                  Container(width: 6, height: 6, decoration: BoxDecoration(color: _getStatusColor(student['status']), shape: BoxShape.circle)),
                                                  const SizedBox(width: 4),
                                                  Text(student['status'], style: TextStyle(color: _getStatusColor(student['status']), fontSize: 11, fontWeight: FontWeight.w600)),
                                                ],
                                              ],
                                            ),
                                          ),
                                        ],
                                      ),
                                      const SizedBox(height: 4),

                                      Text(
                                        student['email'],
                                        style: const TextStyle(fontSize: 13, color: Color(0xFF64748B)),
                                        overflow: TextOverflow.ellipsis,
                                      ),
                                    ],
                                  ),
                                ),
                              ],
                            ),
                            const SizedBox(height: 16),
                            const Divider(height: 1, color: Color(0xFFF1F5F9)),
                            const SizedBox(height: 12),
                            Row(
                              mainAxisAlignment: MainAxisAlignment.spaceBetween,
                              children: [
                                Row(
                                  children: [
                                    const Icon(Icons.calendar_today_outlined, size: 14, color: Color(0xFF94A3B8)),
                                    const SizedBox(width: 6),
                                    Text('Reg: ${student['created_at']}', style: const TextStyle(fontSize: 12, color: Color(0xFF64748B))),
                                  ],
                                ),
                                Row(
                                  children: [

                                    PopupMenuButton<String>(
                                      icon: const Icon(Icons.more_vert, size: 18, color: Color(0xFF475569)),
                                      padding: EdgeInsets.zero,
                                      constraints: const BoxConstraints(),
                                      onSelected: (value) {
                                        if (value == 'approve') {
                                          _setStudentApproval(student, approve: true);
                                        } else if (value == 'reject') {
                                          _setStudentApproval(student, approve: false);
                                        } else if (value == 'edit') {
                                          _editStudent(student);
                                        } else if (value == 'delete') {
                                          _deleteStudent(student['id']);
                                        } else if (value == 'view') {
                                          _viewStudentDetails(student);
                                        }
                                      },
                                      itemBuilder: (BuildContext context) => <PopupMenuEntry<String>>[
                                        if (approvalStatus != 'approved')
                                          const PopupMenuItem<String>(
                                            value: 'approve',
                                            child: Text('Approve Registration', style: TextStyle(color: Color(0xFF16A34A), fontWeight: FontWeight.w600)),
                                          ),
                                        if (approvalStatus != 'rejected')
                                          const PopupMenuItem<String>(
                                            value: 'reject',
                                            child: Text('Reject Registration', style: TextStyle(color: Color(0xFFDC2626), fontWeight: FontWeight.w600)),
                                          ),
                                        const PopupMenuItem<String>(
                                          value: 'view',
                                          child: Text('View Details'),
                                        ),
                                        const PopupMenuItem<String>(
                                          value: 'edit',
                                          child: Text('Edit Student'),
                                        ),
                                        const PopupMenuItem<String>(
                                          value: 'delete',
                                          child: Text('Delete Student', style: TextStyle(color: Colors.red)),
                                        ),
                                      ],
                                    ),
                                  ],
                                ),
                              ],
                            ),
                            if (isPending || isRejected) ...[
                              const SizedBox(height: 12),
                              Row(
                                children: [
                                  if (isPending) ...[
                                    Expanded(
                                      child: OutlinedButton.icon(
                                        onPressed: isUpdating
                                            ? null
                                            : () => _setStudentApproval(student, approve: false),
                                        icon: const Icon(Icons.close_rounded, size: 16),
                                        label: const Text(
                                          'Reject',
                                          style: TextStyle(fontWeight: FontWeight.w700, fontSize: 13),
                                        ),
                                        style: OutlinedButton.styleFrom(
                                          foregroundColor: const Color(0xFFDC2626),
                                          side: const BorderSide(color: Color(0xFFFCA5A5)),
                                          padding: const EdgeInsets.symmetric(vertical: 10),
                                          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                                        ),
                                      ),
                                    ),
                                    const SizedBox(width: 10),
                                  ],
                                  Expanded(
                                    child: ElevatedButton.icon(
                                      onPressed: isUpdating
                                          ? null
                                          : () => _setStudentApproval(student, approve: true),
                                      icon: isUpdating
                                          ? const SizedBox(
                                              width: 14,
                                              height: 14,
                                              child: CircularProgressIndicator(
                                                strokeWidth: 2,
                                                color: Colors.white,
                                              ),
                                            )
                                          : const Icon(Icons.check_rounded, size: 16),
                                      label: Text(
                                        isUpdating ? 'Updating...' : 'Approve',
                                        style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 13),
                                      ),
                                      style: ElevatedButton.styleFrom(
                                        backgroundColor: const Color(0xFF16A34A),
                                        foregroundColor: Colors.white,
                                        elevation: 0,
                                        padding: const EdgeInsets.symmetric(vertical: 10),
                                        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ],
                          ],
                        ),
                      );
                    },
                  ),
                  
                  // Pagination placeholder
                  if (_filteredStudents.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 20),
                      child: Column(
                        children: [
                          Text(
                            'Showing 1 to ${_filteredStudents.length} of $_totalActive registered students',
                            style: const TextStyle(color: Color(0xFF64748B), fontSize: 13),
                          ),
                          const SizedBox(height: 16),
                          Row(
                            mainAxisAlignment: MainAxisAlignment.center,
                            children: [
                              Container(
                                padding: const EdgeInsets.all(8),
                                decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(8)),
                                child: const Icon(Icons.chevron_left, size: 20, color: Color(0xFF94A3B8)),
                              ),
                              const SizedBox(width: 8),
                              Container(
                                padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                                decoration: BoxDecoration(color: const Color(0xFF1E88E5), borderRadius: BorderRadius.circular(8)),
                                child: const Text('1', style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold)),
                              ),
                              const SizedBox(width: 8),
                              const Text('2', style: TextStyle(color: Color(0xFF64748B))),
                              const SizedBox(width: 12),
                              const Text('3', style: TextStyle(color: Color(0xFF64748B))),
                              const SizedBox(width: 12),
                              const Text('...', style: TextStyle(color: Color(0xFF64748B))),
                              const SizedBox(width: 12),
                              Container(
                                padding: const EdgeInsets.all(8),
                                decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(8)),
                                child: const Icon(Icons.chevron_right, size: 20, color: Color(0xFF475569)),
                              ),
                            ],
                          ),
                        ],
                      ),
                    ),
                ],
              ),
            ),
          ),
      bottomNavigationBar: Container(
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
          currentIndex: _currentIndex,
          onTap: (index) {
            setState(() { _currentIndex = index; });
            if (index == 0) {
              Navigator.of(context).pushReplacement(MaterialPageRoute(builder: (context) => const AdminDashboardScreen()));
            } else if (index == 1) {
              Navigator.of(context).pushReplacement(MaterialPageRoute(builder: (context) => const AdminGeofencingScreen()));
            } else if (index == 3) {
              Navigator.of(context).pushReplacement(MaterialPageRoute(builder: (context) => const AdminSettingsScreen()));
            }
          },
          type: BottomNavigationBarType.fixed,
          backgroundColor: Colors.white,
          selectedItemColor: const Color(0xFF0F172A),
          unselectedItemColor: const Color(0xFF94A3B8),
          selectedLabelStyle: const TextStyle(fontWeight: FontWeight.w700, fontSize: 11),
          unselectedLabelStyle: const TextStyle(fontWeight: FontWeight.w600, fontSize: 11),
          elevation: 0,
          items: const [
            BottomNavigationBarItem(
              icon: Icon(Icons.grid_view_rounded),
              label: 'Dashboard',
            ),
            BottomNavigationBarItem(
              icon: Icon(Icons.location_on_outlined),
              label: 'Geofencing',
            ),
            BottomNavigationBarItem(
              icon: Icon(Icons.people_alt_outlined),
              activeIcon: Icon(Icons.people_alt),
              label: 'Students',
            ),
            BottomNavigationBarItem(
              icon: Icon(Icons.settings_outlined),
              label: 'Settings',
            ),
          ],
        ),
      ),
    );
  }
}
