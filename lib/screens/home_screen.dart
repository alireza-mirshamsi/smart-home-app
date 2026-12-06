import 'dart:async';
import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:hive/hive.dart';
import 'package:provider/provider.dart';
import 'package:flutter_serial_communication/flutter_serial_communication.dart';
import 'package:flutter_serial_communication/models/device_info.dart';
import 'package:flutter_foreground_task/flutter_foreground_task.dart';
import 'package:shamsi_date/shamsi_date.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:topaz/providers/connection_provider.dart';
import 'package:topaz/providers/device_provider.dart';
import 'package:topaz/providers/theme_provider.dart';
import 'package:topaz/screens/live_room.dart';
import 'package:topaz/screens/scenarios_screen.dart';
import 'package:topaz/screens/settings_screen.dart';
import 'package:topaz/config/responsive.dart';

// Callback function for foreground task
// @pragma('vm:entry-point')
// void startCallback() {
//   FlutterForegroundTask.setTaskHandler(SerialTaskHandler());
// }

class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key});

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> with WidgetsBindingObserver {
  final _flutterSerialCommunicationPlugin = FlutterSerialCommunication();
  List<DeviceInfo> connectedDevices = [];
  List<String> receivedMessages = [];
  late Timer _timer;
  String _currentTime = DateTime.now().toString().substring(11, 19);
  String _currentDate =
      Jalali.now().formatter.wN +
      '، ' +
      Jalali.now().day.toString() +
      ' ' +
      Jalali.now().formatter.mN +
      ' ' +
      Jalali.now().year.toString();
  int _selectedIndex = 0;
  StreamSubscription? _messageSubscription;
  List<int> receivedBytesBuffer = [];
  bool isConnected = false;

  // UID هاب اصلی به صورت سراسری برای تمام Roomها ذخیره می‌شود.
  // TabScreen نیز همین کلید را می‌خواند.
  static const String _mainHubUidPrefsKey = 'main_hub_uid';
  int? _mainHubUid;
  bool _isConnecting = false;
  String _hubJsonReceiveBuffer = '';
  StreamSubscription? _uiSerialSubscription;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _setupUiSerialListener();
    _initializeForegroundTask();
    _initializeHubAndConnection();
    _flutterSerialCommunicationPlugin
        .getDeviceConnectionListener()
        .receiveBroadcastStream()
        .listen((event) {
          if (!mounted) return;
          Provider.of<ConnectionProvider>(
            context,
            listen: false,
          ).setConnectionStatus(event);
          isConnected = event;

          if (event) {}
        });
    _timer = Timer.periodic(const Duration(seconds: 1), (timer) {
      if (mounted) {
        setState(() {
          _currentTime = DateTime.now().toString().substring(11, 19);
          _currentDate =
              Jalali.now().formatter.wN +
              '، ' +
              Jalali.now().day.toString() +
              ' ' +
              Jalali.now().formatter.mN +
              ' ' +
              Jalali.now().year.toString();
        });
      }
    });
    Provider.of<DeviceProvider>(
      context,
      listen: false,
    ).loadDevicesFromHive('default_item');
    _loadMessagesFromHive();
  }

  Future<void> _initializeHubAndConnection() async {
    await _loadMainHubUid();
    await _checkAndConnectToDevice();
  }

  Future<void> _loadMainHubUid() async {
    final prefs = await SharedPreferences.getInstance();
    final int? savedUid = prefs.getInt(_mainHubUidPrefsKey);

    if (savedUid != null && savedUid > 0 && savedUid <= 0xFFFF) {
      if (mounted) {
        setState(() {
          _mainHubUid = savedUid;
        });
      } else {
        _mainHubUid = savedUid;
      }
      debugPrint('Main Hub UID loaded: $savedUid');
      return;
    }

    if (savedUid != null) {
      await prefs.remove(_mainHubUidPrefsKey);
    }
    _mainHubUid = null;
  }

  Future<void> _saveMainHubUid(int uid) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt(_mainHubUidPrefsKey, uid);

    if (mounted) {
      setState(() {
        _mainHubUid = uid;
      });
    } else {
      _mainHubUid = uid;
    }

    debugPrint('Main Hub UID saved globally: $uid');
  }

  bool _tryDetectMainHubUidFromJson(Map<String, dynamic> data) {
    // در firmware فعلی، send_json مقدار password_rx_uid خود Hub را
    // داخل فیلد maqsad قرار می‌دهد. بنابراین بدون تغییر main.c می‌توانیم
    // UID هاب را از هر پیام JSON معتبر دریافت‌شده روی USB یاد بگیریم.
    final dynamic rawUid = data['maqsad'];
    final int? uid = rawUid is int
        ? rawUid
        : int.tryParse(rawUid?.toString() ?? '');

    if (uid == null || uid <= 0 || uid > 0xFFFF) {
      return false;
    }

    if (_mainHubUid != uid) {
      unawaited(_saveMainHubUid(uid));
      debugPrint('Main Hub UID detected from JSON maqsad: $uid');
    }

    return true;
  }

  void _setupUiSerialListener() {
    _uiSerialSubscription?.cancel();
    _uiSerialSubscription = _flutterSerialCommunicationPlugin
        .getSerialMessageListener()
        .receiveBroadcastStream()
        .listen(
          (event) {
            try {
              final String chunk = utf8.decode(
                List<int>.from(event),
                allowMalformed: true,
              );
              _hubJsonReceiveBuffer += chunk;

              while (true) {
                final int start = _hubJsonReceiveBuffer.indexOf('{');
                if (start == -1) break;
                final int end = _hubJsonReceiveBuffer.indexOf('}', start + 1);
                if (end == -1) break;

                final String jsonMessage = _hubJsonReceiveBuffer
                    .substring(start, end + 1)
                    .trim();
                _hubJsonReceiveBuffer = _hubJsonReceiveBuffer.substring(
                  end + 1,
                );

                try {
                  final dynamic decoded = jsonDecode(jsonMessage);
                  if (decoded is Map<String, dynamic>) {
                    _tryDetectMainHubUidFromJson(decoded);
                  }
                } catch (e) {
                  debugPrint('HomeScreen JSON parse error: $e');
                }

                if (mounted) {
                  setState(() {
                    receivedMessages.add(jsonMessage);
                    if (receivedMessages.length > 100) {
                      receivedMessages.removeAt(0);
                    }
                  });
                }
              }

              if (_hubJsonReceiveBuffer.length > 4096 &&
                  !_hubJsonReceiveBuffer.contains('{')) {
                _hubJsonReceiveBuffer = '';
              }
            } catch (e) {
              debugPrint('HomeScreen serial parse error: $e');
            }
          },
          onError: (error) {
            debugPrint('HomeScreen serial listener error: $error');
          },
        );
  }

  Future<void> _initializeSerialConnection() async {
    await _checkAndConnectToDevice();

    _messageSubscription?.cancel();
    _messageSubscription = _flutterSerialCommunicationPlugin
        .getSerialMessageListener()
        .receiveBroadcastStream()
        .listen(
          (event) {
            receivedBytesBuffer.addAll(event);
            int endIndex = receivedBytesBuffer.indexOf(0x46);
            if (endIndex != -1) {
              int startIndex = receivedBytesBuffer.lastIndexOf(0x23, endIndex);
              if (startIndex != -1) {
                String message = utf8
                    .decode(
                      receivedBytesBuffer.sublist(startIndex, endIndex + 1),
                    )
                    .trim();
                receivedBytesBuffer.removeRange(0, endIndex + 1);
                _processReceivedMessage(message);
                // Send data to main isolate
                FlutterForegroundTask.sendDataToMain({'message': message});
              }
            }
          },
          onError: (error) {
            print("Error in message stream (SerialTaskHandler): $error");
          },
        );
  }

  Future<void> _checkAndConnectToDevice() async {
    if (_isConnecting) return;

    final connectionProvider = Provider.of<ConnectionProvider>(
      context,
      listen: false,
    );

    if (connectionProvider.isConnected || isConnected) {
      isConnected = true;
      return;
    }

    _isConnecting = true;
    try {
      final List<DeviceInfo> devices = await _flutterSerialCommunicationPlugin
          .getAvailableDevices();

      if (devices.isEmpty) {
        isConnected = false;
        if (mounted) {
          connectionProvider.setConnectionStatus(false);
        }
        FlutterForegroundTask.sendDataToMain({'isConnected': false});
        debugPrint('No devices found (HomeScreen)');
        return;
      }

      final bool isConnectionSuccess = await _flutterSerialCommunicationPlugin
          .connect(devices.first, 115200);

      isConnected = isConnectionSuccess;

      if (mounted) {
        connectionProvider.setConnectionStatus(isConnectionSuccess);
      }

      FlutterForegroundTask.sendDataToMain({
        'isConnected': isConnectionSuccess,
      });

      if (isConnectionSuccess) {
        debugPrint('Connected to device: ${devices.first.deviceName}');
      } else {
        debugPrint('Failed to connect to device (HomeScreen)');
      }
    } catch (e) {
      isConnected = false;
      if (mounted) {
        connectionProvider.setConnectionStatus(false);
      }
      FlutterForegroundTask.sendDataToMain({'isConnected': false});
      debugPrint('Serial connection error: $e');
    } finally {
      _isConnecting = false;
    }
  }

  void _processReceivedMessage(String message) {
    RegExp regex = RegExp(r"#(\d)A(\d+)B(\d+)C(\d+)D(\d+)E(\d+)F");
    Match? match = regex.firstMatch(message);
    if (match != null) {
      bool newState = match.group(1) == "1";
      int relayNumber = int.parse(match.group(2)!);
      String receivedDeviceId = match.group(4)!;
      FlutterForegroundTask.sendDataToMain({
        'deviceUpdate': {
          'deviceId': receivedDeviceId,
          'relayNumber': relayNumber,
          'newState': newState,
        },
      });
      print(
        "Updated touch state (SerialTaskHandler): $receivedDeviceId, relay $relayNumber, state $newState",
      );
    }
  }

  Future<void> onStart(DateTime timestamp, TaskStarter starter) async {
    print('onStart(starter: ${starter.name})');
    await _initializeSerialConnection();
    // Update notification
    FlutterForegroundTask.updateService(
      notificationTitle: 'Smart Home Service',
      notificationText: 'Serial communication is running',
    );
  }

  void onRepeatEvent(DateTime timestamp) {
    if (!isConnected) {
      _initializeSerialConnection();
    }
  }

  Future<void> onDestroy(DateTime timestamp, bool isTimeout) async {
    print('onDestroy(isTimeout: $isTimeout)');
    _messageSubscription?.cancel();
    await _flutterSerialCommunicationPlugin.disconnect();
  }

  void onReceiveData(Object data) {
    print('onReceiveData: $data');
  }

  void onNotificationButtonPressed(String id) {
    print('onNotificationButtonPressed: $id');
  }

  void onNotificationPressed() {
    print('onNotificationPressed');
    FlutterForegroundTask.launchApp();
  }

  Future<void> _loadMessagesFromHive() async {
    final box = await Hive.openBox<List<String>>('messages');
    setState(() {
      receivedMessages = box.get('received_messages', defaultValue: [])!;
    });
  }

  Future<void> _requestPermissions() async {
    final NotificationPermission notificationPermission =
        await FlutterForegroundTask.checkNotificationPermission();
    if (notificationPermission != NotificationPermission.granted) {
      await FlutterForegroundTask.requestNotificationPermission();
    }
  }

  void _initializeForegroundTask() {
    FlutterForegroundTask.init(
      androidNotificationOptions: AndroidNotificationOptions(
        channelId: 'smart_home_service',
        channelName: 'Smart Home Service Notification',
        channelDescription:
            'This notification appears when the smart home service is running.',
        onlyAlertOnce: true,
      ),
      iosNotificationOptions: const IOSNotificationOptions(
        showNotification: false,
        playSound: false,
      ),
      foregroundTaskOptions: ForegroundTaskOptions(
        eventAction: ForegroundTaskEventAction.repeat(5000),
        autoRunOnBoot: true,
        autoRunOnMyPackageReplaced: true,
        allowWakeLock: true,
        allowWifiLock: true,
      ),
    );

    FlutterForegroundTask.addTaskDataCallback(_onReceiveTaskData);
    _requestPermissions();
    _startService();
  }

  Future<ServiceRequestResult> _startService() async {
    if (await FlutterForegroundTask.isRunningService) {
      return FlutterForegroundTask.restartService();
    } else {
      return FlutterForegroundTask.startService(
        serviceId: 256,
        notificationTitle: 'Smart Home Service is running',
        notificationText: 'Tap to return to the app',
        notificationIcon: null,
      );
    }
  }

  Future<ServiceRequestResult> _stopService() {
    return FlutterForegroundTask.stopService();
  }

  void _onReceiveTaskData(Object data) {
    print('onReceiveTaskData: $data');
    if (data is Map) {
      if (data.containsKey('isConnected')) {
        Provider.of<ConnectionProvider>(
          context,
          listen: false,
        ).setConnectionStatus(data['isConnected']);
      }
      if (data.containsKey('message')) {
        setState(() {
          receivedMessages.add(data['message']);
          if (receivedMessages.length > 100) receivedMessages.removeAt(0);
          _saveMessagesToHive();
        });
      }
      if (data.containsKey('deviceUpdate')) {
        var update = data['deviceUpdate'];
        Provider.of<DeviceProvider>(context, listen: false).updateButtonState(
          update['deviceId'],
          update['relayNumber'],
          update['newState'],
        );
      }
    }
  }

  Future<void> _saveMessagesToHive() async {
    final box = await Hive.openBox<List<String>>('messages');
    await box.put('received_messages', receivedMessages);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    super.didChangeAppLifecycleState(state);
    debugPrint("Lifecycle State (HomeScreen): $state");
    if (state == AppLifecycleState.resumed) {
      _startService();
    } else if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.inactive) {
      // Service continues running in the background
    }
  }

  void _toggleDarkMode() {
    Provider.of<ThemeProvider>(context, listen: false).toggleTheme();
  }

  Future<void> _getAllConnectedDevicesButtonPressed() async {
    List<DeviceInfo> newConnectedDevices =
        await _flutterSerialCommunicationPlugin.getAvailableDevices();
    setState(() {
      connectedDevices = newConnectedDevices;
    });
    _showConnectedDevicesSheet();
  }

  Future<void> _connectButtonPressed(DeviceInfo deviceInfo) async {
    if (_isConnecting) return;

    _isConnecting = true;
    try {
      final bool isConnectionSuccess = await _flutterSerialCommunicationPlugin
          .connect(deviceInfo, 115200);

      debugPrint('Is Connection Success (HomeScreen): $isConnectionSuccess');

      isConnected = isConnectionSuccess;

      if (mounted) {
        Provider.of<ConnectionProvider>(
          context,
          listen: false,
        ).setConnectionStatus(isConnectionSuccess);
      }

      if (isConnectionSuccess) {}
    } catch (e) {
      debugPrint('Manual connection error: $e');
      isConnected = false;
      if (mounted) {
        Provider.of<ConnectionProvider>(
          context,
          listen: false,
        ).setConnectionStatus(false);
      }
    } finally {
      _isConnecting = false;
    }
  }

  Future<void> _disconnectButtonPressed() async {
    await _flutterSerialCommunicationPlugin.disconnect();
    isConnected = false;
    Provider.of<ConnectionProvider>(
      context,
      listen: false,
    ).setConnectionStatus(false);
    if (mounted) {
      setState(() {
        receivedMessages.clear();
      });
    }
    // UID هاب عمداً پاک نمی‌شود تا اتصال بعدی و تمام Roomها همان Hub را بشناسند.
  }

  void _showConnectedDevicesSheet() {
    showModalBottomSheet(
      context: context,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16.0)),
      ),
      builder: (context) {
        return Container(
          padding: const EdgeInsets.all(16.0),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Text(
                "دستگاه‌های متصل",
                style: TextStyle(
                  fontSize: 20,
                  fontFamily: 'iransans',
                  fontWeight: FontWeight.bold,
                ),
              ),
              const SizedBox(height: 12.0),
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: Theme.of(context).colorScheme.surfaceContainerHighest,
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Row(
                  children: [
                    const Icon(Icons.hub_outlined),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text(
                        _mainHubUid == null
                            ? 'UID هاب هنوز شناسایی نشده؛ یک پیام از یکی از دستگاه‌های قبلاً Pair شده دریافت شود.'
                            : 'UID هاب اصلی: $_mainHubUid (خودکار از JSON)',
                      ),
                    ),
                    TextButton.icon(
                      onPressed: () {
                        Navigator.pop(context);
                        if (!mounted) return;
                        ScaffoldMessenger.of(context).showSnackBar(
                          SnackBar(
                            content: Text(
                              _mainHubUid == null
                                  ? 'برای شناسایی خودکار UID، یک کلید یا سنسور قبلاً متصل‌شده به هاب را فعال کنید.'
                                  : 'UID هاب شناسایی شده است: $_mainHubUid',
                            ),
                          ),
                        );
                      },
                      icon: const Icon(Icons.info_outline, size: 18),
                      label: const Text('وضعیت'),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 16.0),
              connectedDevices.isEmpty
                  ? const Center(
                      child: Text(
                        "هیچ دستگاهی یافت نشد!",
                        style: TextStyle(
                          fontFamily: 'iransans',
                          fontSize: 18,
                          color: Colors.red,
                        ),
                      ),
                    )
                  : ListView.builder(
                      shrinkWrap: true,
                      itemCount: connectedDevices.length,
                      itemBuilder: (context, index) {
                        final device = connectedDevices[index];
                        return ListTile(
                          title: Text(device.productName),
                          subtitle: Text("Vendor ID: ${device.vendorId}"),
                          trailing: ElevatedButton(
                            onPressed: () async {
                              await _connectButtonPressed(device);
                              if (context.mounted) {
                                Navigator.pop(context);
                              }
                            },
                            child: const Text("اتصال"),
                          ),
                        );
                      },
                    ),
            ],
          ),
        );
      },
    );
  }

  void _onItemTapped(int index) {
    setState(() {
      _selectedIndex = index;
    });
  }

  Widget _getSelectedScreen() {
    switch (_selectedIndex) {
      case 0:
        return _buildHomeScreen();
      case 1:
        return const LiveRoom(itemName: 'default_item');
      case 2:
        return const SettingsScreen();
      case 3:
        return const ScenariosScreen();
      default:
        return _buildHomeScreen();
    }
  }

  @override
  void dispose() {
    _timer.cancel();
    _messageSubscription?.cancel();
    _uiSerialSubscription?.cancel();
    FlutterForegroundTask.removeTaskDataCallback(_onReceiveTaskData);
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  Widget _buildHomeScreen() {
    final connectionProvider = Provider.of<ConnectionProvider>(context);
    final deviceProvider = Provider.of<DeviceProvider>(context);
    final themeProvider = Provider.of<ThemeProvider>(context);

    final isMobile = AppBreakpoints.isMobile(context);
    final isDesktop = AppBreakpoints.isDesktop(context);

    final int totalDevices = deviceProvider.getTotalDevices();
    final bool isConnected = connectionProvider.isConnected;

    return SafeArea(
      child: LayoutBuilder(
        builder: (context, constraints) {
          final double maxContentWidth = isDesktop ? 900 : double.infinity;
          final EdgeInsets pagePadding = AppBreakpoints.pagePadding(context);

          return Center(
            child: ConstrainedBox(
              constraints: BoxConstraints(maxWidth: maxContentWidth),
              child: SingleChildScrollView(
                physics: const BouncingScrollPhysics(),
                padding: pagePadding,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    _SimpleHomeHeader(
                      isDarkMode: themeProvider.isDarkMode,
                      onThemeTap: _toggleDarkMode,
                    ),

                    SizedBox(height: isMobile ? 18 : 24),

                    _SimpleHomeMainCard(
                      currentTime: _currentTime,
                      currentDate: _currentDate,
                      isConnected: isConnected,
                      totalDevices: totalDevices,
                      isMobile: isMobile,
                      onDevicesTap: () => _onItemTapped(1),
                    ),

                    if (!isConnected) ...[
                      const SizedBox(height: 14),
                      _SimpleConnectionWarning(
                        onFindDeviceTap: _getAllConnectedDevicesButtonPressed,
                      ),
                    ],

                    const SizedBox(height: 18),

                    _SimpleHomeHint(
                      text: isConnected
                          ? 'برای کنترل وسایل، وارد اتاق کنترل شوید.'
                          : 'ابتدا دستگاه را وصل کنید، سپس کنترل وسایل فعال می‌شود.',
                    ),
                  ],
                ),
              ),
            ),
          );
        },
      ),
    );
  }

  @override
  // Widget build(BuildContext context) {
  //   final themeProvider = Provider.of<ThemeProvider>(context);
  //   return WithForegroundTask(
  //     child: Scaffold(
  //       backgroundColor: themeProvider.isDarkMode
  //           ? Colors.black12
  //           : Colors.grey[200],
  //       body: _getSelectedScreen(),
  //       bottomNavigationBar: Container(
  //         margin: const EdgeInsets.only(
  //           left: 10,
  //           right: 10,
  //           top: 2,
  //           bottom: 15,
  //         ),
  //         decoration: BoxDecoration(
  //           color: themeProvider.isDarkMode ? Colors.grey[800] : Colors.white,
  //           borderRadius: BorderRadius.only(
  //             topLeft: Radius.circular(20),
  //             topRight: Radius.circular(20),
  //             bottomLeft: Radius.circular(45),
  //             bottomRight: Radius.circular(45),
  //           ),
  //           boxShadow: [
  //             BoxShadow(
  //               color: Colors.black.withOpacity(0.1),
  //               spreadRadius: 1,
  //               blurRadius: 4,
  //               offset: const Offset(0, 2),
  //             ),
  //           ],
  //         ),
  //         child: BottomNavigationBar(
  //           items: const <BottomNavigationBarItem>[
  //             BottomNavigationBarItem(
  //               icon: _StyledNavIcon(icon: Icons.home),
  //               label: 'خانه',
  //             ),
  //             BottomNavigationBarItem(
  //               icon: _StyledNavIcon(icon: Icons.devices),
  //               label: 'اتاق کنترل',
  //             ),
  //             BottomNavigationBarItem(
  //               icon: _StyledNavIcon(icon: Icons.settings),
  //               label: 'تنظیمات',
  //             ),
  //             BottomNavigationBarItem(
  //               icon: _StyledNavIcon(icon: Icons.rule),
  //               label: 'سناریوها',
  //             ),
  //           ],
  //           currentIndex: _selectedIndex,
  //           selectedItemColor: Colors.yellow[800],
  //           selectedFontSize: 14,
  //           unselectedItemColor: Colors.grey,
  //           backgroundColor: Colors.transparent,
  //           onTap: _onItemTapped,
  //           type: BottomNavigationBarType.fixed,
  //           elevation: 0,
  //         ),
  //       ),
  //     ),
  //   );
  // }
  Widget build(BuildContext context) {
    final themeProvider = Provider.of<ThemeProvider>(context);
    final isMobile = AppBreakpoints.isMobile(context);
    final isDesktop = AppBreakpoints.isDesktop(context);
    final colorScheme = Theme.of(context).colorScheme;

    final destinations = const [
      NavigationDestination(
        icon: Icon(Icons.home_outlined),
        selectedIcon: Icon(Icons.home_rounded),
        label: 'خانه',
      ),
      NavigationDestination(
        icon: Icon(Icons.devices_outlined),
        selectedIcon: Icon(Icons.devices_rounded),
        label: 'اتاق کنترل',
      ),
      NavigationDestination(
        icon: Icon(Icons.settings_outlined),
        selectedIcon: Icon(Icons.settings_rounded),
        label: 'تنظیمات',
      ),
      NavigationDestination(
        icon: Icon(Icons.rule_outlined),
        selectedIcon: Icon(Icons.rule_rounded),
        label: 'سناریوها',
      ),
    ];

    return WithForegroundTask(
      child: Scaffold(
        backgroundColor: themeProvider.isDarkMode
            ? const Color(0xFF0D1117)
            : const Color(0xFFF6F8FA),

        body: isMobile
            ? _getSelectedScreen()
            : SafeArea(
                child: Row(
                  children: [
                    NavigationRail(
                      selectedIndex: _selectedIndex,
                      extended: isDesktop,
                      minExtendedWidth: 190,
                      labelType: isDesktop
                          ? NavigationRailLabelType.none
                          : NavigationRailLabelType.all,
                      onDestinationSelected: _onItemTapped,
                      leading: Padding(
                        padding: const EdgeInsets.symmetric(vertical: 18),
                        child: CircleAvatar(
                          radius: 24,
                          backgroundColor: colorScheme.primaryContainer,
                          child: Icon(
                            Icons.home_work_rounded,
                            color: colorScheme.onPrimaryContainer,
                          ),
                        ),
                      ),
                      destinations: const [
                        NavigationRailDestination(
                          icon: Icon(Icons.home_outlined),
                          selectedIcon: Icon(Icons.home_rounded),
                          label: Text('خانه'),
                        ),
                        NavigationRailDestination(
                          icon: Icon(Icons.devices_outlined),
                          selectedIcon: Icon(Icons.devices_rounded),
                          label: Text('اتاق کنترل'),
                        ),
                        NavigationRailDestination(
                          icon: Icon(Icons.settings_outlined),
                          selectedIcon: Icon(Icons.settings_rounded),
                          label: Text('تنظیمات'),
                        ),
                        NavigationRailDestination(
                          icon: Icon(Icons.rule_outlined),
                          selectedIcon: Icon(Icons.rule_rounded),
                          label: Text('سناریوها'),
                        ),
                      ],
                    ),
                    const VerticalDivider(width: 1),
                    Expanded(child: _getSelectedScreen()),
                  ],
                ),
              ),

        bottomNavigationBar: isMobile
            ? Padding(
                padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(28),
                  child: NavigationBar(
                    selectedIndex: _selectedIndex,
                    onDestinationSelected: _onItemTapped,
                    destinations: destinations,
                  ),
                ),
              )
            : null,
      ),
    );
  }
}

class _SimpleHomeHeader extends StatelessWidget {
  final bool isDarkMode;
  final VoidCallback onThemeTap;

  const _SimpleHomeHeader({required this.isDarkMode, required this.onThemeTap});

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    return Row(
      children: [
        Container(
          width: 70,
          height: 52,
          padding: const EdgeInsets.all(6),
          decoration: BoxDecoration(
            color: Theme.of(context).cardColor,
            borderRadius: BorderRadius.circular(18),
            border: Border.all(
              color: colorScheme.outlineVariant.withOpacity(0.7),
            ),
          ),
          child: Image.asset('assets/icons/icon.png', fit: BoxFit.contain),
        ),
        const SizedBox(width: 12),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                'خانه هوشمند توپاز',
                style: TextStyle(
                  fontFamily: 'iransans',
                  fontSize: 18,
                  fontWeight: FontWeight.w900,
                  color: colorScheme.onSurface,
                ),
              ),
              const SizedBox(height: 3),
              Text(
                'مدیریت ساده خانه',
                style: TextStyle(
                  fontFamily: 'iransans',
                  fontSize: 12,
                  color: colorScheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
        ),
        IconButton(
          onPressed: onThemeTap,
          icon: Icon(
            isDarkMode ? Icons.light_mode_rounded : Icons.dark_mode_rounded,
          ),
          tooltip: isDarkMode ? 'حالت روشن' : 'حالت تاریک',
        ),
      ],
    );
  }
}

class _SimpleHomeMainCard extends StatelessWidget {
  final String currentTime;
  final String currentDate;
  final bool isConnected;
  final int totalDevices;
  final bool isMobile;
  final VoidCallback onDevicesTap;

  const _SimpleHomeMainCard({
    required this.currentTime,
    required this.currentDate,
    required this.isConnected,
    required this.totalDevices,
    required this.isMobile,
    required this.onDevicesTap,
  });

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final bool isDark = Theme.of(context).brightness == Brightness.dark;

    return Container(
      padding: EdgeInsets.all(isMobile ? 18 : 24),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(30),
        gradient: LinearGradient(
          begin: Alignment.topRight,
          end: Alignment.bottomLeft,
          colors: isDark
              ? [const Color(0xFF1A1A1A), const Color(0xFF050505)]
              : [Colors.white, const Color(0xFFFFF4C7)],
        ),
        border: Border.all(color: colorScheme.primary.withOpacity(0.20)),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withOpacity(isDark ? 0.22 : 0.07),
            blurRadius: 24,
            offset: const Offset(0, 12),
          ),
        ],
      ),
      child: isMobile
          ? Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: _content(context),
            )
          : Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: _content(context),
                  ),
                ),
                const SizedBox(width: 24),
                _ClockBox(currentTime: currentTime, currentDate: currentDate),
              ],
            ),
    );
  }

  List<Widget> _content(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    return [
      Row(
        children: [
          _ConnectionPill(isConnected: isConnected),
          const Spacer(),
          Icon(Icons.home_work_rounded, color: colorScheme.primary, size: 30),
        ],
      ),
      const SizedBox(height: 22),
      Text(
        'خانه‌ات را سریع کنترل کن',
        style: TextStyle(
          fontFamily: 'iransans',
          fontSize: isMobile ? 24 : 30,
          height: 1.35,
          fontWeight: FontWeight.w900,
          color: colorScheme.onSurface,
        ),
      ),
      const SizedBox(height: 8),
      Text(
        'وضعیت اتصال و تعداد دستگاه‌ها را ببین و برای کنترل وسایل وارد اتاق کنترل شو.',
        style: TextStyle(
          fontFamily: 'iransans',
          fontSize: isMobile ? 13 : 15,
          height: 1.8,
          color: colorScheme.onSurfaceVariant,
        ),
      ),
      if (isMobile) ...[
        const SizedBox(height: 18),
        _ClockBox(currentTime: currentTime, currentDate: currentDate),
      ],
      const SizedBox(height: 20),
      Row(
        children: [
          Expanded(child: _DeviceCountBox(totalDevices: totalDevices)),
          const SizedBox(width: 10),
          ElevatedButton.icon(
            onPressed: onDevicesTap,
            icon: const Icon(Icons.devices_rounded),
            label: const Text(
              'اتاق کنترل',
              style: TextStyle(
                fontFamily: 'iransans',
                fontWeight: FontWeight.w800,
              ),
            ),
          ),
        ],
      ),
    ];
  }
}

class _ClockBox extends StatelessWidget {
  final String currentTime;
  final String currentDate;

  const _ClockBox({required this.currentTime, required this.currentDate});

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    return Container(
      width: 260,
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: Theme.of(context).cardColor.withOpacity(0.88),
        borderRadius: BorderRadius.circular(22),
        border: Border.all(color: colorScheme.outlineVariant.withOpacity(0.75)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            currentTime,
            textDirection: TextDirection.ltr,
            style: TextStyle(
              fontFamily: 'iransans',
              fontSize: 32,
              fontWeight: FontWeight.w900,
              color: colorScheme.primary,
            ),
          ),
          const SizedBox(height: 8),
          Row(
            children: [
              Icon(
                Icons.calendar_today_rounded,
                size: 17,
                color: colorScheme.onSurfaceVariant,
              ),
              const SizedBox(width: 7),
              Expanded(
                child: Text(
                  currentDate,
                  style: TextStyle(
                    fontFamily: 'iransans',
                    fontSize: 12,
                    color: colorScheme.onSurfaceVariant,
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _DeviceCountBox extends StatelessWidget {
  final int totalDevices;

  const _DeviceCountBox({required this.totalDevices});

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    return Container(
      height: 48,
      padding: const EdgeInsets.symmetric(horizontal: 12),
      decoration: BoxDecoration(
        color: Theme.of(context).cardColor.withOpacity(0.88),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: colorScheme.outlineVariant.withOpacity(0.75)),
      ),
      child: Row(
        children: [
          Icon(
            Icons.devices_other_rounded,
            size: 21,
            color: colorScheme.primary,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              '$totalDevices دستگاه',
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontFamily: 'iransans',
                fontSize: 13,
                fontWeight: FontWeight.w800,
                color: colorScheme.onSurface,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _ConnectionPill extends StatelessWidget {
  final bool isConnected;

  const _ConnectionPill({required this.isConnected});

  @override
  Widget build(BuildContext context) {
    final Color color = isConnected ? Colors.green : Colors.redAccent;

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: color.withOpacity(0.12),
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: color.withOpacity(0.35)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            isConnected ? Icons.wifi_rounded : Icons.wifi_off_rounded,
            size: 18,
            color: color,
          ),
          const SizedBox(width: 7),
          Text(
            isConnected ? 'متصل' : 'قطع اتصال',
            style: TextStyle(
              fontFamily: 'iransans',
              fontSize: 12,
              fontWeight: FontWeight.w900,
              color: color,
            ),
          ),
        ],
      ),
    );
  }
}

class _SimpleConnectionWarning extends StatelessWidget {
  final VoidCallback onFindDeviceTap;

  const _SimpleConnectionWarning({required this.onFindDeviceTap});

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: Colors.redAccent.withOpacity(0.09),
        borderRadius: BorderRadius.circular(22),
        border: Border.all(color: Colors.redAccent.withOpacity(0.28)),
      ),
      child: Row(
        children: [
          const Icon(Icons.info_outline_rounded, color: Colors.redAccent),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              'دستگاه وصل نیست. برای اتصال، دستگاه را جستجو کن.',
              style: TextStyle(
                fontFamily: 'iransans',
                fontSize: 12,
                height: 1.7,
                color: colorScheme.onSurface,
              ),
            ),
          ),
          TextButton(
            onPressed: onFindDeviceTap,
            child: const Text(
              'جستجو',
              style: TextStyle(
                fontFamily: 'iransans',
                fontWeight: FontWeight.w900,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _SimpleHomeHint extends StatelessWidget {
  final String text;

  const _SimpleHomeHint({required this.text});

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    return Text(
      text,
      textAlign: TextAlign.center,
      style: TextStyle(
        fontFamily: 'iransans',
        fontSize: 12,
        height: 1.7,
        color: colorScheme.onSurfaceVariant,
      ),
    );
  }
}

class _StyledNavIcon extends StatelessWidget {
  final IconData icon;

  const _StyledNavIcon({required this.icon});

  @override
  Widget build(BuildContext context) {
    return Container(
      margin: const EdgeInsets.symmetric(
        horizontal: 8,
        vertical: 4,
      ), // فاصله چپ، راست، بالا و پایین
      child: Icon(icon, size: 24), // آیکون
    );
  }
}
