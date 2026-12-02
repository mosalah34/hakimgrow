// HakimGrow — تطبيق الموبايل (Flutter) لمشروع IoT Mobile Technology
// الموبايل هنا عقدة في النظام: بيقرأ من البروكر، بيبعت أوامر، وبياخد بياناته
// من الجهاز عبر البلوتوث (BLE) لو الإنترنت قطع.
import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'dart:async';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:mqtt_client/mqtt_client.dart';
import 'package:mqtt_client/mqtt_server_client.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() => runApp(const HakimGrowApp());

const kGreen = Color(0xFF35D07F);
const kBg = Color(0xFF08130E);
const kCard = Color(0xFF12251B);
const kLine = Color(0xFF1F3D2B);

class HakimGrowApp extends StatelessWidget {
  const HakimGrowApp({super.key});
  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'HakimGrow',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        brightness: Brightness.dark,
        scaffoldBackgroundColor: kBg,
        colorScheme: const ColorScheme.dark(primary: kGreen, surface: kCard),
        fontFamily: 'Roboto',
      ),
      builder: (context, child) => Directionality(
        textDirection: TextDirection.rtl,
        child: child ?? const SizedBox(),
      ),
      home: const HomePage(),
    );
  }
}

class Reading {
  double? soil, temp, hum, light, water;
  bool pump = false, fan = false, lightOn = false, online = false;
  String mode = 'AUTO';
  DateTime? ts;
  Reading.fromJson(Map<String, dynamic> m) {
    soil = (m['soil_moisture'] as num?)?.toDouble();
    temp = (m['temperature'] as num?)?.toDouble();
    hum = (m['humidity'] as num?)?.toDouble();
    light = (m['light'] as num?)?.toDouble();
    water = (m['water_level'] as num?)?.toDouble();
    ts = DateTime.now();
  }
  Reading.empty();
}

class HomePage extends StatefulWidget {
  const HomePage({super.key});
  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  int tab = 0;
  String dev = 'hakimgrow-01';
  String host = 'broker.hivemq.com';
  int port = 8884;

  MqttServerClient? mq;
  String mqState = 'غير متصل';
  final Reading r = Reading.empty();
  final List<String> log = [];

  BluetoothDevice? bleDev;
  BluetoothCharacteristic? bleTx;   // notify (device -> phone)
  BluetoothCharacteristic? bleRx;   // write  (phone -> device)
  String bleState = 'مش متصل';
  String lastAck = '';
  bool gwOnline = false;
  final List<Map<String, dynamic>> _queue = [];   // أوامر مستنية الرجوع أونلاين (حد أقصى 10)
  int _seq = 0;
  Timer? _phoneTimer;

  // Nordic UART — نفس UUIDs اللي في CONTRACT.md والجيت واي
  static const String kSvc = '6e400001-b5a3-f393-e0a9-e50e24dcca9e';
  static const String kTxUuid = '6e400003-b5a3-f393-e0a9-e50e24dcca9e';
  static const String kRxUuid = '6e400002-b5a3-f393-e0a9-e50e24dcca9e';

  @override
  void initState() {
    super.initState();
    _loadPrefs();
    // الموبايل عقدة: ينشر حالته على topic phone كل دقيقة
    _phoneTimer = Timer.periodic(const Duration(seconds: 60), (_) => _publishPhone());
  }

  Future<void> _loadPrefs() async {
    final p = await SharedPreferences.getInstance();
    setState(() {
      dev = p.getString('dev') ?? dev;
      host = p.getString('host') ?? host;
      port = p.getInt('port') ?? port;
    });
    _connectMqtt();
  }

  Future<void> _savePrefs() async {
    final p = await SharedPreferences.getInstance();
    await p.setString('dev', dev);
    await p.setString('host', host);
    await p.setInt('port', port);
  }

  String _topic(String leaf) => 'hakimgrow/$dev/$leaf';

  Future<void> _connectMqtt() async {
    setState(() => mqState = 'بيتصل...');
    final c = MqttServerClient.withPort(host, 'hgapp-${DateTime.now().millisecondsSinceEpoch}', port);
    c.useWebSocket = true;
    c.secure = true;
    c.logging(on: false);
    c.keepAlivePeriod = 30;
    c.websocketProtocols = MqttClientConstants.protocolsSingleDefault;
    c.onConnected = () {
      setState(() => mqState = 'متصل');
      c.subscribe(_topic('sensors'), MqttQos.atLeastOnce);
      c.subscribe(_topic('state'), MqttQos.atLeastOnce);
      c.subscribe(_topic('status'), MqttQos.atLeastOnce);
      c.subscribe(_topic('ack'), MqttQos.atLeastOnce);
      c.subscribe(_topic('image'), MqttQos.atLeastOnce);
      c.subscribe(_topic('gw/status'), MqttQos.atLeastOnce);
      _publishPhone();
      for (final q in List<Map<String, dynamic>>.from(_queue)) {
        _publish('cmd', q);
      }
      if (_queue.isNotEmpty) {
        _log('بعت ${_queue.length} أمر من الطابور');
        _queue.clear();
      }
    };
    c.onDisconnected = () => setState(() => mqState = 'انقطع');
    c.updates!.listen((List<MqttReceivedMessage<MqttMessage>> msgs) {
      final m = msgs.first;
      final payload = m.payload as MqttPublishMessage;
      final txt = MqttPublishPayload.bytesToStringAsString(payload.payload.message);
      final leaf = m.topic.split('/').last;
      _log('$leaf: ${txt.length > 90 ? txt.substring(0, 90) : txt}');
      if (m.topic.contains('/gw/')) {
        setState(() => gwOnline = txt.toLowerCase().contains('online'));
      } else if (leaf == 'status') {
        setState(() => r.online = txt.toLowerCase().contains('online'));
      } else {
        try {
          _apply(leaf, jsonDecode(txt) as Map<String, dynamic>);
        } catch (_) {}
      }
    });
    try {
      await c.connect();
      mq = c;
    } catch (e) {
      setState(() => mqState = 'فشل الاتصال');
    }
  }

  void _publish(String leaf, Map<String, dynamic> msg) {
    final c = mq;
    if (c == null || c.connectionStatus?.state != MqttConnectionState.connected) return;
    final b = MqttClientPayloadBuilder()..addString(jsonEncode(msg));
    c.publishMessage(_topic(leaf), MqttQos.atLeastOnce, b.payload!);
  }

  String _newId() => 'c${DateTime.now().millisecondsSinceEpoch}${_seq++ % 1000}';

  void _cmd(String device, bool on) {
    _sendCmd({'id': _newId(), 'device': device, 'action': on ? 'ON' : 'OFF'});
  }

  void _setMode(String mode) {
    _sendCmd({'id': _newId(), 'set': 'mode', 'value': mode});
  }

  void _capture() => _sendCmd({'id': _newId(), 'set': 'capture'});

  bool get _mqOnline => mq?.connectionStatus?.state == MqttConnectionState.connected;

  void _sendCmd(Map<String, dynamic> cmd) {
    if (_mqOnline) {
      _publish('cmd', cmd);
    } else if (bleRx != null) {
      _bleSendCmd(cmd);
    } else {
      if (_queue.length < 10) _queue.add(cmd);
      _log('في الطابور (${_queue.length}): ${cmd['device'] ?? cmd['set']}');
      setState(() {});
      return;
    }
    _log('cmd: ${cmd['device'] ?? cmd['set']} ${cmd['action'] ?? cmd['value'] ?? ''}');
    setState(() {});
  }

  void _publishPhone() {
    // الحقول battery/charging/net/distance_m محتاجة plugins (battery_plus/connectivity_plus)
    // لسه ما اتضافتش — بننشر المتاح بس ونكتب الباقي null (صدق في التقرير)
    _publish('phone', {
      'battery': null,
      'charging': null,
      'net': _mqOnline ? 'wifi' : 'none',
      'distance_m': null,
      'ts': DateTime.now().millisecondsSinceEpoch,
    });
  }

  void _apply(String t, Map<String, dynamic> d) {
    setState(() {
      if (t == 'sensors') {
        r.soil = (d['soil_moisture'] as num?)?.toDouble() ?? r.soil;
        r.temp = (d['temperature'] as num?)?.toDouble() ?? r.temp;
        r.hum = (d['humidity'] as num?)?.toDouble() ?? r.hum;
        r.light = (d['light'] as num?)?.toDouble() ?? r.light;
        r.water = (d['water_level'] as num?)?.toDouble() ?? r.water;
        r.online = true;
        r.ts = DateTime.now();
      } else if (t == 'state') {
        r.pump = d['pump'] == 1 || d['pump'] == true;
        r.fan = d['fan'] == 1 || d['fan'] == true;
        r.lightOn = d['light'] == 1 || d['light'] == true;
        r.mode = (d['mode'] ?? r.mode).toString();
      } else if (t == 'ack') {
        final ok = d['ok'] == true || d['ok'] == 1;
        final reason = (d['reason'] ?? '').toString();
        lastAck = ok
            ? 'تم بنجاح${reason.isEmpty ? '' : ' ($reason)'}'
            : 'مرفوض: ${reason.isEmpty ? 'خطأ' : reason}';
        _log('ack: $lastAck');
        if (d['id'] != null) _queue.removeWhere((c) => c['id'] == d['id']);
      }
    });
  }

  void _log(String s) {
    log.insert(0, '${DateTime.now().toIso8601String().substring(11, 19)}  $s');
    if (log.length > 30) log.removeLast();
  }

  // ---------------- BLE ----------------
  Future<void> _bleScan() async {
    setState(() => bleState = 'بيدور على أجهزة...');
    try {
      FlutterBluePlus.startScan(timeout: const Duration(seconds: 8));
      FlutterBluePlus.scanResults.listen((results) async {
        for (final res in results) {
          final name = res.device.platformName;
          if (name.toLowerCase().contains('hakim') || name.toLowerCase().contains('esp32')) {
            await FlutterBluePlus.stopScan();
            await _bleConnect(res.device);
            return;
          }
        }
      });
      await Future.delayed(const Duration(seconds: 9));
      if (bleDev == null) setState(() => bleState = 'ملقيتش جهاز — شغّل ESP32-CAM');
    } catch (e) {
      setState(() => bleState = 'BLE مش متاح: $e');
    }
  }

  Future<void> _bleConnect(BluetoothDevice d) async {
    setState(() => bleState = 'بيتصل بـ ${d.platformName}...');
    try {
      await d.connect();
      final services = await d.discoverServices();
      for (final s in services) {
        if (s.uuid.toString().toLowerCase() != kSvc) continue;
        for (final c in s.characteristics) {
          final u = c.uuid.toString().toLowerCase();
          if (u == kTxUuid && c.properties.notify) {
            bleTx = c;
            await c.setNotifyValue(true);
            c.onValueReceived.listen(_onBleData);
          } else if (u == kRxUuid) {
            bleRx = c;
          }
        }
      }
      if (bleTx == null || bleRx == null) {
        setState(() => bleState = 'متصل بس مفيش Nordic UART service');
        return;
      }
      bleDev = d;
      setState(() => bleState = 'متصل بالبلوتوث');
      _log('BLE: متصل بالجيت واي');
    } catch (e) {
      setState(() => bleState = 'فشل: $e');
    }
  }

  final StringBuffer _bleBuf = StringBuffer();

  void _onBleData(List<int> v) {
    _bleBuf.write(utf8.decode(v, allowMalformed: true));
    var s = _bleBuf.toString();
    var i = s.indexOf('\n');
    while (i >= 0) {
      final line = s.substring(0, i);
      s = s.substring(i + 1);
      if (line.trim().isNotEmpty) _handleFrame(line.trim());
      i = s.indexOf('\n');
    }
    _bleBuf.clear();
    _bleBuf.write(s);
    if (s.length > 2048) _bleBuf.clear();   // إطار بايظ
  }

  void _handleFrame(String line) {
    try {
      final f = jsonDecode(line) as Map<String, dynamic>;
      final t = f['t']?.toString() ?? '';
      final d = (f['d'] as Map?)?.cast<String, dynamic>() ?? <String, dynamic>{};
      _log('BLE $t: ${line.length > 80 ? line.substring(0, 80) : line}');
      _apply(t, d);
    } catch (_) {
      _log('BLE: $line');
    }
  }

  Future<void> _bleSendCmd(Map<String, dynamic> cmd) async {
    final rx = bleRx;
    if (rx == null) return;
    final frame = '${jsonEncode({'t': 'cmd', 'd': cmd})}\n';
    await rx.write(utf8.encode(frame), withoutResponse: false);
  }

  // ---------------- UI ----------------
  @override
  Widget build(BuildContext context) {
    final pages = [_dashboard(), _control(), _blePage(), _settings()];
    return Scaffold(
      appBar: AppBar(
        backgroundColor: kBg,
        title: const Text('HakimGrow', style: TextStyle(fontWeight: FontWeight.w800)),
        actions: [
          Padding(
            padding: const EdgeInsets.only(left: 12),
            child: Center(
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                decoration: BoxDecoration(
                  color: mqState == 'متصل' ? kGreen.withOpacity(.14) : kCard,
                  border: Border.all(color: mqState == 'متصل' ? kGreen : kLine),
                  borderRadius: BorderRadius.circular(99),
                ),
                child: Text(mqState == 'متصل' ? 'MQTT متصل' : mqState,
                    style: TextStyle(fontSize: 12, color: mqState == 'متصل' ? kGreen : Colors.grey)),
              ),
            ),
          ),
        ],
      ),
      body: pages[tab],
      bottomNavigationBar: BottomNavigationBar(
        currentIndex: tab,
        onTap: (i) => setState(() => tab = i),
        backgroundColor: const Color(0xFF0D1C15),
        selectedItemColor: kGreen,
        unselectedItemColor: Colors.grey,
        type: BottomNavigationBarType.fixed,
        items: const [
          BottomNavigationBarItem(icon: Icon(Icons.eco_outlined), label: 'الرئيسية'),
          BottomNavigationBarItem(icon: Icon(Icons.tune), label: 'التحكم'),
          BottomNavigationBarItem(icon: Icon(Icons.bluetooth), label: 'بلوتوث'),
          BottomNavigationBarItem(icon: Icon(Icons.settings), label: 'إعدادات'),
        ],
      ),
    );
  }

  Widget _card(String title, String value, String unit, Color color) {
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(color: kCard, border: Border.all(color: kLine), borderRadius: BorderRadius.circular(16)),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text(title, style: const TextStyle(color: Colors.grey, fontSize: 12)),
        const SizedBox(height: 6),
        Text('$value $unit', style: TextStyle(fontSize: 20, fontWeight: FontWeight.w800, color: color)),
      ]),
    );
  }

  Widget _dashboard() {
    String f(double? v) => v == null ? '--' : v.toStringAsFixed(1);
    return ListView(padding: const EdgeInsets.all(14), children: [
      Row(children: [
        Expanded(child: _card('رطوبة التربة', f(r.soil), '%', kGreen)),
        const SizedBox(width: 10),
        Expanded(child: _card('الحرارة', f(r.temp), '°', Colors.orangeAccent)),
      ]),
      const SizedBox(height: 10),
      Row(children: [
        Expanded(child: _card('الرطوبة', f(r.hum), '%', Colors.lightBlueAccent)),
        const SizedBox(width: 10),
        Expanded(child: _card('الإضاءة', r.light == null ? '--' : (r.light! >= 1 ? 'مضيء' : 'مظلم'), '', Colors.amberAccent)),
      ]),
      const SizedBox(height: 10),
      Row(children: [
        Expanded(child: _card('المياه', r.water == null ? '--' : (r.water! >= 1 ? 'فيه مياه' : 'فاضي'), '', Colors.blueAccent)),
        const SizedBox(width: 10),
        Expanded(child: _card('الجهاز', r.online ? 'شغال' : 'فصل', '', r.online ? kGreen : Colors.redAccent)),
      ]),
      const SizedBox(height: 16),
      Text('آخر الرسائل', style: TextStyle(color: Colors.grey.shade400, fontWeight: FontWeight.bold)),
      const SizedBox(height: 8),
      ...log.take(8).map((l) => Padding(
            padding: const EdgeInsets.symmetric(vertical: 3),
            child: Text(l, style: const TextStyle(fontSize: 11, fontFamily: 'monospace', color: Color(0xFF9FD3B6))),
          )),
    ]);
  }

  Widget _switchRow(String title, String key, bool value, IconData icon) {
    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
      decoration: BoxDecoration(color: kCard, border: Border.all(color: kLine), borderRadius: BorderRadius.circular(16)),
      child: Row(children: [
        Icon(icon, color: kGreen),
        const SizedBox(width: 10),
        Expanded(child: Text(title, style: const TextStyle(fontWeight: FontWeight.w600))),
        Switch(value: value, activeColor: kGreen, onChanged: (v) => _cmd(key, v)),
      ]),
    );
  }

  Widget _control() {
    return ListView(padding: const EdgeInsets.all(14), children: [
      Row(children: [
        const Expanded(child: Text('الوضع', style: TextStyle(fontWeight: FontWeight.bold))),
        SegmentedButton<String>(
          segments: const [
            ButtonSegment(value: 'AUTO', label: Text('تلقائي')),
            ButtonSegment(value: 'MANUAL', label: Text('يدوي')),
          ],
          selected: {r.mode},
          onSelectionChanged: (s) {
            _setMode(s.first);
            setState(() => r.mode = s.first);
          },
        ),
      ]),
      const SizedBox(height: 14),
      _switchRow('المضخة', 'pump', r.pump, Icons.water_drop),
      _switchRow('المروحة', 'fan', r.fan, Icons.wind_power),
      _switchRow('إضاءة النمو', 'light', r.lightOn, Icons.lightbulb_outline),
      const SizedBox(height: 10),
      Text('في الوضع التلقائي الجهاز بيقرر لوحده؛ الأوامر اليدوية محتاجة تحويل الوضع ليدوي.',
          style: TextStyle(color: Colors.grey.shade500, fontSize: 12)),
      const SizedBox(height: 12),
      if (lastAck.isNotEmpty)
        Text(lastAck, style: const TextStyle(color: Color(0xFF9FD3B6), fontSize: 12)),
      const SizedBox(height: 12),
      SizedBox(
        width: double.infinity,
        child: OutlinedButton.icon(
          onPressed: _capture,
          icon: const Icon(Icons.photo_camera),
          label: const Text('صورة من كاميرا ESP32-CAM'),
        ),
      ),
      if (_queue.isNotEmpty) ...[
        const SizedBox(height: 8),
        Text('${_queue.length} أمر مستني الاتصال', style: TextStyle(color: Colors.orange.shade300, fontSize: 12)),
      ],
    ]);
  }

  Widget _blePage() {
    return ListView(padding: const EdgeInsets.all(14), children: [
      Container(
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(color: kCard, border: Border.all(color: kLine), borderRadius: BorderRadius.circular(16)),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          const Text('بلوتوث (BLE) — اتصال بدون إنترنت', style: TextStyle(fontWeight: FontWeight.bold)),
          const SizedBox(height: 8),
          Text(bleState, style: const TextStyle(color: Color(0xFF9FD3B6))),
          const SizedBox(height: 12),
          SizedBox(
            width: double.infinity,
            child: FilledButton.icon(
              onPressed: _bleScan,
              icon: const Icon(Icons.bluetooth_searching),
              label: const Text('دوّر على ESP32-CAM'),
            ),
          ),
          const SizedBox(height: 8),
          Text('لو النت قطع، ESP32-CAM بياخد بيانات ESP8266 عبر ESP-NOW وبيبعتلك نفس الرسائل فوق البلوتوث.',
              style: TextStyle(color: Colors.grey.shade500, fontSize: 12)),
        ]),
      ),
    ]);
  }

  Widget _settings() {
    return ListView(padding: const EdgeInsets.all(14), children: [
      TextField(
        decoration: const InputDecoration(labelText: 'معرّف الجهاز'),
        controller: TextEditingController(text: dev),
        onChanged: (v) => dev = v.trim(),
      ),
      const SizedBox(height: 10),
      TextField(
        decoration: const InputDecoration(labelText: 'عنوان البروكر'),
        controller: TextEditingController(text: host),
        onChanged: (v) => host = v.trim(),
      ),
      const SizedBox(height: 10),
      TextField(
        decoration: const InputDecoration(labelText: 'منفذ WebSocket'),
        keyboardType: TextInputType.number,
        controller: TextEditingController(text: '$port'),
        onChanged: (v) => port = int.tryParse(v) ?? port,
      ),
      const SizedBox(height: 16),
      SizedBox(
        width: double.infinity,
        child: FilledButton(
          onPressed: () async {
            await _savePrefs();
            await _connectMqtt();
          },
          child: const Text('حفظ وإعادة الاتصال'),
        ),
      ),
      const SizedBox(height: 20),
      Text('المواضيع: hakimgrow/$dev/sensors · state · status · cmd · ack · image',
          style: TextStyle(color: Colors.grey.shade500, fontSize: 11)),
    ]);
  }
                                }
