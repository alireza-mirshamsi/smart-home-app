import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:flutter_serial_communication/models/device_info.dart';
import 'package:topaz/providers/connection_provider.dart';
import 'package:topaz/providers/device_provider.dart';
import 'package:topaz/providers/theme_provider.dart';
import 'package:topaz/screens/aio_page.dart';
import 'package:topaz/screens/doors_windows_page.dart';
// import 'package:topaz/screens/gas_sensor_page.dart';
import 'package:topaz/screens/head_lamp.dart';
import 'package:topaz/screens/manage_device.dart';
import 'package:topaz/screens/motion_page.dart';
import 'package:topaz/screens/smoke_page.dart';
import 'package:topaz/screens/temperature_and_humidity.dart';
import 'package:topaz/services/serial_service.dart';

class TabScreen extends StatefulWidget {
  final String itemName;
  final List<String> allRoomNames;

  const TabScreen({
    required this.itemName,
    this.allRoomNames = const <String>[],
  });

  @override
  _TabScreenState createState() => _TabScreenState();
}

class _TabScreenState extends State<TabScreen> with WidgetsBindingObserver {
  final SerialService _serialService = SerialService();
  List<int> receivedBytesBuffer = [];
  List<String> receivedMessages = [];
  String deviceId = '';
  List<Map<String, String>> devices = [];
  bool _isLearning = false;
  bool _isReceiving = false;
  bool _isTransmitting = false;
  StreamSubscription? _serialSubscription;
  Timer? _receiveTimer;
  final TextEditingController _deviceIdController = TextEditingController();
  String _selectedDeviceInfo = '61';
  String _jsonReceiveBuffer = '';
  int _hubPacketCounter = 0;

  // Hub direct-command protocol (STM32 handle_direct_commands)
  static const int _hubModeGetDeviceList = 5;
  static const int _hubModeDeleteDevice = 6;
  static const int _hubModeLearnRx = 7;
  static const int _hubModeAddDevice = 8;
  static const int _hubModeLearnTx = 11;
  static const int _hubDeviceListResponseMode = 13;
  static const int _maxVasile = 10;
  static const String _mainHubUidPrefsKey = 'main_hub_uid';

  final List<int> _hubDeviceUids = <int>[];
  Completer<List<int>>? _hubListCompleter;
  Timer? _hubListFinishTimer;
  bool _isRequestingHubList = false;
  int? _cachedHubUid;

  int? _parseNumber(String? raw) {
    if (raw == null) return null;

    final value = raw.trim();
    if (value.isEmpty) return null;

    if (value.startsWith("0x") || value.startsWith("0X")) {
      return int.tryParse(value.substring(2), radix: 16);
    }

    final direct = int.tryParse(value);
    if (direct != null) return direct;

    final match = RegExp(r'\d+').firstMatch(value);
    if (match != null) return int.tryParse(match.group(0)!);

    return null;
  }

  bool _isSwitchDeviceCode(String code) {
    return ["61", "62", "63", "64", "66"].contains(code);
  }

  // طبق فایل Excel:
  // AIO=3, power meter=4, Sarlampi=5, Hub=7, Hub IR=9,
  // Temp/Humidity=11, PIR/LDR=12, Smoke=13, Door=14,
  // Switches=61/62/63/64/66
  bool _isSupportedDeviceCode(String code) {
    return [
      "3",
      "4",
      "5",
      "7",
      "9",
      "11",
      "12",
      "13",
      "14",
      "61",
      "62",
      "63",
      "64",
      "66",
    ].contains(code);
  }

  int? _readIntField(Map<String, dynamic> data, String key) {
    final value = data[key];
    if (value == null) return null;

    if (value is int) return value;
    if (value is double) return value.toInt();

    return _parseNumber(value.toString());
  }

  bool _isValidLearnPacketForDevice({
    required String deviceCode,
    required int? mode,
  }) {
    if (!_isSupportedDeviceCode(deviceCode)) return false;

    // اگر firmware در پیام learn فیلد mode را نفرستاد، فقط بر اساس deviceCode معتبر
    // تصمیم می‌گیریم تا شناسایی دستگاه‌های قدیمی‌تر هم از کار نیفتد.
    if (mode == null) return true;

    // طبق sheet tx mode:
    // 5=PIR, 6=presence, 7=LDR, 8=temp/humidity, 9=temp float,
    // 10=smoke, 11=relays, 12=IR data, 14=power, 15=door.
    if (_isSwitchDeviceCode(deviceCode)) {
      return mode == 11;
    }

    switch (deviceCode) {
      case "3": // AIO
        return true;
      case "4": // power meter
        return mode == 14;
      case "5": // Sarlampi behaves like a relay device
        return mode == 11;
      case "7": // Hub
        return mode == 1 || mode == 2 || mode == 3 || mode == 4;
      case "9": // Hub IR
        return mode == 12;
      case "11": // Temp & humidity
        return mode == 8 || mode == 9;
      case "12": // PIR & LDR
        return mode == 5 || mode == 6 || mode == 7;
      case "13": // Smoke
        return mode == 10;
      case "14": // Door sensor
        return mode == 15;
      default:
        return false;
    }
  }

  int _poleCountFromDeviceCode(String code) {
    switch (code) {
      case "61":
        return 1;
      case "62":
        return 2;
      case "63":
        return 3;
      case "64":
        return 4;
      case "66":
        return 6;
      default:
        return 1;
    }
  }

  Map<String, String>? _deviceDataFromCode({
    required String deviceCode,
    required String receivedDeviceId,
  }) {
    if (!_isSupportedDeviceCode(deviceCode)) {
      debugPrint("کد دستگاه طبق Excel پشتیبانی نمی‌شود: $deviceCode");
      return null;
    }

    final selected = _deviceTypes.firstWhere(
      (device) => device["value"] == deviceCode,
    );

    final Map<String, String> deviceData = {
      "name": selected["name"]!,
      "deviceId": receivedDeviceId,
      "image": selected["image"]!,
      "deviceInfo": deviceCode,
    };

    if (_isSwitchDeviceCode(deviceCode)) {
      deviceData["poleCount"] = _poleCountFromDeviceCode(deviceCode).toString();
    }

    // طبق کد فعلی پروژه، سرلامپی دو خروجی دارد.
    if (deviceCode == "5") {
      deviceData["poleCount"] = "2";
    }

    return deviceData;
  }

  Future<void> _rememberHubUid(int uid) async {
    if (uid <= 0 || uid > 0xFFFF) return;

    if (mounted && _cachedHubUid != uid) {
      setState(() {
        _cachedHubUid = uid;
      });
    } else {
      _cachedHubUid = uid;
    }

    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt(_mainHubUidPrefsKey, uid);
    debugPrint('Main Hub UID cached globally: $uid');
  }

  void _tryDetectHubUidFromPacket(Map<String, dynamic> data) {
    // بدون تغییر main.c: در JSON فعلی STM32، فیلد maqsad برابر
    // password_rx_uid خود Hub است. با دیدن هر پیام معتبر، UID را global ذخیره می‌کنیم.
    final int? uid = _readIntField(data, 'maqsad');

    if (uid == null || uid <= 0 || uid > 0xFFFF) {
      return;
    }

    if (_cachedHubUid != uid) {
      unawaited(_rememberHubUid(uid));
      debugPrint('Main Hub UID detected from JSON maqsad in TabScreen: $uid');
    }
  }

  Future<void> _forgetHubUidIfMatches(int uid) async {
    final prefs = await SharedPreferences.getInstance();
    final savedUid = prefs.getInt(_mainHubUidPrefsKey);

    if (savedUid == uid || _cachedHubUid == uid) {
      _cachedHubUid = null;
      await prefs.remove(_mainHubUidPrefsKey);
      debugPrint('Main Hub UID removed from global cache: $uid');
    }
  }

  Future<int?> _getSavedHubUid() async {
    if (_cachedHubUid != null) return _cachedHubUid;

    final prefs = await SharedPreferences.getInstance();
    final int? globalHubUid = prefs.getInt(_mainHubUidPrefsKey);
    if (globalHubUid != null && globalHubUid > 0 && globalHubUid <= 0xFFFF) {
      if (mounted && _cachedHubUid != globalHubUid) {
        setState(() {
          _cachedHubUid = globalHubUid;
        });
      } else {
        _cachedHubUid = globalHubUid;
      }
      return globalHubUid;
    }

    // Migration/fallback for older app data:
    // search the current room and all known rooms for a saved Main Hub,
    // then cache its UID globally. This makes one Hub usable by every room.
    final deviceProvider = Provider.of<DeviceProvider>(context, listen: false);
    final roomNames = <String>{widget.itemName, ...widget.allRoomNames};

    for (final roomName in roomNames) {
      await deviceProvider.loadDevicesFromHive(roomName);
      final savedDevices = deviceProvider.getDevices(roomName);

      for (final device in savedDevices) {
        if (device['deviceInfo'] == '7') {
          final hubUid = _parseNumber(device['deviceId']);
          if (hubUid != null && hubUid > 0 && hubUid <= 0xFFFF) {
            await _rememberHubUid(hubUid);
            // Restore the current room after migration scan.
            await deviceProvider.loadDevicesFromHive(widget.itemName);
            return hubUid;
          }
        }
      }
    }

    await deviceProvider.loadDevicesFromHive(widget.itemName);
    return null;
  }

  final List<Map<String, String>> _deviceTypes = [
    {'value': '3', 'name': 'AIO', 'image': 'assets/unknown-device.jpg'},
    {'value': '4', 'name': 'پاور متر', 'image': 'assets/unknown-device.jpg'},
    {'value': '61', 'name': 'کلید لمسی 1 پل', 'image': 'assets/1-pol.png'},
    {'value': '62', 'name': 'کلید لمسی 2 پل', 'image': 'assets/2-pol.png'},
    {'value': '63', 'name': 'کلید لمسی 3 پل', 'image': 'assets/3-pol.png'},
    {'value': '64', 'name': 'کلید لمسی 4 پل', 'image': 'assets/4-pol.png'},
    {'value': '66', 'name': 'کلید لمسی 6 پل', 'image': 'assets/6-pol.png'},
    {'value': '12', 'name': 'تشخیص حرکت', 'image': 'assets/motion-sensor.png'},
    {'value': '13', 'name': 'سنسور دود', 'image': 'assets/smoke-sensor.png'},
    {
      'value': '14',
      'name': 'سنسور در و پنجره',
      'image': 'assets/door-window-sensor.png',
    },
    {
      'value': '11',
      'name': 'سنسور دما و رطوبت',
      'image': 'assets/temp-humidity-sensor.jpg',
    },
    {'value': '5', 'name': 'سر لامپی', 'image': 'assets/lamp-head.jpg'},
    {'value': '9', 'name': 'هاب IR', 'image': 'assets/hub-IR.png'},
    {'value': '7', 'name': 'هاب اصلی', 'image': 'assets/unknown-device.jpg'},
  ];

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _initializeTabScreen();
  }

  Future<void> _initializeTabScreen() async {
    final deviceProvider = Provider.of<DeviceProvider>(context, listen: false);
    await deviceProvider.loadDevicesFromHive(widget.itemName);

    if (!mounted) return;

    await _loadDevicesFromHive();
    await _getSavedHubUid(); // migration/fallback از داده‌های قدیمی

    // Listener را قبل از اتصال فعال می‌کنیم تا هر JSON رسیده از STM32
    // بتواند UID هاب را از فیلد maqsad به صورت خودکار ثبت کند.
    _setupSerialListener();
    await _checkAndConnectToDevice();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    super.didChangeAppLifecycleState(state);
    debugPrint("Lifecycle State (TabScreen): $state");
    if (state == AppLifecycleState.resumed) {
      _checkAndConnectToDevice();
      _setupSerialListener();
    } else if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.inactive) {
      _serialSubscription?.cancel();
    }
  }

  void _setupSerialListener() {
    _serialSubscription?.cancel();

    _serialSubscription = _serialService.getSerialMessages().listen((event) {
      try {
        final chunk = utf8.decode(List<int>.from(event), allowMalformed: true);

        _jsonReceiveBuffer += chunk;

        while (true) {
          final startIndex = _jsonReceiveBuffer.indexOf('{');
          final endIndex = _jsonReceiveBuffer.indexOf('}', startIndex + 1);

          if (startIndex == -1 || endIndex == -1) {
            if (startIndex == -1 && _jsonReceiveBuffer.length > 2000) {
              _jsonReceiveBuffer = '';
            }
            break;
          }

          final jsonMessage = _jsonReceiveBuffer
              .substring(startIndex, endIndex + 1)
              .trim();

          _jsonReceiveBuffer = _jsonReceiveBuffer.substring(endIndex + 1);

          if (jsonMessage.isEmpty) continue;

          debugPrint("پیام JSON دریافتی (TabScreen): $jsonMessage");

          if (!mounted) return;

          setState(() {
            receivedMessages.add(jsonMessage);
            if (receivedMessages.length > 20) {
              receivedMessages.removeAt(0);
            }
          });

          _processReceivedMessage(jsonMessage);
        }
      } catch (e) {
        debugPrint("خطا در دریافت سریال TabScreen: $e");
      }
    });
  }

  bool _isTemperatureHumidityMessage(String message) {
    // بررسی فرمت پیام دما و رطوبت
    RegExp regex = RegExp(r"#(\d+)A(\d+)B(\d+)C([^D]+)D([^E]+)E(\d+)F");
    Match? match = regex.firstMatch(message);

    if (match != null) {
      String deviceInfo = match.group(3)!;
      return deviceInfo == "11";
    }

    return false;
  }

  Future<bool> _sendHubDirectCommand({
    required int mode,
    required int state1,
    int state2 = 0,
  }) async {
    final connectionProvider = Provider.of<ConnectionProvider>(
      context,
      listen: false,
    );

    if (!connectionProvider.isConnected) {
      await _checkAndConnectToDevice();

      final isConnectedAfterReconnect = Provider.of<ConnectionProvider>(
        context,
        listen: false,
      ).isConnected;

      if (!isConnectedAfterReconnect) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text("لطفاً ابتدا دستگاه را متصل کنید")),
          );
        }
        return false;
      }
    }

    final int? hubUid = await _getSavedHubUid();

    if (hubUid == null) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text(
              'UID هاب هنوز شناسایی نشده است. یک کلید یا سنسور قبلاً Pair شده را فعال کنید تا اپ UID هاب را از پیام JSON تشخیص دهد.',
            ),
          ),
        );
      }
      return false;
    }

    final List<int> packet = List<int>.filled(30, 0);

    _hubPacketCounter = (_hubPacketCounter + 1) & 0xFF;

    packet[0] = 0x07; // source_dev: اپ/هاب
    packet[1] = 0x07; // dest_dev: هاب اصلی

    packet[2] = 0x00; // Sender UID High
    packet[3] = 0x00; // Sender UID Low

    packet[4] = (hubUid >> 8) & 0xFF; // Dest UID High
    packet[5] = hubUid & 0xFF; // Dest UID Low

    packet[6] = _hubPacketCounter; // packet_id
    packet[7] = 0x23; // '#'
    packet[8] = 0x00; // repeat_num
    packet[9] = mode & 0xFF; // mode

    packet[10] = (state1 >> 8) & 0xFF;
    packet[11] = state1 & 0xFF;

    packet[12] = (state2 >> 8) & 0xFF;
    packet[13] = state2 & 0xFF;

    final Uint8List bytesToSend = Uint8List.fromList([
      ...packet,
      0x0A, // '\n'
      0x0D, // '\r' طبق CDC_Receive_FS شما، آخرین بایت باید \r باشد
    ]);

    final String debugHex = bytesToSend
        .map((b) => b.toRadixString(16).padLeft(2, '0').toUpperCase())
        .join(' ');

    debugPrint("Hub direct packet: $debugHex");

    final bool sent = await _serialService.writeBytes(bytesToSend);

    if (!sent && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text("ارسال دستور به هاب ناموفق بود")),
      );
    }

    return sent;
  }

  bool _handleHubDeviceListPacket(Map<String, dynamic> data) {
    final int? responseMode = _readIntField(data, "mode");
    final int? sourceDevice = _readIntField(data, "hub");
    final int? responseHubUid = _readIntField(data, "uid");
    final int? savedHubUid = _cachedHubUid;

    if (responseMode != _hubDeviceListResponseMode || sourceDevice != 7) {
      return false;
    }

    // اگر UID هاب را می‌دانیم، پاسخ فقط باید متعلق به همان هاب باشد.
    if (savedHubUid != null && responseHubUid != savedHubUid) {
      return false;
    }

    final int? uid1 = _readIntField(data, "ON_OFF");
    final int? uid2 = _readIntField(data, "relay");

    for (final int? uid in <int?>[uid1, uid2]) {
      if (uid == null || uid == 0 || uid == 0xFFFF) continue;
      if (!_hubDeviceUids.contains(uid)) {
        _hubDeviceUids.add(uid);
      }
    }

    // Firmware پکت پایان جداگانه نمی‌فرستد؛ بعد از آخرین پکت کمی صبر می‌کنیم.
    _hubListFinishTimer?.cancel();
    _hubListFinishTimer = Timer(const Duration(milliseconds: 300), () {
      final completer = _hubListCompleter;
      if (completer != null && !completer.isCompleted) {
        completer.complete(List<int>.unmodifiable(_hubDeviceUids));
      }
    });

    debugPrint("Hub device-list chunk: $_hubDeviceUids");
    return true;
  }

  Future<List<int>> _requestHubDeviceList({bool showResult = true}) async {
    if (_isRequestingHubList && _hubListCompleter != null) {
      return _hubListCompleter!.future;
    }

    _hubDeviceUids.clear();
    _hubListFinishTimer?.cancel();
    _hubListCompleter = Completer<List<int>>();

    if (mounted) {
      setState(() {
        _isRequestingHubList = true;
      });
    } else {
      _isRequestingHubList = true;
    }

    final bool sent = await _sendHubDirectCommand(
      mode: _hubModeGetDeviceList,
      state1: 9,
      state2: 0,
    );

    if (!sent) {
      final completer = _hubListCompleter;
      if (completer != null && !completer.isCompleted) {
        completer.complete(<int>[]);
      }
    } else {
      // اگر لیست خالی باشد Firmware هیچ پکتی برنمی‌گرداند؛ timeout نقش پایان را دارد.
      _hubListFinishTimer = Timer(const Duration(milliseconds: 1200), () {
        final completer = _hubListCompleter;
        if (completer != null && !completer.isCompleted) {
          completer.complete(List<int>.unmodifiable(_hubDeviceUids));
        }
      });
    }

    List<int> result;
    try {
      result = await _hubListCompleter!.future.timeout(
        const Duration(seconds: 4),
        onTimeout: () => List<int>.unmodifiable(_hubDeviceUids),
      );
    } finally {
      _hubListFinishTimer?.cancel();
      _hubListFinishTimer = null;
      _hubListCompleter = null;

      if (mounted) {
        setState(() {
          _isRequestingHubList = false;
        });
      } else {
        _isRequestingHubList = false;
      }
    }

    if (showResult && mounted) {
      await _showHubDeviceListDialog(result);
    }

    return result;
  }

  Future<void> _showHubDeviceListDialog(List<int> uids) async {
    if (!mounted) return;

    await showDialog<void>(
      context: context,
      builder: (dialogContext) {
        final themeProvider = Provider.of<ThemeProvider>(dialogContext);
        return AlertDialog(
          title: const Text('لیست دستگاه‌های ذخیره‌شده در هاب'),
          backgroundColor: themeProvider.isDarkMode
              ? Colors.grey[850]
              : Colors.white,
          content: SizedBox(
            width: double.maxFinite,
            child: uids.isEmpty
                ? const Text('هیچ UID معتبری در هاب ذخیره نشده است.')
                : ListView.separated(
                    shrinkWrap: true,
                    itemCount: uids.length,
                    separatorBuilder: (_, __) => const Divider(height: 1),
                    itemBuilder: (_, index) {
                      return ListTile(
                        dense: true,
                        leading: CircleAvatar(child: Text('${index + 1}')),
                        title: Text('UID: ${uids[index]}'),
                      );
                    },
                  ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(),
              child: const Text('بستن'),
            ),
          ],
        );
      },
    );
  }

  Future<bool> _removeUidFromHubWithoutChangingFirmware(int uid) async {
    if (uid <= 0 || uid > 0xFFFF) return false;

    // The current STM32 single-delete branch rewrites Flash without erasing the
    // page first. To keep main.c unchanged and avoid that Flash limitation, the
    // app rebuilds the Hub UID list using commands that already exist:
    //   1) mode 5  -> read all UIDs
    //   2) mode 6, state2=0 -> erase all UIDs
    //   3) mode 8  -> add every UID except the deleted one
    final List<int> hubUids = await _requestHubDeviceList(showResult: false);

    if (!hubUids.contains(uid)) {
      // Hub does not contain this UID. It is safe to remove only the local card.
      debugPrint('UID $uid is not present in Hub list; local-only removal.');
      return true;
    }

    final List<int> remaining = hubUids.where((value) => value != uid).toList();

    final bool cleared = await _sendHubDirectCommand(
      mode: _hubModeDeleteDevice,
      state1: 0,
      state2: 0,
    );

    if (!cleared) return false;

    // Give the MCU a short gap after page erase before programming UIDs again.
    await Future.delayed(const Duration(milliseconds: 40));

    for (final int remainingUid in remaining) {
      final bool added = await _sendHubDirectCommand(
        mode: _hubModeAddDevice,
        state1: remainingUid,
        state2: 0,
      );

      if (!added) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text(
                'بازسازی لیست هاب کامل نشد. دوباره «لیست هاب» را بررسی کنید.',
              ),
            ),
          );
        }
        return false;
      }

      await Future.delayed(const Duration(milliseconds: 20));
    }

    return true;
  }

  Future<void> _deleteDeviceFromHubAndLocal(
    String deviceId,
    String deviceName,
  ) async {
    final deviceProvider = Provider.of<DeviceProvider>(context, listen: false);
    final matchingDevice = deviceProvider
        .getDevices(widget.itemName)
        .where((device) => device["deviceId"] == deviceId)
        .toList();

    final bool isMainHub =
        matchingDevice.isNotEmpty && matchingDevice.first["deviceInfo"] == "7";

    // The Main Hub is an app-level/global setting; it is not stored inside its
    // own buffer_vasile list, so removing its card does not send mode 6.
    if (isMainHub) {
      final int? hubUid = _parseNumber(deviceId);
      if (hubUid != null) {
        await _forgetHubUidIfMatches(hubUid);
      }
      deviceProvider.removeDevice(deviceId, widget.itemName);
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('هاب $deviceName از اپ حذف شد')));
      }
      return;
    }

    final int? uid = _parseNumber(deviceId);
    if (uid == null || uid <= 0 || uid > 0xFFFF) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('UID دستگاه معتبر نیست: $deviceId')),
        );
      }
      return;
    }

    final bool hubUpdated = await _removeUidFromHubWithoutChangingFirmware(uid);
    if (!hubUpdated) return;

    deviceProvider.removeDevice(deviceId, widget.itemName);

    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('دستگاه $deviceName از هاب و اپ حذف شد')),
      );
    }
  }

  Future<void> _loadDevicesFromHive() async {
    final devices = Provider.of<DeviceProvider>(
      context,
      listen: false,
    ).getDevices(widget.itemName);
    setState(() {
      this.devices = devices;
    });
  }

  Future<void> _checkAndConnectToDevice() async {
    final connectionProvider = Provider.of<ConnectionProvider>(
      context,
      listen: false,
    );

    if (connectionProvider.isConnected) {
      debugPrint('Serial already connected');
      return;
    }

    final List<DeviceInfo> devices = await _serialService.getAvailableDevices();
    if (!mounted) return;

    if (devices.isNotEmpty) {
      final bool isConnectionSuccess = await _serialService.connect(
        devices.first,
        115200,
      );

      if (!mounted) return;

      if (isConnectionSuccess) {
        connectionProvider.setConnectionStatus(true);
        debugPrint('اتصال به دستگاه ${devices.first.deviceName} برقرار شد');
      } else {
        debugPrint('اتصال به دستگاه ناموفق بود');
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('اتصال به دستگاه ناموفق بود')),
        );
      }
    } else {
      debugPrint('هیچ دستگاهی یافت نشد');
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('هیچ دستگاهی یافت نشد')));
    }
  }

  void _processTemperatureHumidityMessage(String message) {
    // فرمت پیام: #<temp>A<humidity>B<?>C<deviceId>D<?>E<?>F
    RegExp regex = RegExp(r"#(\d+)A(\d+)B(\d+)C([^D]+)D([^E]+)E(\d+)F");
    Match? match = regex.firstMatch(message);

    if (match != null) {
      String temperatureStr = match.group(1)!;
      String humidityStr = match.group(2)!;
      String deviceInfo = match.group(3)!;
      String receivedDeviceId = match.group(4)!.trim();

      // بررسی اینکه این پیام برای سنسور دما و رطوبت است
      if (deviceInfo == "11") {
        bool deviceExists = Provider.of<DeviceProvider>(context, listen: false)
            .getDevices(widget.itemName)
            .any((device) => device["deviceId"] == receivedDeviceId);

        if ((_isLearning || _isReceiving) && !deviceExists) {
          // اضافه کردن دستگاه جدید
          Map<String, String> deviceData = {
            "name": "سنسور دما و رطوبت",
            "deviceId": receivedDeviceId,
            "image": "assets/temp-humidity-sensor.jpg",
            "deviceInfo": "11",
          };

          setState(() {
            deviceId = receivedDeviceId;
            Provider.of<DeviceProvider>(
              context,
              listen: false,
            ).addDevice(deviceData, widget.itemName);
          });

          // debugPrint("سنسور دما و رطوبت اضافه شد با ID: $receivedDeviceId");

          // ScaffoldMessenger.of(context).showSnackBar(
          //   SnackBar(
          //     content: Text(
          //       'سنسور دما و رطوبت با ID $receivedDeviceId اضافه شد',
          //     ),
          //     duration: Duration(seconds: 2),
          //   ),
          // );
        }

        // به‌روزرسانی مقادیر دما و رطوبت
        if (deviceExists) {
          try {
            double temperature = double.parse(temperatureStr);
            double humidity = double.parse(humidityStr);

            final deviceProvider = Provider.of<DeviceProvider>(
              context,
              listen: false,
            );

            deviceProvider.updateTemperatureHumidity(
              receivedDeviceId,
              temperature,
              humidity,
            );

            debugPrint(
              "دما و رطوبت به‌روزرسانی شد برای $receivedDeviceId: $temperature°C, $humidity%",
            );
          } catch (e) {
            debugPrint("خطا در پارس کردن دما/رطوبت: $e");
          }
        }
      }
    }
  }

  void _processReceivedMessage(String message) {
    try {
      final Map<String, dynamic> data = jsonDecode(message.trim());

      // بدون تغییر main.c، UID هاب را از maqsad همین پیام یاد می‌گیریم.
      // خود پیام همچنان باید برای Learn/Status پردازش شود، پس return نمی‌کنیم.
      _tryDetectHubUidFromPacket(data);

      // پاسخ Get Device List هاب: mode=13, hub=7
      if (_handleHubDeviceListPacket(data)) {
        return;
      }

      final String deviceCode = data["hub"]?.toString() ?? "";
      final String receivedDeviceId = data["uid"]?.toString() ?? "";

      if (deviceCode.isEmpty || receivedDeviceId.isEmpty) {
        debugPrint("JSON ناقص است: $message");
        return;
      }

      final deviceProvider = Provider.of<DeviceProvider>(
        context,
        listen: false,
      );

      final bool deviceExists = deviceProvider
          .getDevices(widget.itemName)
          .any((device) => device["deviceId"] == receivedDeviceId);

      if ((_isLearning || _isReceiving) && !deviceExists) {
        final int? mode = _readIntField(data, "mode");

        if (!_isSupportedDeviceCode(deviceCode)) {
          debugPrint(
            "دستگاه اضافه نشد؛ کد hub طبق Excel پشتیبانی نمی‌شود: $deviceCode",
          );
        } else if (!_isValidLearnPacketForDevice(
          deviceCode: deviceCode,
          mode: mode,
        )) {
          debugPrint(
            "دستگاه اضافه نشد؛ mode=$mode برای deviceCode=$deviceCode طبق Excel معتبر نیست.",
          );
        } else {
          final Map<String, String>? deviceData = _deviceDataFromCode(
            deviceCode: deviceCode,
            receivedDeviceId: receivedDeviceId,
          );

          if (deviceData != null) {
            if (deviceCode == '7') {
              final int? learnedHubUid = _parseNumber(receivedDeviceId);
              if (learnedHubUid != null) {
                unawaited(_rememberHubUid(learnedHubUid));
              }
            }

            deviceProvider.addDevice(deviceData, widget.itemName);

            debugPrint(
              "Device added: ${deviceData["name"]} | ID=$receivedDeviceId | code=$deviceCode | mode=$mode",
            );

            if (mounted) {
              ScaffoldMessenger.of(context).showSnackBar(
                SnackBar(
                  content: Text(
                    'دستگاه ${deviceData["name"]} با ID $receivedDeviceId اضافه شد',
                  ),
                ),
              );
            }
          }
        }
      }

      if (deviceCode == "11") {
        final double? temperature = double.tryParse(data["ON_OFF"].toString());
        final double? humidity = double.tryParse(data["relay"].toString());

        if (temperature != null && humidity != null) {
          deviceProvider.updateTemperatureHumidity(
            receivedDeviceId,
            temperature,
            humidity,
          );

          debugPrint(
            "دما و رطوبت به‌روزرسانی شد: $receivedDeviceId => $temperature°C, $humidity%",
          );
        }

        return;
      }

      if (_isSwitchDeviceCode(deviceCode) && data.containsKey("ON_OFF")) {
        final int onOffValue = data["ON_OFF"] is int
            ? data["ON_OFF"]
            : int.tryParse(data["ON_OFF"].toString()) ?? 0;

        final String binaryState = onOffValue.toRadixString(2).padLeft(8, '0');

        deviceProvider.updateButtonStatesFromString(
          receivedDeviceId,
          binaryState,
        );

        debugPrint(
          "وضعیت کلید آپدیت شد: ID=$receivedDeviceId | ON_OFF=$onOffValue | $binaryState",
        );
      }
    } catch (e) {
      debugPrint("خطا در پردازش پیام JSON: $e");
      debugPrint("پیام نامعتبر: $message");
    }
  }

  void _startReceiving() {
    setState(() {
      _isReceiving = true;
    });
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text("دریافت پیام‌ها به مدت 1 دقیقه آغاز شد")),
    );
    _receiveTimer = Timer(const Duration(minutes: 1), () {
      setState(() {
        _isReceiving = false;
      });
      debugPrint("Receiving mode disabled");
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text("دریافت پیام‌ها پایان یافت")),
      );
    });
  }

  Future<bool> _hubHasFreeUidSlot() async {
    final int? hubUid = await _getSavedHubUid();
    if (hubUid == null) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text(
              'UID هاب هنوز شناسایی نشده است. ابتدا یک پیام از دستگاه قبلاً Pair شده دریافت کنید.',
            ),
          ),
        );
      }
      return false;
    }

    final List<int> currentHubUids = await _requestHubDeviceList(
      showResult: false,
    );

    if (currentHubUids.length < _maxVasile) {
      return true;
    }

    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
            'حافظه UID هاب پر است. با firmware فعلی حداکثر 10 دستگاه قابل ذخیره است.',
          ),
        ),
      );
    }

    return false;
  }

  Future<void> _sendLearnCommand() async {
    if (_isLearning || _isReceiving || _isTransmitting) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text("فرآیند شناسایی، دریافت یا ارسال در حال انجام است"),
          ),
        );
      }
      return;
    }

    if (!await _hubHasFreeUidSlot()) return;

    // طبق فایل MODES:
    // RX mode 7 = go to learn rx
    // state1 = 1 برای one way learn
    // state1 = 2 برای two way learn
    //
    // برای دکمه «افزودن دستگاه» حالت two way مناسب‌تر است؛
    // یعنی هاب ابتدا وارد Learn RX می‌شود و بعد از دریافت دستگاه، Learn TX را هم انجام می‌دهد.
    const int twoWayLearn = 2;

    final bool isMessageSent = await _sendHubDirectCommand(
      mode: _hubModeLearnRx,
      state1: twoWayLearn,
      state2: 0,
    );

    debugPrint("Is LEARN RX Command Sent: $isMessageSent");

    if (!isMessageSent || !mounted) return;

    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text("هاب وارد حالت شناسایی دستگاه شد...")),
    );

    setState(() {
      _isLearning = true;
    });

    await Future.delayed(const Duration(seconds: 30));

    if (!mounted) return;

    setState(() {
      _isLearning = false;
    });

    debugPrint("LEARN RX mode disabled");
  }

  Future<void> _sendTransCommand() async {
    if (_isLearning || _isReceiving || _isTransmitting) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text("فرآیند شناسایی، دریافت یا ارسال در حال انجام است"),
          ),
        );
      }
      return;
    }

    if (!await _hubHasFreeUidSlot()) return;

    // طبق فایل MODES:
    // RX mode 11 = go to learn tx
    // state1 = 1 برای one way learn
    // state1 = 2 برای two way learn
    //
    // وقتی کاربر روی کلید فیزیکی، حالت Learn را فعال می‌کند و در اپ دکمه Trans را می‌زند،
    // اگر state1 فقط 1 باشد، هاب فقط TX انجام می‌دهد و اپ لزوماً پیامی برای اضافه‌کردن دستگاه دریافت نمی‌کند.
    // بنابراین برای اضافه‌شدن خودکار دستگاه، Trans را به صورت two way می‌فرستیم:
    // اول TX برای یاد دادن هاب به دستگاه، بعد RX برای گرفتن uid/deviceCode از دستگاه.
    const int twoWayLearn = 2;

    if (!mounted) return;

    setState(() {
      _isTransmitting = true;
      _isReceiving = true;
    });

    try {
      final bool isMessageSent = await _sendHubDirectCommand(
        mode: _hubModeLearnTx,
        state1: twoWayLearn,
        state2: 0,
      );

      debugPrint("Is LEARN TX + RX / TRANS Command Sent: $isMessageSent");

      if (!isMessageSent || !mounted) return;

      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
            "هاب وارد حالت Trans شد؛ حالا پیام دستگاه برای اضافه‌شدن دریافت می‌شود...",
          ),
        ),
      );

      await Future.delayed(const Duration(seconds: 30));

      if (!mounted) return;

      debugPrint("LEARN TX + RX / TRANS mode disabled");
    } finally {
      if (mounted) {
        setState(() {
          _isTransmitting = false;
          _isReceiving = false;
        });
      }
    }
  }

  Future<void> _sendClearCommand() async {
    if (!mounted) return;

    final bool? confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('پاک کردن لیست هاب'),
        content: const Text(
          'همه UIDهای ذخیره‌شده در حافظه هاب پاک شوند؟ هاب اصلی در اپ باقی می‌ماند.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('لغو'),
          ),
          ElevatedButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            style: ElevatedButton.styleFrom(backgroundColor: Colors.red),
            child: const Text(
              'پاک کردن',
              style: TextStyle(color: Colors.white),
            ),
          ),
        ],
      ),
    );

    if (confirmed != true) return;

    final bool sent = await _sendHubDirectCommand(
      mode: _hubModeDeleteDevice,
      state1: 0,
      state2: 0,
    );

    debugPrint("Is HUB CLEAR Command Sent: $sent");
    if (!sent || !mounted) return;

    final deviceProvider = Provider.of<DeviceProvider>(context, listen: false);
    final List<String> roomNames = widget.allRoomNames.isEmpty
        ? <String>[widget.itemName]
        : widget.allRoomNames.toSet().toList();

    // Hub اصلی را نگه می‌داریم و دستگاه‌های همه Roomها را با Hub همگام می‌کنیم.
    for (final roomName in roomNames) {
      await deviceProvider.loadDevicesFromHive(roomName);
      final currentDevices = List<Map<String, String>>.from(
        deviceProvider.getDevices(roomName),
      );

      for (final device in currentDevices) {
        if (device['deviceInfo'] != '7' && device['deviceId'] != null) {
          deviceProvider.removeDevice(device['deviceId']!, roomName);
        }
      }
    }

    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('لیست دستگاه‌های هاب و همه Roomها پاک شد'),
        ),
      );
    }
  }

  void _toggleDarkMode() {
    Provider.of<ThemeProvider>(context, listen: false).toggleTheme();
  }

  // حذف دستگاه از Hub و سپس از حافظه محلی اپ
  void _showDeleteDeviceDialog(String deviceId, String deviceName) {
    showDialog(
      context: context,
      builder: (dialogContext) {
        final themeProvider = Provider.of<ThemeProvider>(dialogContext);
        return AlertDialog(
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(16.0),
          ),
          backgroundColor: themeProvider.isDarkMode
              ? Colors.grey[850]
              : Colors.white,
          title: Text(
            'حذف دستگاه',
            style: TextStyle(
              fontWeight: FontWeight.bold,
              color: themeProvider.isDarkMode
                  ? Colors.yellow[300]
                  : Colors.black,
            ),
          ),
          content: Text(
            'آیا مطمئن هستید که می‌خواهید دستگاه "$deviceName" را حذف کنید؟',
            style: TextStyle(
              color: themeProvider.isDarkMode
                  ? Colors.grey[300]
                  : Colors.grey[700],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(),
              child: const Text('لغو', style: TextStyle(color: Colors.grey)),
            ),
            ElevatedButton(
              onPressed: () {
                Navigator.of(dialogContext).pop();
                _deleteDeviceFromHubAndLocal(deviceId, deviceName);
              },
              style: ElevatedButton.styleFrom(
                backgroundColor: Colors.red,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(12.0),
                ),
              ),
              child: const Text('حذف', style: TextStyle(color: Colors.white)),
            ),
          ],
        );
      },
    );
  }

  void _showAddDeviceDialog() {
    _deviceIdController.clear();
    _selectedDeviceInfo = '61'; // ریست به پیش‌فرض

    showDialog(
      context: context,
      builder: (context) {
        final themeProvider = Provider.of<ThemeProvider>(context);
        return StatefulBuilder(
          builder: (context, setDialogState) {
            return AlertDialog(
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(16.0),
              ),
              backgroundColor: themeProvider.isDarkMode
                  ? Colors.grey[850]
                  : Colors.white,
              title: Text(
                'افزودن دستی دستگاه',
                style: TextStyle(
                  fontWeight: FontWeight.bold,
                  color: themeProvider.isDarkMode
                      ? Colors.yellow[300]
                      : Colors.black,
                ),
              ),
              content: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    // انتخاب نوع دستگاه
                    Text(
                      'نوع دستگاه:',
                      style: TextStyle(
                        fontWeight: FontWeight.bold,
                        color: themeProvider.isDarkMode
                            ? Colors.grey[300]
                            : Colors.grey[700],
                      ),
                    ),
                    const SizedBox(height: 8),
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 12),
                      decoration: BoxDecoration(
                        border: Border.all(
                          color: themeProvider.isDarkMode
                              ? Colors.grey[600]!
                              : Colors.grey[400]!,
                        ),
                        borderRadius: BorderRadius.circular(8),
                      ),
                      child: DropdownButtonHideUnderline(
                        child: DropdownButton<String>(
                          value: _selectedDeviceInfo,
                          isExpanded: true,
                          dropdownColor: themeProvider.isDarkMode
                              ? Colors.grey[800]
                              : Colors.white,
                          style: TextStyle(
                            color: themeProvider.isDarkMode
                                ? Colors.grey[300]
                                : Colors.grey[700],
                          ),
                          items: _deviceTypes.map((device) {
                            return DropdownMenuItem<String>(
                              value: device['value'],
                              child: Row(
                                children: [
                                  Image.asset(
                                    device['image']!,
                                    width: 24,
                                    height: 24,
                                    fit: BoxFit.contain,
                                  ),
                                  const SizedBox(width: 8),
                                  Expanded(
                                    child: Text(
                                      device['name']!,
                                      overflow: TextOverflow.ellipsis,
                                    ),
                                  ),
                                ],
                              ),
                            );
                          }).toList(),
                          onChanged: (value) {
                            setDialogState(() {
                              _selectedDeviceInfo = value!;
                            });
                          },
                        ),
                      ),
                    ),
                    const SizedBox(height: 16),

                    // وارد کردن Device ID
                    Text(
                      'شناسه دستگاه (Device ID):',
                      style: TextStyle(
                        fontWeight: FontWeight.bold,
                        color: themeProvider.isDarkMode
                            ? Colors.grey[300]
                            : Colors.grey[700],
                      ),
                    ),
                    const SizedBox(height: 8),
                    TextField(
                      controller: _deviceIdController,
                      keyboardType: TextInputType.number,
                      inputFormatters: [
                        FilteringTextInputFormatter.digitsOnly,
                        LengthLimitingTextInputFormatter(10), // محدود کردن طول
                      ],
                      style: TextStyle(
                        color: themeProvider.isDarkMode
                            ? Colors.grey[300]
                            : Colors.grey[700],
                      ),
                      decoration: InputDecoration(
                        hintText: 'مثال: 12345',
                        hintStyle: TextStyle(
                          color: themeProvider.isDarkMode
                              ? Colors.grey[500]
                              : Colors.grey[400],
                        ),
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(8),
                          borderSide: BorderSide(
                            color: themeProvider.isDarkMode
                                ? Colors.grey[600]!
                                : Colors.grey[400]!,
                          ),
                        ),
                        enabledBorder: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(8),
                          borderSide: BorderSide(
                            color: themeProvider.isDarkMode
                                ? Colors.grey[600]!
                                : Colors.grey[400]!,
                          ),
                        ),
                        focusedBorder: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(8),
                          borderSide: BorderSide(
                            color: themeProvider.isDarkMode
                                ? Colors.yellow[300]!
                                : Colors.amber[700]!,
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.of(context).pop(),
                  child: const Text(
                    'لغو',
                    style: TextStyle(color: Colors.grey),
                  ),
                ),
                ElevatedButton(
                  onPressed: () async {
                    final bool added = await _addDeviceManually();
                    if (added && context.mounted) {
                      Navigator.of(context).pop();
                    }
                  },
                  style: ElevatedButton.styleFrom(
                    backgroundColor: themeProvider.isDarkMode
                        ? Colors.yellow[300]
                        : Colors.amber[700],
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(12.0),
                    ),
                  ),
                  child: const Text(
                    'افزودن',
                    style: TextStyle(color: Colors.black),
                  ),
                ),
              ],
            );
          },
        );
      },
    );
  }

  Future<bool> _addDeviceManually() async {
    final String inputDeviceId = _deviceIdController.text.trim();

    if (inputDeviceId.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text("لطفاً شناسه دستگاه را وارد کنید")),
      );
      return false;
    }

    final int? uid = _parseNumber(inputDeviceId);
    if (uid == null || uid <= 0 || uid > 0xFFFF) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text("Device ID باید بین 1 تا 65535 باشد")),
      );
      return false;
    }

    final deviceProvider = Provider.of<DeviceProvider>(context, listen: false);
    final bool deviceExists = deviceProvider
        .getDevices(widget.itemName)
        .any((device) => device["deviceId"] == inputDeviceId);

    if (deviceExists) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text("دستگاه با این شناسه قبلاً اضافه شده است"),
        ),
      );
      return false;
    }

    // پیدا کردن اطلاعات دستگاه انتخاب شده
    final selectedDevice = _deviceTypes.firstWhere(
      (device) => device['value'] == _selectedDeviceInfo,
    );

    String deviceName = selectedDevice['name']!;
    String deviceImage = selectedDevice['image']!;
    Map<String, String> deviceData;

    // ایجاد deviceData بر اساس نوع دستگاه
    if ([
      "3",
      "4",
      "7",
      "9",
      "11",
      "12",
      "13",
      "14",
    ].contains(_selectedDeviceInfo)) {
      // سنسورها و دستگاه‌های ویژه طبق Excel
      deviceData = {
        "name": deviceName,
        "deviceId": inputDeviceId,
        "image": deviceImage,
        "deviceInfo": _selectedDeviceInfo,
      };
    } else if (_selectedDeviceInfo == "5") {
      deviceData = {
        "name": deviceName,
        "deviceId": inputDeviceId,
        "image": deviceImage,
        "deviceInfo": _selectedDeviceInfo,
        "poleCount": "2",
      };
    } else {
      // کلیدهای لمسی
      int poleCount = 0;
      switch (_selectedDeviceInfo) {
        case "66":
          poleCount = 6;
          break;
        case "64":
          poleCount = 4;
          break;
        case "63":
          poleCount = 3;
          break;
        case "62":
          poleCount = 2;
          break;
        case "61":
          poleCount = 1;
          break;
        default:
          poleCount = 1;
          break;
      }
      deviceData = {
        "name": deviceName,
        "deviceId": inputDeviceId,
        "image": deviceImage,
        "poleCount": poleCount.toString(),
        "deviceInfo": _selectedDeviceInfo,
      };
    }

    // Hub اصلی global است و به Room خاصی وابسته نیست.
    // خود Hub را داخل buffer_vasile خودش ذخیره نمی‌کنیم.
    if (_selectedDeviceInfo == '7') {
      final int? existingHubUid = await _getSavedHubUid();
      if (existingHubUid != null && existingHubUid != uid) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text(
                'یک هاب اصلی با UID=$existingHubUid قبلاً ثبت شده است. ابتدا هاب قبلی را حذف کنید.',
              ),
            ),
          );
        }
        return false;
      }

      await _rememberHubUid(uid);
    } else {
      // قبل از افزودن، ظرفیت Hub را با MAX_VASILE فعلی firmware چک می‌کنیم.
      final List<int> currentHubUids = await _requestHubDeviceList(
        showResult: false,
      );
      if (!currentHubUids.contains(uid) &&
          currentHubUids.length >= _maxVasile) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text('حافظه UID هاب پر است (حداکثر 10 دستگاه).'),
            ),
          );
        }
        return false;
      }

      final bool sent = await _sendHubDirectCommand(
        mode: _hubModeAddDevice,
        state1: uid,
        state2: 0,
      );

      if (!sent) return false;
    }

    deviceProvider.addDevice(deviceData, widget.itemName);

    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            _selectedDeviceInfo == "7"
                ? 'هاب اصلی $deviceName با موفقیت در اپ ثبت شد'
                : 'دستگاه $deviceName در هاب و اپ اضافه شد',
          ),
        ),
      );
    }

    debugPrint(
      "Device manually added: $deviceName with ID $inputDeviceId | hubMode=${_selectedDeviceInfo == '7' ? 'local-hub' : _hubModeAddDevice}",
    );

    return true;
  }

  @override
  void dispose() {
    _serialSubscription?.cancel();
    _receiveTimer?.cancel();
    _hubListFinishTimer?.cancel();
    final hubListCompleter = _hubListCompleter;
    if (hubListCompleter != null && !hubListCompleter.isCompleted) {
      hubListCompleter.complete(List<int>.unmodifiable(_hubDeviceUids));
    }
    _deviceIdController.dispose();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  bool get _isHubBusy =>
      _isLearning || _isReceiving || _isTransmitting || _isRequestingHubList;

  Future<void> _refreshRoom() async {
    final deviceProvider = Provider.of<DeviceProvider>(context, listen: false);
    await deviceProvider.loadDevicesFromHive(widget.itemName);
    await _getSavedHubUid();
    if (mounted) setState(() {});
  }

  void _openDevice(Map<String, String> device) {
    final String info = device["deviceInfo"] ?? '';
    final String id = device["deviceId"] ?? '';
    final String name = device["name"] ?? 'دستگاه';

    Widget page;

    if (info == "3") {
      page = AioPage(deviceName: name, deviceId: deviceId);
    } else if (info == "12") {
      page = MotionPage(deviceName: name, deviceId: id);
    } else if (info == "5") {
      page = HeadLamp(
        deviceId: id,
        itemName: widget.itemName,
        deviceInfo: info,
      );
    } else if (info == "13") {
      page = SmokePage(deviceName: name, deviceId: deviceId);
    } else if (info == "14") {
      page = DoorsWindowsPage(deviceName: name, deviceId: deviceId);
    } else if (info == "11") {
      page = TemperatureAndHumidity(deviceName: name, deviceId: id);
    } else {
      page = ManageDevice(
        deviceId: id,
        itemName: widget.itemName,
        deviceInfo: info,
      );
    }

    Navigator.push(context, MaterialPageRoute(builder: (_) => page));
  }

  IconData _deviceIcon(String? code) {
    switch (code) {
      case '61':
      case '62':
      case '63':
      case '64':
      case '66':
        return Icons.toggle_on_rounded;
      case '12':
        return Icons.directions_run_rounded;
      case '13':
        return Icons.local_fire_department_rounded;
      case '14':
        return Icons.meeting_room_rounded;
      case '11':
        return Icons.thermostat_rounded;
      case '5':
        return Icons.lightbulb_outline_rounded;
      case '9':
        return Icons.settings_remote_rounded;
      case '7':
        return Icons.router_rounded;
      case '4':
        return Icons.bolt_rounded;
      case '3':
        return Icons.memory_rounded;
      default:
        return Icons.devices_other_rounded;
    }
  }

  Color _deviceAccent(BuildContext context, String? code) {
    final bool dark = Theme.of(context).brightness == Brightness.dark;
    switch (code) {
      case '61':
      case '62':
      case '63':
      case '64':
      case '66':
        return dark ? const Color(0xFFFFC857) : const Color(0xFFB7791F);
      case '12':
        return dark ? const Color(0xFF68D391) : const Color(0xFF2F855A);
      case '13':
        return dark ? const Color(0xFFFC8181) : const Color(0xFFC53030);
      case '14':
        return dark ? const Color(0xFF76E4F7) : const Color(0xFF0E7490);
      case '11':
        return dark ? const Color(0xFF90CDF4) : const Color(0xFF2B6CB0);
      case '5':
        return dark ? const Color(0xFFF6E05E) : const Color(0xFFB7791F);
      case '9':
      case '7':
        return dark ? const Color(0xFFB794F4) : const Color(0xFF6B46C1);
      default:
        return Theme.of(context).colorScheme.primary;
    }
  }

  String _busyStatusText() {
    if (_isTransmitting) return 'در حال Learn کلید / Trans...';
    if (_isLearning) return 'در حال شناسایی دستگاه...';
    if (_isReceiving) return 'در حال دریافت پیام‌ها...';
    if (_isRequestingHubList) return 'در حال دریافت لیست هاب...';
    return 'آماده';
  }

  Widget _buildOverviewCard({
    required BuildContext context,
    required bool connected,
    required int deviceCount,
  }) {
    final colorScheme = Theme.of(context).colorScheme;
    final bool dark = Theme.of(context).brightness == Brightness.dark;
    final bool hasHub = _cachedHubUid != null;
    final Color connectionColor = connected
        ? const Color(0xFF22A06B)
        : const Color(0xFFD64545);

    return Container(
      padding: const EdgeInsets.all(18),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(26),
        gradient: LinearGradient(
          begin: Alignment.topRight,
          end: Alignment.bottomLeft,
          colors: dark
              ? const [Color(0xFF22262D), Color(0xFF14171C)]
              : [colorScheme.primaryContainer, colorScheme.surface],
        ),
        border: Border.all(color: colorScheme.outlineVariant.withOpacity(0.65)),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withOpacity(dark ? 0.22 : 0.06),
            blurRadius: 24,
            offset: const Offset(0, 10),
          ),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Container(
                width: 50,
                height: 50,
                decoration: BoxDecoration(
                  color: colorScheme.primary.withOpacity(0.12),
                  borderRadius: BorderRadius.circular(16),
                ),
                child: Icon(
                  Icons.meeting_room_rounded,
                  color: colorScheme.primary,
                  size: 28,
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      widget.itemName,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontFamily: 'iransans',
                        fontSize: 20,
                        fontWeight: FontWeight.w900,
                        color: colorScheme.onSurface,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      'مدیریت دستگاه‌های این فضا',
                      style: TextStyle(
                        fontFamily: 'iransans',
                        fontSize: 12,
                        color: colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
              Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 7,
                ),
                decoration: BoxDecoration(
                  color: connectionColor.withOpacity(0.12),
                  borderRadius: BorderRadius.circular(999),
                  border: Border.all(color: connectionColor.withOpacity(0.30)),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Container(
                      width: 8,
                      height: 8,
                      decoration: BoxDecoration(
                        color: connectionColor,
                        shape: BoxShape.circle,
                      ),
                    ),
                    const SizedBox(width: 6),
                    Text(
                      connected ? 'متصل' : 'قطع',
                      style: TextStyle(
                        fontFamily: 'iransans',
                        fontSize: 11,
                        fontWeight: FontWeight.w800,
                        color: connectionColor,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 18),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              _OverviewChip(
                icon: Icons.devices_rounded,
                label: '$deviceCount دستگاه در اتاق',
              ),
              _OverviewChip(
                icon: Icons.storage_rounded,
                label: 'ظرفیت هاب: $_maxVasile UID',
              ),
              _OverviewChip(
                icon: hasHub
                    ? Icons.verified_rounded
                    : Icons.info_outline_rounded,
                label: hasHub
                    ? 'UID هاب: $_cachedHubUid'
                    : 'UID هاب هنوز شناسایی نشده',
              ),
            ],
          ),
          if (_isHubBusy) ...[
            const SizedBox(height: 16),
            ClipRRect(
              borderRadius: BorderRadius.circular(999),
              child: const LinearProgressIndicator(minHeight: 5),
            ),
            const SizedBox(height: 8),
            Text(
              _busyStatusText(),
              style: TextStyle(
                fontFamily: 'iransans',
                fontSize: 12,
                fontWeight: FontWeight.w700,
                color: colorScheme.onSurfaceVariant,
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildQuickActions(BuildContext context) {
    final bool disabled = _isLearning || _isReceiving || _isTransmitting;

    return LayoutBuilder(
      builder: (context, constraints) {
        final int columns = constraints.maxWidth >= 850
            ? 4
            : constraints.maxWidth >= 520
            ? 2
            : 2;
        final double gap = 10;
        final double itemWidth =
            (constraints.maxWidth - gap * (columns - 1)) / columns;

        return Wrap(
          spacing: gap,
          runSpacing: gap,
          children: [
            SizedBox(
              width: itemWidth,
              child: _QuickActionCard(
                icon: Icons.radar_rounded,
                title: 'Learn دستگاه',
                subtitle: 'Hub ابتدا دریافت می‌کند',
                emphasized: true,
                loading: _isLearning,
                onTap: disabled ? null : _sendLearnCommand,
              ),
            ),
            SizedBox(
              width: itemWidth,
              child: _QuickActionCard(
                icon: Icons.wifi_tethering_rounded,
                title: 'Learn کلید',
                subtitle: 'بعد از Learn فیزیکی / Trans',
                loading: _isTransmitting,
                onTap: disabled ? null : _sendTransCommand,
              ),
            ),
            SizedBox(
              width: itemWidth,
              child: _QuickActionCard(
                icon: Icons.list_alt_rounded,
                title: 'لیست هاب',
                subtitle: 'UIDهای ذخیره‌شده',
                loading: _isRequestingHubList,
                onTap: _isRequestingHubList
                    ? null
                    : () => _requestHubDeviceList(showResult: true),
              ),
            ),
            SizedBox(
              width: itemWidth,
              child: _QuickActionCard(
                icon: Icons.add_box_outlined,
                title: 'افزودن دستی',
                subtitle: 'ثبت UID و نوع دستگاه',
                onTap: disabled ? null : _showAddDeviceDialog,
              ),
            ),
          ],
        );
      },
    );
  }

  Widget _buildEmptyState(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    return Container(
      margin: const EdgeInsets.only(top: 8),
      padding: const EdgeInsets.fromLTRB(22, 30, 22, 26),
      decoration: BoxDecoration(
        color: colorScheme.surface,
        borderRadius: BorderRadius.circular(26),
        border: Border.all(color: colorScheme.outlineVariant.withOpacity(0.7)),
      ),
      child: Column(
        children: [
          Container(
            width: 82,
            height: 82,
            decoration: BoxDecoration(
              color: colorScheme.primary.withOpacity(0.10),
              shape: BoxShape.circle,
            ),
            child: Icon(
              Icons.devices_other_rounded,
              size: 40,
              color: colorScheme.primary,
            ),
          ),
          const SizedBox(height: 18),
          Text(
            'هنوز دستگاهی در ${widget.itemName} نیست',
            textAlign: TextAlign.center,
            style: TextStyle(
              fontFamily: 'iransans',
              fontSize: 17,
              fontWeight: FontWeight.w900,
              color: colorScheme.onSurface,
            ),
          ),
          const SizedBox(height: 8),
          Text(
            'برای دستگاه‌هایی که خودشان پیام Learn می‌فرستند «Learn دستگاه» را بزن؛ برای کلیدهای دارای Learn فیزیکی، ابتدا کلید را Learn کن و سپس «Learn کلید» را بزن.',
            textAlign: TextAlign.center,
            style: TextStyle(
              fontFamily: 'iransans',
              fontSize: 12,
              height: 1.9,
              color: colorScheme.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: 20),
          Wrap(
            alignment: WrapAlignment.center,
            spacing: 10,
            runSpacing: 10,
            children: [
              FilledButton.icon(
                onPressed: _isHubBusy ? null : _sendLearnCommand,
                icon: const Icon(Icons.radar_rounded),
                label: const Text('Learn دستگاه'),
              ),
              OutlinedButton.icon(
                onPressed: _isHubBusy ? null : _sendTransCommand,
                icon: const Icon(Icons.wifi_tethering_rounded),
                label: const Text('Learn کلید'),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildDeviceCard(BuildContext context, Map<String, String> device) {
    final colorScheme = Theme.of(context).colorScheme;
    final bool dark = Theme.of(context).brightness == Brightness.dark;
    final String deviceInfo = device['deviceInfo'] ?? '';
    final Color accent = _deviceAccent(context, deviceInfo);
    final String name = device['name'] ?? 'دستگاه';
    final String id = device['deviceId'] ?? '-';

    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: () => _openDevice(device),
        borderRadius: BorderRadius.circular(24),
        child: Ink(
          decoration: BoxDecoration(
            color: colorScheme.surface,
            borderRadius: BorderRadius.circular(24),
            border: Border.all(
              color: colorScheme.outlineVariant.withOpacity(0.65),
            ),
            boxShadow: [
              BoxShadow(
                color: Colors.black.withOpacity(dark ? 0.20 : 0.055),
                blurRadius: 18,
                offset: const Offset(0, 8),
              ),
            ],
          ),
          child: Padding(
            padding: const EdgeInsets.all(13),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Container(
                      width: 36,
                      height: 36,
                      decoration: BoxDecoration(
                        color: accent.withOpacity(0.12),
                        borderRadius: BorderRadius.circular(12),
                      ),
                      child: Icon(
                        _deviceIcon(deviceInfo),
                        color: accent,
                        size: 21,
                      ),
                    ),
                    const Spacer(),
                    PopupMenuButton<String>(
                      tooltip: 'گزینه‌های دستگاه',
                      icon: Icon(
                        Icons.more_horiz_rounded,
                        color: colorScheme.onSurfaceVariant,
                      ),
                      onSelected: (value) {
                        if (value == 'delete') {
                          _showDeleteDeviceDialog(id, name);
                        }
                      },
                      itemBuilder: (context) => const [
                        PopupMenuItem<String>(
                          value: 'delete',
                          child: Row(
                            children: [
                              Icon(
                                Icons.delete_outline_rounded,
                                color: Colors.red,
                              ),
                              SizedBox(width: 8),
                              Text('حذف دستگاه'),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
                const SizedBox(height: 7),
                Expanded(
                  child: Center(
                    child: Container(
                      constraints: const BoxConstraints(
                        maxHeight: 82,
                        maxWidth: 92,
                      ),
                      padding: const EdgeInsets.all(8),
                      decoration: BoxDecoration(
                        color: accent.withOpacity(dark ? 0.08 : 0.055),
                        borderRadius: BorderRadius.circular(18),
                      ),
                      child: Image.asset(
                        device['image'] ?? 'assets/unknown-device.jpg',
                        fit: BoxFit.contain,
                        errorBuilder: (_, __, ___) => Icon(
                          _deviceIcon(deviceInfo),
                          size: 42,
                          color: accent,
                        ),
                      ),
                    ),
                  ),
                ),
                const SizedBox(height: 10),
                Text(
                  name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  textAlign: TextAlign.start,
                  style: TextStyle(
                    fontFamily: 'iransans',
                    fontSize: 14,
                    fontWeight: FontWeight.w900,
                    color: colorScheme.onSurface,
                  ),
                ),
                const SizedBox(height: 7),
                Row(
                  children: [
                    Expanded(
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 9,
                          vertical: 6,
                        ),
                        decoration: BoxDecoration(
                          color: accent.withOpacity(0.10),
                          borderRadius: BorderRadius.circular(10),
                        ),
                        child: Text(
                          'UID: $id',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontFamily: 'iransans',
                            fontSize: 10.5,
                            fontWeight: FontWeight.w800,
                            color: accent,
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(width: 7),
                    Icon(
                      Icons.arrow_back_ios_new_rounded,
                      size: 14,
                      color: colorScheme.onSurfaceVariant,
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

  Future<void> _showMoreActionsSheet() async {
    if (!mounted) return;
    final colorScheme = Theme.of(context).colorScheme;

    await showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
      ),
      builder: (sheetContext) {
        return SafeArea(
          top: false,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 22),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  'ابزارهای بیشتر',
                  style: TextStyle(
                    fontFamily: 'iransans',
                    fontSize: 18,
                    fontWeight: FontWeight.w900,
                    color: colorScheme.onSurface,
                  ),
                ),
                const SizedBox(height: 10),
                ListTile(
                  leading: const Icon(Icons.mark_email_unread_outlined),
                  title: const Text('دریافت پیام‌ها برای ۱ دقیقه'),
                  subtitle: const Text('برای بررسی پیام‌های دریافتی دستگاه‌ها'),
                  onTap: () {
                    Navigator.pop(sheetContext);
                    _startReceiving();
                  },
                ),
                ListTile(
                  leading: const Icon(Icons.add_circle_outline_rounded),
                  title: const Text('افزودن دستی دستگاه'),
                  subtitle: const Text('UID و نوع دستگاه را دستی وارد کن'),
                  onTap: () {
                    Navigator.pop(sheetContext);
                    _showAddDeviceDialog();
                  },
                ),
                const Divider(),
                ListTile(
                  leading: const Icon(
                    Icons.delete_sweep_outlined,
                    color: Colors.red,
                  ),
                  title: const Text(
                    'پاک کردن همه دستگاه‌های هاب',
                    style: TextStyle(
                      color: Colors.red,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  subtitle: const Text(
                    'این عملیات روی همه Roomها اثر می‌گذارد',
                  ),
                  onTap: () {
                    Navigator.pop(sheetContext);
                    _sendClearCommand();
                  },
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final connectionProvider = Provider.of<ConnectionProvider>(context);
    final deviceProvider = Provider.of<DeviceProvider>(context);
    final themeProvider = Provider.of<ThemeProvider>(context);
    final colorScheme = Theme.of(context).colorScheme;
    final devices = deviceProvider.getDevices(widget.itemName);
    final double width = MediaQuery.of(context).size.width;
    final bool isWide = width >= 700;

    return Scaffold(
      backgroundColor: themeProvider.isDarkMode
          ? const Color(0xFF0D1117)
          : const Color(0xFFF6F8FA),
      appBar: AppBar(
        elevation: 0,
        scrolledUnderElevation: 0,
        backgroundColor: Colors.transparent,
        foregroundColor: colorScheme.onSurface,
        titleSpacing: 8,
        title: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              widget.itemName,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                fontFamily: 'iransans',
                fontSize: 18,
                fontWeight: FontWeight.w900,
              ),
            ),
            Text(
              '${devices.length} دستگاه',
              style: TextStyle(
                fontFamily: 'iransans',
                fontSize: 10.5,
                fontWeight: FontWeight.w600,
                color: colorScheme.onSurfaceVariant,
              ),
            ),
          ],
        ),
        actions: [
          IconButton(
            tooltip: themeProvider.isDarkMode ? 'حالت روشن' : 'حالت تاریک',
            onPressed: _toggleDarkMode,
            icon: Icon(
              themeProvider.isDarkMode
                  ? Icons.light_mode_rounded
                  : Icons.dark_mode_rounded,
            ),
          ),
          IconButton(
            tooltip: 'ابزارهای بیشتر',
            onPressed: _showMoreActionsSheet,
            icon: const Icon(Icons.more_vert_rounded),
          ),
          const SizedBox(width: 4),
        ],
      ),
      body: SafeArea(
        child: RefreshIndicator(
          onRefresh: _refreshRoom,
          child: CustomScrollView(
            physics: const AlwaysScrollableScrollPhysics(
              parent: BouncingScrollPhysics(),
            ),
            slivers: [
              SliverToBoxAdapter(
                child: Center(
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 1180),
                    child: Padding(
                      padding: EdgeInsets.fromLTRB(
                        isWide ? 24 : 14,
                        8,
                        isWide ? 24 : 14,
                        0,
                      ),
                      child: _buildOverviewCard(
                        context: context,
                        connected: connectionProvider.isConnected,
                        deviceCount: devices.length,
                      ),
                    ),
                  ),
                ),
              ),
              SliverToBoxAdapter(
                child: Center(
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 1180),
                    child: Padding(
                      padding: EdgeInsets.fromLTRB(
                        isWide ? 24 : 14,
                        16,
                        isWide ? 24 : 14,
                        0,
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Row(
                            children: [
                              Text(
                                'دسترسی سریع',
                                style: TextStyle(
                                  fontFamily: 'iransans',
                                  fontSize: 16,
                                  fontWeight: FontWeight.w900,
                                  color: colorScheme.onSurface,
                                ),
                              ),
                              const Spacer(),
                              if (!connectionProvider.isConnected)
                                Text(
                                  'هاب متصل نیست',
                                  style: TextStyle(
                                    fontFamily: 'iransans',
                                    fontSize: 11,
                                    fontWeight: FontWeight.w700,
                                    color: colorScheme.error,
                                  ),
                                ),
                            ],
                          ),
                          const SizedBox(height: 10),
                          _buildQuickActions(context),
                          const SizedBox(height: 22),
                          Row(
                            children: [
                              Text(
                                'دستگاه‌های ${widget.itemName}',
                                style: TextStyle(
                                  fontFamily: 'iransans',
                                  fontSize: 16,
                                  fontWeight: FontWeight.w900,
                                  color: colorScheme.onSurface,
                                ),
                              ),
                              const Spacer(),
                              Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 10,
                                  vertical: 5,
                                ),
                                decoration: BoxDecoration(
                                  color: colorScheme.primary.withOpacity(0.10),
                                  borderRadius: BorderRadius.circular(999),
                                ),
                                child: Text(
                                  '${devices.length}',
                                  style: TextStyle(
                                    fontFamily: 'iransans',
                                    fontSize: 11,
                                    fontWeight: FontWeight.w900,
                                    color: colorScheme.primary,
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
              ),
              if (devices.isEmpty)
                SliverToBoxAdapter(
                  child: Center(
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 720),
                      child: Padding(
                        padding: EdgeInsets.fromLTRB(
                          isWide ? 24 : 14,
                          12,
                          isWide ? 24 : 14,
                          110,
                        ),
                        child: _buildEmptyState(context),
                      ),
                    ),
                  ),
                )
              else
                SliverPadding(
                  padding: EdgeInsets.fromLTRB(
                    isWide ? 24 : 14,
                    12,
                    isWide ? 24 : 14,
                    110,
                  ),
                  sliver: SliverGrid(
                    delegate: SliverChildBuilderDelegate(
                      (context, index) =>
                          _buildDeviceCard(context, devices[index]),
                      childCount: devices.length,
                    ),
                    gridDelegate: SliverGridDelegateWithMaxCrossAxisExtent(
                      maxCrossAxisExtent: isWide ? 280 : 230,
                      mainAxisSpacing: 12,
                      crossAxisSpacing: 12,
                      childAspectRatio: isWide ? 0.96 : 0.82,
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
      floatingActionButton: FloatingActionButton.extended(
        onPressed: _isHubBusy ? null : _sendLearnCommand,
        tooltip: 'افزودن دستگاه با Learn RX',
        icon: _isLearning
            ? const SizedBox(
                width: 18,
                height: 18,
                child: CircularProgressIndicator(strokeWidth: 2),
              )
            : const Icon(Icons.add_rounded),
        label: Text(
          _isLearning ? 'در حال Learn...' : 'افزودن دستگاه',
          style: const TextStyle(
            fontFamily: 'iransans',
            fontWeight: FontWeight.w900,
          ),
        ),
      ),
      floatingActionButtonLocation: FloatingActionButtonLocation.endFloat,
    );
  }

  int _getCrossAxisCount(BuildContext context) {
    final width = MediaQuery.of(context).size.width;
    if (width > 1200) return 4;
    if (width > 600) return 3;
    return 2;
  }

  double _getChildAspectRatio(BuildContext context) {
    final width = MediaQuery.of(context).size.width;
    if (width > 1200) return 0.85; // for desktop
    if (width > 600) return 0.9; // for tablet
    return 1.0; // for mobile
  }
}

class _OverviewChip extends StatelessWidget {
  final IconData icon;
  final String label;

  const _OverviewChip({required this.icon, required this.label});

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      decoration: BoxDecoration(
        color: colorScheme.surface.withOpacity(0.72),
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: colorScheme.outlineVariant.withOpacity(0.65)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 16, color: colorScheme.primary),
          const SizedBox(width: 6),
          Text(
            label,
            style: TextStyle(
              fontFamily: 'iransans',
              fontSize: 10.5,
              fontWeight: FontWeight.w700,
              color: colorScheme.onSurfaceVariant,
            ),
          ),
        ],
      ),
    );
  }
}

class _QuickActionCard extends StatelessWidget {
  final IconData icon;
  final String title;
  final String subtitle;
  final VoidCallback? onTap;
  final bool emphasized;
  final bool loading;

  const _QuickActionCard({
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.onTap,
    this.emphasized = false,
    this.loading = false,
  });

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final bool enabled = onTap != null;
    final Color accent = emphasized
        ? colorScheme.primary
        : colorScheme.onSurfaceVariant;

    return Opacity(
      opacity: enabled ? 1 : 0.55,
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          onTap: onTap,
          borderRadius: BorderRadius.circular(20),
          child: Ink(
            padding: const EdgeInsets.all(13),
            decoration: BoxDecoration(
              color: emphasized
                  ? colorScheme.primary.withOpacity(0.10)
                  : colorScheme.surface,
              borderRadius: BorderRadius.circular(20),
              border: Border.all(
                color: emphasized
                    ? colorScheme.primary.withOpacity(0.28)
                    : colorScheme.outlineVariant.withOpacity(0.70),
              ),
            ),
            child: Row(
              children: [
                Container(
                  width: 42,
                  height: 42,
                  decoration: BoxDecoration(
                    color: accent.withOpacity(0.12),
                    borderRadius: BorderRadius.circular(14),
                  ),
                  child: loading
                      ? Padding(
                          padding: const EdgeInsets.all(11),
                          child: CircularProgressIndicator(
                            strokeWidth: 2.2,
                            color: accent,
                          ),
                        )
                      : Icon(icon, color: accent, size: 23),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontFamily: 'iransans',
                          fontSize: 12.5,
                          fontWeight: FontWeight.w900,
                          color: colorScheme.onSurface,
                        ),
                      ),
                      const SizedBox(height: 3),
                      Text(
                        subtitle,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontFamily: 'iransans',
                          fontSize: 9.5,
                          height: 1.35,
                          color: colorScheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
