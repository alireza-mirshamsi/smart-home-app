import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:flutter/services.dart';
import 'package:flutter_serial_communication/models/device_info.dart';
import 'package:topaz/providers/connection_provider.dart';
import 'package:topaz/providers/device_provider.dart';
import 'package:topaz/providers/theme_provider.dart';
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
  const TabScreen({required this.itemName});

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

  int? _getSavedHubUid() {
    final savedDevices = Provider.of<DeviceProvider>(
      context,
      listen: false,
    ).getDevices(widget.itemName);

    for (final device in savedDevices) {
      if (device["deviceInfo"] == "7") {
        final hubUid = _parseNumber(device["deviceId"]);
        if (hubUid != null && hubUid > 0 && hubUid <= 0xFFFF) {
          return hubUid;
        }
      }
    }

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
    Provider.of<DeviceProvider>(
      context,
      listen: false,
    ).loadDevicesFromHive(widget.itemName);
    _loadDevicesFromHive();
    _checkAndConnectToDevice();
    _setupSerialListener();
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

    final int? hubUid = _getSavedHubUid();

    if (hubUid == null) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text(
              "UID هاب اصلی پیدا نشد. ابتدا هاب اصلی را دستی اضافه کنید.",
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
    List<DeviceInfo> devices = await _serialService.getAvailableDevices();
    if (devices.isNotEmpty) {
      bool isConnectionSuccess = await _serialService.connect(
        devices.first,
        115200,
      );
      if (isConnectionSuccess) {
        Provider.of<ConnectionProvider>(
          context,
          listen: false,
        ).setConnectionStatus(true);
        debugPrint("اتصال به دستگاه ${devices.first.deviceName} برقرار شد");
      } else {
        debugPrint("اتصال به دستگاه ناموفق بود");
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text("اتصال به دستگاه ناموفق بود")),
        );
      }
    } else {
      debugPrint("هیچ دستگاهی یافت نشد");
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text("هیچ دستگاهی یافت نشد")));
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

    // طبق فایل MODES:
    // RX mode 7 = go to learn rx
    // state1 = 1 برای one way learn
    // state1 = 2 برای two way learn
    //
    // برای دکمه «افزودن دستگاه» حالت two way مناسب‌تر است؛
    // یعنی هاب ابتدا وارد Learn RX می‌شود و بعد از دریافت دستگاه، Learn TX را هم انجام می‌دهد.
    const int learnRxMode = 7;
    const int twoWayLearn = 2;

    final bool isMessageSent = await _sendHubDirectCommand(
      mode: learnRxMode,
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

    // طبق فایل MODES:
    // RX mode 11 = go to learn tx
    // state1 = 1 برای one way learn
    // state1 = 2 برای two way learn
    //
    // وقتی کاربر روی کلید فیزیکی، حالت Learn را فعال می‌کند و در اپ دکمه Trans را می‌زند،
    // اگر state1 فقط 1 باشد، هاب فقط TX انجام می‌دهد و اپ لزوماً پیامی برای اضافه‌کردن دستگاه دریافت نمی‌کند.
    // بنابراین برای اضافه‌شدن خودکار دستگاه، Trans را به صورت two way می‌فرستیم:
    // اول TX برای یاد دادن هاب به دستگاه، بعد RX برای گرفتن uid/deviceCode از دستگاه.
    const int learnTxMode = 11;
    const int twoWayLearn = 2;

    if (!mounted) return;

    setState(() {
      _isTransmitting = true;
      _isReceiving = true;
    });

    try {
      final bool isMessageSent = await _sendHubDirectCommand(
        mode: learnTxMode,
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

  _sendClearCommand() async {
    String command = "CLEAR\r";
    bool isMessageSent = await _serialService.write(command);
    debugPrint("Is CLEAR Command Sent: $isMessageSent");
  }

  void _toggleDarkMode() {
    Provider.of<ThemeProvider>(context, listen: false).toggleTheme();
  }

  // Show confirmation dialog for device deletion
  void _showDeleteDeviceDialog(String deviceId, String deviceName) {
    showDialog(
      context: context,
      builder: (context) {
        final themeProvider = Provider.of<ThemeProvider>(context);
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
              onPressed: () => Navigator.of(context).pop(),
              child: const Text('لغو', style: TextStyle(color: Colors.grey)),
            ),
            ElevatedButton(
              onPressed: () {
                Provider.of<DeviceProvider>(
                  context,
                  listen: false,
                ).removeDevice(deviceId, widget.itemName);
                Navigator.of(context).pop();
                ScaffoldMessenger.of(context).showSnackBar(
                  SnackBar(
                    content: Text('دستگاه $deviceName با موفقیت حذف شد'),
                  ),
                );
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
                  onPressed: () {
                    _addDeviceManually();
                    Navigator.of(context).pop();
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

  void _addDeviceManually() {
    String inputDeviceId = _deviceIdController.text.trim();

    // بررسی خالی نبودن Device ID
    if (inputDeviceId.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text("لطفاً شناسه دستگاه را وارد کنید")),
      );
      return;
    }

    // بررسی تکراری نبودن Device ID
    bool deviceExists = Provider.of<DeviceProvider>(context, listen: false)
        .getDevices(widget.itemName)
        .any((device) => device["deviceId"] == inputDeviceId);

    if (deviceExists) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text("دستگاه با این شناسه قبلاً اضافه شده است"),
        ),
      );
      return;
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

    // افزودن دستگاه
    Provider.of<DeviceProvider>(
      context,
      listen: false,
    ).addDevice(deviceData, widget.itemName);

    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('دستگاه $deviceName با موفقیت اضافه شد')),
    );

    debugPrint("Device manually added: $deviceName with ID $inputDeviceId");
  }

  @override
  void dispose() {
    _serialSubscription?.cancel();
    _receiveTimer?.cancel();
    _deviceIdController.dispose();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final connectionProvider = Provider.of<ConnectionProvider>(context);
    final isTablet = MediaQuery.of(context).size.width > 600;
    final themeProvider = Provider.of<ThemeProvider>(context);
    final deviceProvider = Provider.of<DeviceProvider>(context);

    return Scaffold(
      appBar: AppBar(
        title: Text(
          widget.itemName,
          style: TextStyle(
            fontSize: isTablet ? 30 : 20,
            fontWeight: FontWeight.bold,
            color: Colors.black,
          ),
        ),
        backgroundColor: themeProvider.isDarkMode
            ? Colors.grey[900]
            : Colors.amber[700],
        actions: [
          IconButton(
            icon: Icon(
              Icons.send,
              color: Colors.white,
              size: isTablet ? 28 : 24,
            ),
            tooltip: 'گیرنده با واسطه',
            onPressed: _startReceiving,
          ),
          IconButton(
            icon: Icon(
              Icons.call_received,
              color: Colors.white,
              size: isTablet ? 28 : 24,
            ),
            tooltip: 'فرستنده',
            onPressed: _sendTransCommand,
          ),
          IconButton(
            icon: Icon(
              Icons.restore_from_trash,
              color: Colors.white,
              size: isTablet ? 28 : 24,
            ),
            tooltip: 'پاک کردن',
            onPressed: _sendClearCommand,
          ),
          IconButton(
            icon: Icon(
              Icons.add_circle_outline,
              color: Colors.white,
              size: isTablet ? 28 : 24,
            ),
            tooltip: 'افزودن دستی دستگاه',
            onPressed: _showAddDeviceDialog,
          ),
        ],
      ),
      body: SafeArea(
        child: deviceProvider.getDevices(widget.itemName).isEmpty
            ? Center(
                child: AnimatedOpacity(
                  opacity: 1.0,
                  duration: const Duration(milliseconds: 500),
                  child: Container(
                    padding: const EdgeInsets.all(24.0),
                    decoration: BoxDecoration(
                      color: themeProvider.isDarkMode
                          ? Colors.grey[850]
                          : Colors.grey[200],
                      borderRadius: BorderRadius.circular(16.0),
                      boxShadow: const [
                        BoxShadow(
                          color: Colors.black12,
                          blurRadius: 8.0,
                          offset: Offset(0, 2),
                        ),
                      ],
                    ),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          Icons.device_unknown,
                          size: 60,
                          color: themeProvider.isDarkMode
                              ? Colors.yellow[300]
                              : Colors.yellow[800],
                        ),
                        const SizedBox(height: 16.0),
                        Text(
                          "هیچ دستگاهی یافت نشد",
                          style: TextStyle(
                            fontSize: 20,
                            fontWeight: FontWeight.bold,
                            color: themeProvider.isDarkMode
                                ? Colors.yellow[300]
                                : Colors.yellow[800],
                          ),
                          textAlign: TextAlign.center,
                        ),
                        const SizedBox(height: 8.0),
                        Text(
                          "لطفاً دستگاه را متصل کنید یا دوباره تلاش کنید",
                          style: TextStyle(
                            fontSize: 14,
                            color: themeProvider.isDarkMode
                                ? Colors.grey[500]
                                : Colors.grey[700],
                          ),
                          textAlign: TextAlign.center,
                        ),
                      ],
                    ),
                  ),
                ),
              )
            : GridView.builder(
                padding: EdgeInsets.all(isTablet ? 20.0 : 16.0),
                gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                  crossAxisCount: _getCrossAxisCount(context),
                  crossAxisSpacing: isTablet ? 16.0 : 12.0,
                  mainAxisSpacing: isTablet ? 16.0 : 12.0,
                  childAspectRatio: _getChildAspectRatio(context),
                ),
                itemCount: deviceProvider.getDevices(widget.itemName).length,
                itemBuilder: (context, index) {
                  final device = deviceProvider.getDevices(
                    widget.itemName,
                  )[index];
                  return Stack(
                    children: [
                      GestureDetector(
                        onTap: () {
                          if (device["deviceInfo"] == "12") {
                            Navigator.push(
                              context,
                              MaterialPageRoute(
                                builder: (context) => MotionPage(
                                  deviceName: device["name"]!,
                                  deviceId: device["deviceId"]!,
                                ),
                              ),
                            );
                          } else if (device["deviceInfo"] == "5") {
                            Navigator.push(
                              context,
                              MaterialPageRoute(
                                builder: (context) => HeadLamp(
                                  deviceId: device["deviceId"]!,
                                  itemName: widget.itemName,
                                  deviceInfo: device["deviceInfo"]!,
                                ),
                              ),
                            );
                          } else if (device["deviceInfo"] == "13") {
                            Navigator.push(
                              context,
                              MaterialPageRoute(
                                builder: (context) =>
                                    SmokePage(deviceName: device["name"]!),
                              ),
                            );
                          } else if (device["deviceInfo"] == "14") {
                            Navigator.push(
                              context,
                              MaterialPageRoute(
                                builder: (context) => DoorsWindowsPage(
                                  deviceName: device["name"]!,
                                ),
                              ),
                            );
                          } else if (device["deviceInfo"] == "11") {
                            Navigator.push(
                              context,
                              MaterialPageRoute(
                                builder: (context) => TemperatureAndHumidity(
                                  deviceName: device["name"]!,
                                  deviceId: device["deviceId"]!,
                                ),
                              ),
                            );
                          } else if ([
                            "5",
                            "9",
                            "7",
                          ].contains(device["deviceInfo"])) {
                            Navigator.push(
                              context,
                              MaterialPageRoute(
                                builder: (context) => ManageDevice(
                                  deviceId: device["deviceId"]!,
                                  itemName: widget.itemName,
                                  deviceInfo: device["deviceInfo"]!,
                                ),
                              ),
                            );
                          } else {
                            Navigator.push(
                              context,
                              MaterialPageRoute(
                                builder: (context) => ManageDevice(
                                  deviceId: device["deviceId"]!,
                                  itemName: widget.itemName,
                                  deviceInfo: device["deviceInfo"]!,
                                ),
                              ),
                            );
                          }
                        },
                        child: AnimatedContainer(
                          duration: const Duration(milliseconds: 200),
                          child: Card(
                            elevation: themeProvider.isDarkMode ? 8.0 : 6.0,
                            shadowColor: themeProvider.isDarkMode
                                ? Colors.black54
                                : Colors.grey.withOpacity(0.3),
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(
                                isTablet ? 20.0 : 16.0,
                              ),
                              side: BorderSide(
                                color: themeProvider.isDarkMode
                                    ? Colors.grey[700]!
                                    : Colors.grey[300]!,
                                width: 0.5,
                              ),
                            ),
                            color: themeProvider.isDarkMode
                                ? Colors.grey[850]
                                : Colors.white,
                            child: Container(
                              padding: EdgeInsets.symmetric(
                                horizontal: isTablet ? 16 : 12,
                                vertical: isTablet ? 20 : 16,
                              ),
                              child: Column(
                                mainAxisAlignment: MainAxisAlignment.center,
                                crossAxisAlignment: CrossAxisAlignment.center,
                                children: [
                                  Container(
                                    height: isTablet ? 100 : 70,
                                    width: isTablet ? 100 : 70,
                                    padding: const EdgeInsets.all(8),
                                    decoration: BoxDecoration(
                                      color: themeProvider.isDarkMode
                                          ? Colors.grey[800]
                                          : Colors.grey[100],
                                      borderRadius: BorderRadius.circular(
                                        isTablet ? 16 : 12,
                                      ),
                                      border: Border.all(
                                        color: themeProvider.isDarkMode
                                            ? Colors.grey[600]!
                                            : Colors.grey[300]!,
                                        width: 1,
                                      ),
                                    ),
                                    child: Image.asset(
                                      device["image"]!,
                                      fit: BoxFit.contain,
                                      errorBuilder:
                                          (context, error, stackTrace) {
                                            return Icon(
                                              Icons.device_unknown,
                                              size: isTablet ? 50 : 35,
                                              color: themeProvider.isDarkMode
                                                  ? Colors.grey[500]
                                                  : Colors.grey[600],
                                            );
                                          },
                                    ),
                                  ),
                                  SizedBox(height: isTablet ? 16.0 : 12.0),
                                  Container(
                                    width: double.infinity,
                                    child: Text(
                                      device["name"]!,
                                      style: TextStyle(
                                        fontSize: isTablet ? 18 : 14,
                                        fontWeight: FontWeight.bold,
                                        color: themeProvider.isDarkMode
                                            ? Colors.grey[100]
                                            : Colors.grey[800],
                                        height: 1.2,
                                      ),
                                      textAlign: TextAlign.center,
                                      maxLines: 2,
                                      overflow: TextOverflow.ellipsis,
                                    ),
                                  ),
                                  SizedBox(height: isTablet ? 8.0 : 6.0),
                                  Container(
                                    padding: EdgeInsets.symmetric(
                                      horizontal: isTablet ? 12 : 8,
                                      vertical: isTablet ? 6 : 4,
                                    ),
                                    decoration: BoxDecoration(
                                      color: themeProvider.isDarkMode
                                          ? Colors.amber[800]?.withOpacity(0.2)
                                          : Colors.amber[100],
                                      borderRadius: BorderRadius.circular(
                                        isTablet ? 12 : 8,
                                      ),
                                      border: Border.all(
                                        color: themeProvider.isDarkMode
                                            ? Colors.amber[600]!
                                            : Colors.amber[300]!,
                                        width: 1,
                                      ),
                                    ),
                                    child: Text(
                                      "ID: ${device["deviceId"]!}",
                                      style: TextStyle(
                                        fontSize: isTablet ? 13 : 11,
                                        fontWeight: FontWeight.w600,
                                        color: themeProvider.isDarkMode
                                            ? Colors.amber[300]
                                            : Colors.amber[800],
                                        letterSpacing: 0.5,
                                      ),
                                      textAlign: TextAlign.center,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                      ),
                      Positioned(
                        top: isTablet ? 12 : 8,
                        right: isTablet ? 12 : 8,
                        child: Container(
                          decoration: BoxDecoration(
                            borderRadius: BorderRadius.circular(
                              isTablet ? 12 : 8,
                            ),
                          ),
                          child: IconButton(
                            icon: Icon(
                              Icons.close_rounded,
                              color: Colors.red[600],
                              size: isTablet ? 23 : 20,
                            ),
                            onPressed: () => _showDeleteDeviceDialog(
                              device["deviceId"]!,
                              device["name"]!,
                            ),
                            padding: EdgeInsets.all(isTablet ? 8 : 4),
                            tooltip: 'حذف دستگاه',
                          ),
                        ),
                      ),
                    ],
                  );
                },
              ),
      ),
      floatingActionButton: FloatingActionButton.extended(
        onPressed: _isLearning || _isReceiving || _isTransmitting
            ? null
            : _sendLearnCommand,
        backgroundColor: _isLearning || _isReceiving || _isTransmitting
            ? Colors.grey
            : Colors.amber,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(12.0),
        ),
        label: Row(
          children: [
            if (_isLearning || _isTransmitting)
              const SizedBox(
                width: 16,
                height: 16,
                child: CircularProgressIndicator(
                  strokeWidth: 2,
                  valueColor: AlwaysStoppedAnimation<Color>(Colors.black),
                ),
              ),
            const SizedBox(width: 8),
            Text(
              _isTransmitting
                  ? "در حال Trans..."
                  : (_isLearning ? "در حال شناسایی..." : "افزودن دستگاه"),
              style: const TextStyle(
                fontSize: 16,
                fontWeight: FontWeight.bold,
                color: Colors.black,
              ),
            ),
          ],
        ),
        icon: Icon(
          _isLearning || _isTransmitting ? Icons.hourglass_empty : Icons.add,
          color: Colors.black,
        ),
        elevation: 6,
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
