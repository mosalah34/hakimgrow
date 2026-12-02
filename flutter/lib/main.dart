import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:mqtt_client/mqtt_client.dart';
import 'package:mqtt_client/mqtt_server_client.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:http/http.dart' as http;
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:image_picker/image_picker.dart';

const kBg = Color(0xFF07130E);
const kCard = Color(0xFF0D1C15);
const kLine = Color(0xFF1D3A2C);
const kGreen = Color(0xFF35D07F);

void main() => runApp(const HakimGrowApp());

class HakimGrowApp extends StatelessWidget {
  const HakimGrowApp({super.key});
  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'حكيم · المزرعة الذكية',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        brightness: Brightness.dark,
        scaffoldBackgroundColor: kBg,
        colorScheme: const ColorScheme.dark(primary: kGreen, secondary: kGreen),
        useMaterial3: true,
      ),
      builder: (context, child) => Directionality(textDirection: TextDirection.rtl, child: child!),
      home: const HomePage(),
    );
  }
}

class Reading {
  double? soil, soilTemp, temp, hum, light, water;
  bool pump = false, fan = false, lightOn = false, online = false, gwOnline = false;
  String mode = 'auto';
  DateTime? ts;
}

class Plant {
  String id, name;
  String? photo;
  double soilTemp, soilMoist, airTemp, airHum;
  int light;
  Plant({
    required this.id,
    required this.name,
    this.photo,
    this.soilTemp = 0,
    this.soilMoist = 0,
    this.airTemp = 0,
    this.airHum = 0,
    this.light = 1,
  });
  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'photo': photo,
        'soilTemp': soilTemp,
        'soilMoist': soilMoist,
        'airTemp': airTemp,
        'airHum': airHum,
        'light': light,
      };
  static Plant fromJson(Map<String, dynamic> m) => Plant(
        id: (m['id'] ?? '').toString(),
        name: (m['name'] ?? '').toString(),
        photo: m['photo']?.toString(),
        soilTemp: (m['soilTemp'] as num?)?.toDouble() ?? 0,
        soilMoist: (m['soilMoist'] as num?)?.toDouble() ?? 0,
        airTemp: (m['airTemp'] as num?)?.toDouble() ?? 0,
        airHum: (m['airHum'] as num?)?.toDouble() ?? 0,
        light: (m['light'] as num?)?.toInt() ?? 1,
      );
}

class HomePage extends StatefulWidget {
  const HomePage({super.key});
  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  int tab = 0;
  String dev = 'hakimgrow-01';
  String host = 'broker.emqx.io';
  int port = 8084;   // WebSocket Secure (WSS) على broker.emqx.io
  // قيم افتراضية مشفّرة في البناء — المستخدم يقدر يغيّرها أو يمسحها من الإعدادات،
  // وأي قيمة محفوظة على الموبايل بتغلب الافتراضي.
  String fbKey = 'AIzaSyD81PCSGJ9sLBmTS7BdWjlW0iUlzquJ02A';
  String fbProject = 'hakimgrow-724ee';

  MqttServerClient? mq;
  String mqState = 'غير متصل';
  String mqEndpoint = '';
  String mqErr = '';
  final List<String> mqAttempts = [];
  static const String kAppVersion = '1.9.0 (9)';
  final Reading r = Reading();
  final List<String> log = [];
  final List<Map<String, dynamic>> hist = [];
  String lastAck = '';
  final List<Map<String, dynamic>> queue = [];

  BluetoothDevice? bleDev;
  BluetoothCharacteristic? bleTx;
  BluetoothCharacteristic? bleRx;
  String bleState = 'مش متصل';
  final StringBuffer bleBuf = StringBuffer();

  // WiFi provisioning عبر BLE → ESP32-CAM → ESP-NOW → ESP8266
  final TextEditingController wifiSsidCtl = TextEditingController();
  final TextEditingController wifiPskCtl = TextEditingController();
  String wifiStatus = '';
  bool wifiBusy = false;

  static const String kSvc = '6e400001-b5a3-f393-e0a9-e50e24dcca9e';
  static const String kTxUuid = '6e400003-b5a3-f393-e0a9-e50e24dcca9e';
  static const String kRxUuid = '6e400002-b5a3-f393-e0a9-e50e24dcca9e';

  List<Plant> plants = [];
  List<String> images = [];
  String? lastImage;
  DateTime? lastImageAt;
  bool autoCapture = false;
  int _seq = 0;

  // الكاميرا والرفع على السحابة (imgbb / freeimage) + Firestore
  String imgbbKey = 'c2642910257dca4c014644e36859c7b2';
  String freeImgKey = '';
  String camDoc = 'camera/status';   // مسار مستند الكاميرا في Firestore
  String galleryCol = 'gallery';     // مجموعة المعرض في Firestore
  String camStatus = 'ready';
  String? lastImageUrl;              // الرابط بعد الرفع
  String cloudMsg = '';              // نتيجة الكتابة على Firestore
  bool camBusy = false;
  String fbToken = '';
  String fbRefresh = '';
  int fbTokenAt = 0;
  Timer? phoneTimer;
  Timer? captureTimer;

  // حساسات الموبايل (الموبايل عقدة)
  double? batLevel;
  bool charging = false;
  double? lat, lon;
  double accel = 0;
  int pumpRuns = 0;
  bool offlineMode = false;

  final FlutterLocalNotificationsPlugin _ln = FlutterLocalNotificationsPlugin();
  final ImagePicker _picker = ImagePicker();
  final Map<String, DateTime> _lastAlert = {};
  String? banner;
  Timer? bannerTimer;

  String? userEmail;
  final TextEditingController emailCtl = TextEditingController();
  final TextEditingController passCtl = TextEditingController();

  @override
  void initState() {
    super.initState();
    _loadPrefs();
    _initNotifications();
    _startPhoneSensors();
    phoneTimer = Timer.periodic(const Duration(seconds: 60), (_) => _publishPhone());
  }

  @override
  void dispose() {
    phoneTimer?.cancel();
    captureTimer?.cancel();
    bannerTimer?.cancel();
    emailCtl.dispose();
    passCtl.dispose();
    super.dispose();
  }

  Future<void> _startPhoneSensors() async {
    // حساسات الموبايل (بطارية/GPS/حركة) محتاجة plugins — اتأجلت للنسخة الجاية
  }

  Future<void> _initNotifications() async {
    const android = AndroidInitializationSettings('@mipmap/ic_launcher');
    const ios = DarwinInitializationSettings();
    try {
      await _ln.initialize(const InitializationSettings(android: android, iOS: ios));
      await _ln
          .resolvePlatformSpecificImplementation<AndroidFlutterLocalNotificationsPlugin>()
          ?.requestNotificationsPermission();
    } catch (_) {}
  }

  /// تنبيه داخل التطبيق (بدون إنترنت). كل نوع له 10 دقايق تهدئة.
  Future<void> _notify(String key, String title, String body) async {
    final now = DateTime.now();
    final last = _lastAlert[key];
    if (last != null && now.difference(last) < const Duration(minutes: 10)) return;
    _lastAlert[key] = now;
    if (!mounted) return;
    setState(() => banner = '$title — $body');
    bannerTimer?.cancel();
    bannerTimer = Timer(const Duration(seconds: 6), () {
      if (mounted) setState(() => banner = null);
    });
    try {
      await _ln.show(
        key.hashCode & 0x7fffffff,
        title,
        body,
        const NotificationDetails(
          android: AndroidNotificationDetails(
            'hakimgrow_alerts',
            'تنبيهات حكيم',
            channelDescription: 'مياه، رطوبة، حرارة، صحة',
            importance: Importance.high,
            priority: Priority.high,
          ),
          iOS: DarwinNotificationDetails(),
        ),
      );
    } catch (_) {}
  }

  void _checkAlerts() {
    if (r.water != null && r.water! < 1) {
      _notify('tank', 'خزان المياه فاضي', 'المضخة اتقفلت للحماية — عبّي الخزان');
    }
    if (r.soil != null && r.soil! < 30) {
      _notify('soil', 'التربة محتاجة ري', 'رطوبة التربة ${r.soil!.toStringAsFixed(0)}% (أقل من 30%)');
    }
    if (r.temp != null && (r.temp! > 32 || r.temp! < 15)) {
      _notify('temp', 'حرارة الجو خارج النطاق', '${r.temp!.toStringAsFixed(1)}°C — النطاق 15 إلى 32');
    }
    if (r.soilTemp != null && (r.soilTemp! > 35 || r.soilTemp! < 12)) {
      _notify('soilTemp', 'حرارة التربة خارج النطاق', '${r.soilTemp!.toStringAsFixed(1)}°C');
    }
    if (healthScore < 60) {
      _notify('health', 'صحة النباتات ضعيفة', 'درجة الصحة $healthScore/100 — راجع المؤشرات');
    }
  }

  Future<void> _loadPrefs() async {
    final p = await SharedPreferences.getInstance();
    setState(() {
      dev = p.getString('dev') ?? dev;
      host = p.getString('host') ?? host;
      port = p.getInt('port') ?? port;
      fbKey = p.getString('fbKey') ?? fbKey;
      fbProject = p.getString('fbProject') ?? fbProject;
      userEmail = p.getString('userEmail');
      imgbbKey = p.getString('imgbbKey') ?? imgbbKey;
      freeImgKey = p.getString('freeImgKey') ?? '';
      camDoc = p.getString('camDoc') ?? camDoc;
      galleryCol = p.getString('galleryCol') ?? galleryCol;
      fbToken = p.getString('fbToken') ?? '';
      fbRefresh = p.getString('fbRefresh') ?? '';
      fbTokenAt = p.getInt('fbTokenAt') ?? 0;
      r.mode = p.getString('mode') ?? r.mode;
      final hraw = p.getString('hist');
      if (hraw != null && hraw.isNotEmpty) {
        hist.clear();
        for (final e in jsonDecode(hraw) as List) {
          hist.add((e as Map).cast<String, dynamic>());
        }
      }
      final raw = p.getString('plants');
      if (raw != null && raw.isNotEmpty) {
        plants = (jsonDecode(raw) as List)
            .map((e) => Plant.fromJson((e as Map).cast<String, dynamic>()))
            .toList();
      }
    });
    _connectMqtt();
  }

  Future<void> _savePrefs() async {
    final p = await SharedPreferences.getInstance();
    await p.setString('dev', dev);
    await p.setString('host', host);
    await p.setInt('port', port);
    await p.setString('fbKey', fbKey);
    await p.setString('fbProject', fbProject);
    await p.setString('imgbbKey', imgbbKey);
    await p.setString('freeImgKey', freeImgKey);
    await p.setString('camDoc', camDoc);
    await p.setString('galleryCol', galleryCol);
    await p.setString('mode', r.mode);
    await p.setString('fbToken', fbToken);
    await p.setString('fbRefresh', fbRefresh);
    await p.setInt('fbTokenAt', fbTokenAt);
  }

  /// سجل القراءات بيتحفظ على الموبايل عشان الرسم يفضل موجود بعد إعادة التشغيل.
  Future<void> _saveHist() async {
    try {
      final p = await SharedPreferences.getInstance();
      await p.setString('hist', jsonEncode(hist));
    } catch (_) {}
  }

  /* ------------------------- Firestore (REST) ------------------------- */
  Map<String, dynamic> _fsVal(Object? v) {
    if (v is int) return {'integerValue': '$v'};
    if (v is double) return {'doubleValue': v};
    if (v is bool) return {'booleanValue': v};
    if (v is String) return {'stringValue': v};
    return {'nullValue': null};
  }

  Map<String, dynamic> _fsBody(Map<String, dynamic> m) =>
      {'fields': m.map((k, v) => MapEntry(k, _fsVal(v)))};

  /// توكن صالح، بيجدد نفسه من refresh token لو انتهى وقته.
  Future<String?> _fbIdToken() async {
    final now = DateTime.now().millisecondsSinceEpoch;
    if (fbToken.isNotEmpty && now - fbTokenAt < 50 * 60 * 1000) return fbToken;
    if (fbRefresh.isNotEmpty && fbKey.isNotEmpty) {
      try {
        final res = await http.post(
          Uri.parse('https://securetoken.googleapis.com/v1/token?key=$fbKey'),
          headers: {'Content-Type': 'application/x-www-form-urlencoded'},
          body: {'grant_type': 'refresh_token', 'refresh_token': fbRefresh},
        );
        if (res.statusCode == 200) {
          final j = jsonDecode(res.body) as Map<String, dynamic>;
          fbToken = (j['id_token'] ?? '').toString();
          fbRefresh = (j['refresh_token'] ?? fbRefresh).toString();
          fbTokenAt = now;
          final p = await SharedPreferences.getInstance();
          await p.setString('fbToken', fbToken);
          await p.setString('fbRefresh', fbRefresh);
          await p.setInt('fbTokenAt', fbTokenAt);
        }
      } catch (_) {}
    }
    return fbToken.isEmpty ? null : fbToken;
  }

  String? _fsUrl(String path) {
    if (fbProject.isEmpty) return null;
    return 'https://firestore.googleapis.com/v1/projects/$fbProject/databases/(default)/documents/$path';
  }

  /// PATCH: بيكتب الحقول على مستند وبيعمل المستند لو مش موجود. بيرجع رسالة خطأ أو null.
  Future<String?> _fsPatch(String path, Map<String, dynamic> fields) async {
    final base = _fsUrl(path);
    if (base == null) return 'محتاج Project ID في الإعدادات';
    final tok = await _fbIdToken();
    if (tok == null && fbKey.isEmpty) return 'محتاج تسجيل دخول أو API key';
    final url = tok == null ? '$base?key=$fbKey' : base;
    try {
      final res = await http.patch(
        Uri.parse(url),
        headers: {
          'Content-Type': 'application/json',
          if (tok != null) 'Authorization': 'Bearer $tok',
        },
        body: jsonEncode(_fsBody(fields)),
      );
      if (res.statusCode >= 200 && res.statusCode < 300) return null;
      final b = res.body.length > 180 ? res.body.substring(0, 180) : res.body;
      return 'Firestore ${res.statusCode}: $b';
    } catch (e) {
      return 'Firestore: $e';
    }
  }

  /// POST: مستند جديد بمعرّف تلقائي جوه مجموعة. بيرجع رسالة خطأ أو null.
  Future<String?> _fsCreate(String collection, Map<String, dynamic> fields) async {
    final base = _fsUrl(collection);
    if (base == null) return 'محتاج Project ID في الإعدادات';
    final tok = await _fbIdToken();
    if (tok == null && fbKey.isEmpty) return 'محتاج تسجيل دخول أو API key';
    final url = tok == null ? '$base?key=$fbKey' : base;
    try {
      final res = await http.post(
        Uri.parse(url),
        headers: {
          'Content-Type': 'application/json',
          if (tok != null) 'Authorization': 'Bearer $tok',
        },
        body: jsonEncode(_fsBody(fields)),
      );
      if (res.statusCode >= 200 && res.statusCode < 300) return null;
      final b = res.body.length > 180 ? res.body.substring(0, 180) : res.body;
      return 'Firestore ${res.statusCode}: $b';
    } catch (e) {
      return 'Firestore: $e';
    }
  }

  Future<void> _savePlants() async {
    final p = await SharedPreferences.getInstance();
    await p.setString('plants', jsonEncode(plants.map((e) => e.toJson()).toList()));
  }

  String _topic(String leaf) => 'hakimgrow/$dev/$leaf';
  bool get _mqOnline => mq?.connectionStatus?.state == MqttConnectionState.connected;

  /// بروكرات WSS بتتجرب بالترتيب — أول واحد يقبل الاتصال هو اللي بنشتغل عليه.
  static const List<String> _mqEndpoints = <String>[
    'wss://broker.emqx.io:8084/mqtt',
    'wss://broker.hivemq.com:8884/mqtt',
    'wss://test.mosquitto.org:8081/mqtt',
  ];

  int _portOf(String u) {
    final p = Uri.tryParse(u)?.port ?? 0;
    return p == 0 ? 8084 : p;
  }

  /// بيحوّل اللي في الإعدادات لعنوان WSS كامل: scheme + port + مسار /mqtt.
  String _asWsUri(String h, int p) {
    final t = h.trim();
    if (t.isEmpty) return '';
    if (t.startsWith('ws://') || t.startsWith('wss://')) {
      final u = Uri.tryParse(t);
      if (u == null || u.host.isEmpty) return '';
      final path = (u.path.isEmpty || u.path == '/') ? '/mqtt' : u.path;
      final q = u.hasQuery ? '?${u.query}' : '';
      return '${u.scheme}://${u.host}${u.hasPort ? ':${u.port}' : ':$p'}$path$q';
    }
    if (t.contains(':')) return 'wss://$t/mqtt';
    return 'wss://$t:$p/mqtt';
  }

  /// مستمع الرسائل بيتركّب بعد نجاح الاتصال بس: c.updates بيرجع null قبل connect()
  /// لأن subscriptionsManager بيتعمل جوه connect، و c.updates! كان بيرمي TypeError
  /// بيقتل _connectMqtt قبل ما أي socket يتفتح.
  void _attachMqUpdates(MqttServerClient c) {
    final up = c.updates;
    if (up == null) return;
    up.listen((List<MqttReceivedMessage<MqttMessage>> msgs) {
      final m = msgs.first;
      final payload = m.payload as MqttPublishMessage;
      final txt = MqttPublishPayload.bytesToStringAsString(payload.payload.message);
      final leaf = m.topic.split('/').last;
      _log('$leaf: ${txt.length > 90 ? txt.substring(0, 90) : txt}');
      if (m.topic.contains('/gw/')) {
        setState(() => r.gwOnline = txt.toLowerCase().contains('online'));
      } else if (leaf == 'status') {
        setState(() => r.online = txt.toLowerCase().contains('online'));
      } else if (leaf == 'image') {
        try {
          final d = jsonDecode(txt) as Map<String, dynamic>;
          final u = d['url']?.toString();
          if (u != null && u.isNotEmpty) {
            setState(() {
              lastImage = u;
              lastImageUrl = u;
              lastImageAt = DateTime.now();
              images.insert(0, u);
              if (images.length > 12) images.removeLast();
            });
            if (autoCapture) _notify('img', 'صورة جديدة', 'الكاميرا التقطت صورة (تصوير تلقائي)');
          }
        } catch (_) {}
      } else {
        try {
          _apply(leaf, jsonDecode(txt) as Map<String, dynamic>);
        } catch (_) {}
      }
    });
  }

  Future<void> _connectMqtt() async {
    try {
      mq?.disconnect();
    } catch (_) {}
    final cands = <String>[];
    final mine = _asWsUri(host, port);
    if (mine.isNotEmpty) cands.add(mine);
    for (final e in _mqEndpoints) {
      if (!cands.contains(e)) cands.add(e);
    }
    mqErr = '';
    mqEndpoint = '';
    setState(() {
      mqAttempts.clear();
      mqState = 'بيبدأ';
    });
    for (var i = 0; i < cands.length; i++) {
      final ep = cands[i];
      // الحالة بتتكتب قبل المحاولة وبعدها، فالمحاولة اللي علّقت بتبان علّقت.
      setState(() {
        mqState = 'بيتصل ${i + 1}/${cands.length}';
        mqAttempts.add('${i + 1}) $ep … بيتصل');
      });
      String outcome = 'فشل غير معروف';
      MqttServerClient? c;
      try {
        c = MqttServerClient.withPort(
            ep, 'hgapp-${DateTime.now().millisecondsSinceEpoch}', _portOf(ep),
            maxConnectionAttempts: 1);
        final client = c;
        c.useWebSocket = true;
        c.logging(on: false);
        c.keepAlivePeriod = 30;
        c.connectTimeoutPeriod = 8000;
        c.websocketProtocols = MqttClientConstants.protocolsSingleDefault;
        var attached = false;
        void attach() {
          if (attached) return;
          attached = true;
          _attachMqUpdates(client);
        }

        c.onConnected = () {
          setState(() {
            mqState = 'متصل';
            mqEndpoint = ep;
          });
          attach();
          client.subscribe(_topic('sensors'), MqttQos.atLeastOnce);
          client.subscribe(_topic('state'), MqttQos.atLeastOnce);
          client.subscribe(_topic('status'), MqttQos.atLeastOnce);
          client.subscribe(_topic('ack'), MqttQos.atLeastOnce);
          client.subscribe(_topic('image'), MqttQos.atLeastOnce);
          client.subscribe(_topic('gw/status'), MqttQos.atLeastOnce);
          _publishPhone();
          for (final q in List<Map<String, dynamic>>.from(queue)) {
            _publish('cmd', q);
          }
          if (queue.isNotEmpty) {
            _log('بعت ${queue.length} أمر من الطابور');
            queue.clear();
          }
        };
        c.onDisconnected = () => setState(() {
              mqState = 'انقطع';
              mqEndpoint = '';
            });
        // مهلة صريحة 10 ثواني: WebSocket.connect جوه المكتبة مالوش timeout خالص.
        await c.connect().timeout(const Duration(seconds: 10));
        if (c.connectionStatus?.state == MqttConnectionState.connected) {
          mq = c;
          attach();
          setState(() {
            mqState = 'متصل';
            mqEndpoint = ep;
          });
          _log('اتصل بـ $ep');
          return;
        }
        outcome = 'connect() رجع بدون اتصال (${c.connectionStatus?.returnCode})';
      } on TimeoutException {
        outcome = 'timeout بعد 10 ثواني';
      } catch (e) {
        outcome = e.toString();
      }
      mqErr = outcome;
      setState(() {
        mqAttempts.removeLast();
        mqAttempts.add('${i + 1}) $ep ← $outcome');
      });
      _log('فشل $ep: $outcome');
      // مش بنستنى disconnect: ممكن يعلّق على عميل نصه مفتوح. بنرميه وخلاص.
      try {
        c?.disconnect();
      } catch (_) {}
    }
    setState(() => mqState = 'فشل الاتصال');
  }

  void _publish(String leaf, Map<String, dynamic> msg) {
    final c = mq;
    if (c == null || c.connectionStatus?.state != MqttConnectionState.connected) return;
    final b = MqttClientPayloadBuilder()..addString(jsonEncode(msg));
    c.publishMessage(_topic(leaf), MqttQos.atLeastOnce, b.payload!);
  }

  void _publishPhone() {
    _publish('phone', {
      'battery': batLevel?.round(),
      'charging': charging,
      'net': _mqOnline ? 'wifi' : 'none',
      'distance_m': null,
      'lat': lat,
      'lon': lon,
      'accel': double.parse(accel.toStringAsFixed(2)),
      'ts': DateTime.now().millisecondsSinceEpoch,
    });
  }

  void _apply(String t, Map<String, dynamic> d) {
    setState(() {
      if (t == 'sensors') {
        r.soil = (d['soil_moisture'] as num?)?.toDouble() ?? r.soil;
        r.soilTemp = (d['soil_temp'] as num?)?.toDouble() ?? r.soilTemp;
        r.temp = (d['temperature'] as num?)?.toDouble() ?? r.temp;
        r.hum = (d['humidity'] as num?)?.toDouble() ?? r.hum;
        r.light = (d['light'] as num?)?.toDouble() ?? r.light;
        r.water = (d['water_level'] as num?)?.toDouble() ?? r.water;
        r.online = true;
        r.ts = DateTime.now();
        _checkAlerts();
        hist.add({
          't': DateTime.now().millisecondsSinceEpoch,
          'soil': r.soil,
          'temp': r.temp,
          'hum': r.hum,
        });
        if (hist.length > 120) hist.removeAt(0);
        _saveHist();
      } else if (t == 'state') {
        final wasPump = r.pump;
        r.pump = d['pump'] == 1 || d['pump'] == true;
        if (!wasPump && r.pump) pumpRuns++;
        r.fan = d['fan'] == 1 || d['fan'] == true;
        r.lightOn = d['light'] == 1 || d['light'] == true;
        r.mode = (d['mode'] ?? r.mode).toString();
      } else if (t == 'ack') {
        final ok = d['ok'] == true || d['ok'] == 1;
        final reason = (d['reason'] ?? '').toString();
        lastAck = ok ? 'تم بنجاح${reason.isEmpty ? '' : ' ($reason)'}' : 'مرفوض: ${reason.isEmpty ? 'خطأ' : reason}';
        _log('ack: $lastAck');
        if (d['id'] != null) queue.removeWhere((c) => c['id'] == d['id']);
        if (wifiBusy) {
          wifiBusy = false;
          wifiStatus = ok ? 'الجيت واي استلم: $lastAck' : 'الجيت واي رفض: $lastAck';
        }
      } else if (t == 'wifi') {
        final st = (d['status'] ?? '').toString();
        final ssid = (d['ssid'] ?? '').toString();
        final ip = (d['ip'] ?? '').toString();
        final msg = (d['msg'] ?? '').toString();
        wifiBusy = false;
        if (st == 'ok') {
          wifiStatus = 'اتوصلت بالشبكة $ssid${ip.isEmpty ? '' : ' — IP: $ip'}';
        } else if (st == 'stored') {
          wifiStatus = 'الجيت واي حفظ البيانات وبعتها للعقدة بـ ESP-NOW — العقدة بتتصل دلوقتي...';
        } else {
          wifiStatus = 'فشل: ${msg.isEmpty ? st : msg}';
        }
        _log('wifi: $wifiStatus');
      }
    });
  }

  String _newId() => 'c${DateTime.now().millisecondsSinceEpoch}${_seq++ % 1000}';

  void _cmd(String device, bool on) => _sendCmd({'id': _newId(), 'device': device, 'action': on ? 'ON' : 'OFF'});

  void _setMode(String mode) => _sendCmd({'id': _newId(), 'set': 'mode', 'value': mode});

  void _capture() => _sendCmd({'id': _newId(), 'set': 'capture'});

  /// رفع على imgbb (لو فيه مفتاح)، وبعدها freeimage.host كخطة تانية.
  /// مفيش Firebase Storage هنا: التخزين مدفوع، فالصورة بترفع على مستضيف صور مجاني
  /// والرابط هو اللي بيتحفظ في Firestore.
  Future<String?> _uploadImgbb(Uint8List bytes) async {
    if (imgbbKey.isEmpty) return null;
    try {
      final req = http.MultipartRequest(
          'POST', Uri.parse('https://api.imgbb.com/1/upload?key=$imgbbKey'));
      req.files.add(http.MultipartFile.fromBytes('image', bytes, filename: 'cam.jpg'));
      final res = await req.send().timeout(const Duration(seconds: 45));
      final body = await res.stream.bytesToString();
      if (res.statusCode != 200) {
        _log('imgbb HTTP ${res.statusCode}');
        return null;
      }
      final j = jsonDecode(body) as Map<String, dynamic>;
      final d = j['data'];
      final u = (d is Map ? (d['url'] ?? d['display_url']) : null)?.toString();
      if (u != null && u.isNotEmpty) return u;
      _log('imgbb: مفيش رابط في الرد');
      return null;
    } catch (e) {
      _log('imgbb error: $e');
      return null;
    }
  }

  Future<String?> _uploadFreeImage(Uint8List bytes) async {
    if (freeImgKey.isEmpty) return null;
    try {
      final req = http.MultipartRequest(
          'POST', Uri.parse('https://freeimage.host/api/1/upload'));
      req.fields['key'] = freeImgKey;
      req.fields['format'] = 'json';
      req.fields['source'] = base64Encode(bytes);
      final res = await req.send().timeout(const Duration(seconds: 45));
      final body = await res.stream.bytesToString();
      if (res.statusCode != 200) {
        _log('freeimage HTTP ${res.statusCode}');
        return null;
      }
      final j = jsonDecode(body) as Map<String, dynamic>;
      final img = j['image'];
      final u = (img is Map ? (img['url'] ?? img['display_url']) : null)?.toString();
      if (u != null && u.isNotEmpty) return u;
      return null;
    } catch (e) {
      _log('freeimage error: $e');
      return null;
    }
  }

  /// تصوير بكاميرا الموبايل → رفع الصورة → كتابة الرابط والوقت في Firestore.
  Future<void> _phoneCapture() async {
    if (camBusy) return;
    setState(() {
      camBusy = true;
      camStatus = 'capturing';
      cloudMsg = 'بيجهز الكاميرا...';
    });
    try {
      final x = await _picker.pickImage(
          source: ImageSource.camera, maxWidth: 1280, maxHeight: 1280, imageQuality: 85);
      if (x == null) {
        setState(() {
          camBusy = false;
          camStatus = 'cancelled';
          cloudMsg = 'التصوير اتلغى';
        });
        return;
      }
      final bytes = await x.readAsBytes();
      final name = x.name.toLowerCase();
      final fmt = (x.mimeType ?? (name.endsWith('.png') ? 'image/png' : 'image/jpeg')).toString();
      final ts = DateTime.now().millisecondsSinceEpoch;
      setState(() {
        lastImage = 'data:$fmt;base64,${base64Encode(bytes)}';
        lastImageAt = DateTime.now();
        camStatus = 'uploading';
        cloudMsg = 'اتصورت ${(bytes.length / 1024).toStringAsFixed(0)} كيلو — بيرفع...';
      });
      _log('camera: ${bytes.length} bytes $fmt');

      String? url = await _uploadImgbb(bytes);
      if (url == null) url = await _uploadFreeImage(bytes);

      if (url == null) {
        final noKey = imgbbKey.isEmpty && freeImgKey.isEmpty;
        setState(() {
          camBusy = false;
          camStatus = 'upload_failed';
          cloudMsg = noKey
              ? 'الصورة اتحفظت على الموبايل بس — حط مفتاح imgbb أو freeimage في الإعدادات عشان تترفع ويتحفظ رابطها'
              : 'الرفع فشل — الصورة محفوظة على الموبايل، شوف آخر الرسائل';
        });
        _notify('img', 'الصورة اتلقطت', noKey ? 'محتاجة مفتاح رفع في الإعدادات' : 'الرفع فشل');
        await _fsPatch(camDoc, {'cam_status': 'upload_failed', 'cam_lastUpdate': ts});
        return;
      }

      final shown = url;
      setState(() {
        lastImageUrl = shown;
        lastImage = shown;
        lastImageAt = DateTime.now();
        camStatus = 'ready';
        images.insert(0, shown);
        if (images.length > 10) images.removeLast();
      });
      _log('uploaded: $shown');

      final camErr = await _fsPatch(camDoc, {
        'latestImageUrl': shown,
        'latestImageTime': ts,
        'latestImageSize': bytes.length,
        'latestImageFormat': fmt,
        'cam_status': 'ready',
        'cam_lastUpdate': ts,
      });
      final galErr = await _fsCreate(galleryCol, {
        'latestImageUrl': shown,
        'latestImageTime': ts,
        'latestImageSize': bytes.length,
        'latestImageFormat': fmt,
        'url': shown,
        'timestamp': ts,
        'size': bytes.length,
        'format': fmt,
        'source': 'phone',
        'cam_status': 'ready',
        'cam_lastUpdate': ts,
      });
      final err = camErr ?? galErr;
      setState(() {
        camBusy = false;
        cloudMsg = err == null
            ? 'اتحفظ في Firestore: $camDoc + $galleryCol'
            : 'الرفع تم، والكتابة على Firestore فشلت — $err';
      });
      if (err == null) {
        _notify('img', 'صورة جديدة', 'اترفعت واتحفظ رابطها في Firestore');
      }
    } catch (e) {
      setState(() {
        camBusy = false;
        camStatus = 'error';
        cloudMsg = 'خطأ في الكاميرا: $e';
      });
      _log('camera error: $e');
      _notify('img', 'كاميرا الموبايل مش متاحة', '$e');
    }
  }

  void _sendCmd(Map<String, dynamic> cmd) {
    if (_mqOnline) {
      _publish('cmd', cmd);
    } else if (bleRx != null) {
      _bleSendCmd(cmd);
    } else {
      if (queue.length < 10) queue.add(cmd);
      _log('في الطابور (${queue.length}): ${cmd['device'] ?? cmd['set']}');
      setState(() {});
      return;
    }
    _log('cmd: ${cmd['device'] ?? cmd['set']} ${cmd['action'] ?? cmd['value'] ?? ''}');
    setState(() {});
  }

  Future<void> _bleScan() async {
    setState(() => bleState = 'بيدور على أجهزة...');
    try {
      FlutterBluePlus.startScan(timeout: const Duration(seconds: 8));
      FlutterBluePlus.scanResults.listen((results) async {
        for (final res in results) {
          final name = res.device.platformName.toLowerCase();
          if (name.contains('hakim') || name.contains('esp32')) {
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

  void _onBleData(List<int> v) {
    bleBuf.write(utf8.decode(v, allowMalformed: true));
    var s = bleBuf.toString();
    var i = s.indexOf('\n');
    while (i >= 0) {
      final line = s.substring(0, i).trim();
      s = s.substring(i + 1);
      if (line.isNotEmpty) _handleFrame(line);
      i = s.indexOf('\n');
    }
    bleBuf.clear();
    bleBuf.write(s);
    if (s.length > 2048) bleBuf.clear();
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

  Future<void> _provisionWifi() async {
    final ssid = wifiSsidCtl.text.trim();
    final psk = wifiPskCtl.text;
    if (ssid.isEmpty) {
      setState(() => wifiStatus = 'اكتب اسم الشبكة الأول');
      return;
    }
    if (bleRx == null) {
      setState(() => wifiStatus = 'محتاج تتصل بالـ ESP32-CAM بالبلوتوث الأول (زرار تحت)');
      return;
    }
    setState(() {
      wifiBusy = true;
      wifiStatus = 'اتبعت للجيت واي بالبلوتوث — مستني الرد...';
    });
    await _bleSendCmd({'id': _newId(), 'set': 'wifi', 'ssid': ssid, 'psk': psk});
    _log('BLE wifi → $ssid');
    Future.delayed(const Duration(seconds: 15), () {
      if (mounted && wifiBusy) {
        setState(() {
          wifiBusy = false;
          wifiStatus = 'مفيش رد من الجيت واي — اتأكد إنه متوصل بالبلوتوث وإن ESP-NOW شغال';
        });
      }
    });
  }

  Future<void> _bleSendCmd(Map<String, dynamic> cmd) async {
    final rx = bleRx;
    if (rx == null) return;
    final frame = '${jsonEncode({'t': 'cmd', 'd': cmd})}\n';
    await rx.write(utf8.encode(frame), withoutResponse: false);
  }

  void _log(String s) {
    log.insert(0, '${DateTime.now().toIso8601String().substring(11, 19)}  $s');
    if (log.length > 40) log.removeLast();
  }

  bool get fbReady => fbKey.isNotEmpty && fbProject.isNotEmpty;

  Future<String?> _fbLogin(String email, String pass, bool register) async {
    if (!fbReady) return 'محتاج مفتاح المشروع في الإعدادات';
    final url = register
        ? 'https://identitytoolkit.googleapis.com/v1/accounts:signUp?key=$fbKey'
        : 'https://identitytoolkit.googleapis.com/v1/accounts:signInWithPassword?key=$fbKey';
    final res = await http.post(
      Uri.parse(url),
      headers: {'Content-Type': 'application/json'},
      body: jsonEncode({'email': email, 'password': pass, 'returnSecureToken': true}),
    );
    if (res.statusCode == 200) {
      final j = jsonDecode(res.body) as Map<String, dynamic>;
      fbToken = (j['idToken'] ?? '').toString();
      fbRefresh = (j['refreshToken'] ?? '').toString();
      fbTokenAt = DateTime.now().millisecondsSinceEpoch;
      setState(() => userEmail = (j['email'] ?? email).toString());
      final p = await SharedPreferences.getInstance();
      await p.setString('userEmail', userEmail!);
      await p.setString('fbToken', fbToken);
      await p.setString('fbRefresh', fbRefresh);
      await p.setInt('fbTokenAt', fbTokenAt);
      return null;
    }
    return 'فشل: ${res.body}';
  }

  Future<void> _fbLogout() async {
    setState(() => userEmail = null);
    fbToken = '';
    fbRefresh = '';
    fbTokenAt = 0;
    final p = await SharedPreferences.getInstance();
    await p.remove('userEmail');
    await p.remove('fbToken');
    await p.remove('fbRefresh');
    await p.remove('fbTokenAt');
  }

  int get healthScore {
    int s = 100;
    final soil = r.soil;
    final t = r.temp;
    if (soil != null) {
      if (soil < 25) s -= ((25 - soil) * 1.2).round();
      if (soil > 80) s -= ((soil - 80) * 1.0).round();
    }
    if (t != null) {
      if (t < 18) s -= ((18 - t) * 2).round();
      if (t > 32) s -= ((t - 32) * 2).round();
    }
    if (r.water == 0) s -= 15;
    return s.clamp(0, 100);
  }

  String get healthLabel {
    final h = healthScore;
    if (h >= 85) return 'ممتاز';
    if (h >= 70) return 'جيد';
    if (h >= 50) return 'متوسط';
    return 'خطر';
  }

  List<String> get recommendations {
    final out = <String>[];
    final soil = r.soil;
    if (soil != null && soil < 30) out.add('التربة جافة — شغّل الري أو سيب الوضع تلقائي.');
    if (soil != null && soil > 80) out.add('التربة مشبعة زيادة — أوقف الري شوية.');
    if (r.water == 0) out.add('الخزان فاضي — لازم تعبّيه، المضخة مقفولة للحماية.');
    final t = r.temp;
    if (t != null && t > 32) out.add('الحرارة عالية — شغّل المروحة أو ظلل المكان.');
    if (t != null && t < 15) out.add('الجو بارد — قلل التهوية.');
    if (r.light == 0) out.add('الإضاءة ضعيفة — شغّل إضاءة النمو.');
    if (out.isEmpty) out.add('كل المؤشرات في النطاق الطبيعي.');
    return out;
  }

  @override
  Widget build(BuildContext context) {
    final pages = [_live(), _plants(), _analytics(), _settings()];
    return Scaffold(
      appBar: AppBar(
        backgroundColor: kBg,
        title: const Text('حكيم · المزرعة الذكية', style: TextStyle(fontWeight: FontWeight.w800)),
        actions: [
          Center(
            child: Container(
              margin: const EdgeInsets.only(left: 8),
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
              decoration: BoxDecoration(
                color: _mqOnline ? kGreen.withValues(alpha: .14) : kCard,
                border: Border.all(color: _mqOnline ? kGreen : kLine),
                borderRadius: BorderRadius.circular(99),
              ),
              child: Text(_mqOnline ? 'متصل' : mqState,
                  style: TextStyle(fontSize: 12, color: _mqOnline ? kGreen : Colors.grey)),
            ),
          ),
          IconButton(
            tooltip: userEmail == null ? 'تسجيل الدخول' : 'خروج',
            onPressed: () => _authSheet(),
            icon: Icon(userEmail == null ? Icons.person_outline : Icons.logout),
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
          BottomNavigationBarItem(icon: Icon(Icons.monitor_heart_outlined), label: 'المراقبة'),
          BottomNavigationBarItem(icon: Icon(Icons.local_florist_outlined), label: 'بنك البذور'),
          BottomNavigationBarItem(icon: Icon(Icons.show_chart), label: 'التحليلات'),
          BottomNavigationBarItem(icon: Icon(Icons.settings), label: 'إعدادات'),
        ],
      ),
    );
  }

  Widget _box({required Widget child, EdgeInsets? pad}) => Container(
        padding: pad ?? const EdgeInsets.all(14),
        decoration: BoxDecoration(
            color: kCard, border: Border.all(color: kLine), borderRadius: BorderRadius.circular(16)),
        child: child,
      );

  Widget _metric(String title, String value, String unit, Color color) => _box(
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(title, style: const TextStyle(color: Colors.grey, fontSize: 12)),
          const SizedBox(height: 6),
          Text('$value $unit', style: TextStyle(fontSize: 19, fontWeight: FontWeight.w800, color: color)),
        ]),
      );

  String _f(double? v, [int d = 1]) => v == null ? '--' : v.toStringAsFixed(d);

  Widget _sw(String title, bool value, IconData icon, ValueChanged<bool> onChanged) => Row(children: [
        Icon(icon, color: kGreen, size: 18),
        const SizedBox(width: 8),
        Expanded(child: Text(title, style: const TextStyle(fontSize: 13))),
        Switch(value: value, activeThumbColor: kGreen, onChanged: onChanged),
      ]);

  Widget _live() {
    final lowTank = r.water != null && r.water! < 1;
    return ListView(padding: const EdgeInsets.all(14), children: [
      if (_mqOnline)
        Container(
          margin: const EdgeInsets.only(bottom: 10),
          padding: const EdgeInsets.all(10),
          decoration: BoxDecoration(
              color: kGreen.withValues(alpha: .12),
              border: Border.all(color: kGreen),
              borderRadius: BorderRadius.circular(12)),
          child: Row(children: [
            const Icon(Icons.cloud_done, color: kGreen, size: 18),
            const SizedBox(width: 8),
            Expanded(
                child: Text('متصل — ${mqEndpoint.isEmpty ? 'بروكر' : mqEndpoint}',
                    style: const TextStyle(fontSize: 12))),
          ]),
        ),
      if (!_mqOnline)
        Container(
          margin: const EdgeInsets.only(bottom: 10),
          padding: const EdgeInsets.all(10),
          decoration: BoxDecoration(
              color: Colors.orange.withValues(alpha: .10),
              border: Border.all(color: Colors.orange),
              borderRadius: BorderRadius.circular(12)),
          child: Row(children: [
            const Icon(Icons.cloud_off, color: Colors.orange, size: 18),
            const SizedBox(width: 8),
            Expanded(
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(
                  'بدون اتصال — البيانات محفوظة على الموبايل (${hist.length} قراءة) والأوامر بتتبعت لما يرجع',
                  style: const TextStyle(fontSize: 12)),
              const SizedBox(height: 4),
              Text('المحاولة: $mqState',
                  style: const TextStyle(fontSize: 10, color: Colors.grey)),
              if (mqAttempts.isNotEmpty) ...[
                const SizedBox(height: 6),
                ...mqAttempts.map((a) => Padding(
                      padding: const EdgeInsets.only(bottom: 3),
                      child: SelectableText(a,
                          style: const TextStyle(fontSize: 10, color: Colors.orangeAccent)),
                    )),
              ],
              if (mqEndpoint.isNotEmpty) ...[
                const SizedBox(height: 4),
                Text('آخر بروكر: $mqEndpoint',
                    style: const TextStyle(fontSize: 10, color: Colors.grey)),
              ],
            ])),
          ]),
        ),
      if (banner != null)
        Container(
          margin: const EdgeInsets.only(bottom: 10),
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
              color: kGreen.withValues(alpha: .12),
              border: Border.all(color: kGreen),
              borderRadius: BorderRadius.circular(12)),
          child: Row(children: [
            const Icon(Icons.notifications_active, color: kGreen),
            const SizedBox(width: 8),
            Expanded(child: Text(banner!, style: const TextStyle(fontSize: 12))),
            IconButton(icon: const Icon(Icons.close, size: 16), onPressed: () => setState(() => banner = null)),
          ]),
        ),
      if (lowTank)
        Container(
          margin: const EdgeInsets.only(bottom: 10),
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
              color: Colors.red.withValues(alpha: .12),
              border: Border.all(color: Colors.redAccent),
              borderRadius: BorderRadius.circular(12)),
          child: const Row(children: [
            Icon(Icons.warning_amber_rounded, color: Colors.redAccent),
            SizedBox(width: 8),
            Expanded(child: Text('تحذير: منسوب المياه منخفض — المضخة مقفولة للحماية')),
          ]),
        ),
      _box(
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Row(children: [
            const Icon(Icons.water, color: Colors.blueAccent),
            const SizedBox(width: 8),
            const Text('خزان المياه', style: TextStyle(fontWeight: FontWeight.bold)),
            const Spacer(),
            Text(r.water == null ? '--' : (r.water! >= 1 ? 'ممتلئ' : 'فاضي'),
                style: TextStyle(
                    color: r.water == null ? Colors.grey : (r.water! >= 1 ? kGreen : Colors.redAccent),
                    fontWeight: FontWeight.bold)),
          ]),
          const SizedBox(height: 10),
          ClipRRect(
            borderRadius: BorderRadius.circular(99),
            child: LinearProgressIndicator(
              value: r.water == null ? 0 : (r.water! >= 1 ? 1.0 : 0.08),
              minHeight: 10,
              backgroundColor: kLine,
              valueColor: AlwaysStoppedAnimation(r.water != null && r.water! >= 1 ? kGreen : Colors.redAccent),
            ),
          ),
        ]),
      ),
      const SizedBox(height: 10),
      Row(children: [
        Expanded(child: _metric('رطوبة التربة', _f(r.soil, 0), '%', kGreen)),
        const SizedBox(width: 10),
        Expanded(child: _metric('حرارة التربة', _f(r.soilTemp), '°C', Colors.tealAccent)),
      ]),
      const SizedBox(height: 10),
      Row(children: [
        Expanded(child: _metric('حرارة الجو', _f(r.temp), '°C', Colors.orangeAccent)),
        const SizedBox(width: 10),
        Expanded(child: _metric('رطوبة الجو', _f(r.hum, 0), '%', Colors.lightBlueAccent)),
      ]),
      const SizedBox(height: 10),
      Row(children: [
        Expanded(
            child: _metric('الإضاءة', r.light == null ? '--' : (r.light! >= 1 ? 'مضيء' : 'مظلم'), '',
                Colors.amberAccent)),
        const SizedBox(width: 10),
        Expanded(
            child: _metric('آخر تحديث', r.ts == null ? '--' : r.ts!.toIso8601String().substring(11, 19), '',
                Colors.grey)),
      ]),
      const SizedBox(height: 12),
      _box(
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Row(children: [
            const Text('المشغلات', style: TextStyle(fontWeight: FontWeight.bold)),
            const Spacer(),
            Text(r.mode == 'auto' ? 'الوضع التلقائي' : 'الوضع اليدوي',
                style: const TextStyle(color: kGreen, fontSize: 12)),
            Switch(
                value: r.mode == 'auto',
                activeThumbColor: kGreen,
                onChanged: (v) {
                  final m = v ? 'auto' : 'manual';
                  setState(() => r.mode = m);
                  _setMode(m);
                  _savePrefs();
                  _log('mode -> $m');
                  _snack(v
                      ? 'الوضع التلقائي اتفعّل — العقدة هي اللي بتتحكم'
                      : (_mqOnline
                          ? 'الوضع اليدوي اتفعّل — التحكم بقى في إيدك'
                          : 'الوضع اليدوي — الأمر في الطابور لحد ما الاتصال يرجع'));
                }),
          ]),
          _sw('مضخة الري', r.pump, Icons.water_drop, (v) {
            setState(() => r.pump = v);
            _cmd('pump', v);
            _log('pump -> ${v ? 'ON' : 'OFF'}');
            _snack(v
                ? (_mqOnline ? 'أمر تشغيل المضخة اتبعت' : 'أمر تشغيل المضخة في الطابور (مفيش اتصال)')
                : (_mqOnline ? 'أمر إيقاف المضخة اتبعت' : 'أمر إيقاف المضخة في الطابور'));
          }),
          _sw('مروحة التهوية', r.fan, Icons.wind_power, (v) {
            setState(() => r.fan = v);
            _cmd('fan', v);
          }),
          _sw('إضاءة النمو', r.lightOn, Icons.lightbulb_outline, (v) {
            setState(() => r.lightOn = v);
            _cmd('light', v);
          }),
          if (lowTank)
            const Padding(
                padding: EdgeInsets.only(top: 4),
                child: Text('الخزان فاضي — العقدة بترفض تشغيل المضخة للحماية، والزرار نفسه شغال',
                    style: TextStyle(fontSize: 11, color: Colors.orange))),
          if (lastAck.isNotEmpty)
            Padding(
                padding: const EdgeInsets.only(top: 6),
                child: Text(lastAck, style: const TextStyle(color: Color(0xFF9FD3B6), fontSize: 12))),
        ]),
      ),
      const SizedBox(height: 12),
      _box(
        child: Row(children: [
          SizedBox(
            width: 96,
            height: 96,
            child: CustomPaint(
              painter: _GaugePainter(healthScore.toDouble()),
              child: Center(
                child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
                  Text('$healthScore',
                      style: const TextStyle(fontSize: 22, fontWeight: FontWeight.w800, color: kGreen)),
                  const Text('صحة', style: TextStyle(fontSize: 10, color: Colors.grey)),
                ]),
              ),
            ),
          ),
          const SizedBox(width: 14),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text('مراقبة صحة النباتات — $healthLabel', style: const TextStyle(fontWeight: FontWeight.bold)),
              const SizedBox(height: 6),
              Text('لون الأوراق: ${healthScore > 75 ? 'أخضر صحي' : 'أصفر جزئياً'}',
                  style: const TextStyle(fontSize: 12, color: Color(0xFF9FD3B6))),
              Text('نسبة الذبول: ${100 - healthScore}%',
                  style: const TextStyle(fontSize: 12, color: Color(0xFF9FD3B6))),
              Text('معدل النمو: ${healthScore > 70 ? 'طبيعي' : 'ضعيف'}',
                  style: const TextStyle(fontSize: 12, color: Color(0xFF9FD3B6))),
            ]),
          ),
        ]),
      ),
      const SizedBox(height: 12),
      const SizedBox(height: 12),
      _box(
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          const Text('الكاميرا', style: TextStyle(fontWeight: FontWeight.bold)),
          const SizedBox(height: 8),
          SizedBox(
              width: double.infinity,
              child: FilledButton.tonalIcon(
                  onPressed: camBusy ? null : _phoneCapture,
                  icon: camBusy
                      ? const SizedBox(
                          width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                      : const Icon(Icons.add_a_photo),
                  label: Text(camBusy ? 'بيصور ويرفع...' : 'التقاط بكاميرا الموبايل'))),
          const SizedBox(height: 8),
          Row(children: [
            Expanded(
                child: FilledButton.icon(
                    onPressed: _capture, icon: const Icon(Icons.photo_camera), label: const Text('التقاط من الجيت واي'))),
            const SizedBox(width: 8),
            Expanded(
              child: OutlinedButton.icon(
                onPressed: () {
                  setState(() => autoCapture = !autoCapture);
                  captureTimer?.cancel();
                  if (autoCapture) {
                    captureTimer = Timer.periodic(const Duration(seconds: 60), (_) => _capture());
                  }
                },
                icon: Icon(autoCapture ? Icons.stop : Icons.play_arrow),
                label: Text(autoCapture ? 'إيقاف تلقائي' : 'تصوير تلقائي'),
              ),
            ),
          ]),
          const SizedBox(height: 10),
          Text(lastImageAt == null ? 'لم يتم التقاط صور بعد' : 'آخر صورة: ${lastImageAt!.toIso8601String().substring(11, 19)}',
              style: const TextStyle(fontSize: 12, color: Colors.grey)),
          if (cloudMsg.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text(cloudMsg,
                  style: TextStyle(
                      fontSize: 11,
                      color: camStatus == 'ready' ? const Color(0xFF9FD3B6) : Colors.orange.shade300))),
          if (lastImageUrl != null)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text(lastImageUrl!, style: const TextStyle(fontSize: 10, color: Colors.grey))),
          if (lastImage != null)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: ClipRRect(
                borderRadius: BorderRadius.circular(12),
                child: lastImage!.startsWith('data:image')
                    ? Image.memory(base64Decode(lastImage!.split(',').last),
                        height: 160, width: double.infinity, fit: BoxFit.cover)
                    : Image.network(lastImage!, height: 160, width: double.infinity, fit: BoxFit.cover,
                        errorBuilder: (_, __, ___) => const Text('الصورة مش متاحة')),
              ),
            ),
          if (images.length > 1) ...[
            const SizedBox(height: 8),
            SizedBox(
              height: 56,
              child: ListView.separated(
                scrollDirection: Axis.horizontal,
                itemCount: images.length,
                separatorBuilder: (_, __) => const SizedBox(width: 6),
                itemBuilder: (_, i) => ClipRRect(
                  borderRadius: BorderRadius.circular(8),
                  child: Image.network(images[i], width: 56, height: 56, fit: BoxFit.cover,
                      errorBuilder: (_, __, ___) => const Icon(Icons.broken_image)),
                ),
              ),
            ),
          ],
        ]),
      ),
      const SizedBox(height: 12),
      _box(
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          const Text('التوصيات', style: TextStyle(fontWeight: FontWeight.bold)),
          const SizedBox(height: 6),
          ...recommendations.map((t) => Padding(
              padding: const EdgeInsets.symmetric(vertical: 2),
              child: Text('• $t', style: const TextStyle(fontSize: 12, color: Color(0xFF9FD3B6))))),
        ]),
      ),
      const SizedBox(height: 12),
      Text('آخر الرسائل', style: TextStyle(color: Colors.grey.shade400, fontWeight: FontWeight.bold)),
      const SizedBox(height: 6),
      ...log.take(6).map((l) => Padding(
            padding: const EdgeInsets.symmetric(vertical: 2),
            child: Text(l,
                style: const TextStyle(fontSize: 11, fontFamily: 'monospace', color: Color(0xFF9FD3B6))),
          )),
    ]);
  }

  Widget _plants() {
    return ListView(padding: const EdgeInsets.all(14), children: [
      Row(children: [
        const Text('بنك البذور', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 16)),
        const Spacer(),
        FilledButton.icon(onPressed: () => _plantSheet(null), icon: const Icon(Icons.add), label: const Text('إضافة نبات')),
      ]),
      const SizedBox(height: 10),
      if (plants.isEmpty) _box(child: const Text('لا توجد نباتات مضافة', textAlign: TextAlign.center)),
      GridView.count(
        crossAxisCount: 2,
        shrinkWrap: true,
        physics: const NeverScrollableScrollPhysics(),
        mainAxisSpacing: 10,
        crossAxisSpacing: 10,
        childAspectRatio: .78,
        children: plants.map((p) {
          return _box(
            pad: const EdgeInsets.all(10),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Expanded(
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(10),
                  child: p.photo != null && p.photo!.isNotEmpty
                      ? (p.photo!.startsWith('data:')
                          ? Image.memory(base64Decode(p.photo!.split(',').last), fit: BoxFit.cover)
                          : Image.network(p.photo!, width: double.infinity, fit: BoxFit.cover,
                              errorBuilder: (_, __, ___) => const Icon(Icons.local_florist, size: 40)))
                      : Container(color: kLine, child: const Icon(Icons.local_florist, size: 40)),
                ),
              ),
              const SizedBox(height: 6),
              Text(p.name,
                  style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 13),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis),
              Text('تربة ${p.soilMoist.toStringAsFixed(0)}% · جو ${p.airTemp.toStringAsFixed(0)}°',
                  style: const TextStyle(fontSize: 10, color: Colors.grey)),
              Row(children: [
                IconButton(icon: const Icon(Icons.edit, size: 16), onPressed: () => _plantSheet(p)),
                IconButton(icon: const Icon(Icons.delete_outline, size: 16), onPressed: () => _deletePlant(p)),
              ]),
            ]),
          );
        }).toList(),
      ),
    ]);
  }

  void _deletePlant(Plant p) {
    setState(() => plants.removeWhere((x) => x.id == p.id));
    _savePlants();
  }

  void _plantSheet(Plant? p) {
    final nameCtl = TextEditingController(text: p?.name ?? '');
    final photoCtl = TextEditingController(text: p?.photo ?? '');
    final stCtl = TextEditingController(text: (p?.soilTemp ?? 0).toString());
    final smCtl = TextEditingController(text: (p?.soilMoist ?? 0).toString());
    final atCtl = TextEditingController(text: (p?.airTemp ?? 0).toString());
    final ahCtl = TextEditingController(text: (p?.airHum ?? 0).toString());
    bool light = (p?.light ?? 1) == 1;

    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: kCard,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setS) => Padding(
          padding: EdgeInsets.only(bottom: MediaQuery.of(ctx).viewInsets.bottom, left: 16, right: 16, top: 16),
          child: SingleChildScrollView(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
              Text(p == null ? '➕ إضافة نبات جديد' : 'تعديل النبات',
                  style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 16)),
              const SizedBox(height: 10),
              TextField(controller: nameCtl, decoration: const InputDecoration(labelText: 'اسم النبات')),
              const SizedBox(height: 8),
              TextField(controller: photoCtl, decoration: const InputDecoration(labelText: 'رابط صورة النبات')),
              const SizedBox(height: 8),
              Row(children: [
                Expanded(
                    child: TextField(
                        controller: stCtl,
                        keyboardType: TextInputType.number,
                        decoration: const InputDecoration(labelText: 'حرارة التربة °C'))),
                const SizedBox(width: 8),
                Expanded(
                    child: TextField(
                        controller: smCtl,
                        keyboardType: TextInputType.number,
                        decoration: const InputDecoration(labelText: 'رطوبة التربة %'))),
              ]),
              Row(children: [
                Expanded(
                    child: TextField(
                        controller: atCtl,
                        keyboardType: TextInputType.number,
                        decoration: const InputDecoration(labelText: 'حرارة الجو °C'))),
                const SizedBox(width: 8),
                Expanded(
                    child: TextField(
                        controller: ahCtl,
                        keyboardType: TextInputType.number,
                        decoration: const InputDecoration(labelText: 'رطوبة الجو %'))),
              ]),
              Row(children: [
                const Text('الإضاءة'),
                Switch(value: light, activeThumbColor: kGreen, onChanged: (v) => setS(() => light = v)),
                Text(light ? 'مضيء' : 'مظلم', style: const TextStyle(color: Colors.grey, fontSize: 12)),
              ]),
              const SizedBox(height: 10),
              SizedBox(
                width: double.infinity,
                child: FilledButton(
                  onPressed: () {
                    final np = Plant(
                      id: p?.id ?? DateTime.now().millisecondsSinceEpoch.toString(),
                      name: nameCtl.text.trim().isEmpty ? 'نبات' : nameCtl.text.trim(),
                      photo: photoCtl.text.trim().isEmpty ? null : photoCtl.text.trim(),
                      soilTemp: double.tryParse(stCtl.text) ?? 0,
                      soilMoist: double.tryParse(smCtl.text) ?? 0,
                      airTemp: double.tryParse(atCtl.text) ?? 0,
                      airHum: double.tryParse(ahCtl.text) ?? 0,
                      light: light ? 1 : 0,
                    );
                    setState(() {
                      final i = plants.indexWhere((x) => x.id == np.id);
                      if (i >= 0) {
                        plants[i] = np;
                      } else {
                        plants.add(np);
                      }
                    });
                    _savePlants();
                    Navigator.pop(ctx);
                  },
                  child: const Text('حفظ البيانات'),
                ),
              ),
              const SizedBox(height: 16),
            ]),
          ),
        ),
      ),
    );
  }

  Widget _analytics() {
    final soils = hist.map((e) => (e['soil'] as num?)?.toDouble() ?? 0).toList();
    final temps = hist.map((e) => (e['temp'] as num?)?.toDouble() ?? 0).toList();
    final hums = hist.map((e) => (e['hum'] as num?)?.toDouble() ?? 0).toList();
    String stat(List<double> v, String unit) {
      if (v.isEmpty) return '--';
      final mn = v.reduce(math.min);
      final mx = v.reduce(math.max);
      final avg = v.reduce((a, b) => a + b) / v.length;
      return 'أقل ${mn.toStringAsFixed(1)}$unit · متوسط ${avg.toStringAsFixed(1)}$unit · أعلى ${mx.toStringAsFixed(1)}$unit';
    }

    double? avg(List<double> v) => v.isEmpty ? null : v.reduce((a, b) => a + b) / v.length;
    final dry = soils.where((v) => v < 30).length;
    final good = soils.where((v) => v >= 30 && v <= 70).length;
    final wet = soils.where((v) => v > 70).length;

    final byDay = <String, List<Map<String, dynamic>>>{};
    for (final e in hist) {
      final t = (e['t'] as num?)?.toInt();
      if (t == null) continue;
      final d = DateTime.fromMillisecondsSinceEpoch(t);
      final key = '${d.year}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';
      byDay.putIfAbsent(key, () => []).add(e);
    }
    final days = byDay.keys.toList()..sort((a, b) => b.compareTo(a));

    Widget ring(String label, bool on, IconData icon) => Column(children: [
          SizedBox(
              width: 62,
              height: 62,
              child: Stack(alignment: Alignment.center, children: [
                CustomPaint(
                    size: const Size(62, 62),
                    painter: _RingPainter(on ? 1.0 : 0.02, on ? kGreen : Colors.grey)),
                Icon(icon, size: 20, color: on ? kGreen : Colors.grey),
              ])),
          const SizedBox(height: 4),
          Text(label, style: const TextStyle(fontSize: 11)),
          Text(on ? 'شغال' : 'واقف',
              style: TextStyle(fontSize: 10, color: on ? kGreen : Colors.grey)),
        ]);

    return ListView(padding: const EdgeInsets.all(14), children: [
      _box(
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Row(children: [
            const Text('اتجاه رطوبة التربة والحرارة', style: TextStyle(fontWeight: FontWeight.bold)),
            const Spacer(),
            Text('${hist.length} قراءة', style: const TextStyle(fontSize: 11, color: Colors.grey)),
          ]),
          const SizedBox(height: 10),
          SizedBox(
              height: 170,
              child: CustomPaint(
                  painter: _LinePainter(soils, temps, hist.length), size: Size.infinite)),
          const SizedBox(height: 6),
          const Row(children: [
            _Legend(color: kGreen, label: 'رطوبة التربة (0-100%)'),
            SizedBox(width: 12),
            _Legend(color: Colors.orangeAccent, label: 'حرارة الجو (0-50°)'),
          ]),
          const SizedBox(height: 8),
          Text('الرطوبة: ${stat(soils, '%')}',
              style: const TextStyle(fontSize: 11, color: Color(0xFF9FD3B6))),
          Text('الحرارة: ${stat(temps, '°')}',
              style: const TextStyle(fontSize: 11, color: Color(0xFF9FD3B6))),
          Text('الرطوبة الجوية: ${stat(hums, '%')}',
              style: const TextStyle(fontSize: 11, color: Color(0xFF9FD3B6))),
          if (hist.isEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text(
                  'مفيش قراءات لسه — الرسم بيتغذى من رسائل sensors اللي العقدة بتبعتها. '
                  'القراءات بتتحفظ على الموبايل فبتفضل موجودة بعد ما تقفل التطبيق.',
                  style: TextStyle(fontSize: 11, color: Colors.grey.shade400)),
            ),
        ]),
      ),
      const SizedBox(height: 12),
      _box(
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          const Text('نبض كل حساس (آخر 120 قراءة)', style: TextStyle(fontWeight: FontWeight.bold)),
          const SizedBox(height: 10),
          _sparkRow('رطوبة التربة', soils, kGreen, '%'),
          const SizedBox(height: 8),
          _sparkRow('حرارة الجو', temps, Colors.orangeAccent, '°'),
          const SizedBox(height: 8),
          _sparkRow('الرطوبة الجوية', hums, Colors.lightBlueAccent, '%'),
          if (hist.isEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text('الخطوط دي بتبان أول ما توصل قراءات.',
                  style: TextStyle(fontSize: 11, color: Colors.grey.shade400)),
            ),
        ]),
      ),
      const SizedBox(height: 12),
      _box(
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          const Text('توزيع رطوبة التربة', style: TextStyle(fontWeight: FontWeight.bold)),
          const SizedBox(height: 10),
          Row(children: [
            SizedBox(
                width: 120,
                height: 120,
                child: Stack(alignment: Alignment.center, children: [
                  CustomPaint(
                      size: const Size(120, 120),
                      painter: _DonutPainter(
                          [dry.toDouble(), good.toDouble(), wet.toDouble()],
                          [Colors.orangeAccent, kGreen, Colors.lightBlueAccent])),
                  Text('${soils.isEmpty ? 0 : (good * 100 / soils.length).round()}%',
                      style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w800)),
                ])),
            const SizedBox(width: 14),
            Expanded(
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              _Legend(color: Colors.orangeAccent, label: 'جافة أقل من 30% — $dry قراءة'),
              const SizedBox(height: 6),
              _Legend(color: kGreen, label: 'مناسبة 30 إلى 70% — $good قراءة'),
              const SizedBox(height: 6),
              _Legend(color: Colors.lightBlueAccent, label: 'مشبعة فوق 70% — $wet قراءة'),
              const SizedBox(height: 8),
              Text(
                  soils.isEmpty
                      ? 'النسبة بتتحسب لما توصل قراءات.'
                      : 'النسبة في النص = نصيب النطاق المناسب من قراءاتك.',
                  style: TextStyle(fontSize: 11, color: Colors.grey.shade400)),
            ])),
          ]),
        ]),
      ),
      const SizedBox(height: 12),
      _box(
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          const Text('المشغّلات دلوقتي', style: TextStyle(fontWeight: FontWeight.bold)),
          const SizedBox(height: 10),
          Row(mainAxisAlignment: MainAxisAlignment.spaceAround, children: [
            ring('المضخة', r.pump, Icons.water_drop),
            ring('المروحة', r.fan, Icons.air),
            ring('الإضاءة', r.lightOn, Icons.wb_sunny_outlined),
          ]),
          const SizedBox(height: 10),
          Text('مرات تشغيل المضخة في الجلسة دي: $pumpRuns',
              style: const TextStyle(fontSize: 12, color: Color(0xFF9FD3B6))),
          Text(
              'حالة العقدة: ${r.online ? 'متصل' : 'مش متصل'} · الجيت واي: ${r.gwOnline ? 'متصل' : 'مش متصل'}',
              style: const TextStyle(fontSize: 11, color: Colors.grey)),
        ]),
      ),
      const SizedBox(height: 12),
      _box(
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          const Text('ملخص يوم بيوم', style: TextStyle(fontWeight: FontWeight.bold)),
          const SizedBox(height: 8),
          if (days.isEmpty)
            Text('مفيش أيام مسجلة لسه.', style: TextStyle(fontSize: 12, color: Colors.grey.shade400)),
          ...days.take(5).map((d) {
            final rows = byDay[d]!;
            final sAvg = avg(rows.map((e) => (e['soil'] as num?)?.toDouble() ?? 0).toList());
            final tAvg = avg(rows.map((e) => (e['temp'] as num?)?.toDouble() ?? 0).toList());
            return Padding(
              padding: const EdgeInsets.symmetric(vertical: 5),
              child: Row(children: [
                SizedBox(width: 88, child: Text(d, style: const TextStyle(fontSize: 11))),
                Expanded(
                    child: Text(
                        '${rows.length} قراءة · رطوبة ${sAvg == null ? '--' : sAvg.toStringAsFixed(0)}% · حرارة ${tAvg == null ? '--' : tAvg.toStringAsFixed(1)}°',
                        style: const TextStyle(fontSize: 11, color: Color(0xFF9FD3B6)))),
              ]),
            );
          }),
        ]),
      ),
      const SizedBox(height: 12),
      _box(
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          const Text('مقارنة النباتات (رطوبة التربة)', style: TextStyle(fontWeight: FontWeight.bold)),
          const SizedBox(height: 8),
          if (plants.isEmpty)
            const Text('ضيف نباتات الأول عشان المقارنة تظهر', style: TextStyle(fontSize: 12, color: Colors.grey)),
          ...plants.map((p) => Padding(
                padding: const EdgeInsets.symmetric(vertical: 4),
                child: Row(children: [
                  SizedBox(
                      width: 70,
                      child: Text(p.name, style: const TextStyle(fontSize: 12), overflow: TextOverflow.ellipsis)),
                  Expanded(
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(99),
                      child: LinearProgressIndicator(
                          value: (p.soilMoist / 100).clamp(0, 1).toDouble(),
                          minHeight: 8,
                          backgroundColor: kLine,
                          valueColor: const AlwaysStoppedAnimation(kGreen)),
                    ),
                  ),
                  const SizedBox(width: 6),
                  Text('${p.soilMoist.toStringAsFixed(0)}%', style: const TextStyle(fontSize: 11, color: Colors.grey)),
                ]),
              )),
        ]),
      ),
      const SizedBox(height: 12),
      Row(children: [
        Expanded(child: _metric('معدل النمو', healthScore > 70 ? 'طبيعي' : 'ضعيف', '', kGreen)),
        const SizedBox(width: 10),
        Expanded(child: _metric('صحة النبات', '$healthScore', '/100', kGreen)),
      ]),
    ]);
  }

  Widget _sparkRow(String label, List<double> v, Color color, String unit) {
    final mn = v.isEmpty ? null : v.reduce(math.min);
    final mx = v.isEmpty ? null : v.reduce(math.max);
    return Row(children: [
      SizedBox(width: 92, child: Text(label, style: const TextStyle(fontSize: 11))),
      Expanded(
        child: SizedBox(
          height: 34,
          child: CustomPaint(size: Size.infinite, painter: _SparkPainter(v, color)),
        ),
      ),
      const SizedBox(width: 8),
      Text(v.isEmpty ? '--' : '${mn!.toStringAsFixed(0)}/${mx!.toStringAsFixed(0)}$unit',
          style: const TextStyle(fontSize: 10, color: Colors.grey)),
    ]);
  }

  Widget _settings() {
    return ListView(padding: const EdgeInsets.all(14), children: [
      _box(
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          const Text('الحساب', style: TextStyle(fontWeight: FontWeight.bold)),
          const SizedBox(height: 8),
          Text(userEmail ?? 'مش مسجل دخول', style: const TextStyle(color: Color(0xFF9FD3B6))),
          const SizedBox(height: 8),
          Row(children: [
            Expanded(
                child: FilledButton(
                    onPressed: () => _authSheet(),
                    child: Text(userEmail == null ? 'تسجيل الدخول' : 'تبديل الحساب'))),
            const SizedBox(width: 8),
            if (userEmail != null) OutlinedButton(onPressed: _fbLogout, child: const Text('خروج')),
          ]),
        ]),
      ),
      const SizedBox(height: 12),
      _box(
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          const Text('بلوتوث (BLE) — المسار الأساسي (الموبايل ↔ ESP32-CAM ↔ ESP-NOW ↔ العقدة)', style: TextStyle(fontWeight: FontWeight.bold)),
          const SizedBox(height: 8),
          Text(bleState, style: const TextStyle(color: Color(0xFF9FD3B6), fontSize: 12)),
          const SizedBox(height: 8),
          SizedBox(
              width: double.infinity,
              child: FilledButton.icon(
                  onPressed: _bleScan, icon: const Icon(Icons.bluetooth_searching), label: const Text('دوّر على ESP32-CAM'))),
        ]),
      ),
      const SizedBox(height: 12),
      _box(
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          const Text('ربط الواي فاي بالبلوتوث (WiFi Provisioning)', style: TextStyle(fontWeight: FontWeight.bold)),
          const SizedBox(height: 6),
          Text(
              'الموبايل بيبعت بيانات الشبكة للـ ESP32-CAM بالبلوتوث، والجيت واي بيحفظها ويبعتها للعقدة ESP8266 بـ ESP-NOW. '
              '(ESP8266 أصلاً مفيهاش بلوتوث — عشان كده المسار بيمر بالجيت واي.)',
              style: TextStyle(fontSize: 11, color: Colors.grey.shade400)),
          const SizedBox(height: 8),
          TextField(controller: wifiSsidCtl, decoration: const InputDecoration(labelText: 'اسم الشبكة (SSID)')),
          TextField(
              controller: wifiPskCtl,
              obscureText: true,
              decoration: const InputDecoration(labelText: 'كلمة سر الشبكة (PSK)')),
          const SizedBox(height: 8),
          SizedBox(
              width: double.infinity,
              child: FilledButton.icon(
                  onPressed: wifiBusy ? null : _provisionWifi,
                  icon: const Icon(Icons.wifi),
                  label: Text(wifiBusy ? 'بيبعت...' : 'إرسال بيانات الشبكة'))),
          if (wifiStatus.isNotEmpty) ...[
            const SizedBox(height: 6),
            Text(wifiStatus, style: const TextStyle(fontSize: 12, color: Color(0xFF9FD3B6))),
          ],
        ]),
      ),
      const SizedBox(height: 12),
      _box(
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          const Text('الاتصال (MQTT — المسار البعيد)', style: TextStyle(fontWeight: FontWeight.bold)),
          const SizedBox(height: 8),
          TextField(
              decoration: const InputDecoration(labelText: 'معرّف الجهاز'),
              controller: TextEditingController(text: dev),
              onChanged: (v) => dev = v.trim()),
          TextField(
              decoration: const InputDecoration(labelText: 'عنوان البروكر'),
              controller: TextEditingController(text: host),
              onChanged: (v) => host = v.trim()),
          TextField(
              decoration: const InputDecoration(labelText: 'منفذ WebSocket'),
              keyboardType: TextInputType.number,
              controller: TextEditingController(text: '$port'),
              onChanged: (v) => port = int.tryParse(v) ?? port),
          const SizedBox(height: 8),
          SizedBox(
              width: double.infinity,
              child: FilledButton(
                  onPressed: () async {
                    await _savePrefs();
                    await _connectMqtt();
                  },
                  child: const Text('حفظ وإعادة الاتصال'))),
          const SizedBox(height: 6),
          Text('الإصدار $kAppVersion — بيجرب البروكرات بالترتيب',
              style: TextStyle(fontSize: 11, color: Colors.grey.shade500)),
        ]),
      ),
      const SizedBox(height: 12),
      _box(
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          const Text('Firebase (أساسي — الحساب وبيانات النباتات وسجل الصور)', style: TextStyle(fontWeight: FontWeight.bold)),
          const SizedBox(height: 8),
          TextField(
              decoration: const InputDecoration(labelText: 'API key'),
              controller: TextEditingController(text: fbKey),
              onChanged: (v) => fbKey = v.trim()),
          TextField(
              decoration: const InputDecoration(labelText: 'Project ID'),
              controller: TextEditingController(text: fbProject),
              onChanged: (v) => fbProject = v.trim()),
          const SizedBox(height: 8),
          Text('المفاتيح مش متخزنة في الكود — بتتحط هنا مرة واحدة على الموبايل.',
              style: TextStyle(fontSize: 11, color: Colors.grey.shade500)),
          const SizedBox(height: 8),
          SizedBox(width: double.infinity, child: OutlinedButton(onPressed: _savePrefs, child: const Text('حفظ'))),
        ]),
      ),
      const SizedBox(height: 12),
      _box(
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          const Text('الكاميرا والرفع', style: TextStyle(fontWeight: FontWeight.bold)),
          const SizedBox(height: 6),
          Text(
              'الصورة بترفع على مستضيف صور مجاني (مفيش Firebase Storage — محتاج خطة مدفوعة). '
              'الرابط بعد كده بيتحفظ في Firestore مع الوقت والمقاس والصيغة.',
              style: TextStyle(fontSize: 11, color: Colors.grey.shade400)),
          const SizedBox(height: 8),
          TextField(
              decoration: const InputDecoration(labelText: 'imgbb API key'),
              controller: TextEditingController(text: imgbbKey),
              onChanged: (v) => imgbbKey = v.trim()),
          TextField(
              decoration: const InputDecoration(labelText: 'freeimage.host API key (بديل)'),
              controller: TextEditingController(text: freeImgKey),
              onChanged: (v) => freeImgKey = v.trim()),
          TextField(
              decoration: const InputDecoration(labelText: 'مسار مستند الكاميرا'),
              controller: TextEditingController(text: camDoc),
              onChanged: (v) => camDoc = v.trim().isEmpty ? 'camera/status' : v.trim()),
          TextField(
              decoration: const InputDecoration(labelText: 'مجموعة المعرض'),
              controller: TextEditingController(text: galleryCol),
              onChanged: (v) => galleryCol = v.trim().isEmpty ? 'gallery' : v.trim()),
          const SizedBox(height: 8),
          SizedBox(width: double.infinity, child: OutlinedButton(onPressed: _savePrefs, child: const Text('حفظ'))),
        ]),
      ),
      const SizedBox(height: 12),
      Text('المواضيع: hakimgrow/$dev/sensors · state · status · cmd · ack · image · phone · gw/status',
          style: TextStyle(color: Colors.grey.shade500, fontSize: 11)),
    ]);
  }

  void _authSheet() {
    bool register = false;
    showModalBottomSheet(
      context: context,
      backgroundColor: kCard,
      isScrollControlled: true,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setS) => Padding(
          padding: EdgeInsets.only(bottom: MediaQuery.of(ctx).viewInsets.bottom, left: 16, right: 16, top: 16),
          child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(register ? 'إنشاء حساب' : 'دخول', style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 16)),
            const SizedBox(height: 10),
            TextField(
                controller: emailCtl,
                decoration: const InputDecoration(labelText: 'البريد'),
                keyboardType: TextInputType.emailAddress),
            const SizedBox(height: 8),
            TextField(controller: passCtl, decoration: const InputDecoration(labelText: 'كلمة السر'), obscureText: true),
            if (!fbReady)
              Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: Text('حط API key و Project ID في الإعدادات الأول',
                      style: TextStyle(color: Colors.orange.shade300, fontSize: 12))),
            const SizedBox(height: 10),
            Row(children: [
              Expanded(
                child: FilledButton(
                  onPressed: () async {
                    final err = await _fbLogin(emailCtl.text.trim(), passCtl.text, register);
                    if (!ctx.mounted) return;
                    Navigator.pop(ctx);
                    if (err != null) _snack(err);
                  },
                  child: Text(register ? 'إنشاء حساب' : 'دخول'),
                ),
              ),
              const SizedBox(width: 8),
              OutlinedButton(onPressed: () => setS(() => register = !register), child: Text(register ? 'عندي حساب' : 'حساب جديد')),
            ]),
            const SizedBox(height: 16),
          ]),
        ),
      ),
    );
  }

  void _snack(String s) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(s)));
  }
}

class _Legend extends StatelessWidget {
  final Color color;
  final String label;
  const _Legend({required this.color, required this.label});
  @override
  Widget build(BuildContext context) => Row(children: [
        Container(width: 10, height: 10, color: color),
        const SizedBox(width: 4),
        Text(label, style: const TextStyle(fontSize: 11, color: Colors.grey)),
      ]);
}

class _GaugePainter extends CustomPainter {
  final double value;
  _GaugePainter(this.value);
  @override
  void paint(Canvas canvas, Size size) {
    final rect = Rect.fromLTWH(6, 6, size.width - 12, size.height - 12);
    final bg = Paint()
      ..color = kLine
      ..style = PaintingStyle.stroke
      ..strokeWidth = 8;
    final fg = Paint()
      ..color = kGreen
      ..style = PaintingStyle.stroke
      ..strokeWidth = 8
      ..strokeCap = StrokeCap.round;
    canvas.drawArc(rect, math.pi * 0.75, math.pi * 1.5, false, bg);
    canvas.drawArc(rect, math.pi * 0.75, math.pi * 1.5 * (value.clamp(0, 100) / 100), false, fg);
  }

  @override
  bool shouldRepaint(covariant _GaugePainter oldDelegate) => oldDelegate.value != value;
}

class _LinePainter extends CustomPainter {
  final List<double> a; // رطوبة التربة 0..100
  final List<double> b; // حرارة الجو 0..50
  final int n;
  _LinePainter(this.a, this.b, this.n);

  @override
  void paint(Canvas canvas, Size size) {
    final grid = Paint()
      ..color = kLine
      ..strokeWidth = 1;
    for (var i = 0; i <= 4; i++) {
      final y = size.height * i / 4;
      canvas.drawLine(Offset(0, y), Offset(size.width, y), grid);
    }
    if (a.isEmpty && b.isEmpty) {
      final tp = TextPainter(
        text: const TextSpan(
            text: 'لا توجد قراءات بعد', style: TextStyle(color: Colors.grey, fontSize: 12)),
        textDirection: TextDirection.rtl,
      )..layout();
      tp.paint(canvas, Offset((size.width - tp.width) / 2, (size.height - tp.height) / 2));
      return;
    }

    void line(List<double> data, Color color, double minV, double maxV) {
      if (data.isEmpty) return;
      final p = Paint()
        ..color = color
        ..strokeWidth = 2
        ..style = PaintingStyle.stroke;
      final dot = Paint()..color = color;
      final span = (maxV - minV) == 0 ? 1.0 : (maxV - minV);
      Offset at(int i) {
        final x = data.length == 1 ? size.width / 2 : size.width * i / (data.length - 1);
        final v = ((data[i] - minV) / span).clamp(0.0, 1.0);
        return Offset(x, size.height - v * (size.height - 10) - 5);
      }

      if (data.length == 1) {
        canvas.drawCircle(at(0), 4, dot);
        return;
      }
      final path = Path();
      for (var i = 0; i < data.length; i++) {
        final o = at(i);
        if (i == 0) {
          path.moveTo(o.dx, o.dy);
        } else {
          path.lineTo(o.dx, o.dy);
        }
      }
      canvas.drawPath(path, p);
      canvas.drawCircle(at(data.length - 1), 3, dot);
    }

    line(a, kGreen, 0, 100);
    line(b, Colors.orangeAccent, 0, 50);
  }

  @override
  bool shouldRepaint(covariant _LinePainter oldDelegate) =>
      oldDelegate.n != n || oldDelegate.a.length != a.length || oldDelegate.b.length != b.length;
}

class _SparkPainter extends CustomPainter {
  final List<double> v;
  final Color color;
  _SparkPainter(this.v, this.color);
  @override
  void paint(Canvas c, Size s) {
    if (v.length < 2) return;
    final mn = v.reduce(math.min);
    final mx = v.reduce(math.max);
    final rng = (mx - mn).abs() < 0.001 ? 1.0 : (mx - mn);
    final path = Path();
    for (var i = 0; i < v.length; i++) {
      final x = s.width * i / (v.length - 1);
      final y = s.height - ((v[i] - mn) / rng) * (s.height - 6) - 3;
      if (i == 0) {
        path.moveTo(x, y);
      } else {
        path.lineTo(x, y);
      }
    }
    c.drawPath(
        path,
        Paint()
          ..color = color
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.6);
  }

  @override
  bool shouldRepaint(covariant _SparkPainter old) => old.v != v || old.color != color;
}

class _RingPainter extends CustomPainter {
  final double value;
  final Color color;
  _RingPainter(this.value, this.color);
  @override
  void paint(Canvas c, Size s) {
    final rect = Rect.fromLTWH(4, 4, s.width - 8, s.height - 8);
    c.drawArc(
        rect,
        -math.pi / 2,
        math.pi * 2,
        false,
        Paint()
          ..color = kLine
          ..style = PaintingStyle.stroke
          ..strokeWidth = 7);
    c.drawArc(
        rect,
        -math.pi / 2,
        math.pi * 2 * value.clamp(0.0, 1.0),
        false,
        Paint()
          ..color = color
          ..style = PaintingStyle.stroke
          ..strokeWidth = 7
          ..strokeCap = StrokeCap.round);
  }

  @override
  bool shouldRepaint(covariant _RingPainter old) => old.value != value || old.color != color;
}

class _DonutPainter extends CustomPainter {
  final List<double> parts;
  final List<Color> colors;
  _DonutPainter(this.parts, this.colors);
  @override
  void paint(Canvas c, Size s) {
    final total = parts.fold<double>(0, (a, b) => a + b);
    final rect = Rect.fromLTWH(8, 8, s.width - 16, s.height - 16);
    if (total <= 0) {
      c.drawArc(
          rect,
          0,
          math.pi * 2,
          false,
          Paint()
            ..color = kLine
            ..style = PaintingStyle.stroke
            ..strokeWidth = 14);
      return;
    }
    var start = -math.pi / 2;
    for (var i = 0; i < parts.length; i++) {
      final sweep = math.pi * 2 * parts[i] / total;
      if (sweep <= 0) continue;
      c.drawArc(
          rect,
          start,
          sweep,
          false,
          Paint()
            ..color = colors[i]
            ..style = PaintingStyle.stroke
            ..strokeWidth = 14);
      start += sweep;
    }
  }

  @override
  bool shouldRepaint(covariant _DonutPainter old) => old.parts != parts;
}
