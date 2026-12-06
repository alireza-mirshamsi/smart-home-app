import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_serial_communication/flutter_serial_communication.dart';
import 'package:flutter_serial_communication/models/device_info.dart';
import 'package:provider/provider.dart';

import 'package:topaz/providers/connection_provider.dart';
import 'package:topaz/providers/theme_provider.dart';
import 'package:topaz/services/serial_service.dart';

class AioPage extends StatefulWidget {
  final String deviceName;
  final String deviceId;

  const AioPage({
    super.key,
    required this.deviceName,
    required this.deviceId,
  });

  @override
  State<AioPage> createState() => _AioPageState();
}

class _AioPageState extends State<AioPage> {
  static const int _aioDeviceCode = 3;

  final SerialService _serialService = SerialService();
  final FlutterSerialCommunication _serial =
      FlutterSerialCommunication();

  StreamSubscription? _serialSubscription;

  String _jsonReceiveBuffer = '';

  final List<String> receivedMessages = [];

  int? _state1;
  int? _state2;
  int? _packetMode;
  int? _packetId;
  int? _repeat;
  int? _sourceDevice;
  int? _targetHubUid;

  List<int> _interfaces = <int>[];

  DateTime? _lastUpdate;

  @override
  void initState() {
    super.initState();
    _initialize();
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
            final int startIndex =
                _jsonReceiveBuffer.indexOf('{');

            if (startIndex == -1) {
              if (_jsonReceiveBuffer.length > 2000) {
                _jsonReceiveBuffer = '';
              }
              break;
            }

            final int endIndex =
                _jsonReceiveBuffer.indexOf(
              '}',
              startIndex + 1,
            );

            if (endIndex == -1) {
              if (startIndex > 0) {
                _jsonReceiveBuffer =
                    _jsonReceiveBuffer.substring(
                  startIndex,
                );
              }
              break;
            }

            final String jsonMessage =
                _jsonReceiveBuffer
                    .substring(
                      startIndex,
                      endIndex + 1,
                    )
                    .trim();

            _jsonReceiveBuffer =
                _jsonReceiveBuffer.substring(
              endIndex + 1,
            );

            if (jsonMessage.isEmpty) {
              continue;
            }

            debugPrint(
              'AIO RX: $jsonMessage',
            );

            _processReceivedMessage(
              jsonMessage,
            );
          }
        } catch (e) {
          debugPrint(
            'خطا در دریافت سریال AIO: $e',
          );
        }
      },
      onError: (error) {
        debugPrint(
          'خطای Stream مربوط به AIO: $error',
        );
      },
    );
  }

  void _processReceivedMessage(
    String message,
  ) {
    try {
      final dynamic decoded =
          jsonDecode(message.trim());

      if (decoded is! Map<String, dynamic>) {
        debugPrint(
          'JSON دریافتی AIO معتبر نیست: $message',
        );
        return;
      }

      final Map<String, dynamic> data =
          decoded;

      final String receivedDeviceId =
          data['uid']?.toString().trim() ??
              '';

      // فقط پیام همین دستگاه.
      if (receivedDeviceId !=
          widget.deviceId.trim()) {
        return;
      }

      // در JSON هاب:
      // hub = source_dev
      //
      // طبق جدول دستگاه‌های پروژه:
      // AIO = device code 3
      final int? sourceDevice =
          _parseInt(data['hub']);

      if (sourceDevice !=
          _aioDeviceCode) {
        debugPrint(
          'پیام UID درست است ولی مربوط به AIO نیست. '
          'hub=$sourceDevice',
        );
        return;
      }

      final int? state1 =
          _parseInt(data['ON_OFF']);

      final int? state2 =
          _parseInt(data['relay']);

      final int? packetMode =
          _parseInt(data['mode']);

      final int? packetId =
          _parseInt(data['packet']);

      final int? repeat =
          _parseInt(data['repeat']);

      final int? maqsad =
          _parseInt(data['maqsad']);

      final List<int> interfaces =
          _parseInterfaces(
        data['interfaces'],
      );

      if (!mounted) return;

      setState(() {
        _state1 = state1;
        _state2 = state2;
        _packetMode = packetMode;
        _packetId = packetId;
        _repeat = repeat;
        _sourceDevice = sourceDevice;
        _targetHubUid = maqsad;
        _interfaces = interfaces;
        _lastUpdate = DateTime.now();

        receivedMessages.add(message);

        if (receivedMessages.length > 10) {
          receivedMessages.removeAt(0);
        }
      });

      debugPrint(
        'AIO parsed => '
        'uid=$receivedDeviceId, '
        'hub=$sourceDevice, '
        'mode=$packetMode, '
        'state1=$state1, '
        'state2=$state2',
      );
    } catch (e) {
      debugPrint(
        'خطا در پردازش JSON دستگاه AIO: $e',
      );
      debugPrint(
        'پیام نامعتبر: $message',
      );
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

    final String raw =
        value.toString().trim();

    if (raw.isEmpty) return null;

    if (raw.startsWith('0x') ||
        raw.startsWith('0X')) {
      return int.tryParse(
        raw.substring(2),
        radix: 16,
      );
    }

    return int.tryParse(raw);
  }

  List<int> _parseInterfaces(
    dynamic value,
  ) {
    if (value is! List) {
      return <int>[];
    }

    final List<int> result = <int>[];

    for (final dynamic item in value) {
      final int? parsed =
          _parseInt(item);

      if (parsed != null) {
        result.add(parsed);
      }
    }

    return result;
  }

  Future<void> _reconnectIfNeeded() async {
    final connectionProvider =
        Provider.of<ConnectionProvider>(
      context,
      listen: false,
    );

    if (connectionProvider.isConnected) {
      return;
    }

    try {
      final List<DeviceInfo> devices =
          await _serialService
              .getAvailableDevices();

      if (!mounted) return;

      if (devices.isEmpty) {
        ScaffoldMessenger.of(context)
            .showSnackBar(
          const SnackBar(
            content: Text(
              'هیچ دستگاهی یافت نشد',
            ),
          ),
        );
        return;
      }

      final bool success =
          await _serialService.connect(
        devices.first,
        115200,
      );

      connectionProvider
          .setConnectionStatus(success);

      debugPrint(
        'وضعیت اتصال AIO: $success',
      );

      if (!success && mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(
          const SnackBar(
            content: Text(
              'اتصال به دستگاه ناموفق بود',
            ),
          ),
        );
      }
    } catch (e) {
      debugPrint(
        'خطا در اتصال AIO: $e',
      );

      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(
          SnackBar(
            content: Text(
              'خطا در اتصال: $e',
            ),
          ),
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
    final ThemeProvider themeProvider =
        Provider.of<ThemeProvider>(
      context,
    );

    final bool hasData =
        _lastUpdate != null;

    return Scaffold(
      appBar: AppBar(
        title: Text(widget.deviceName),
        backgroundColor:
            themeProvider.isDarkMode
                ? Colors.grey[900]
                : Colors.amber,
        actions: [
          PopupMenuButton<String>(
            icon: Icon(
              themeProvider.isDarkMode
                  ? Icons.light_mode
                  : Icons.dark_mode,
              color: Colors.white,
            ),
            onSelected: (
              String value,
            ) {
              if (value ==
                  'toggle_theme') {
                Provider.of<ThemeProvider>(
                  context,
                  listen: false,
                ).toggleTheme();
              }
            },
            itemBuilder:
                (BuildContext context) => [
              PopupMenuItem<String>(
                value: 'toggle_theme',
                child: Row(
                  children: [
                    Icon(
                      themeProvider.isDarkMode
                          ? Icons.light_mode
                          : Icons.dark_mode,
                      color:
                          themeProvider.isDarkMode
                              ? Colors
                                  .yellow[300]
                              : Colors
                                  .yellow[800],
                    ),
                    const SizedBox(
                      width: 8,
                    ),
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
          padding:
              const EdgeInsets.all(16),
          children: [
            _buildHeaderCard(
              context,
              hasData,
            ),
            const SizedBox(height: 16),
            Row(
              children: [
                Expanded(
                  child: _buildValueCard(
                    context: context,
                    title: 'State 1',
                    subtitle: 'ON_OFF',
                    value: _state1
                            ?.toString() ??
                        '--',
                    icon:
                        Icons.input_rounded,
                  ),
                ),
                const SizedBox(
                  width: 12,
                ),
                Expanded(
                  child: _buildValueCard(
                    context: context,
                    title: 'State 2',
                    subtitle: 'relay',
                    value: _state2
                            ?.toString() ??
                        '--',
                    icon:
                        Icons.output_rounded,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 16),
            _buildPacketInfoCard(
              context,
              themeProvider,
            ),
            const SizedBox(height: 16),
            _buildMessagesCard(
              context,
              themeProvider,
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildHeaderCard(
    BuildContext context,
    bool hasData,
  ) {
    return Card(
      elevation: 4,
      shape: RoundedRectangleBorder(
        borderRadius:
            BorderRadius.circular(16),
      ),
      child: Padding(
        padding:
            const EdgeInsets.all(24),
        child: Column(
          children: [
            Icon(
              Icons.memory_rounded,
              size: 72,
              color: hasData
                  ? Colors.green
                  : Colors.grey,
            ),
            const SizedBox(height: 12),
            Text(
              'AIO',
              style: Theme.of(context)
                  .textTheme
                  .headlineSmall
                  ?.copyWith(
                    fontWeight:
                        FontWeight.bold,
                  ),
            ),
            const SizedBox(height: 6),
            Text(
              'Device Code: 3',
              style: Theme.of(context)
                  .textTheme
                  .bodyMedium,
            ),
            const SizedBox(height: 6),
            Text(
              'UID: ${widget.deviceId}',
              style: Theme.of(context)
                  .textTheme
                  .bodyMedium,
            ),
            const SizedBox(height: 8),
            Text(
              hasData
                  ? 'آخرین دریافت: ${_formatDateTime(_lastUpdate!)}'
                  : 'در انتظار اطلاعات دستگاه...',
              textAlign:
                  TextAlign.center,
              style: Theme.of(context)
                  .textTheme
                  .bodySmall,
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildValueCard({
    required BuildContext context,
    required String title,
    required String subtitle,
    required String value,
    required IconData icon,
  }) {
    return Card(
      elevation: 3,
      shape: RoundedRectangleBorder(
        borderRadius:
            BorderRadius.circular(16),
      ),
      child: Padding(
        padding:
            const EdgeInsets.symmetric(
          vertical: 22,
          horizontal: 12,
        ),
        child: Column(
          children: [
            Icon(
              icon,
              size: 38,
            ),
            const SizedBox(height: 10),
            Text(
              value,
              style: Theme.of(context)
                  .textTheme
                  .headlineSmall
                  ?.copyWith(
                    fontWeight:
                        FontWeight.bold,
                  ),
            ),
            const SizedBox(height: 6),
            Text(
              title,
              style: Theme.of(context)
                  .textTheme
                  .titleMedium,
            ),
            Text(
              subtitle,
              style: Theme.of(context)
                  .textTheme
                  .bodySmall,
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildPacketInfoCard(
    BuildContext context,
    ThemeProvider themeProvider,
  ) {
    return Card(
      elevation: 3,
      shape: RoundedRectangleBorder(
        borderRadius:
            BorderRadius.circular(16),
      ),
      child: Padding(
        padding:
            const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment:
              CrossAxisAlignment.start,
          children: [
            Text(
              'اطلاعات پکت',
              style: Theme.of(context)
                  .textTheme
                  .titleMedium
                  ?.copyWith(
                    fontWeight:
                        FontWeight.bold,
                  ),
            ),
            const SizedBox(height: 12),
            _infoRow(
              'Source / hub',
              _sourceDevice?.toString() ??
                  '--',
            ),
            _infoRow(
              'Packet mode',
              _packetMode?.toString() ??
                  '--',
            ),
            _infoRow(
              'Packet ID',
              _packetId?.toString() ??
                  '--',
            ),
            _infoRow(
              'Repeat',
              _repeat?.toString() ??
                  '--',
            ),
            _infoRow(
              'Hub UID / maqsad',
              _targetHubUid
                      ?.toString() ??
                  '--',
            ),
            _infoRow(
              'Interfaces',
              _interfaces.isEmpty
                  ? '--'
                  : _interfaces.join(', '),
            ),
          ],
        ),
      ),
    );
  }

  Widget _infoRow(
    String label,
    String value,
  ) {
    return Padding(
      padding:
          const EdgeInsets.symmetric(
        vertical: 5,
      ),
      child: Row(
        children: [
          Expanded(
            child: Text(label),
          ),
          Text(
            value,
            style: const TextStyle(
              fontWeight:
                  FontWeight.bold,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildMessagesCard(
    BuildContext context,
    ThemeProvider themeProvider,
  ) {
    return Container(
      padding:
          const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: themeProvider.isDarkMode
            ? Colors.grey[800]
            : Colors.grey[200],
        borderRadius:
            BorderRadius.circular(12),
        boxShadow: [
          BoxShadow(
            color: Colors.black
                .withOpacity(0.1),
            blurRadius: 8,
            offset:
                const Offset(0, 4),
          ),
        ],
      ),
      child: Column(
        crossAxisAlignment:
            CrossAxisAlignment.start,
        children: [
          Text(
            'پیام‌های دریافتی AIO:',
            style: TextStyle(
              fontSize: 18,
              fontWeight:
                  FontWeight.bold,
              color:
                  themeProvider.isDarkMode
                      ? Colors.grey[200]
                      : Colors.black87,
            ),
          ),
          const SizedBox(height: 8),
          SizedBox(
            height: 150,
            child: receivedMessages
                    .isEmpty
                ? Text(
                    'هیچ پیام AIO دریافت نشده است',
                    style: TextStyle(
                      color: themeProvider
                              .isDarkMode
                          ? Colors.grey[400]
                          : Colors.black54,
                    ),
                  )
                : ListView.builder(
                    itemCount:
                        receivedMessages
                            .length,
                    itemBuilder:
                        (context, index) {
                      final int
                          reverseIndex =
                          receivedMessages
                                  .length -
                              1 -
                              index;

                      return Padding(
                        padding:
                            const EdgeInsets
                                .only(
                          bottom: 8,
                        ),
                        child: Text(
                          receivedMessages[
                              reverseIndex],
                          style: TextStyle(
                            fontSize: 13,
                            height: 1.4,
                            color: themeProvider
                                    .isDarkMode
                                ? Colors
                                    .grey[400]
                                : Colors
                                    .black54,
                          ),
                        ),
                      );
                    },
                  ),
          ),
        ],
      ),
    );
  }

  String _formatDateTime(
    DateTime dateTime,
  ) {
    return '${dateTime.hour.toString().padLeft(2, '0')}:'
        '${dateTime.minute.toString().padLeft(2, '0')}:'
        '${dateTime.second.toString().padLeft(2, '0')}'
        ' - '
        '${dateTime.day}/${dateTime.month}/${dateTime.year}';
  }
}
