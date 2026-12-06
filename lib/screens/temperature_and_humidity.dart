import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:flutter_serial_communication/flutter_serial_communication.dart';
import 'package:flutter_serial_communication/models/device_info.dart';
import 'package:topaz/providers/connection_provider.dart';
import 'package:topaz/providers/device_provider.dart';
import 'package:topaz/providers/theme_provider.dart';
import 'package:topaz/services/serial_service.dart';

class TemperatureAndHumidity extends StatefulWidget {
  final String deviceName;
  final String deviceId;

  const TemperatureAndHumidity({
    super.key,
    required this.deviceName,
    required this.deviceId,
  });

  @override
  State<TemperatureAndHumidity> createState() =>
      _TemperatureAndHumidityPageState();
}

class _TemperatureAndHumidityPageState
    extends State<TemperatureAndHumidity> {
  final SerialService _serialService = SerialService();
  final FlutterSerialCommunication _flutterSerialCommunicationPlugin =
      FlutterSerialCommunication();

  StreamSubscription? _serialSubscription;
  String _jsonReceiveBuffer = '';
  final List<String> receivedMessages = [];

  @override
  void initState() {
    super.initState();

    WidgetsBinding.instance.addPostFrameCallback((_) async {
      final deviceProvider =
          Provider.of<DeviceProvider>(context, listen: false);
      await deviceProvider.loadTemperatureHumidityFromHive(widget.deviceId);
    });

    _initialize();
  }

  Future<void> _initialize() async {
    await _reconnectIfNeeded();
    if (!mounted) return;
    _setupSerialListener();
  }

  void _setupSerialListener() {
    _serialSubscription?.cancel();

    _serialSubscription = _flutterSerialCommunicationPlugin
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

            final int endIndex =
                _jsonReceiveBuffer.indexOf('}', startIndex + 1);

            if (endIndex == -1) {
              if (startIndex > 0) {
                _jsonReceiveBuffer =
                    _jsonReceiveBuffer.substring(startIndex);
              }
              break;
            }

            final String jsonMessage = _jsonReceiveBuffer
                .substring(startIndex, endIndex + 1)
                .trim();

            _jsonReceiveBuffer =
                _jsonReceiveBuffer.substring(endIndex + 1);

            if (jsonMessage.isEmpty) continue;

            debugPrint('Temperature/Humidity RX: $jsonMessage');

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
          debugPrint('خطا در دریافت سریال دما و رطوبت: $e');
        }
      },
      onError: (error) {
        debugPrint('خطای Stream سریال دما و رطوبت: $error');
      },
    );
  }

  void _processReceivedMessage(String message) {
    try {
      final dynamic decoded = jsonDecode(message.trim());

      if (decoded is! Map<String, dynamic>) {
        debugPrint('JSON دریافتی Map نیست: $message');
        return;
      }

      final Map<String, dynamic> data = decoded;
      final int? mode = _parseInt(data['mode']);

      // دما و رطوبت فقط با mode = 11 پردازش می‌شود.
      if (mode != 11) {
        debugPrint('پیام مربوط به دما/رطوبت نیست. mode=$mode');
        return;
      }

      final String receivedDeviceId =
          data['uid']?.toString().trim() ?? '';

      if (receivedDeviceId != widget.deviceId.trim()) {
        debugPrint(
          'UID سنسور مطابقت ندارد. '
          'received=$receivedDeviceId, current=${widget.deviceId}',
        );
        return;
      }

      // طبق send_json هاب:
      // ON_OFF = state_1
      // relay  = state_2
      if (!data.containsKey('ON_OFF') || !data.containsKey('relay')) {
        debugPrint(
          'پیام mode=11 است ولی ON_OFF یا relay ندارد: $message',
        );
        return;
      }

      final double? temperature = _parseDouble(data['ON_OFF']);
      final double? humidity = _parseDouble(data['relay']);

      if (temperature == null || humidity == null) {
        debugPrint(
          'مقدار دما یا رطوبت معتبر نیست. '
          'temperature=${data['ON_OFF']}, humidity=${data['relay']}',
        );
        return;
      }

      debugPrint(
        'Temperature/Humidity => '
        'temperature=$temperature °C, humidity=$humidity %',
      );

      final deviceProvider =
          Provider.of<DeviceProvider>(context, listen: false);

      deviceProvider.updateTemperatureHumidity(
        widget.deviceId,
        temperature,
        humidity,
      );
    } catch (e) {
      debugPrint('خطا در پردازش JSON دما و رطوبت: $e');
      debugPrint('پیام نامعتبر: $message');
    }
  }

  int? _parseInt(dynamic value) {
    if (value == null) return null;
    if (value is int) return value;
    if (value is double) return value.toInt();
    return int.tryParse(value.toString().trim());
  }

  double? _parseDouble(dynamic value) {
    if (value == null) return null;
    if (value is num) return value.toDouble();
    return double.tryParse(value.toString().trim());
  }

  Future<void> _reconnectIfNeeded() async {
    final connectionProvider =
        Provider.of<ConnectionProvider>(context, listen: false);

    if (connectionProvider.isConnected) return;

    try {
      final List<DeviceInfo> devices =
          await _serialService.getAvailableDevices();

      if (!mounted) return;

      if (devices.isEmpty) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('هیچ دستگاهی یافت نشد')),
        );
        return;
      }

      final bool success =
          await _serialService.connect(devices.first, 115200);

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
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('خطا در اتصال: $e')),
        );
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
    final data = deviceProvider.getTemperatureHumidity(widget.deviceId);

    String temperatureText = '-- °C';
    String humidityText = '--%';
    String lastUpdateText = 'در انتظار داده...';

    if (data != null) {
      temperatureText = '${data.temperature.toStringAsFixed(1)} °C';
      humidityText = '${data.humidity.toStringAsFixed(1)}%';
      lastUpdateText =
          'آخرین به‌روزرسانی: ${_formatDateTime(data.lastUpdate)}';
    }

    return Scaffold(
      appBar: AppBar(
        title: Text(widget.deviceName),
        backgroundColor:
            themeProvider.isDarkMode ? Colors.grey[900] : Colors.amber,
        actions: [
          PopupMenuButton<String>(
            icon: Icon(
              themeProvider.isDarkMode
                  ? Icons.light_mode
                  : Icons.dark_mode,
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
                    Text(
                      themeProvider.isDarkMode
                          ? 'حالت روشن'
                          : 'حالت تاریک',
                    ),
                  ],
                ),
              ),
            ],
          ),
        ],
      ),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.all(12),
          children: [
            _buildValueCard(
              context: context,
              icon: Icons.thermostat,
              iconColor: data == null ? Colors.grey : Colors.red,
              value: temperatureText,
              title: 'دمای فعلی',
              lastUpdate: lastUpdateText,
            ),
            const SizedBox(height: 20),
            _buildValueCard(
              context: context,
              icon: Icons.water_drop,
              iconColor: data == null ? Colors.grey : Colors.blue,
              value: humidityText,
              title: 'رطوبت فعلی',
              lastUpdate: lastUpdateText,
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

  Widget _buildValueCard({
    required BuildContext context,
    required IconData icon,
    required Color iconColor,
    required String value,
    required String title,
    required String lastUpdate,
  }) {
    return Card(
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(16),
      ),
      elevation: 4,
      child: Container(
        padding: const EdgeInsets.all(20),
        width: double.infinity,
        child: Column(
          children: [
            Icon(icon, size: 60, color: iconColor),
            const SizedBox(height: 10),
            Text(
              value,
              style: Theme.of(context).textTheme.headlineMedium,
            ),
            const SizedBox(height: 5),
            Text(
              title,
              style: Theme.of(context).textTheme.bodyMedium,
            ),
            const SizedBox(height: 4),
            Text(
              lastUpdate,
              style: Theme.of(context).textTheme.bodySmall,
              textAlign: TextAlign.center,
            ),
          ],
        ),
      ),
    );
  }

  String _formatDateTime(DateTime dateTime) {
    return '${dateTime.hour}:'
        '${dateTime.minute.toString().padLeft(2, '0')}'
        ' - '
        '${dateTime.day}/${dateTime.month}/${dateTime.year}';
  }
}
