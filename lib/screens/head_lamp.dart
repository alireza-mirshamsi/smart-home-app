import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_serial_communication/flutter_serial_communication.dart';
import 'package:flutter_serial_communication/models/device_info.dart';
import 'package:provider/provider.dart';

import 'package:topaz/providers/connection_provider.dart';
import 'package:topaz/providers/device_provider.dart';
import 'package:topaz/providers/theme_provider.dart';
import 'package:topaz/services/serial_service.dart';
import 'package:topaz/widgets/smart_device_box.dart';

class HeadLamp extends StatefulWidget {
  final String deviceId;
  final String itemName;
  final String deviceInfo;

  const HeadLamp({
    super.key,
    required this.deviceId,
    required this.itemName,
    required this.deviceInfo,
  });

  @override
  State<HeadLamp> createState() => _HeadLampState();
}

class _HeadLampState extends State<HeadLamp> {
  final SerialService _serialService = SerialService();
  final _serial = FlutterSerialCommunication();

  StreamSubscription? _subscription;

  String _buffer = '';
  bool _sending = false;

  List mySmartDevices = [];
  List<String> receivedMessages = [];
  List<String> sentMessages = [];

  @override
  void initState() {
    super.initState();
    _init();
  }

  Future<void> _init() async {
    await _reconnectIfNeeded();

    final provider = Provider.of<DeviceProvider>(context, listen: false);
    await provider.loadButtonStatesFromHive(widget.deviceId);
    await provider.loadPacketNumbersFromHive(widget.deviceId);

    _updateDevices(provider);
    _listenSerial();
  }

  void _updateDevices(DeviceProvider provider) {
    final device = provider.getDeviceById(widget.deviceId, widget.itemName);

    if (device.isEmpty) return;

    final count = int.tryParse(device['poleCount']?.toString() ?? '1') ?? 1;

    setState(() {
      mySmartDevices = List.generate(
        count,
        (i) => [
          'تاچ ${i + 1}',
          'assets/lightbulb.png',
          (provider.getButtonStates(widget.deviceId)[i + 1] ?? '0') == '1',
        ],
      );
    });
  }

  void _listenSerial() {
    _subscription?.cancel();

    _subscription = _serial
        .getSerialMessageListener()
        .receiveBroadcastStream()
        .listen((event) {
          try {
            _buffer += utf8.decode(List<int>.from(event), allowMalformed: true);

            while (true) {
              final s = _buffer.indexOf('{');
              final e = _buffer.indexOf('}', s + 1);

              if (s < 0 || e < 0) break;

              final msg = _buffer.substring(s, e + 1);
              _buffer = _buffer.substring(e + 1);

              receivedMessages.add(msg);
              if (receivedMessages.length > 10) {
                receivedMessages.removeAt(0);
              }

              _processReceivedMessage(msg);
            }

            if (mounted) setState(() {});
          } catch (_) {}
        });
  }

  void _processReceivedMessage(String message) {
    try {
      final data = jsonDecode(message);

      if (data['mode'].toString() != '5') return;
      if (data['uid'].toString() != widget.deviceId) return;

      final value = int.tryParse(data['ON_OFF'].toString()) ?? 0;

      final state = value == 1 ? '1' : '0';

      final provider = Provider.of<DeviceProvider>(context, listen: false);

      provider.updateButtonState(widget.deviceId, 1, state);

      if (mounted) {
        setState(() {
          if (mySmartDevices.isNotEmpty) {
            mySmartDevices[0][2] = value == 1;
          }
        });
      }
    } catch (e) {
      debugPrint('HeadLamp JSON Error $e');
    }
  }

  Future<void> _toggleCommand(int relay, bool on) async {
    if (_sending) return;

    final provider = Provider.of<DeviceProvider>(context, listen: false);

    setState(() => _sending = true);

    try {
      final last = provider.getLastPacketNumber(widget.deviceId, relay);

      final packetId = (last + 1) & 0xff;

      final uid = int.parse(widget.deviceId);

      final packet = List<int>.filled(30, 0);

      packet[0] = 7;
      packet[1] = 5; // Sarlampi
      packet[4] = (uid >> 8) & 0xff;
      packet[5] = uid & 0xff;
      packet[6] = packetId;
      packet[7] = 0x23;
      packet[8] = 0;
      packet[9] = 5; // mode Sarlampi
      packet[10] = 0;
      packet[11] = relay;
      packet[12] = 0;
      packet[13] = on ? 1 : 0;

      final bytes = Uint8List.fromList([...packet, 0x0A, 0x0D]);

      await _serialService.writeBytes(bytes);

      provider.updateLastPacketNumber(widget.deviceId, relay, packetId);

      provider.updateButtonState(widget.deviceId, relay, on ? '1' : '0');

      setState(() {
        sentMessages.add(
          bytes.map((e) => e.toRadixString(16).padLeft(2, '0')).join(' '),
        );
        if (sentMessages.length > 10) {
          sentMessages.removeAt(0);
        }
        mySmartDevices[relay - 1][2] = on;
      });
    } finally {
      setState(() => _sending = false);
    }
  }

  Future<void> _reconnectIfNeeded() async {
    final cp = Provider.of<ConnectionProvider>(context, listen: false);

    if (!cp.isConnected) {
      final devices = await _serialService.getAvailableDevices();

      if (devices.isNotEmpty) {
        final ok = await _serialService.connect(devices.first, 115200);
        cp.setConnectionStatus(ok);
      }
    }
  }

  @override
  void dispose() {
    _subscription?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Provider.of<ThemeProvider>(context);

    final provider = Provider.of<DeviceProvider>(context);

    _updateDevices(provider);

    return Scaffold(
      appBar: AppBar(title: Text('مدیریت سرلامپی ${widget.deviceId}')),
      body: GridView.builder(
        padding: const EdgeInsets.all(16),
        itemCount: mySmartDevices.length,
        gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
          crossAxisCount: 2,
        ),
        itemBuilder: (context, index) {
          return SmartDeviceBox(
            smartDeviceName: mySmartDevices[index][0],
            iconPath: mySmartDevices[index][1],
            powerOn: mySmartDevices[index][2],
            relayNumber: index + 1,
            deviceId: widget.deviceId,
            onChanged: (v) => _toggleCommand(index + 1, v),
          );
        },
      ),
    );
  }
}
