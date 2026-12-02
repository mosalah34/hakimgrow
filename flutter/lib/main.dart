// HakimGrow — تطبيق الموبايل (Flutter) لمشروع IoT Mobile Technology
// الموبايل هنا عقدة في النظام: بيقرأ من البروكر، بيبعت أوامر، وبياخد بياناته
// من الجهاز عبر البلوتوث (BLE) لو الإنترنت قطع.
import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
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
  BluetoothCharacteristic? bleChar;
  String bleState = 'مش متصل';

  @override
  void initState() {
    super.initState();
    _loadPrefs();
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
      _publish('get', {'req': 'all', 'src': 'app'});
    };
    c.onDisconnected = () => setState(() => mqState = 'انقطع');
    c.updates!.listen((List<MqttReceivedMessage<MqttMessage>> msgs) {
      final m = msgs.first;
      final payload = m.payload as MqttPublishMessage;
      final txt = MqttPublishPayload.bytesToStringAsString(payload.payload.message);
      final leaf = m.topic.split('/').last;
      _log('$leaf: ${txt.length > 90 ? txt.substring(0, 90) : txt}');
      setState(() {
        if (leaf == 'status') {
          r.online = txt.toLowerCase().contains('online');
        } else {
          try {
            final data = jsonDecode(txt) as Map<String, dynamic>;
            if (leaf == 'sensors') {
              r.soil = (data['soil_moisture'] as num?)?.toDouble();
              r.temp = (data['temperature'] as num?)?.toDouble();
              r.hum = (data['humidity'] as num?)?.toDouble();
              r.light = (data['light'] as num?)?.toDouble();
              r.water = (data['water_level'] as num?)?.toDouble();
              r.online = true;
              r.ts = DateTime.now();
            } else if (leaf == 'state') {
              r.pump = data['pump'] == true;
              r.fan = data['fan'] == true;
              r.lightOn = data['light'] == true;
              r.mode = (data['mode'] ?? r.mode).toString();
            }
          } catch (_) {}
        }
      });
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

  void _cmd(String device, bool on) {
    r.pump = device == 'pump' ? on : r.pump;
    r.fan = device == 'fan' ? on : r.fan;
    r.lightOn = device == 'light' ? on : r.lightOn;
    _publish('cmd', {'device': device, 'action': on ? 'ON' : 'OFF', 'src': 'app'});
    _log('cmd: $device ${on ? "ON" : "OFF"}');
    setState(() {});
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
        for (final c in s.characteristics) {
          if (c.properties.notify) {
            bleChar = c;
            await c.setNotifyValue(true);
            c.onValueReceived.listen((v) {
              final txt = utf8.decode(v, allowMalformed: true);
              _log('BLE: $txt');
              try {
                final data = jsonDecode(txt) as Map<String, dynamic>;
                setState(() {
                  r.soil = (data['soil_moisture'] as num?)?.toDouble() ?? r.soil;
                  r.temp = (data['temperature'] as num?)?.toDouble() ?? r.temp;
                  r.hum = (data['humidity'] as num?)?.toDouble() ?? r.hum;
                  r.light = (data['light'] as num?)?.toDouble() ?? r.light;
                  r.water = (data['water_level'] as num?)?.toDouble() ?? r.water;
                  r.online = true;
                  r.ts = DateTime.now();
                });
              } catch (_) {}
            });
          }
        }
      }
      bleDev = d;
      setState(() => bleState = 'متصل بالبلوتوث');
    } catch (e) {
      setState(() => bleState = 'فشل: $e');
    }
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
        Expanded(child: _card('الإضاءة', f(r.light), 'lux', Colors.amberAccent)),
      ]),
      const SizedBox(height: 10),
      Row(children: [
        Expanded(child: _card('المياه', f(r.water), '%', Colors.blueAccent)),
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
            r.mode = s.first;
            _publish('cmd', {'set': 'mode', 'value': s.first, 'src': 'app'});
            setState(() {});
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
