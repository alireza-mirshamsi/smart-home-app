import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_serial_communication/flutter_serial_communication.dart';
import 'package:flutter_serial_communication/models/device_info.dart';
import 'package:provider/provider.dart';

import 'package:topaz/providers/connection_provider.dart';
import 'package:topaz/providers/device_provider.dart';
import 'package:topaz/providers/theme_provider.dart';
import 'package:topaz/services/serial_service.dart';

class MotionPage extends StatefulWidget {
  final String deviceName;
  final String deviceId;

  const MotionPage({
    super.key,
    required this.deviceName,
    required this.deviceId,
  });

  @override
  State<MotionPage> createState() => _MotionPageState();
}

class _MotionPageState extends State<MotionPage> {
  final SerialService _serialService = SerialService();
  final FlutterSerialCommunication _serial = FlutterSerialCommunication();

  StreamSubscription? _serialSubscription;

  String _jsonReceiveBuffer = '';

  final List<String> receivedMessages = [];

  bool _isSensorActive = true;
  bool _motionDetected = false;
  bool _hasReceivedData = false;

  @override
  void initState() {
    super.initState();
    _initialize();
    _loadMotionData();
  }

  Future<void> _loadMotionData() async {
    final deviceProvider = Provider.of<DeviceProvider>(context, listen: false);

    await deviceProvider.loadMotionDataFromHive(widget.deviceId);

    if (!mounted) return;

    final motionData = deviceProvider.getMotionData(widget.deviceId);

    if (motionData != null) {
      setState(() {
        _isSensorActive = motionData.isActive;
      });
    }
  }

  Future<void> _initialize() async {
    await _reconnectIfNeeded();

    if (!mounted) return;

    _setupSerialListener();
  }

  void _setupSerialListener() {
    _serialSubscription?.cancel();

    _serialSubscription = _serial
        .getSerialMessageListener()
        .receiveBroadcastStream()
        .listen(
          (event) {
            try {
              final String chunk = utf8.decode(
                List<int>.from(event),
                allowMalformed: true,
              );

              _jsonReceiveBuffer += chunk;

              while (true) {
                final int startIndex = _jsonReceiveBuffer.indexOf('{');

                if (startIndex == -1) {
                  if (_jsonReceiveBuffer.length > 2000) {
                    _jsonReceiveBuffer = '';
                  }
                  break;
                }

                final int endIndex = _jsonReceiveBuffer.indexOf(
                  '}',
                  startIndex + 1,
                );

                if (endIndex == -1) {
                  if (startIndex > 0) {
                    _jsonReceiveBuffer = _jsonReceiveBuffer.substring(
                      startIndex,
                    );
                  }
                  break;
                }

                final String jsonMessage = _jsonReceiveBuffer
                    .substring(startIndex, endIndex + 1)
                    .trim();

                _jsonReceiveBuffer = _jsonReceiveBuffer.substring(endIndex + 1);

                if (jsonMessage.isEmpty) {
                  continue;
                }

                debugPrint('Motion RX: $jsonMessage');

                if (!mounted) return;

                setState(() {
                  receivedMessages.add(jsonMessage);

                  if (receivedMessages.length > 10) {
                    receivedMessages.removeAt(0);
                  }
                });

                _processReceivedMessage(jsonMessage);
              }
            } catch (e) {
              debugPrint('خطا در دریافت سریال سنسور حرکت: $e');
            }
          },
          onError: (error) {
            debugPrint('خطای Stream سنسور حرکت: $error');
          },
        );
  }

  void _processReceivedMessage(String message) {
    try {
      final dynamic decoded = jsonDecode(message.trim());

      if (decoded is! Map<String, dynamic>) {
        debugPrint('JSON دریافتی معتبر نیست: $message');
        return;
      }

      final Map<String, dynamic> data = decoded;

      final int? mode = _parseInt(data['mode']);

      // سنسور حرکت
      if (mode != 12) {
        return;
      }

      final String receivedDeviceId = data['uid']?.toString().trim() ?? '';

      if (receivedDeviceId != widget.deviceId.trim()) {
        debugPrint(
          'UID سنسور حرکت مطابقت ندارد. '
          'received=$receivedDeviceId, '
          'current=${widget.deviceId}',
        );
        return;
      }

      if (!data.containsKey('ON_OFF')) {
        debugPrint('پیام mode=12 است ولی ON_OFF ندارد: $message');
        return;
      }

      final int? motionValue = _parseInt(data['ON_OFF']);

      if (motionValue == null) {
        debugPrint(
          'مقدار حرکت معتبر نیست: '
          '${data['ON_OFF']}',
        );
        return;
      }

      // طبق ساختار JSON هاب:
      // ON_OFF = state_1
      // relay  = state_2
      //
      // برای سنسور حرکت:
      // ON_OFF == 0  => بدون حرکت
      // ON_OFF != 0  => حرکت شناسایی شده
      final bool detected = motionValue != 0;

      final String relayMode = data.containsKey('relay')
          ? data['relay'].toString()
          : motionValue.toString();

      debugPrint(
        'Motion parsed => '
        'ON_OFF=$motionValue, '
        'relay=$relayMode, '
        'detected=$detected',
      );

      final deviceProvider = Provider.of<DeviceProvider>(
        context,
        listen: false,
      );

      deviceProvider.updateMotionData(
        widget.deviceId,
        relayMode,
        isActive: _isSensorActive,
      );

      if (!mounted) return;

      setState(() {
        _motionDetected = detected;
        _hasReceivedData = true;
      });

      if (_isSensorActive && detected) {
        _showMotionDetectedNotification(relayMode);
      }
    } catch (e) {
      debugPrint('خطا در پردازش JSON سنسور حرکت: $e');
      debugPrint('پیام نامعتبر: $message');
    }
  }

  int? _parseInt(dynamic value) {
    if (value == null) return null;

    if (value is int) {
      return value;
    }

    if (value is double) {
      return value.toInt();
    }

    return int.tryParse(value.toString().trim());
  }

  void _showMotionDetectedNotification(String relayMode) {
    if (!mounted) return;

    ScaffoldMessenger.of(context).hideCurrentSnackBar();

    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Row(
          children: [
            const Icon(Icons.motion_photos_on, color: Colors.white),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                'حرکت شناسایی شد! '
                '(Relay: $relayMode)',
              ),
            ),
          ],
        ),
        backgroundColor: Colors.orange.shade700,
        duration: const Duration(seconds: 3),
      ),
    );
  }

  Future<void> _reconnectIfNeeded() async {
    final connectionProvider = Provider.of<ConnectionProvider>(
      context,
      listen: false,
    );

    if (connectionProvider.isConnected) {
      return;
    }

    try {
      final List<DeviceInfo> devices = await _serialService
          .getAvailableDevices();

      if (!mounted) return;

      if (devices.isEmpty) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('هیچ دستگاهی یافت نشد')));
        return;
      }

      final bool success = await _serialService.connect(devices.first, 115200);

      connectionProvider.setConnectionStatus(success);

      debugPrint('وضعیت اتصال: $success');

      if (!success && mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('اتصال به دستگاه ناموفق بود')),
        );
      }
    } catch (e) {
      debugPrint('خطا در اتصال مجدد: $e');

      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('خطا در اتصال: $e')));
      }
    }
  }

  @override
  void dispose() {
    _serialSubscription?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final themeProvider = Provider.of<ThemeProvider>(context);

    final deviceProvider = Provider.of<DeviceProvider>(context);

    final motionData = deviceProvider.getMotionData(widget.deviceId);

    final bool showMotion =
        _isSensorActive && _hasReceivedData && _motionDetected;

    return Scaffold(
      appBar: AppBar(
        title: Text(widget.deviceName),
        backgroundColor: themeProvider.isDarkMode
            ? Colors.grey[900]
            : Colors.amber,
        actions: [
          PopupMenuButton<String>(
            icon: Icon(
              themeProvider.isDarkMode ? Icons.light_mode : Icons.dark_mode,
              color: Colors.white,
            ),
            onSelected: (String value) {
              if (value == 'toggle_theme') {
                Provider.of<ThemeProvider>(
                  context,
                  listen: false,
                ).toggleTheme();
              }
            },
            itemBuilder: (BuildContext context) => [
              PopupMenuItem<String>(
                value: 'toggle_theme',
                child: Row(
                  children: [
                    Icon(
                      themeProvider.isDarkMode
                          ? Icons.light_mode
                          : Icons.dark_mode,
                      color: themeProvider.isDarkMode
                          ? Colors.yellow[300]
                          : Colors.yellow[800],
                    ),
                    const SizedBox(width: 8),
                    Text(themeProvider.isDarkMode ? 'حالت روشن' : 'حالت تاریک'),
                  ],
                ),
              ),
            ],
          ),
        ],
      ),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            Card(
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(16),
              ),
              elevation: 4,
              child: Container(
                padding: const EdgeInsets.all(30),
                width: double.infinity,
                child: Column(
                  children: [
                    Icon(
                      showMotion
                          ? Icons.motion_photos_on
                          : Icons.motion_photos_off,
                      size: 80,
                      color: !_hasReceivedData
                          ? Colors.grey
                          : showMotion
                          ? Colors.orange.shade600
                          : Colors.green,
                    ),
                    const SizedBox(height: 10),
                    Text(
                      !_hasReceivedData
                          ? 'در انتظار داده...'
                          : showMotion
                          ? 'حرکت شناسایی شد!'
                          : 'بدون حرکت',
                      style: Theme.of(context).textTheme.headlineSmall
                          ?.copyWith(
                            color: !_hasReceivedData
                                ? Colors.grey
                                : showMotion
                                ? Colors.red
                                : Colors.green,
                          ),
                    ),
                    const SizedBox(height: 8),
                    Text(
                      'Mode: 12',
                      style: Theme.of(context).textTheme.bodySmall,
                    ),
                    if (motionData != null) ...[
                      const SizedBox(height: 12),
                      Text(
                        'آخرین تشخیص: '
                        '${motionData.getFormattedTime()}',
                        style: TextStyle(
                          color: themeProvider.isDarkMode
                              ? Colors.grey[400]
                              : Colors.black54,
                        ),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        'حالت: '
                        '${motionData.relayMode}',
                        style: TextStyle(
                          fontWeight: FontWeight.bold,
                          color: themeProvider.isDarkMode
                              ? Colors.amber[300]
                              : Colors.amber[800],
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
            const SizedBox(height: 30),
            Container(
              padding: const EdgeInsets.all(16),
              decoration: BoxDecoration(
                color: themeProvider.isDarkMode
                    ? Colors.grey[800]
                    : Colors.grey[200],
                borderRadius: BorderRadius.circular(12),
                boxShadow: [
                  BoxShadow(
                    color: Colors.black.withOpacity(0.1),
                    blurRadius: 8,
                    offset: const Offset(0, 4),
                  ),
                ],
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'پیام‌های دریافتی:',
                    style: TextStyle(
                      fontSize: 18,
                      fontWeight: FontWeight.bold,
                      color: themeProvider.isDarkMode
                          ? Colors.grey[200]
                          : Colors.black87,
                    ),
                  ),
                  const SizedBox(height: 8),
                  SizedBox(
                    height: 120,
                    child: receivedMessages.isEmpty
                        ? Text(
                            'هیچ پیامی دریافت نشده است',
                            style: TextStyle(
                              fontSize: 16,
                              color: themeProvider.isDarkMode
                                  ? Colors.grey[400]
                                  : Colors.black54,
                            ),
                          )
                        : ListView.builder(
                            itemCount: receivedMessages.length,
                            itemBuilder: (context, index) {
                              final int reverseIndex =
                                  receivedMessages.length - 1 - index;

                              return Padding(
                                padding: const EdgeInsets.only(bottom: 6),
                                child: Text(
                                  receivedMessages[reverseIndex],
                                  style: TextStyle(
                                    fontSize: 14,
                                    color: themeProvider.isDarkMode
                                        ? Colors.grey[400]
                                        : Colors.black54,
                                    height: 1.4,
                                  ),
                                ),
                              );
                            },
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
}
