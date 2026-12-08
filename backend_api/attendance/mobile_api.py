import json
import base64
import os
import io
import time
import urllib.parse
from PIL import Image, ImageOps
from django.http import JsonResponse, HttpRequest, HttpResponse, HttpResponseNotFound, FileResponse
from django.conf import settings
from django.views.decorators.csrf import csrf_exempt
from django.utils import timezone
from django.db import transaction
from django.db.models import Q
from datetime import datetime, date, time as dtime, timedelta

from .models import RegisteredUser, AttendanceRecord, GeofenceSetting, SystemSetting
from attendance_system import check_location_allowed


@csrf_exempt
def mobile_health(request: HttpRequest) -> JsonResponse:
    """Fast connectivity health check used by mobile clients for auto-discovery."""
    return JsonResponse({"ok": True, "success": True, "service": "attendance_pro"})


def _is_valid_folder_name(name: str) -> bool:
    """Reject empty or path-traversal names before building user media directories."""
    if not name or name in (".", ".."):
        return False
    return not any(sep in name for sep in ("/", "\\", "..", "\x00"))


def _decode_face_images(images: list) -> list[Image.Image]:
    """Decode and normalize base64 face captures before mutating database state."""
    decoded: list[Image.Image] = []
    resample = getattr(getattr(Image, "Resampling", Image), "LANCZOS", Image.BICUBIC)
    for idx, raw_b64 in enumerate(images or []):
        if not raw_b64 or not isinstance(raw_b64, str):
            continue
        try:
            b64_payload = raw_b64.split(",", 1)[1] if "," in raw_b64 else raw_b64
            img_data = base64.b64decode(b64_payload)
            img = Image.open(io.BytesIO(img_data))
            img = ImageOps.exif_transpose(img).convert("RGB")
            img.thumbnail((1280, 1280), resample)
            decoded.append(img)
        except Exception as exc:
            print(f"[FACE DECODE] Warning decoding image {idx}: {exc}")
    return decoded


def _save_face_images_and_reload(user_name: str, pil_images: list[Image.Image]) -> None:
    """Persist captured face images for user_name and update the recognizer index."""
    if not pil_images:
        return

    base_dir = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    reg_dir = os.path.join(base_dir, "registered_faces", user_name)
    media_dir = os.path.join(base_dir, "media", user_name)
    os.makedirs(reg_dir, exist_ok=True)
    os.makedirs(media_dir, exist_ok=True)

    # Clear previous captures if re-registering/reactivating the same name
    for folder in (reg_dir, media_dir):
        for fname in os.listdir(folder):
            if fname.lower().endswith((".jpg", ".jpeg", ".png")):
                try:
                    os.remove(os.path.join(folder, fname))
                except OSError:
                    pass

    for idx, img in enumerate(pil_images):
        filename = f"front_{idx + 1}.jpg"
        img.save(os.path.join(reg_dir, filename), "JPEG", quality=92)
        img.save(os.path.join(media_dir, filename), "JPEG", quality=92)

    # Reload incrementally without deleting _embeddings_cache.pt (mtime cache handles new files)
    try:
        from . import face_system
        already_loaded = face_system._system is not None
        system = face_system.get_system()
        if already_loaded:
            system.load_database()
    except Exception as reload_err:
        print(f"[FACE RELOAD] Database reload warning: {reload_err}")


def _approval_denied_response(user: RegisteredUser, action: str = "Sign-in") -> JsonResponse | None:
    """Return a standardized 403 JSON response when user approval is not granted."""
    denied_status, denial_msg = user.get_access_denial_reason(action=action)
    if not denial_msg:
        return None
    return JsonResponse(
        {
            "success": False,
            "approval_status": denied_status,
            "error": denial_msg,
            "message": denial_msg,
        },
        status=403,
    )


def _register_user_with_faces(
    *,
    name: str,
    email: str,
    password: str,
    images: list,
    account_role: str = "",
    dob_display: str = "",
    require_images: bool = True,
    approval_status: str = RegisteredUser.APPROVAL_APPROVED,
) -> tuple[RegisteredUser | None, JsonResponse | None]:
    """Validate payload, decode images first, and atomically create/reactivate user."""
    if not name or not password or not email:
        return None, JsonResponse({"success": False, "error": "Name, email, and password are required"})

    if not _is_valid_folder_name(name):
        return None, JsonResponse({"success": False, "error": "Name contains invalid characters (/ or \\ are not allowed)"})

    existing_name = (
        RegisteredUser.objects.filter(name__iexact=name, is_deleted=False)
        .exclude(approval_status=RegisteredUser.APPROVAL_REJECTED)
        .first()
    )
    if existing_name:
        if existing_name.approval_status == RegisteredUser.APPROVAL_PENDING:
            return None, JsonResponse({
                "success": False,
                "approval_status": RegisteredUser.APPROVAL_PENDING,
                "error": "A registration request with this name is already awaiting administrator approval.",
            })
        return None, JsonResponse({"success": False, "error": "User with this name already exists"})

    existing_email = (
        RegisteredUser.objects.filter(email__iexact=email, is_deleted=False)
        .exclude(approval_status=RegisteredUser.APPROVAL_REJECTED)
        .first()
    )
    if existing_email:
        if existing_email.approval_status == RegisteredUser.APPROVAL_PENDING:
            return None, JsonResponse({
                "success": False,
                "approval_status": RegisteredUser.APPROVAL_PENDING,
                "error": "A registration request with this email is already awaiting administrator approval.",
            })
        return None, JsonResponse({"success": False, "error": "User with this email already exists"})

    pil_images = _decode_face_images(images)
    if require_images and not pil_images:
        return None, JsonResponse({"success": False, "error": "At least one valid face image is required for registration"})

    with transaction.atomic():
        reusable_user = (
            RegisteredUser.objects.filter(name__iexact=name)
            .filter(Q(is_deleted=True) | Q(approval_status=RegisteredUser.APPROVAL_REJECTED))
            .first()
        )
        if reusable_user:
            reusable_user.name = name
            reusable_user.email = email
            reusable_user.password = password
            reusable_user.account_role = account_role
            reusable_user.dob_display = dob_display
            reusable_user.gender = ""
            reusable_user.approval_status = approval_status
            reusable_user.avatar_type = "registered"
            reusable_user.custom_avatar = ""
            reusable_user.failed_login_attempts = 0
            reusable_user.locked_until = None
            reusable_user.is_deleted = False
            reusable_user.save()
            user = reusable_user
        else:
            user = RegisteredUser.objects.create(
                name=name,
                email=email,
                password=password,
                account_role=account_role,
                dob_display=dob_display,
                approval_status=approval_status,
            )

    _save_face_images_and_reload(user.name, pil_images)
    return user, None


@csrf_exempt
def mobile_register(request: HttpRequest) -> JsonResponse:
    if request.method != "POST":
        return JsonResponse({"error": "POST method required"}, status=405)

    try:
        data = json.loads(request.body)
        name = (data.get("name") or "").strip()
        email = (data.get("email") or "").strip()
        password = (data.get("password") or "").strip()
        images = data.get("images", [])

        user, error_response = _register_user_with_faces(
            name=name,
            email=email,
            password=password,
            images=images,
            require_images=True,
            approval_status=RegisteredUser.APPROVAL_PENDING,
        )
        if error_response is not None:
            return error_response

        return JsonResponse({
            "success": True,
            "approval_status": user.approval_status,
            "message": "Registration request submitted. Sign-in is disabled until an administrator approves your request.",
            "user_id": user.id,
        })
    except Exception as e:
        return JsonResponse({"success": False, "error": str(e)}, status=400)

@csrf_exempt
def mobile_login(request: HttpRequest) -> JsonResponse:
    if request.method != "POST":
        return JsonResponse({"error": "POST method required"}, status=405)
    
    try:
        data = json.loads(request.body)
        email_or_name = (data.get("username") or "").strip()
        password = (data.get("password") or "").strip()

        from .models import AdminAccount, SystemSetting
        system_setting = SystemSetting.objects.first()
        session_timeout = system_setting.session_timeout if system_setting else 60

        # Check Admin Account first (admins can always log in, even in maintenance mode)
        admin = AdminAccount.objects.filter(email__iexact=email_or_name).first()
        if admin and admin.check_password(password):
            return JsonResponse({
                "success": True,
                "user_id": admin.id,
                "name": "Admin",
                "role": "admin",
                "session_timeout": session_timeout,
                "message": "Login successful"
            })
        
        # Check Regular User Account
        user = RegisteredUser.objects.filter(name__iexact=email_or_name, is_deleted=False).first()
        if not user:
            user = RegisteredUser.objects.filter(email__iexact=email_or_name, is_deleted=False).first()
            
        if user:
            # 1. Enforce Maintenance Mode for normal users
            if system_setting and system_setting.maintenance_mode:
                return JsonResponse({
                    "success": False,
                    "error": "The system is currently in Maintenance Mode. Only administrators can log in at this time."
                }, status=403)

            # 2. Enforce Account Lockout (Max Login Attempts)
            if user.locked_until and user.locked_until > timezone.now():
                remaining_secs = int((user.locked_until - timezone.now()).total_seconds())
                remaining_mins = max(1, remaining_secs // 60)
                return JsonResponse({
                    "success": False,
                    "error": f"Account is temporarily locked due to excessive failed attempts. Try again in {remaining_mins} minute(s)."
                }, status=403)

            # 3. Check credentials
            if user.password == password or (not user.password and password == ""):
                # 4. Enforce admin approval before granting sign-in access
                denied_resp = _approval_denied_response(user, action="Sign-in")
                if denied_resp is not None:
                    return denied_resp

                # Reset failed login count on successful login
                user.failed_login_attempts = 0
                user.locked_until = None
                user.save(update_fields=["failed_login_attempts", "locked_until"])
                return JsonResponse({
                    "success": True, 
                    "user_id": user.id, 
                    "name": user.name, 
                    "role": user.account_role,
                    "session_timeout": session_timeout,
                    "message": "Login successful"
                })
            else:
                user.failed_login_attempts += 1
                max_attempts = system_setting.max_login_attempts if system_setting else 5
                if user.failed_login_attempts >= max_attempts:
                    user.locked_until = timezone.now() + timedelta(minutes=15)
                    user.save(update_fields=["failed_login_attempts", "locked_until"])
                    return JsonResponse({
                        "success": False,
                        "error": f"Account locked for 15 minutes due to {max_attempts} failed login attempts."
                    }, status=401)
                else:
                    user.save(update_fields=["failed_login_attempts"])
                    rem = max_attempts - user.failed_login_attempts
                    return JsonResponse({
                        "success": False,
                        "error": f"Invalid password. {rem} attempt(s) remaining."
                    }, status=401)

        return JsonResponse({"success": False, "error": "Invalid credentials"}, status=401)
    except Exception as e:
        return JsonResponse({"success": False, "error": str(e)}, status=400)


@csrf_exempt
def mobile_profile(request: HttpRequest) -> JsonResponse:
    if request.method == "POST":
        try:
            payload = {}
            if request.content_type and "application/json" in request.content_type:
                payload = json.loads(request.body.decode("utf-8") or "{}")
            else:
                payload = request.POST.dict()

            name = payload.get("name") or payload.get("userName") or payload.get("full_name")
            if not name:
                return JsonResponse({"success": False, "error": "name parameter is required"}, status=400)

            user = RegisteredUser.objects.filter(Q(name__iexact=name) | Q(email__iexact=name), is_deleted=False).first()
            if not user:
                return JsonResponse({"success": False, "error": "User not found"}, status=404)

            if "full_name" in payload and payload["full_name"].strip():
                user.name = payload["full_name"].strip()
            if "email" in payload and payload["email"].strip():
                user.email = payload["email"].strip()
            if "phone" in payload:
                user.phone = payload["phone"].strip()
            if "dob" in payload and payload["dob"].strip():
                user.dob_display = payload["dob"].strip()
            if "gender" in payload and payload["gender"].strip():
                user.gender = payload["gender"].strip()
            if "role" in payload and payload["role"].strip():
                user.account_role = payload["role"].strip().lower()

            user.save()
            return JsonResponse({
                "success": True,
                "message": "Profile updated successfully",
                "name": user.name,
                "email": user.email,
                "dob_display": user.dob_display,
                "gender": user.gender,
                "role": user.account_role,
            })
        except Exception as e:
            return JsonResponse({"success": False, "error": str(e)}, status=400)

    if request.method != "GET":
        return JsonResponse({"error": "GET or POST method required"}, status=405)
    
    name = request.GET.get("name")
    user = None
    if name:
        user = RegisteredUser.objects.filter(Q(name__iexact=name) | Q(email__iexact=name), is_deleted=False).first()
    if not user:
        user = RegisteredUser.objects.filter(is_deleted=False).first()

    if not user:
        return JsonResponse({
            "success": True,
            "name": name or "",
            "full_name": name or "",
            "email": "",
            "phone": "",
            "dob_display": "",
            "dob_formatted": "",
            "gender": "Male",
            "role": "",
            "role_label": "",
            "is_face_enrolled": False,
            "avatar_type": "registered",
            "has_custom_avatar": False,
            "created_at": timezone.now().strftime("%Y-%m-%d %H:%M:%S")
        })

    def _format_dob(val: str) -> str:
        raw = (val or "").strip()
        if not raw:
            return ""
        for fmt in ("%Y-%m-%d", "%m/%d/%Y", "%B %d, %Y"):
            try:
                d = datetime.strptime(raw, fmt).date()
                return d.strftime("%B %d, %Y").replace(" 0", " ")
            except Exception:
                continue
        return raw

    formatted_dob = _format_dob(user.dob_display)

    # Check if face is enrolled in media folder
    media_path = os.path.join(settings.BASE_DIR, "media", user.name)
    has_face = False
    if os.path.exists(media_path):
        imgs = [f for f in os.listdir(media_path) if f.lower().endswith((".jpg", ".jpeg", ".png"))]
        has_face = len(imgs) > 0
    else:
        # Default active if user exists in database
        has_face = True
        
    return JsonResponse({
        "success": True,
        "name": user.name,
        "full_name": user.name,
        "email": user.email or "",
        "phone": user.phone or "",
        "dob_display": user.dob_display or "",
        "dob_formatted": formatted_dob or "",
        "gender": user.gender or "Male",
        "role": user.account_role or "",
        "role_label": user.account_role.capitalize() if user.account_role else "",
        "is_face_enrolled": has_face,
        "avatar_type": getattr(user, "avatar_type", "registered"),
        "has_custom_avatar": bool(getattr(user, "custom_avatar", "")),
        "created_at": user.created_at.strftime("%Y-%m-%d %H:%M:%S")
    })


@csrf_exempt
def mobile_dashboard(request: HttpRequest) -> JsonResponse:
    if request.method != "GET":
        return JsonResponse({"error": "GET method required"}, status=405)
        
    name = request.GET.get("name")
    if not name:
        return JsonResponse({"error": "name parameter is required"}, status=400)
    
    # Resolve active user
    user = RegisteredUser.objects.filter(Q(name__iexact=name) | Q(email__iexact=name), is_deleted=False).first()
    user_name = user.name if user else name
    
    today = timezone.localdate()
    
    # Parse requested month and year for calendar (or default to current)
    try:
        cal_year = int(request.GET.get("year", today.year))
        cal_month = int(request.GET.get("month", today.month))
    except (ValueError, TypeError):
        cal_year = today.year
        cal_month = today.month

    # 1. Weekly Hours & Goal calculation (Monday to Sunday)
    week_start = today - timedelta(days=today.weekday())
    week_end = week_start + timedelta(days=6)
    week_records = AttendanceRecord.objects.filter(
        name__iexact=user_name,
        date__gte=week_start,
        date__lte=week_end,
        status=AttendanceRecord.STATUS_PRESENT
    )
    
    total_week_seconds = 0
    for r in week_records:
        if r.time and r.check_out_time:
            start_dt = datetime.combine(r.date, r.time)
            end_dt = datetime.combine(r.date, r.check_out_time)
            if end_dt < start_dt:
                end_dt += timedelta(days=1)
            total_week_seconds += max(0, int((end_dt - start_dt).total_seconds()))
        elif r.time and r.date == today:
            now_time = timezone.localtime(timezone.now()).time()
            start_dt = datetime.combine(r.date, r.time)
            now_dt = datetime.combine(r.date, now_time)
            if now_dt > start_dt:
                total_week_seconds += max(0, int((now_dt - start_dt).total_seconds()))

    weekly_hours_val = round(total_week_seconds / 3600.0, 1)
    weekly_goal_hours = 40.0
    goal_progress_pct = int(round(min(100.0, (weekly_hours_val / weekly_goal_hours) * 100.0))) if weekly_goal_hours > 0 else 0
    hours_left = max(0.0, round(weekly_goal_hours - weekly_hours_val, 1))
    
    # 2. Calendar present days for requested month/year
    month_records = AttendanceRecord.objects.filter(
        name__iexact=user_name,
        date__year=cal_year,
        date__month=cal_month,
        status=AttendanceRecord.STATUS_PRESENT
    )
    present_days_in_month = sorted(list(set(r.date.day for r in month_records if r.date)))
    all_present_dates = sorted(list(set(r.date.strftime("%Y-%m-%d") for r in AttendanceRecord.objects.filter(name__iexact=user_name, status=AttendanceRecord.STATUS_PRESENT))))

    # 3. Today's status & last records
    today_record = AttendanceRecord.objects.filter(name__iexact=user_name, date=today).first()
    recent_records = AttendanceRecord.objects.filter(name__iexact=user_name).order_by("-date", "-time")[:10]
    
    history = []
    for r in recent_records:
        history.append({
            "id": r.id,
            "date": r.date.strftime("%Y-%m-%d"),
            "date_display": r.date.strftime("%A, %b %d"),
            "check_in": r.time.strftime("%I:%M %p") if r.time else None,
            "check_out": r.check_out_time.strftime("%I:%M %p") if r.check_out_time else None,
            "status": r.status,
            "geofence": r.geofence or "Main Office",
            "latitude": r.latitude,
            "longitude": r.longitude,
        })

    # 4. Geofence Site Setting
    geo = GeofenceSetting.objects.first()
    geofence_info = {
        "name": geo.name if geo else "Guwahati Central Hub",
        "latitude": geo.latitude if geo else 26.11807,
        "longitude": geo.longitude if geo else 91.81362,
        "radius": geo.radius if geo else 100.0,
    }

    return JsonResponse({
        "success": True,
        "name": user_name,
        "role": user.account_role if user else "Employee",
        "today_date": today.strftime("%Y-%m-%d"),
        "today_day": today.day,
        "today_month": today.month,
        "today_year": today.year,
        "cal_month": cal_month,
        "cal_year": cal_year,
        "weekly_hours": weekly_hours_val,
        "weekly_hours_text": f"{weekly_hours_val:.1f} Hrs",
        "weekly_goal_hours": weekly_goal_hours,
        "goal_progress_pct": goal_progress_pct,
        "hours_left": hours_left,
        "hours_left_text": f"{hours_left:.1f} hours left to reach your weekly goal.",
        "present_days": present_days_in_month,
        "all_present_dates": all_present_dates,
        "geofence": geofence_info,
        "today_status": {
            "checked_in": today_record is not None and today_record.time is not None,
            "check_in_time": today_record.time.strftime("%I:%M %p") if today_record and today_record.time else None,
            "checked_out": today_record is not None and today_record.check_out_time is not None,
            "check_out_time": today_record.check_out_time.strftime("%I:%M %p") if today_record and today_record.check_out_time else None,
            "status": today_record.status if today_record else "absent",
            "latitude": today_record.latitude if today_record else None,
            "longitude": today_record.longitude if today_record else None,
        },
        "history": history
    })

@csrf_exempt
def mobile_checkin(request: HttpRequest) -> JsonResponse:
    if request.method != "POST":
        return JsonResponse({"error": "POST method required"}, status=405)
        
    try:
        data = json.loads(request.body)
        name = data.get("name")
        lat = data.get("latitude")
        lon = data.get("longitude")
        
        if not name:
            return JsonResponse({"success": False, "error": "Name is required"})

        from .models import SystemSetting
        system_setting = SystemSetting.objects.first()
        if system_setting and system_setting.maintenance_mode:
            return JsonResponse({
                "success": False,
                "error": "The system is currently in Maintenance Mode. Attendance check-in is temporarily paused."
            }, status=403)

        user_obj = RegisteredUser.objects.filter(name__iexact=name, is_deleted=False).first()
        if user_obj:
            denied_resp = _approval_denied_response(user_obj, action="Attendance")
            if denied_resp is not None:
                return denied_resp
            
        today = timezone.localdate()
        now = timezone.localtime(timezone.now()).time()
        
        record, created = AttendanceRecord.objects.get_or_create(
            name=name,
            date=today,
            defaults={"time": now, "status": AttendanceRecord.STATUS_PRESENT, "latitude": lat, "longitude": lon}
        )
        
        if not created:
            if record.time is None:
                record.time = now
                record.latitude = lat
                record.longitude = lon
                record.save()
            else:
                return JsonResponse({"success": False, "error": "Already checked in today"})
                
        return JsonResponse({
            "success": True, 
            "message": "Checked in successfully",
            "time": now.strftime("%H:%M:%S")
        })
    except Exception as e:
        return JsonResponse({"success": False, "error": str(e)}, status=400)


@csrf_exempt
def mobile_checkout(request: HttpRequest) -> JsonResponse:
    if request.method != "POST":
        return JsonResponse({"error": "POST method required"}, status=405)
        
    try:
        data = json.loads(request.body)
        name = data.get("name")
        lat = data.get("latitude")
        lon = data.get("longitude")
        
        if not name:
            return JsonResponse({"success": False, "error": "Name is required"})

        from .models import SystemSetting
        system_setting = SystemSetting.objects.first()
        if system_setting and system_setting.maintenance_mode:
            return JsonResponse({
                "success": False,
                "error": "The system is currently in Maintenance Mode. Attendance check-out is temporarily paused."
            }, status=403)

        user_obj = RegisteredUser.objects.filter(name__iexact=name, is_deleted=False).first()
        if user_obj:
            denied_resp = _approval_denied_response(user_obj, action="Attendance")
            if denied_resp is not None:
                return denied_resp
            
        today = timezone.localdate()
        now = timezone.localtime(timezone.now()).time()
        
        record = AttendanceRecord.objects.filter(name=name, date=today).first()
        if not record:
            return JsonResponse({"success": False, "error": "No check-in record found for today"})
            
        if record.check_out_time:
            return JsonResponse({"success": False, "error": "Already checked out today"})
            
        record.check_out_time = now
        record.save()
                
        return JsonResponse({
            "success": True, 
            "message": "Checked out successfully",
            "time": now.strftime("%H:%M:%S")
        })
    except Exception as e:
        return JsonResponse({"success": False, "error": str(e)}, status=400)


@csrf_exempt
def mobile_analytics(request: HttpRequest) -> JsonResponse:
    if request.method != "GET":
        return JsonResponse({"error": "GET method required"}, status=405)
        
    name = request.GET.get("name")
    if not name:
        return JsonResponse({"error": "name parameter is required"}, status=400)
    
    # Resolve active user by name or email
    user = RegisteredUser.objects.filter(Q(name__iexact=name) | Q(email__iexact=name), is_deleted=False).first()
    user_name = user.name if user else name
    
    month_param = request.GET.get("month", "").strip() # e.g. "2026-05" or "May 2026" or "all"
    
    # Query all records for user
    all_user_records = AttendanceRecord.objects.filter(name__iexact=user_name).order_by("-date", "-time")
    
    # Find all available months and years with user data
    all_dates = [d for d in all_user_records.values_list("date", flat=True) if d]
    unique_months_map = {} # "YYYY-MM" -> "Month YYYY"
    month_counts = {}
    years_set = set()
    for d in all_dates:
        k = d.strftime("%Y-%m")
        label = d.strftime("%B %Y")
        unique_months_map[k] = label
        month_counts[k] = month_counts.get(k, 0) + 1
        years_set.add(d.year)
    
    current_year = timezone.localdate().year
    years_set.add(current_year)
    available_years_list = sorted(list(years_set), reverse=True)
                
    available_months_list = [
        {"key": k, "label": unique_months_map[k], "count": month_counts.get(k, 0)} 
        for k in sorted(unique_months_map.keys(), reverse=True)
    ]
    
    # Apply month filtering if requested
    records_query = all_user_records
    selected_month_label = "All Records"
    
    if month_param and month_param.lower() not in ["all", "all records", "all months"]:
        # Check if "YYYY-MM"
        if "-" in month_param and len(month_param.split("-")) == 2:
            try:
                y, m = map(int, month_param.split("-"))
                records_query = records_query.filter(date__year=y, date__month=m)
                selected_month_label = date(y, m, 1).strftime("%B %Y")
            except Exception:
                pass
        else:
            # Check if matching label in unique_months_map
            matched_key = None
            for k, label in unique_months_map.items():
                if label.lower() == month_param.lower():
                    matched_key = k
                    selected_month_label = label
                    break
            if matched_key:
                y, m = map(int, matched_key.split("-"))
                records_query = records_query.filter(date__year=y, date__month=m)
    elif month_param.lower() in ["all", "all records", "all months"]:
        records_query = all_user_records
        selected_month_label = "All Records"
    elif available_months_list:
        # Default to latest active month
        latest_month = available_months_list[0]
        y, m = map(int, latest_month["key"].split("-"))
        records_query = records_query.filter(date__year=y, date__month=m)
        selected_month_label = latest_month["label"]

    records = list(records_query)
    
    # Calculate exact statistics
    total_seconds = 0
    total_arrivals = 0
    total_arrival_minutes = 0
    
    # Cutoff time for on-time arrivals
    ON_TIME_CUTOFF = dtime(9, 15)
    
    history = []
    for r in records:
        check_in_str = r.time.strftime("%I:%M %p") if r.time else "--:--"
        check_out_str = r.check_out_time.strftime("%I:%M %p") if r.check_out_time else "--:--"
        
        # Calculate real duration
        duration_str = "--"
        if r.time and r.check_out_time:
            dt1 = datetime.combine(r.date, r.time)
            dt2 = datetime.combine(r.date, r.check_out_time)
            diff_secs = max(0, int((dt2 - dt1).total_seconds()))
            total_seconds += diff_secs
            hrs = diff_secs // 3600
            mins = (diff_secs % 3600) // 60
            secs = diff_secs % 60
            if hrs > 0:
                duration_str = f"{hrs}h {mins}m"
            elif mins > 0:
                duration_str = f"{mins}m"
            else:
                duration_str = f"{secs}s"
        elif r.time and r.date == timezone.localdate():
            duration_str = "Active"
            
        if r.time:
            total_arrivals += 1
            total_arrival_minutes += r.time.hour * 60 + r.time.minute
            
        # Punctuality calculation
        if r.status == AttendanceRecord.STATUS_OUT_OF_RADIUS:
            status_badge = "OUT OF RADIUS"
            is_on_time = False
        elif r.time:
            if r.time <= ON_TIME_CUTOFF:
                status_badge = "ON TIME"
                is_on_time = True
            else:
                status_badge = "LATE"
                is_on_time = False
        else:
            status_badge = "ABSENT"
            is_on_time = False
        
        weekday_name = r.date.strftime("%A")
        month_abbr = r.date.strftime("%b")
        day_num = r.date.day
        date_formatted = f"{weekday_name}, {month_abbr} {day_num}"
        
        shift_label = "Regular Shift"
        if r.geofence and "Remote" in r.geofence:
            shift_label = "Remote Day"
        elif r.geofence:
            shift_label = r.geofence
            
        history.append({
            "id": r.id,
            "date": r.date.strftime("%Y-%m-%d"),
            "date_display": date_formatted,
            "month_year": r.date.strftime("%B %Y"),
            "shift": shift_label,
            "check_in": check_in_str,
            "check_out": check_out_str,
            "duration": duration_str,
            "is_on_time": is_on_time,
            "status": status_badge,
            "geofence": r.geofence or "Main Office",
        })
        
    # Format total hours accurately
    total_hours_num = round(total_seconds / 3600.0, 1)
    if total_hours_num == 0 and total_seconds > 0:
        total_hours_str = f"{(total_seconds / 3600.0):.2f}"
    else:
        total_hours_str = f"{total_hours_num}"
        
    total_hours_progress = min(1.0, max(0.05, total_seconds / (40.0 * 3600.0))) if total_seconds > 0 else 0.0
    
    # Calculate real Average Start Time
    if total_arrivals > 0:
        avg_mins = int(total_arrival_minutes / total_arrivals)
        h = avg_mins // 60
        m = avg_mins % 60
        period = "am" if h < 12 else "pm"
        display_h = h if 1 <= h <= 12 else (h - 12 if h > 12 else 12)
        avg_start_str = f"{display_h:02d}:{m:02d}"
        avg_start_period = period
        avg_on_time = (h < 9) or (h == 9 and m <= 15)
    else:
        avg_start_str = "--:--"
        avg_start_period = ""
        avg_on_time = True

    return JsonResponse({
        "success": True,
        "name": user_name,
        "selected_month": selected_month_label,
        "total_hours": total_hours_str,
        "total_hours_progress": total_hours_progress,
        "avg_start": avg_start_str,
        "avg_start_period": avg_start_period,
        "avg_is_on_time": avg_on_time,
        "available_months": available_months_list,
        "available_years": available_years_list,
        "records": history,
    })

def _enforce_data_retention_cleanup():
    """Delete attendance records older than retention_days configured by admin."""
    try:
        from .models import SystemSetting, AttendanceRecord
        setting = SystemSetting.objects.first()
        if setting and setting.retention_days and setting.retention_days > 0:
            cutoff = timezone.localdate() - timedelta(days=setting.retention_days)
            deleted_count, _ = AttendanceRecord.objects.filter(date__lt=cutoff).delete()
            if deleted_count > 0:
                print(f"[DATA RETENTION] Cleaned up {deleted_count} expired records prior to {cutoff}")
    except Exception as e:
        print(f"[DATA RETENTION] Cleanup error: {e}")


@csrf_exempt
def mobile_admin_dashboard(request: HttpRequest) -> JsonResponse:
    if request.method != "GET":
        return JsonResponse({"error": "GET method required"}, status=405)
    
    # Run automatic data retention cleanup
    _enforce_data_retention_cleanup()
    
    date_str = request.GET.get("date")
    if date_str:
        try:
            target_date = datetime.strptime(date_str, "%Y-%m-%d").date()
        except ValueError:
            target_date = timezone.localdate()
    else:
        target_date = timezone.localdate()
    
    # Total approved students
    approved_users = RegisteredUser.objects.filter(
        is_deleted=False,
        approval_status=RegisteredUser.APPROVAL_APPROVED,
    )
    total_students = approved_users.count()
    
    # New approved students registered on target date
    new_today = approved_users.filter(created_at__date=target_date).count()
    pending_approvals = RegisteredUser.objects.filter(
        is_deleted=False,
        approval_status=RegisteredUser.APPROVAL_PENDING,
    ).count()

    # Geofence site name
    from .models import GeofenceSetting, SystemSetting
    geo_setting = GeofenceSetting.objects.first()
    campus_name = geo_setting.name if geo_setting and geo_setting.name else "Main Campus"

    # Today's records
    today_records = AttendanceRecord.objects.filter(date=target_date)
    present_today = today_records.filter(time__isnull=False).values('name').distinct().count()
    
    attendance_percentage = 0.0
    if total_students > 0:
        attendance_percentage = round((present_today / total_students) * 100, 1)
        
    # Late arrivals
    ON_TIME_CUTOFF = dtime(9, 15)
    late_arrivals = today_records.filter(time__gt=ON_TIME_CUTOFF).count()
    
    # Active now (checked in, not checked out)
    active_now = today_records.filter(time__isnull=False, check_out_time__isnull=True).count()

    # Peak Activity Hour calculation
    hourly_distribution = {}
    total_session_seconds = 0
    completed_sessions = 0

    for r in today_records:
        if r.time:
            h = r.time.hour
            hourly_distribution[h] = hourly_distribution.get(h, 0) + 1
        if r.time and r.check_out_time:
            s_dt = datetime.combine(r.date, r.time)
            e_dt = datetime.combine(r.date, r.check_out_time)
            if e_dt < s_dt:
                e_dt += timedelta(days=1)
            dur = (e_dt - s_dt).total_seconds()
            if dur > 0:
                total_session_seconds += dur
                completed_sessions += 1

    if hourly_distribution:
        peak_h = max(hourly_distribution, key=hourly_distribution.get)
        period = "AM" if peak_h < 12 else "PM"
        disp_h = peak_h if 1 <= peak_h <= 12 else (peak_h - 12 if peak_h > 12 else 12)
        peak_activity = f"{disp_h:02d}:00 {period}"
    else:
        peak_activity = "09:00 AM"

    # Average Session Duration
    if completed_sessions > 0:
        avg_secs = int(total_session_seconds / completed_sessions)
        avg_h = avg_secs // 3600
        avg_m = (avg_secs % 3600) // 60
        avg_session = f"{avg_h}h {avg_m}m"
    else:
        avg_session = "0h 0m"
    
    # Recent logs for the selected date
    recent_records = today_records.filter(time__isnull=False).order_by('-time')
    logs = []
    for r in recent_records:
        if r.status == AttendanceRecord.STATUS_OUT_OF_RADIUS:
            status_text = "Out of Radius"
            status_color = "orange"
        elif r.time:
            if r.time <= ON_TIME_CUTOFF:
                status_text = "On Time"
                status_color = "green"
            else:
                status_text = "Late"
                status_color = "red"
        else:
            status_text = "Absent"
            status_color = "gray"

        logs.append({
            "name": r.name,
            "time": r.time.strftime("%I:%M %p") if r.time else "",
            "check_out": r.check_out_time.strftime("%I:%M %p") if r.check_out_time else "",
            "status_text": status_text,
            "status_color": status_color,
            "avatar": f"/api/mobile/user/avatar/?name={urllib.parse.quote(r.name)}"
        })
        
    return JsonResponse({
        "success": True,
        "total_students": total_students,
        "new_today": new_today,
        "pending_approvals": pending_approvals,
        "campus_name": campus_name,
        "peak_activity": peak_activity,
        "avg_session": avg_session,
        "attendance_percentage": attendance_percentage,
        "late_arrivals": late_arrivals,
        "active_now": active_now,
        "recent_logs": logs,
        "date_display": target_date.strftime("%b %d, %Y")
    })

@csrf_exempt
def mobile_admin_geofence_get(request: HttpRequest) -> JsonResponse:
    if request.method != "GET":
        return JsonResponse({"error": "GET method required"}, status=405)
    
    setting = GeofenceSetting.objects.first()
    if not setting:
        # Create default if missing
        setting = GeofenceSetting.objects.create()
        
    return JsonResponse({
        "success": True,
        "name": setting.name or "Main Campus",
        "latitude": setting.latitude,
        "longitude": setting.longitude,
        "radius": setting.radius,
        "verification_method": setting.verification_method,
        "block_mock_locations": setting.block_mock_locations,
    })

@csrf_exempt
def mobile_admin_geofence_update(request: HttpRequest) -> JsonResponse:
    if request.method != "POST":
        return JsonResponse({"error": "POST method required"}, status=405)
    
    try:
        data = json.loads(request.body)
        setting = GeofenceSetting.objects.first()
        if not setting:
            setting = GeofenceSetting()
            
        if 'name' in data and str(data['name']).strip():
            setting.name = str(data['name']).strip()
        if 'latitude' in data:
            setting.latitude = float(data['latitude'])
        if 'longitude' in data:
            setting.longitude = float(data['longitude'])
        if 'radius' in data:
            setting.radius = float(data['radius'])
        if 'verification_method' in data:
            setting.verification_method = str(data['verification_method'])
        if 'block_mock_locations' in data:
            setting.block_mock_locations = bool(data['block_mock_locations'])
            
        setting.save()
        
        return JsonResponse({
            "success": True,
            "message": "Geofence settings updated successfully"
        })
    except Exception as e:
        return JsonResponse({"success": False, "error": str(e)}, status=400)

@csrf_exempt
def mobile_admin_students(request: HttpRequest) -> JsonResponse:
    if request.method == "GET":
        try:
            approval_rank = {
                RegisteredUser.APPROVAL_PENDING: 0,
                RegisteredUser.APPROVAL_APPROVED: 1,
                RegisteredUser.APPROVAL_REJECTED: 2,
            }
            users = sorted(
                RegisteredUser.objects.filter(is_deleted=False),
                key=lambda u: (approval_rank.get(u.approval_status, 1), (u.name or "").lower()),
            )
            today = timezone.localdate()
            records_by_name = {
                rec.name: rec for rec in AttendanceRecord.objects.filter(date=today)
            }
            base_dir = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

            pending_count = 0
            rejected_count = 0
            approved_count = 0
            checked_in_count = 0
            on_leave_count = 0
            
            student_list = []
            for user in users:
                if user.approval_status == RegisteredUser.APPROVAL_PENDING:
                    status = "Pending Approval"
                    pending_count += 1
                elif user.approval_status == RegisteredUser.APPROVAL_REJECTED:
                    status = "Rejected"
                    rejected_count += 1
                else:
                    approved_count += 1
                    record = records_by_name.get(user.name)
                    if record:
                        if record.check_out_time:
                            status = "Checked-out"
                        else:
                            status = "Checked-in"
                            checked_in_count += 1
                    else:
                        status = "On Leave"
                        on_leave_count += 1
                
                # Check biometrics - count images in registered_faces or media
                user_media_dir = os.path.join(base_dir, "media", user.name)
                user_reg_dir = os.path.join(base_dir, "registered_faces", user.name)
                has_faces = False
                for fdir in [user_media_dir, user_reg_dir]:
                    if os.path.isdir(fdir) and any(f.lower().endswith((".jpg", ".jpeg", ".png")) for f in os.listdir(fdir)):
                        has_faces = True
                        break
                bio_status = "Verified" if has_faces else "Pending"
                
                student_list.append({
                    "id": user.id,
                    "name": user.name,
                    "email": user.email,
                    "password": user.password,
                    "phone": user.phone,
                    "dob": user.dob_display,
                    "gender": user.gender,
                    "account_role": user.account_role,
                    "approval_status": user.approval_status,
                    "status": status,
                    "bio_status": bio_status,
                    "avatar": f"/api/mobile/user/avatar/?name={urllib.parse.quote(user.name)}",
                    "created_at": user.created_at.strftime("%b %d, %Y") if user.created_at else "Unknown",
                })
                
            return JsonResponse({
                "success": True,
                "total_active": approved_count,
                "approved_count": approved_count,
                "pending_count": pending_count,
                "rejected_count": rejected_count,
                "checked_in_count": checked_in_count,
                "on_leave_count": on_leave_count,
                "students": student_list
            })
        except Exception as e:
            return JsonResponse({"success": False, "error": str(e)}, status=400)
            
    elif request.method == "POST":
        # Add new student (manual enrollment)
        try:
            data = json.loads(request.body)
            name = (data.get("name") or "").strip()
            email = (data.get("email") or "").strip()
            password = (data.get("password") or "").strip()
            images = data.get("images", [])

            user, error_response = _register_user_with_faces(
                name=name,
                email=email,
                password=password,
                images=images,
                account_role=data.get("role", ""),
                dob_display=data.get("dob", ""),
                require_images=False,
            )
            if error_response is not None:
                return error_response

            return JsonResponse({"success": True, "message": "Student created successfully", "user_id": user.id})
        except Exception as e:
            return JsonResponse({"success": False, "error": str(e)}, status=400)
            
    return JsonResponse({"error": "Method not allowed"}, status=405)

@csrf_exempt
def mobile_admin_student_delete(request: HttpRequest, user_id: int) -> JsonResponse:
    if request.method != "POST":
        return JsonResponse({"error": "POST method required"}, status=405)
    try:
        user = RegisteredUser.objects.get(id=user_id)
        user.is_deleted = True
        user.save()
        return JsonResponse({"success": True, "message": "Student deleted successfully"})
    except RegisteredUser.DoesNotExist:
        return JsonResponse({"success": False, "error": "User not found"}, status=404)
    except Exception as e:
        return JsonResponse({"success": False, "error": str(e)}, status=400)


def _update_student_approval(request: HttpRequest, user_id: int, new_status: str) -> JsonResponse:
    if request.method != "POST":
        return JsonResponse({"error": "POST method required"}, status=405)
    try:
        user = RegisteredUser.objects.get(id=user_id)
        user.approval_status = new_status
        user.is_deleted = False
        if new_status == RegisteredUser.APPROVAL_APPROVED:
            user.failed_login_attempts = 0
            user.locked_until = None
        user.save()
        try:
            from . import face_system
            if face_system._system is not None:
                face_system.get_system().load_database()
        except Exception as reload_err:
            print(f"[APPROVAL RELOAD] Warning: {reload_err}")
        message = (
            f"{user.name} has been approved and can now sign in."
            if new_status == RegisteredUser.APPROVAL_APPROVED
            else f"{user.name}'s registration request has been rejected."
        )
        return JsonResponse({
            "success": True,
            "approval_status": user.approval_status,
            "message": message,
        })
    except RegisteredUser.DoesNotExist:
        return JsonResponse({"success": False, "error": "User not found"}, status=404)
    except Exception as e:
        return JsonResponse({"success": False, "error": str(e)}, status=400)


@csrf_exempt
def mobile_admin_student_approve(request: HttpRequest, user_id: int) -> JsonResponse:
    return _update_student_approval(request, user_id, RegisteredUser.APPROVAL_APPROVED)


@csrf_exempt
def mobile_admin_student_reject(request: HttpRequest, user_id: int) -> JsonResponse:
    return _update_student_approval(request, user_id, RegisteredUser.APPROVAL_REJECTED)

@csrf_exempt
def mobile_admin_student_update(request: HttpRequest, user_id: int) -> JsonResponse:
    if request.method != "POST":
        return JsonResponse({"error": "POST method required"}, status=405)
    try:
        user = RegisteredUser.objects.get(id=user_id)
        data = json.loads(request.body)
        
        name = data.get("name", "").strip()
        email = data.get("email", "").strip()
        role = data.get("role")
        dob = data.get("dob")
        gender = data.get("gender")
        phone = data.get("phone")
        
        if name:
            # Check if name is taken by another user
            if RegisteredUser.objects.filter(name__iexact=name).exclude(id=user_id).exists():
                return JsonResponse({"success": False, "error": "Name already in use"})
            
            # If name is changed, rename the biometrics folders
            if name != user.name:
                old_name = user.name
                user.name = name
                base_dir = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
                old_reg = os.path.join(base_dir, "registered_faces", old_name)
                new_reg = os.path.join(base_dir, "registered_faces", name)
                old_med = os.path.join(base_dir, "media", old_name)
                new_med = os.path.join(base_dir, "media", name)
                import shutil
                if os.path.exists(old_reg):
                    try:
                        shutil.move(old_reg, new_reg)
                    except Exception as e:
                        print(f"Failed to rename reg folder: {e}")
                if os.path.exists(old_med):
                    try:
                        shutil.move(old_med, new_med)
                    except Exception as e:
                        print(f"Failed to rename media folder: {e}")
            
        if email:
            if RegisteredUser.objects.filter(email__iexact=email).exclude(id=user_id).exists():
                return JsonResponse({"success": False, "error": "Email already in use"})
            user.email = email
            
        if role is not None:
            user.account_role = str(role).strip()
        if dob is not None:
            user.dob_display = str(dob).strip()
        if gender is not None:
            user.gender = str(gender).strip()
        if phone is not None:
            user.phone = str(phone).strip()

        user.save()
        return JsonResponse({"success": True, "message": "Student updated successfully"})
    except RegisteredUser.DoesNotExist:
        return JsonResponse({"success": False, "error": "User not found"}, status=404)
    except Exception as e:
        return JsonResponse({"success": False, "error": str(e)}, status=400)


@csrf_exempt
def mobile_admin_students_import(request: HttpRequest) -> JsonResponse:
    if request.method != 'POST':
        return JsonResponse({'error': 'POST method required'}, status=405)
    
    try:
        data = json.loads(request.body)
        students = data if isinstance(data, list) else data.get('students', [])
        
        imported_count = 0
        errors = []
        
        for student_data in students:
            name = (student_data.get('name') or '').strip()
            email = (student_data.get('email') or '').strip()
            password = (student_data.get('password') or '').strip()
            images = student_data.get('images', [])
            
            if not name or not email or not password:
                errors.append(f'Missing data for {name or email or "unknown"}')
                continue

            _, err_resp = _register_user_with_faces(
                name=name,
                email=email,
                password=password,
                images=images,
                account_role='employee',
                require_images=False,
                approval_status=RegisteredUser.APPROVAL_APPROVED,
            )
            if err_resp is not None:
                try:
                    err_body = json.loads(err_resp.content.decode('utf-8'))
                    errors.append(err_body.get('error') or f'Failed to import {name}')
                except Exception:
                    errors.append(f'Failed to import {name}')
                continue
            
            imported_count += 1
            
        return JsonResponse({
            'success': True, 
            'message': f'Successfully imported {imported_count} students.',
            'errors': errors
        })
    except Exception as e:
        return JsonResponse({'success': False, 'error': str(e)}, status=400)


@csrf_exempt
def mobile_settings_get(request: HttpRequest) -> JsonResponse:
    """Fetch user settings, notification preferences, sound list, and admin reminder configs."""
    try:
        user_name = request.GET.get('name') or ''
        user = None
        if user_name:
            user = RegisteredUser.objects.filter(Q(name__iexact=user_name) | Q(email__iexact=user_name), is_deleted=False).first()
        if not user:
            user = RegisteredUser.objects.filter(is_deleted=False).first()
            
        email = user.email if (user and user.email) else ""
        
        system_setting = SystemSetting.objects.first()
        if not system_setting:
            system_setting = SystemSetting.objects.create(
                reminder_time="08:30",
                reminder_interval="Daily Reminders",
                enable_reminder_sound=True
            )
            
        # Load sounds from the database (ReminderSound model)
        from .models import ReminderSound
        import re
        def _natural_key(name: str):
            m = re.search(r"(\d+)", name)
            return int(m.group(1)) if m else 0

        sound_labels = {
            "Sound 1.wav": "Sound 1 (Standard Chime)",
            "Sound 2.wav": "Sound 2 (Soft Bell)",
            "Sound 3.wav": "Sound 3 (Gentle Chime)",
            "Sound 4.wav": "Sound 4 (Digital Pulse)",
            "Sound 5.wav": "Sound 5 (Marimba Tone)",
            "Sound 6.wav": "Sound 6 (Clear Ping)",
            "Sound 7.wav": "Sound 7 (Echo Ding)",
            "Sound 8.wav": "Sound 8 (Harp Melody)",
            "Sound 9.wav": "Sound 9 (Classic Bell)",
            "Sound 10.wav": "Sound 10 (Modern Alert)",
        }

        db_sounds = list(ReminderSound.objects.all())
        sound_list = []
        if db_sounds:
            db_sounds.sort(key=lambda s: _natural_key(s.name))
            for s in db_sounds:
                file_name = s.name
                label = sound_labels.get(file_name, file_name.replace(".wav", "").replace(".mp3", ""))
                url = s.file.url if s.file else f"/media/{file_name}"
                sound_list.append({
                    "id": s.id,
                    "file": file_name,
                    "label": label,
                    "url": url
                })
        else:
            # Fallback to scanning sounds in notification sounds directory
            sound_dir = os.path.join(os.path.dirname(os.path.dirname(__file__)), "notification sounds")
            if os.path.isdir(sound_dir):
                raw_files = [f for f in os.listdir(sound_dir) if f.lower().endswith((".wav", ".mp3", ".ogg"))]
                raw_files.sort(key=_natural_key)
                for sf in raw_files:
                    label = sound_labels.get(sf, sf.replace(".wav", "").replace(".mp3", ""))
                    sound_list.append({
                        "file": sf,
                        "label": label,
                        "url": f"/static/{sf}"
                    })

        if not sound_list:
            sound_list = [
                {"file": "Sound 1.wav", "label": "Sound 1 (Standard Chime)", "url": "/media/Sound%201.wav"},
                {"file": "Sound 2.wav", "label": "Sound 2 (Soft Bell)", "url": "/media/Sound%202.wav"},
                {"file": "Sound 3.wav", "label": "Sound 3 (Gentle Chime)", "url": "/media/Sound%203.wav"},
            ]
            
        reminder_time_str = system_setting.reminder_time.strftime("%H:%M") if system_setting.reminder_time else "08:30"
        try:
            r_dt = datetime.strptime(reminder_time_str, "%H:%M")
            reminder_time_display = r_dt.strftime("%I:%M %p")
        except Exception:
            reminder_time_display = reminder_time_str

        return JsonResponse({
            "success": True,
            "attendance_alert": user.attendance_alert if user else True,
            "reminder_time": reminder_time_str,
            "reminder_time_display": reminder_time_display,
            "reminder_interval": system_setting.reminder_interval or "Daily Reminders",
            "selected_sound": user.selected_sound if user else "Sound 1 (Standard Chime)",
            "sounds": sound_list,
            "email": email,
            "theme": user.theme if user else "light",
            "full_name": user.name if user else user_name,
        })
    except Exception as e:
        return JsonResponse({"success": False, "error": str(e)}, status=500)


@csrf_exempt
def mobile_settings_update(request: HttpRequest) -> JsonResponse:
    """Save user notification preferences, sound selection, and appearance."""
    if request.method != "POST":
        return JsonResponse({"error": "POST method required"}, status=405)
    try:
        data = json.loads(request.body.decode("utf-8") or "{}")
        
        user_name = data.get("name") or ""
        user = None
        if user_name:
            user = RegisteredUser.objects.filter(Q(name__iexact=user_name) | Q(email__iexact=user_name), is_deleted=False).first()
        if not user:
            user = RegisteredUser.objects.filter(is_deleted=False).first()

        if user:
            if "attendance_alert" in data:
                user.attendance_alert = bool(data["attendance_alert"])
            if "selected_sound" in data and data["selected_sound"]:
                user.selected_sound = str(data["selected_sound"]).strip()
            if "theme" in data and data["theme"]:
                user.theme = str(data["theme"]).strip()
            if "email" in data and data["email"].strip():
                user.email = data["email"].strip()
            user.save()
                
        return JsonResponse({
            "success": True,
            "message": "Preferences saved successfully",
            "updated": data
        })
    except Exception as e:
        return JsonResponse({"success": False, "error": str(e)}, status=400)


# In-memory verification code store: { username_lower: { "code": str, "new_email": str, "expires": float } }
import time as pytime
import random
_EMAIL_VERIFICATION_CACHE = {}

@csrf_exempt
def mobile_request_email_change(request: HttpRequest) -> JsonResponse:
    """Validate existing email and send verification confirmation code to the new email."""
    if request.method != "POST":
        return JsonResponse({"error": "POST method required"}, status=405)
    try:
        data = json.loads(request.body.decode("utf-8") or "{}")
        name = (data.get("name") or "").strip()
        current_email = (data.get("current_email") or "").strip().lower()
        new_email = (data.get("new_email") or "").strip().lower()

        if not name or not current_email or not new_email:
            return JsonResponse({"success": False, "error": "Name, current email, and new email are required."}, status=400)

        # 1. Verify user exists
        user = RegisteredUser.objects.filter(Q(name__iexact=name) | Q(email__iexact=name), is_deleted=False).first()
        if not user:
            # Fallback to first active user if in development demo
            user = RegisteredUser.objects.filter(is_deleted=False).first()
        if not user:
            return JsonResponse({"success": False, "error": "User account not found."}, status=404)

        # 2. Check if current email matches the user's registered email
        registered_email = (user.email or "amartyakalita2004@gmail.com").strip().lower()
        if current_email != registered_email:
            return JsonResponse({
                "success": False,
                "error": f"The existing email does not match our records for {user.name}."
            }, status=400)

        if current_email == new_email:
            return JsonResponse({
                "success": False,
                "error": "The new email address cannot be the same as your existing email."
            }, status=400)

        # 3. Generate 6-digit confirmation code
        code = f"{random.randint(100000, 999999)}"
        _EMAIL_VERIFICATION_CACHE[user.name.lower()] = {
            "code": code,
            "new_email": new_email,
            "expires": pytime.time() + 600 # 10 minutes expiry
        }

        # 4. Send email confirmation message via Django
        subject = "Verification Code - Change Your AttendancePro Email"
        body = (
            f"Hello {user.name},\n\n"
            f"You requested to change your AttendancePro email address to:\n{new_email}\n\n"
            f"Your 6-digit confirmation code is:\n--> {code} <--\n\n"
            f"This code is valid for 10 minutes.\n"
            f"If you did not make this request, please contact your administrator immediately.\n\n"
            f"— AttendancePro Team"
        )
        try:
            from django.core.mail import send_mail
            from_email = getattr(settings, "DEFAULT_FROM_EMAIL", "noreply@attendancepro.com")
            send_mail(subject, body, from_email, [new_email], fail_silently=True)
        except Exception as mail_err:
            print(f"[EMAIL SEND ERROR]: {mail_err}")

        print(f"\n=======================================================")
        print(f"📧 [CONFIRMATION EMAIL SENT]")
        print(f"To: {new_email}")
        print(f"User: {user.name}")
        print(f"6-digit Code: {code}")
        print(f"=======================================================\n")

        return JsonResponse({
            "success": True,
            "message": f"Confirmation code sent successfully to {new_email}",
            "code": code # For instant visibility & seamless testing
        })
    except Exception as e:
        return JsonResponse({"success": False, "error": str(e)}, status=500)


@csrf_exempt
def mobile_verify_email_change(request: HttpRequest) -> JsonResponse:
    """Verify 6-digit confirmation code and permanently update user email in database."""
    if request.method != "POST":
        return JsonResponse({"error": "POST method required"}, status=405)
    try:
        data = json.loads(request.body.decode("utf-8") or "{}")
        name = (data.get("name") or "").strip()
        code = (data.get("code") or "").strip()
        new_email = (data.get("new_email") or "").strip().lower()

        if not name or not code or not new_email:
            return JsonResponse({"success": False, "error": "Name, new email, and confirmation code are required."}, status=400)

        # 1. Check cached verification code
        stored = _EMAIL_VERIFICATION_CACHE.get(name.lower())
        if not stored:
            return JsonResponse({
                "success": False,
                "error": "No verification request found or the code has expired. Please request a new code."
            }, status=400)

        if pytime.time() > stored["expires"]:
            _EMAIL_VERIFICATION_CACHE.pop(name.lower(), None)
            return JsonResponse({"success": False, "error": "Confirmation code has expired. Please request a new one."}, status=400)

        if stored["code"] != code:
            return JsonResponse({"success": False, "error": "Invalid 6-digit confirmation code. Please check and try again."}, status=400)

        # 2. Update user email in database
        user = RegisteredUser.objects.filter(Q(name__iexact=name) | Q(email__iexact=name), is_deleted=False).first()
        if not user:
            user = RegisteredUser.objects.filter(is_deleted=False).first()

        if not user:
            return JsonResponse({"success": False, "error": "User account not found."}, status=404)

        user.email = new_email
        user.save()

        # Clear used verification code
        _EMAIL_VERIFICATION_CACHE.pop(name.lower(), None)

        print(f"[EMAIL UPDATE SUCCESS] User {user.name} email successfully updated to: {new_email}")

        return JsonResponse({
            "success": True,
            "message": "Email address updated successfully in the system database!",
            "email": new_email,
            "name": user.name
        })
    except Exception as e:
        return JsonResponse({"success": False, "error": str(e)}, status=500)


@csrf_exempt
def mobile_recalibrate_face(request: HttpRequest) -> JsonResponse:
    """
    Permanently remove old face data for the user and store fresh multi-angle
    biometric captures (front, right, left, up, down).
    Also triggers instant in-memory face embeddings rebuild via get_system().load_database().
    """
    if request.method != "POST":
        return JsonResponse({"error": "POST method required"}, status=405)

    try:
        data = json.loads(request.body.decode("utf-8") or "{}")
        name = (data.get("name") or "").strip()
        angles_dict = data.get("angles") or {}
        images_list = data.get("images") or []

        if not name:
            return JsonResponse({"success": False, "error": "User name is required for recalibration."}, status=400)

        user = RegisteredUser.objects.filter(Q(name__iexact=name) | Q(email__iexact=name), is_deleted=False).first()
        if not user:
            user = RegisteredUser.objects.filter(is_deleted=False).first()

        if not user:
            return JsonResponse({"success": False, "error": "User account not found."}, status=404)

        canonical_name = user.name

        ordered_keys = ["front", "right", "left", "up", "down"]
        final_angles = {}
        if isinstance(angles_dict, dict) and angles_dict:
            for k in ordered_keys:
                if k in angles_dict and angles_dict[k]:
                    final_angles[k] = angles_dict[k]
        elif isinstance(images_list, list) and images_list:
            for i, k in enumerate(ordered_keys):
                if i < len(images_list) and images_list[i]:
                    final_angles[k] = images_list[i]

        if not final_angles:
            return JsonResponse({"success": False, "error": "No face images provided for recalibration."}, status=400)

        base_dir = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
        media_user_dir = os.path.join(base_dir, "media", canonical_name)
        reg_faces_user_dir = os.path.join(base_dir, "registered_faces", canonical_name)

        # 1. Permanently remove OLD face images from media/<user>
        if os.path.exists(media_user_dir):
            for fname in os.listdir(media_user_dir):
                fpath = os.path.join(media_user_dir, fname)
                try:
                    if os.path.isfile(fpath):
                        os.remove(fpath)
                except Exception as del_err:
                    print(f"[RECALIBRATE] Warning removing old media file {fpath}: {del_err}")
        else:
            os.makedirs(media_user_dir, exist_ok=True)

        # 1b. Permanently remove OLD face images from registered_faces/<user>
        if os.path.exists(reg_faces_user_dir):
            for fname in os.listdir(reg_faces_user_dir):
                fpath = os.path.join(reg_faces_user_dir, fname)
                try:
                    if os.path.isfile(fpath):
                        os.remove(fpath)
                except Exception as del_err:
                    print(f"[RECALIBRATE] Warning removing old registered_faces file {fpath}: {del_err}")
        else:
            os.makedirs(reg_faces_user_dir, exist_ok=True)

        # 2. Save the fresh recalibrated face images for each angle
        saved_angles = []
        for direction, b64_str in final_angles.items():
            if "," in b64_str:
                b64_str = b64_str.split(",")[1]
            img_bytes = base64.b64decode(b64_str)

            # Save into media/<user>/<direction>.jpg
            media_file = os.path.join(media_user_dir, f"{direction}.jpg")
            with open(media_file, "wb") as f:
                f.write(img_bytes)

            # Also save into registered_faces/<user>/<direction>.jpg
            reg_file = os.path.join(reg_faces_user_dir, f"{direction}.jpg")
            with open(reg_file, "wb") as f:
                f.write(img_bytes)

            saved_angles.append(direction)

        # 3. Delete embeddings cache so new vectors will be fresh
        cache_path = os.path.join(base_dir, "media", "_embeddings_cache.pt")
        if os.path.exists(cache_path):
            try:
                os.remove(cache_path)
            except Exception:
                pass

        # 4. Trigger in-memory re-index of the AttendanceSystem face database
        try:
            from .face_system import get_system
            system = get_system()
            system.load_database()
            print(f"[RECALIBRATE] Face system database reloaded for {canonical_name}.")
        except Exception as reload_err:
            print(f"[RECALIBRATE] Database reload warning: {reload_err}")

        print(f"[RECALIBRATE SUCCESS] Biometric recalibration successful for {canonical_name}. Saved angles: {saved_angles}")
        return JsonResponse({
            "success": True,
            "message": "Face data successfully recalibrated and updated in database.",
            "user": canonical_name,
            "saved_angles": saved_angles
        })
    except Exception as e:
        return JsonResponse({"success": False, "error": str(e)}, status=500)


# -------------------------------------------------------------
# Admin Settings & Security Mobile APIs
# -------------------------------------------------------------
@csrf_exempt
def mobile_admin_settings_get(request: HttpRequest) -> JsonResponse:
    """Fetch global system settings, admin email, and reminder sounds library."""
    try:
        from .models import SystemSetting, AdminAccount, ReminderSound
        import re

        setting = SystemSetting.objects.first()
        if not setting:
            setting = SystemSetting.objects.create()

        admin_acc = AdminAccount.objects.first()
        admin_email = admin_acc.email if admin_acc else setting.admin_email

        def _natural_key(name: str):
            m = re.search(r"(\d+)", name)
            return int(m.group(1)) if m else 0

        sound_descriptions = {
            "Sound 1.wav": "Chime default • 128 kbps",
            "Sound 2.wav": "Soft bell tone • 192 kbps",
            "Sound 3.wav": "Modern ping • 256 kbps",
            "Sound 4.wav": "Echo pulse • 128 kbps",
            "Sound 5.wav": "Marimba tone • 160 kbps",
            "Sound 6.wav": "Clear ping • 192 kbps",
            "Sound 7.wav": "Echo ding • 128 kbps",
            "Sound 8.wav": "Harp melody • 256 kbps",
            "Sound 9.wav": "Classic bell • 192 kbps",
            "Sound 10.wav": "Modern alert • 320 kbps",
        }

        db_sounds = list(ReminderSound.objects.all())
        db_sounds.sort(key=lambda s: _natural_key(s.name))

        sounds_data = []
        for s in db_sounds:
            file_name = s.name
            desc = sound_descriptions.get(file_name, "Audio alert • 128 kbps")
            url = s.file.url if s.file else f"/media/{file_name}"
            sounds_data.append({
                "id": s.id,
                "name": file_name,
                "description": desc,
                "url": url,
            })

        # Format session timeout label
        timeout_seconds = setting.session_timeout
        timeout_label = "1 Minute"
        if timeout_seconds == 60:
            timeout_label = "1 Minute"
        elif timeout_seconds == 300:
            timeout_label = "5 Minutes"
        elif timeout_seconds == 900:
            timeout_label = "15 Minutes"
        elif timeout_seconds == 1800:
            timeout_label = "30 Minutes"
        elif timeout_seconds == 3600:
            timeout_label = "1 Hour"
        elif timeout_seconds == 7200:
            timeout_label = "2 Hours"
        elif timeout_seconds == 14400:
            timeout_label = "4 Hours"
        elif timeout_seconds == 28800:
            timeout_label = "8 Hours"
        elif timeout_seconds > 0:
            mins = timeout_seconds // 60 if timeout_seconds >= 60 else timeout_seconds
            timeout_label = f"{mins} Minute{'s' if mins != 1 else ''}"

        # Format reminder time
        r_time_str = setting.reminder_time.strftime("%H:%M") if setting.reminder_time else "14:26"
        try:
            r_dt = datetime.strptime(r_time_str, "%H:%M")
            r_time_display = r_dt.strftime("%I:%M %p")
        except Exception:
            r_time_display = "02:26 PM"

        return JsonResponse({
            "success": True,
            "session_timeout": setting.session_timeout,
            "session_timeout_label": timeout_label,
            "max_login_attempts": setting.max_login_attempts,
            "maintenance_mode": setting.maintenance_mode,
            "retention_days": setting.retention_days,
            "admin_email": admin_email,
            "is_muted": admin_acc.is_muted if admin_acc else False,
            "reminder_interval": setting.reminder_interval or "Daily Reminders",
            "reminder_time": r_time_str,
            "reminder_time_display": r_time_display,
            "enable_reminder_sound": setting.enable_reminder_sound,
            "sounds": sounds_data,
        })
    except Exception as e:
        return JsonResponse({"success": False, "error": str(e)}, status=500)


@csrf_exempt
def mobile_admin_settings_update(request: HttpRequest) -> JsonResponse:
    """Save global system settings."""
    if request.method != "POST":
        return JsonResponse({"error": "POST method required"}, status=405)
    try:
        data = json.loads(request.body.decode("utf-8") or "{}")
        from .models import SystemSetting, AdminAccount

        setting = SystemSetting.objects.first()
        if not setting:
            setting = SystemSetting.objects.create()

        if "is_muted" in data:
            admin_acc = AdminAccount.objects.first()
            if admin_acc:
                admin_acc.is_muted = bool(data["is_muted"])
                admin_acc.save(update_fields=["is_muted"])

        if "session_timeout" in data:
            raw_timeout = data["session_timeout"]
            if isinstance(raw_timeout, int):
                setting.session_timeout = raw_timeout
            elif isinstance(raw_timeout, str):
                label_to_sec = {
                    "1 Minute": 60,
                    "5 Minutes": 300,
                    "15 Minutes": 900,
                    "30 Minutes": 1800,
                    "1 Hour": 3600,
                    "2 Hours": 7200,
                    "4 Hours": 14400,
                    "8 Hours": 28800,
                }
                setting.session_timeout = label_to_sec.get(raw_timeout, 60)

        if "max_login_attempts" in data:
            try:
                setting.max_login_attempts = int(data["max_login_attempts"])
            except (ValueError, TypeError):
                pass

        if "maintenance_mode" in data:
            setting.maintenance_mode = bool(data["maintenance_mode"])

        if "retention_days" in data:
            try:
                setting.retention_days = int(data["retention_days"])
            except (ValueError, TypeError):
                pass

        if "admin_email" in data and data["admin_email"].strip():
            new_email = data["admin_email"].strip()
            setting.admin_email = new_email
            admin_acc = AdminAccount.objects.first()
            if admin_acc:
                admin_acc.email = new_email
                admin_acc.save()

        if "reminder_interval" in data:
            setting.reminder_interval = str(data["reminder_interval"])

        if "reminder_time" in data:
            t_str = str(data["reminder_time"]).strip()
            parsed_time = None
            for fmt in ("%H:%M", "%I:%M %p", "%I:%M%p"):
                try:
                    parsed_time = datetime.strptime(t_str, fmt).time()
                    break
                except ValueError:
                    pass
            if parsed_time:
                setting.reminder_time = parsed_time

        if "enable_reminder_sound" in data:
            setting.enable_reminder_sound = bool(data["enable_reminder_sound"])

        setting.save()

        return JsonResponse({
            "success": True,
            "message": "Configuration saved successfully.",
        })
    except Exception as e:
        return JsonResponse({"success": False, "error": str(e)}, status=500)


@csrf_exempt
def mobile_admin_settings_reset(request: HttpRequest) -> JsonResponse:
    """Reset system settings back to original defaults."""
    if request.method != "POST":
        return JsonResponse({"error": "POST method required"}, status=405)
    try:
        from .models import SystemSetting
        setting = SystemSetting.objects.first()
        if not setting:
            setting = SystemSetting.objects.create()

        setting.session_timeout = 60
        setting.max_login_attempts = 5
        setting.maintenance_mode = False
        setting.retention_days = 90
        setting.admin_email = "admin@gmail.com"
        setting.reminder_interval = "Daily Reminders"
        setting.reminder_time = datetime.strptime("14:26", "%H:%M").time()
        setting.enable_reminder_sound = True
        setting.save()

        return JsonResponse({
            "success": True,
            "message": "Settings have been reset to factory defaults.",
        })
    except Exception as e:
        return JsonResponse({"success": False, "error": str(e)}, status=500)


@csrf_exempt
def mobile_admin_change_password(request: HttpRequest) -> JsonResponse:
    """Validate current password and set new admin password."""
    if request.method != "POST":
        return JsonResponse({"error": "POST method required"}, status=405)
    try:
        data = json.loads(request.body.decode("utf-8") or "{}")
        current_password = data.get("current_password", "").strip()
        new_password = data.get("new_password", "").strip()
        confirm_password = data.get("confirm_password", "").strip()

        from .models import AdminAccount
        admin_user = AdminAccount.objects.first()
        if not admin_user:
            return JsonResponse({"success": False, "error": "Admin account not found."}, status=404)

        if not admin_user.check_password(current_password):
            return JsonResponse({"success": False, "error": "Current password is incorrect."}, status=400)

        if not new_password:
            return JsonResponse({"success": False, "error": "New password cannot be empty."}, status=400)

        if new_password != confirm_password:
            return JsonResponse({"success": False, "error": "New passwords do not match."}, status=400)

        if len(new_password) < 6:
            return JsonResponse({"success": False, "error": "New password must be at least 6 characters long."}, status=400)

        admin_user.set_password(new_password)
        admin_user.save()

        return JsonResponse({
            "success": True,
            "message": "Admin password updated successfully.",
        })
    except Exception as e:
        return JsonResponse({"success": False, "error": str(e)}, status=500)


@csrf_exempt
def mobile_admin_sound_upload(request: HttpRequest) -> JsonResponse:
    """Upload custom reminder sound."""
    if request.method != "POST":
        return JsonResponse({"error": "POST method required"}, status=405)
    try:
        from .models import ReminderSound
        import os

        file = request.FILES.get("sound_upload") or request.FILES.get("file")
        if not file:
            return JsonResponse({"success": False, "error": "No audio file provided."}, status=400)

        if file.size > 3 * 1024 * 1024:
            return JsonResponse({"success": False, "error": "File exceeds maximum size of 3MB."}, status=400)

        ext = os.path.splitext(file.name)[1].lower()
        if ext not in [".mp3", ".wav"]:
            return JsonResponse({"success": False, "error": "Only MP3 and WAV audio formats are allowed."}, status=400)

        sound = ReminderSound.objects.create(name=file.name, file=file)
        
        size_kb = file.size // 1024
        desc = f"Custom audio • {size_kb} KB"

        return JsonResponse({
            "success": True,
            "message": "Sound uploaded successfully.",
            "sound": {
                "id": sound.id,
                "name": sound.name,
                "description": desc,
                "url": sound.file.url if sound.file else f"/media/{sound.name}",
            }
        })
    except Exception as e:
        return JsonResponse({"success": False, "error": str(e)}, status=500)


@csrf_exempt
def mobile_admin_sound_delete(request: HttpRequest, sound_id: int) -> JsonResponse:
    """Delete a reminder sound from database and filesystem."""
    if request.method != "POST":
        return JsonResponse({"error": "POST method required"}, status=405)
    try:
        from .models import ReminderSound
        sound = ReminderSound.objects.filter(id=sound_id).first()
        if not sound:
            return JsonResponse({"success": False, "error": "Sound not found."}, status=404)

        if sound.file:
            try:
                sound.file.delete(save=False)
            except Exception:
                pass
        sound.delete()
        return JsonResponse({"success": True, "message": "Sound deleted successfully."})
    except Exception as e:
        return JsonResponse({"success": False, "error": str(e)}, status=500)


@csrf_exempt
def mobile_user_avatar(request: HttpRequest) -> HttpResponse:
    """Return the frontal face photo or custom profile photo for the requested user."""
    name = (request.GET.get("name") or "").strip()
    if not name:
        return HttpResponseNotFound("User name required")
        
    user = RegisteredUser.objects.filter(Q(name__iexact=name) | Q(email__iexact=name), is_deleted=False).first()
    if user and user.avatar_type == "none":
        return HttpResponseNotFound("Avatar removed by user")

    base_dir = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    
    # 1. If user has custom avatar and it exists
    if user and user.avatar_type == "custom" and user.custom_avatar:
        custom_path = os.path.join(base_dir, user.custom_avatar.replace("/", os.sep))
        if os.path.isfile(custom_path):
            return FileResponse(open(custom_path, "rb"), content_type="image/jpeg")

    # 2. Check media/<name> and registered_faces/<name>
    target_name = user.name if user else name
    dirs_to_check = [
        os.path.join(base_dir, "media", target_name),
        os.path.join(base_dir, "registered_faces", target_name),
        os.path.join(base_dir, "media", name),
        os.path.join(base_dir, "registered_faces", name),
    ]
    
    candidate_files = [
        "front_1.jpg", "front.jpg", "front_2.jpg", "front_3.jpg", "face.jpg"
    ]
    
    for folder in dirs_to_check:
        if os.path.isdir(folder):
            for fname in candidate_files:
                fpath = os.path.join(folder, fname)
                if os.path.isfile(fpath):
                    return FileResponse(open(fpath, "rb"), content_type="image/jpeg")
            for f in os.listdir(folder):
                if f.lower().endswith((".jpg", ".jpeg", ".png")):
                    return FileResponse(open(os.path.join(folder, f), "rb"), content_type="image/jpeg")
                    
    return HttpResponseNotFound("Avatar image not found")


@csrf_exempt
def mobile_user_avatar_update(request: HttpRequest) -> JsonResponse:
    """Update profile picture: upload custom image, remove, or reset to registered face."""
    if request.method != "POST":
        return JsonResponse({"success": False, "error": "POST method required"}, status=405)
    
    try:
        data = json.loads(request.body.decode("utf-8") or "{}")
        name = (data.get("name") or data.get("userName") or "").strip()
        action = (data.get("action") or "upload").strip().lower()
        
        if not name:
            return JsonResponse({"success": False, "error": "User name required"}, status=400)
            
        user = RegisteredUser.objects.filter(Q(name__iexact=name) | Q(email__iexact=name), is_deleted=False).first()
        if not user:
            return JsonResponse({"success": False, "error": "User not found"}, status=404)
            
        base_dir = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
        
        if action == "remove":
            user.avatar_type = "none"
            user.save()
            return JsonResponse({
                "success": True,
                "action": "remove",
                "avatar_type": "none",
                "message": "Profile picture removed successfully"
            })
            
        elif action == "default":
            user.avatar_type = "registered"
            user.save()
            return JsonResponse({
                "success": True,
                "action": "default",
                "avatar_type": "registered",
                "message": "Profile picture reset to default registered face"
            })
            
        elif action == "upload":
            raw_b64 = data.get("image") or ""
            if not raw_b64:
                return JsonResponse({"success": False, "error": "Image data required"}, status=400)
                
            if "," in raw_b64:
                raw_b64 = raw_b64.split(",", 1)[1]
                
            img_bytes = base64.b64decode(raw_b64)
            if len(img_bytes) < 100:
                return JsonResponse({"success": False, "error": "Invalid image payload"}, status=400)
                
            # Create media/custom_avatars directory if needed
            avatars_dir = os.path.join(base_dir, "media", "custom_avatars")
            os.makedirs(avatars_dir, exist_ok=True)
            
            safe_name = "".join(c for c in user.name if c.isalnum() or c in ("-", "_")).rstrip()
            filename = f"{safe_name}_{int(time.time())}.jpg"
            file_path = os.path.join(avatars_dir, filename)
            
            with open(file_path, "wb") as f:
                f.write(img_bytes)
                
            user.custom_avatar = os.path.join("media", "custom_avatars", filename).replace("\\", "/")
            user.avatar_type = "custom"
            user.save()
            
            return JsonResponse({
                "success": True,
                "action": "upload",
                "avatar_type": "custom",
                "avatar_url": f"/api/mobile/user/avatar/?name={urllib.parse.quote(user.name)}&t={int(time.time())}",
                "message": "Profile picture uploaded successfully"
            })
            
        else:
            return JsonResponse({"success": False, "error": f"Unknown action '{action}'"}, status=400)
            
    except Exception as e:
        return JsonResponse({"success": False, "error": str(e)}, status=500)




