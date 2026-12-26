import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';

void main() => runApp(const EyadMotorServiceApp());

class EyadMotorServiceApp extends StatelessWidget {
  const EyadMotorServiceApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: ThemeData.dark().copyWith(
        scaffoldBackgroundColor: const Color(0xFF0D1117),
        colorScheme: const ColorScheme.dark(primary: Color(0xFF10B981)),
      ),
      home: const Directionality(
        textDirection: TextDirection.rtl,
        child: DiagnosticHomePage(),
      ),
    );
  }
}

class DtcItem {
  final String code;
  final String title;
  final String severity;

  const DtcItem({
    required this.code,
    required this.title,
    required this.severity,
  });
}

const Map<String, (String, String)> kDtcDictionary = {
  'P0133': ('بطء استجابة حساس الأكسجين (Bank 1 Sensor 1)', 'متوسطة'),
  'P0300': ('تقطيع عشوائي في الاحتراق (Random Misfire)', 'عالية'),
  'P0171': ('خليط وقود فقير (System Too Lean)', 'متوسطة'),
  'P0420': ('انخفاض كفاءة المحول الحفاز (Catalyst Efficiency)', 'متوسطة'),
};

class DiagnosticHomePage extends StatefulWidget {
  const DiagnosticHomePage({super.key});

  @override
  State<DiagnosticHomePage> createState() => _DiagnosticHomePageState();
}

class _DiagnosticHomePageState extends State<DiagnosticHomePage> {
  BluetoothDevice? connectedDevice;
  BluetoothCharacteristic? writeChar;
  StreamSubscription<List<int>>? notifySub;

  final StringBuffer _rxBuffer = StringBuffer();
  Completer<String>? _cmdCompleter;

  bool isBusy = false;
  String status = 'غير متصل — اضغط اتصال لاختيار القطعة';
  String rawLog = 'لا توجد سجلات بعد';

  double? batteryVolts; // PID 0142 (Control module voltage)
  int? coolantTempC; // PID 0105 (Engine coolant temperature)
  List<DtcItem> dtcs = [];

  Future<void> openDevicePicker() async {
    final adapterState = await FlutterBluePlus.adapterState.first;
    if (adapterState != BluetoothAdapterState.on) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('شغّل البلوتوث الأول على الموبايل')),
      );
      return;
    }

    if (!mounted) return;
    final selected = await showModalBottomSheet<BluetoothDevice>(
      context: context,
      backgroundColor: const Color(0xFF161B22),
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(18)),
      ),
      builder: (_) => const _BleDevicesSheet(),
    );

    if (selected != null) {
      await _connectAndInit(selected);
    }
  }

  Future<void> _connectAndInit(BluetoothDevice device) async {
    setState(() {
      isBusy = true;
      batteryVolts = null;
      coolantTempC = null;
      dtcs = [];
      status = 'جاري الاتصال بـ ${_deviceLabel(device)}...';
    });

    try {
      await connectedDevice?.disconnect();
      await device.connect(timeout: const Duration(seconds: 10));

      final services = await device.discoverServices();
      BluetoothCharacteristic? tx;
      BluetoothCharacteristic? rx;

      for (final s in services) {
        for (final c in s.characteristics) {
          if (c.properties.write || c.properties.writeWithoutResponse) tx ??= c;
          if (c.properties.notify || c.properties.indicate) rx ??= c;
        }
      }

      if (rx != null) {
        await rx.setNotifyValue(true);
        await notifySub?.cancel();
        notifySub = rx.lastValueStream.listen(_onBytesReceived);
      }

      if (!mounted) return;
      setState(() {
        connectedDevice = device;
        writeChar = tx;
        status = 'متصل — جاري تهيئة القطعة...';
      });

      await _sendObdCommand('ATZ', wait: const Duration(milliseconds: 900));
      await _sendObdCommand('ATE0');
      await _sendObdCommand('ATL0');
      await _sendObdCommand('ATSP0');

      await readLiveSensors();

      if (!mounted) return;
      setState(() {
        status = 'جاهز للفحص على ${_deviceLabel(device)}';
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => status = 'فشل الاتصال: $e');
    } finally {
      if (mounted) setState(() => isBusy = false);
    }
  }

  void _onBytesReceived(List<int> bytes) {
    final chunk = String.fromCharCodes(bytes);
    if (chunk.isEmpty) return;
    _rxBuffer.write(chunk);

    final current = _rxBuffer.toString();
    if (current.contains('>') &&
        _cmdCompleter != null &&
        !_cmdCompleter!.isCompleted) {
      _rxBuffer.clear();
      _cmdCompleter!.complete(current);
    }
  }

  Future<String> _sendObdCommand(
    String cmd, {
    Duration wait = const Duration(seconds: 3),
  }) async {
    if (writeChar == null) {
      const msg = 'لا توجد قناة كتابة BLE على القطعة';
      if (mounted) setState(() => rawLog = msg);
      return msg;
    }

    _rxBuffer.clear();
    _cmdCompleter = Completer<String>();

    final payload = '$cmd\r'.codeUnits;
    await writeChar!.write(
      payload,
      withoutResponse: writeChar!.properties.writeWithoutResponse,
    );

    String response;
    try {
      response = await _cmdCompleter!.future.timeout(wait);
    } catch (_) {
      response = _rxBuffer.toString();
      if (response.trim().isEmpty) response = 'TIMEOUT';
    }

    final clean = response
        .replaceAll('>', '')
        .replaceAll('\r', ' ')
        .replaceAll('\n', ' ')
        .trim();

    if (mounted) {
      setState(() => rawLog = '$cmd => $clean');
    }
    return clean;
  }

  List<String> _hexTokens(String raw) => RegExp(r'\b[0-9A-F]{2}\b')
      .allMatches(raw.toUpperCase())
      .map((m) => m.group(0)!)
      .toList();

  Future<void> readLiveSensors() async {
    if (connectedDevice == null || isBusy) return;
    setState(() => isBusy = true);
    try {
      final tempReply = await _sendObdCommand('0105', wait: const Duration(seconds: 4));
      final tempTokens = _hexTokens(tempReply);
      int? parsedTemp;
      for (int i = 0; i + 2 < tempTokens.length; i++) {
        if (tempTokens[i] == '41' && tempTokens[i + 1] == '05') {
          parsedTemp = int.parse(tempTokens[i + 2], radix: 16) - 40;
          break;
        }
      }

      final voltReply = await _sendObdCommand('0142', wait: const Duration(seconds: 4));
      final voltTokens = _hexTokens(voltReply);
      double? parsedVolts;
      for (int i = 0; i + 3 < voltTokens.length; i++) {
        if (voltTokens[i] == '41' && voltTokens[i + 1] == '42') {
          final a = int.parse(voltTokens[i + 2], radix: 16);
          final b = int.parse(voltTokens[i + 3], radix: 16);
          parsedVolts = ((a * 256) + b) / 1000.0;
          break;
        }
      }

      if (!mounted) return;
      setState(() {
        coolantTempC = parsedTemp;
        batteryVolts = parsedVolts;
      });
    } finally {
      if (mounted) setState(() => isBusy = false);
    }
  }

  Future<void> scanDtcs() async {
    setState(() => isBusy = true);
    try {
      final reply = await _sendObdCommand('03', wait: const Duration(seconds: 5));
      final parsed = _parseDtcs(reply);
      if (!mounted) return;
      setState(() {
        dtcs = parsed;
        status = parsed.isEmpty
            ? 'الفحص انتهى — لا توجد أعطال مسجلة أو الرد فارغ'
            : 'تم العثور على ${parsed.length} كود عطل';
      });
    } finally {
      if (mounted) setState(() => isBusy = false);
    }
  }

  Future<void> clearDtcs() async {
    setState(() => isBusy = true);
    try {
      final reply = await _sendObdCommand('04', wait: const Duration(seconds: 5));
      if (!mounted) return;
      setState(() {
        dtcs = [];
        status = 'تم إرسال أمر المسح (04): $reply';
      });
    } finally {
      if (mounted) setState(() => isBusy = false);
    }
  }

  List<DtcItem> _parseDtcs(String raw) {
    final upper = raw.toUpperCase();
    if (upper.contains('NO DATA') ||
        upper.contains('NODATA') ||
        upper.contains('TIMEOUT')) {
      return [];
    }

    final tokens = _hexTokens(upper);
    final results = <DtcItem>[];
    for (int i = 0; i + 2 < tokens.length; i++) {
      if (tokens[i] == '43') {
        for (int j = i + 1; j + 1 < tokens.length; j += 2) {
          final b1 = int.parse(tokens[j], radix: 16);
          final b2 = int.parse(tokens[j + 1], radix: 16);
          if (b1 == 0 && b2 == 0) continue;

          final code = _bytesToDtcCode(b1, b2);
          final info = kDtcDictionary[code];
          results.add(
            DtcItem(
              code: code,
              title: info?.$1 ?? 'كود عطل يتطلب مراجعة كتالوج السيارة',
              severity: info?.$2 ?? 'غير محدد',
            ),
          );
        }
        break;
      }
    }
    return results;
  }

  String _bytesToDtcCode(int b1, int b2) {
    const systemChars = ['P', 'C', 'B', 'U'];
    final sys = systemChars[(b1 & 0xC0) >> 6];
    final d1 = (b1 & 0x30) >> 4;
    final d2 = b1 & 0x0F;
    final d3 = (b2 & 0xF0) >> 4;
    final d4 = b2 & 0x0F;
    return '$sys$d1$d2$d3$d4';
  }

  Future<void> _disconnect() async {
    await notifySub?.cancel();
    await connectedDevice?.disconnect();
    if (!mounted) return;
    setState(() {
      connectedDevice = null;
      writeChar = null;
      batteryVolts = null;
      coolantTempC = null;
      status = 'تم قطع الاتصال';
    });
  }

  String _deviceLabel(BluetoothDevice d) =>
      d.platformName.isEmpty ? d.remoteId.str : d.platformName;

  @override
  void dispose() {
    notifySub?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final isConnected = connectedDevice != null;

    return Scaffold(
      appBar: AppBar(title: const Text('Eyad Motor Service')),
      body: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Container(
              padding: const EdgeInsets.all(14),
              decoration: BoxDecoration(
                color: const Color(0xFF161B22),
                borderRadius: BorderRadius.circular(14),
                border: Border.all(
                  color: isConnected ? const Color(0xFF10B981) : Colors.white12,
                ),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(status, style: const TextStyle(fontWeight: FontWeight.bold)),
                  const SizedBox(height: 10),
                  Row(
                    children: [
                      Expanded(
                        child: ElevatedButton.icon(
                          onPressed: isBusy ? null : openDevicePicker,
                          icon: const Icon(Icons.bluetooth_searching),
                          label: Text(isConnected ? 'تغيير القطعة' : 'اتصال'),
                        ),
                      ),
                      if (isConnected) ...[
                        const SizedBox(width: 8),
                        OutlinedButton(
                          onPressed: isBusy ? null : _disconnect,
                          child: const Text('فصل'),
                        ),
                      ],
                    ],
                  ),
                ],
              ),
            ),
            const SizedBox(height: 10),
            Row(
              children: [
                Expanded(
                  child: _MetricCard(
                    title: 'البطارية (0142)',
                    value: batteryVolts == null
                        ? '-- V'
                        : '${batteryVolts!.toStringAsFixed(2)} V',
                    icon: Icons.battery_charging_full,
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: _MetricCard(
                    title: 'الحرارة (0105)',
                    value: coolantTempC == null ? '-- °C' : '$coolantTempC °C',
                    icon: Icons.thermostat,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 10),
            Row(
              children: [
                Expanded(
                  child: ElevatedButton.icon(
                    onPressed: (!isConnected || isBusy) ? null : scanDtcs,
                    icon: const Icon(Icons.search),
                    label: const Text('فحص (03)'),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: OutlinedButton.icon(
                    onPressed: (!isConnected || isBusy) ? null : readLiveSensors,
                    icon: const Icon(Icons.sync),
                    label: const Text('تحديث القراءات'),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: OutlinedButton.icon(
                    onPressed: (!isConnected || isBusy) ? null : clearDtcs,
                    icon: const Icon(Icons.delete_outline),
                    label: const Text('مسح (04)'),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 10),
            Container(
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: const Color(0xFF161B22),
                borderRadius: BorderRadius.circular(10),
              ),
              child: Text(
                rawLog,
                style: const TextStyle(fontSize: 12, color: Colors.white70),
              ),
            ),
            const SizedBox(height: 10),
            Expanded(
              child: dtcs.isEmpty
                  ? const Center(child: Text('لا توجد أعطال معروضة حالياً'))
                  : ListView.builder(
                      itemCount: dtcs.length,
                      itemBuilder: (_, i) {
                        final item = dtcs[i];
                        return Card(
                          color: const Color(0xFF161B22),
                          child: ListTile(
                            title: Text(
                              item.code,
                              style: const TextStyle(fontWeight: FontWeight.bold),
                            ),
                            subtitle: Text(
                              '${item.title}\nالخطورة: ${item.severity}',
                            ),
                            isThreeLine: true,
                          ),
                        );
                      },
                    ),
            ),
          ],
        ),
      ),
    );
  }
}

class _MetricCard extends StatelessWidget {
  final String title;
  final String value;
  final IconData icon;

  const _MetricCard({
    required this.title,
    required this.value,
    required this.icon,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: const Color(0xFF161B22),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: Colors.white12),
      ),
      child: Row(
        children: [
          Icon(icon, color: const Color(0xFF10B981)),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(title, style: const TextStyle(fontSize: 12, color: Colors.white70)),
                const SizedBox(height: 2),
                Text(
                  value,
                  style: const TextStyle(fontSize: 17, fontWeight: FontWeight.bold),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _BleDevicesSheet extends StatefulWidget {
  const _BleDevicesSheet();

  @override
  State<_BleDevicesSheet> createState() => _BleDevicesSheetState();
}

class _BleDevicesSheetState extends State<_BleDevicesSheet> {
  final Map<String, ScanResult> _found = {};
  StreamSubscription<List<ScanResult>>? _sub;
  bool _scanning = true;

  @override
  void initState() {
    super.initState();
    _startScan();
  }

  Future<void> _startScan() async {
    setState(() {
      _found.clear();
      _scanning = true;
    });
    await _sub?.cancel();
    _sub = FlutterBluePlus.scanResults.listen((results) {
      if (!mounted) return;
      setState(() {
        for (final r in results) {
          _found[r.device.remoteId.str] = r;
        }
      });
    });

    await FlutterBluePlus.startScan(timeout: const Duration(seconds: 8));
    if (mounted) setState(() => _scanning = false);
  }

  @override
  void dispose() {
    FlutterBluePlus.stopScan();
    _sub?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final items = _found.values.toList()
      ..sort((a, b) => b.rssi.compareTo(a.rssi));

    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: SizedBox(
          height: MediaQuery.of(context).size.height * 0.65,
          child: Column(
            children: [
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  const Text(
                    'اختر قطعة OBD-II',
                    style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
                  ),
                  IconButton(
                    onPressed: _scanning ? null : _startScan,
                    icon: const Icon(Icons.refresh),
                  ),
                ],
              ),
              if (_scanning) const LinearProgressIndicator(),
              const SizedBox(height: 8),
              Expanded(
                child: items.isEmpty
                    ? const Center(child: Text('جاري البحث...'))
                    : ListView.builder(
                        itemCount: items.length,
                        itemBuilder: (_, i) {
                          final r = items[i];
                          final name = r.device.platformName.isEmpty
                              ? 'جهاز BLE'
                              : r.device.platformName;
                          return Card(
                            color: const Color(0xFF0D1117),
                            child: ListTile(
                              title: Text(name),
                              subtitle: Text(
                                '${r.device.remoteId.str} • ${r.rssi} dBm',
                              ),
                              trailing: ElevatedButton(
                                onPressed: () => Navigator.pop(context, r.device),
                                child: const Text('ربط'),
                              ),
                            ),
                          );
                        },
                      ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
