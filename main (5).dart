// pubspec.yaml:  flutter_blue_plus: 1.36.8
import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';

void main() => runApp(const EyadMotorServiceApp());

const kCard = Color(0xFF161B22);
const kGreen = Color(0xFF10B981);

class EyadMotorServiceApp extends StatelessWidget {
  const EyadMotorServiceApp({super.key});

  @override
  Widget build(BuildContext context) => MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: ThemeData.dark().copyWith(
          scaffoldBackgroundColor: const Color(0xFF0D1117),
          colorScheme: const ColorScheme.dark(primary: kGreen),
        ),
        builder: (_, child) =>
            Directionality(textDirection: TextDirection.rtl, child: child!),
        home: const HomePage(),
      );
}

const kDtc = {
  'P0133': 'بطء استجابة حساس الأكسجين (Bank 1 Sensor 1)',
  'P0300': 'تقطيع عشوائي في الاحتراق (Random Misfire)',
  'P0171': 'خليط وقود فقير (System Too Lean)',
  'P0420': 'انخفاض كفاءة المحول الحفاز (Catalyst Efficiency)',
};

class HomePage extends StatefulWidget {
  const HomePage({super.key});
  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  BluetoothDevice? device;
  BluetoothCharacteristic? tx;
  StreamSubscription<List<int>>? rxSub;
  StreamSubscription<BluetoothConnectionState>? connSub;
  Completer<String>? pending;
  final buffer = StringBuffer();

  bool busy = false, isCan = false;
  String status = 'غير متصل';
  String log = '';
  String battery = '--', temp = '--';
  List<String> dtcs = [];

  void say(String s) {
    if (mounted) setState(() => status = s);
  }

  // يمنع تنفيذ عمليتين في نفس الوقت ويعرض أي خطأ
  Future<void> run(Future<void> Function() job) async {
    if (busy) return;
    setState(() => busy = true);
    try {
      await job();
    } catch (e) {
      say('خطأ: $e');
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<bool> turnOnBluetooth() async {
    final state = await FlutterBluePlus.adapterState
        .firstWhere((s) => s != BluetoothAdapterState.unknown);
    if (state == BluetoothAdapterState.on) return true;
    if (defaultTargetPlatform != TargetPlatform.android) {
      say('شغّل البلوتوث من إعدادات الموبايل');
      return false;
    }
    await FlutterBluePlus.turnOn();
    return true;
  }

  Future<void> pickDevice() => run(() async {
        if (!await turnOnBluetooth() || !mounted) return;
        final d = await showModalBottomSheet<BluetoothDevice>(
          context: context,
          backgroundColor: kCard,
          isScrollControlled: true,
          builder: (_) => const DevicesSheet(),
        );
        if (d != null) await connect(d);
      });

  Future<void> connect(BluetoothDevice d) async {
    await disconnect();
    final name = d.platformName.isEmpty ? d.remoteId.str : d.platformName;
    say('جاري الاتصال بـ $name...');
    await d.connect(timeout: const Duration(seconds: 12));
    device = d;
    connSub = d.connectionState.listen((s) {
      if (s == BluetoothConnectionState.disconnected) disconnect();
    });

    BluetoothCharacteristic? w, n;
    for (final s in await d.discoverServices()) {
      final id = s.uuid.str.toLowerCase();
      final preferred = ['ffe0', 'fff0', '6e40'].any(id.contains);
      for (final c in s.characteristics) {
        final p = c.properties;
        if ((p.write || p.writeWithoutResponse) && (w == null || preferred)) w = c;
        if ((p.notify || p.indicate) && (n == null || preferred)) n = c;
      }
    }
    if (w == null || n == null) {
      say('متصل بـ $name، لكنه ليس قطعة OBD-II');
      return;
    }

    rxSub = n.onValueReceived.listen((bytes) {
      buffer.write(String.fromCharCodes(bytes));
      if (buffer.toString().contains('>') && pending?.isCompleted == false) {
        pending!.complete(buffer.toString());
      }
    });
    await n.setNotifyValue(true);
    tx = w;

    await send('ATZ');
    for (final c in ['ATE0', 'ATL0', 'ATH0', 'ATSP0']) {
      await send(c);
    }
    final hello = await send('0100', seconds: 12); // البحث عن البروتوكول
    if (!hello.replaceAll(' ', '').contains('4100')) {
      say('القطعة متصلة لكن العربية لا ترد — افتح الكونتاكت');
      return;
    }
    final proto = (await send('ATDPN')).trim().replaceFirst('A', '');
    isCan = RegExp(r'^[6-9ABC]').hasMatch(proto);
    await readLive();
    say('جاهز للفحص على $name');
  }

  Future<String> send(String cmd, {int seconds = 5}) async {
    final c = tx;
    if (c == null) throw 'القطعة غير متصلة';
    buffer.clear();
    final done = pending = Completer<String>();
    await c.write('$cmd\r'.codeUnits, withoutResponse: !c.properties.write);
    final reply = await done.future.timeout(Duration(seconds: seconds),
        onTimeout: () => 'TIMEOUT');
    final clean = reply.replaceAll('>', '').replaceAll('\u0000', '').toUpperCase();
    if (mounted) setState(() => log = '$cmd => ${clean.replaceAll('\r', ' ').trim()}');
    return clean;
  }

  Future<void> readLive() async {
    final v = RegExp(r'\d+\.\d+V').firstMatch(await send('ATRV'))?.group(0);
    final raw = (await send('0105')).replaceAll(' ', '');
    final m = RegExp(r'4105([0-9A-F]{2})').firstMatch(raw);
    if (!mounted) return;
    setState(() {
      battery = v ?? '--';
      temp = m == null ? '--' : '${int.parse(m[1]!, radix: 16) - 40}°C';
    });
  }

  // يرجع null لو الرد ليس رد أعطال صحيح
  List<String>? parseDtcs(String raw) {
    final messages = <String>[];
    var multi = '';
    for (var line in raw.split(RegExp(r'[\r\n]+'))) {
      line = line.trim();
      final frame = RegExp(r'^[0-9A-F]:').hasMatch(line);
      if (frame) {
        multi += line.substring(2).replaceAll(' ', '');
      } else {
        messages.add(line.replaceAll(' ', ''));
      }
    }
    messages.add(multi);

    final codes = <String>{};
    var valid = false;
    for (final msg in messages.where((m) => m.startsWith('43'))) {
      valid = true;
      var data = msg.substring(2);
      var count = 999;
      if (isCan && data.length >= 2) {
        count = int.parse(data.substring(0, 2), radix: 16);
        data = data.substring(2);
      }
      for (var i = 0; i + 4 <= data.length && i ~/ 4 < count; i += 4) {
        final n = int.tryParse(data.substring(i, i + 4), radix: 16);
        if (n == null || n == 0) continue;
        final rest = (n & 0x3FFF).toRadixString(16).padLeft(4, '0');
        codes.add('${'PCBU'[n >> 14]}${rest.toUpperCase()}');
      }
    }
    return valid ? codes.toList() : null;
  }

  Future<void> scan() => run(() async {
        final result = parseDtcs(await send('03', seconds: 8));
        if (!mounted) return;
        setState(() => dtcs = result ?? []);
        say(result == null
            ? 'تعذر قراءة الأعطال — راجع السجل'
            : result.isEmpty
                ? 'لا توجد أعطال مخزنة'
                : 'عدد الأكواد: ${result.length}');
      });

  Future<void> clear() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('مسح الأعطال؟'),
        content: const Text('سجّل الأكواد أولاً. المسح لا يصلح العطل.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('إلغاء')),
          TextButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('مسح')),
        ],
      ),
    );
    if (ok != true) return;
    await run(() async {
      final done = (await send('04', seconds: 8))
          .split(RegExp(r'[\r\n]+'))
          .any((l) => l.trim().startsWith('44'));
      if (done && mounted) setState(() => dtcs = []);
      say(done ? 'تم مسح الأعطال' : 'لم يتم المسح — راجع السجل');
    });
  }

  Future<void> disconnect() async {
    final d = device;
    device = null;
    tx = null;
    await rxSub?.cancel();
    await connSub?.cancel();
    if (pending?.isCompleted == false) pending!.complete('DISCONNECTED');
    await d?.disconnect();
    if (!mounted || d == null) return;
    setState(() {
      battery = temp = '--';
      dtcs = [];
      status = 'تم قطع الاتصال';
    });
  }

  @override
  void dispose() {
    rxSub?.cancel();
    connSub?.cancel();
    device?.disconnect();
    super.dispose();
  }

  Widget gauge(String title, String value) => Expanded(
        child: Card(
          color: kCard,
          child: ListTile(
            title: Text(title),
            subtitle: Text(value,
                textDirection: TextDirection.ltr,
                style: const TextStyle(fontSize: 22, color: kGreen)),
          ),
        ),
      );

  Widget button(String label, VoidCallback? action) =>
      ElevatedButton(onPressed: busy ? null : action, child: Text(label));

  @override
  Widget build(BuildContext context) {
    final ready = tx != null;
    return Scaffold(
      appBar: AppBar(title: const Text('Eyad Motor Service')),
      body: ListView(
        padding: const EdgeInsets.all(14),
        children: [
          Text(status, style: const TextStyle(fontWeight: FontWeight.bold)),
          if (busy) const LinearProgressIndicator(),
          button('تشغيل البلوتوث', () => run(() async {
                if (await turnOnBluetooth()) say('البلوتوث يعمل');
              })),
          button(device == null ? 'بحث واتصال' : 'تغيير الجهاز', pickDevice),
          if (device != null) button('فصل', () => run(disconnect)),
          Row(children: [gauge('البطارية', battery), gauge('حرارة المحرك', temp)]),
          button('تحديث القراءات', ready ? () => run(readLive) : null),
          button('فحص الأعطال (03)', ready ? scan : null),
          button('مسح الأعطال (04)', ready ? clear : null),
          Text(log, style: const TextStyle(fontSize: 12, color: Colors.white70)),
          for (final code in dtcs)
            Card(
              color: kCard,
              child: ListTile(
                title: Text(code),
                subtitle: Text(kDtc[code] ?? 'راجع كتالوج السيارة'),
              ),
            ),
        ],
      ),
    );
  }
}

class DevicesSheet extends StatefulWidget {
  const DevicesSheet({super.key});
  @override
  State<DevicesSheet> createState() => _DevicesSheetState();
}

class _DevicesSheetState extends State<DevicesSheet> {
  String? error;

  @override
  void initState() {
    super.initState();
    scan();
  }

  Future<void> scan() async {
    try {
      setState(() => error = null);
      await FlutterBluePlus.startScan(timeout: const Duration(seconds: 10));
    } catch (e) {
      if (mounted) setState(() => error = 'فشل البحث: $e');
    }
  }

  @override
  void dispose() {
    FlutterBluePlus.stopScan();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => SafeArea(
        child: SizedBox(
          height: MediaQuery.of(context).size.height * 0.65,
          child: Column(children: [
            StreamBuilder<bool>(
              stream: FlutterBluePlus.isScanning,
              builder: (_, s) => s.data == true
                  ? const LinearProgressIndicator()
                  : TextButton(onPressed: scan, child: const Text('بحث من جديد')),
            ),
            if (error != null) Text(error!),
            Expanded(
              child: StreamBuilder<List<ScanResult>>(
                stream: FlutterBluePlus.scanResults,
                builder: (_, s) {
                  final items = [...?s.data]..sort((a, b) => b.rssi.compareTo(a.rssi));
                  if (items.isEmpty) return const Center(child: Text('لا توجد أجهزة بعد'));
                  return ListView(children: [
                    for (final r in items)
                      ListTile(
                        title: Text(r.advertisementData.advName.isNotEmpty
                            ? r.advertisementData.advName
                            : r.device.platformName.isNotEmpty
                                ? r.device.platformName
                                : 'جهاز BLE'),
                        subtitle: Text('${r.device.remoteId.str} • ${r.rssi} dBm'),
                        onTap: () => Navigator.pop(context, r.device),
                      ),
                  ]);
                },
              ),
            ),
          ]),
        ),
      );
}
