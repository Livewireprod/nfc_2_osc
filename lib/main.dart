import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:nfc_manager/nfc_manager.dart';
import 'package:osc/osc.dart';
import 'package:shared_preferences/shared_preferences.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final state = AppState();
  await state.initialize();
  runApp(MyApp(state: state));
}

const Color _ink = Color(0xFF102136);
const Color _brand = Color(0xFF1956A8);
const Color _brandSoft = Color(0xFFE9F1FC);
const Color _surface = Color(0xFFF5F7FB);
const Color _success = Color(0xFF177D57);
const Color _warning = Color(0xFFB7791F);

int _triggerIdCounter = 0;

String _generateTriggerId() {
  _triggerIdCounter += 1;
  return 'trigger_${DateTime.now().microsecondsSinceEpoch}_$_triggerIdCounter';
}

class ButtonMapping {
  ButtonMapping({
    String? id,
    required this.label,
    required this.layer,
    required this.column,
    this.tagUid,
    this.clipName,
  }) : id = id ?? _generateTriggerId();

  String id;
  String label;
  int layer;
  int column;
  String? tagUid;
  String? clipName;

  String get displayLabel {
    final liveName = clipName?.trim();
    if (liveName != null && liveName.isNotEmpty) {
      return liveName;
    }
    final manual = label.trim();
    return manual.isEmpty ? 'Trigger' : manual;
  }

  Map<String, dynamic> toJson() => {
    'id': id,
    'label': label,
    'layer': layer,
    'column': column,
    'tagUid': tagUid,
    'clipName': clipName,
  };

  factory ButtonMapping.fromJson(Map<String, dynamic> json) => ButtonMapping(
    id: json['id'] as String?,
    label: (json['label'] as String?) ?? 'Trigger',
    layer: (json['layer'] as num?)?.toInt() ?? 1,
    column: (json['column'] as num?)?.toInt() ?? 1,
    tagUid: json['tagUid'] as String?,
    clipName: json['clipName'] as String?,
  );
}

class AppState extends ChangeNotifier {
  static const _prefsKey = 'nfc_2_osc_state_v3';

  String ip = '192.168.1.100';
  int port = 7000;
  int listenPort = 7001;
  int webPort = 8787;
  bool webServerEnabled = true;
  bool useGlobalTagLearning = false;

  int selectedIndex = 0;
  int? learningIndex;
  bool isLearningGlobalTag = false;

  String? globalTagUid;
  String? lastLearnedUid;
  String? lastScannedUid;
  DateTime? lastTriggeredAt;
  String? lastTriggeredSource;
  String? lastClipSyncAt;

  String statusMessage = 'Ready';
  bool oscListenerHealthy = false;
  bool webServerHealthy = false;
  List<String> localAddresses = const [];

  final List<ButtonMapping> buttons = [
    ButtonMapping(label: 'Trigger 1', layer: 1, column: 1),
  ];

  RawDatagramSocket? _oscListener;
  HttpServer? _webServer;
  Timer? _saveTimer;
  String? _lastUid;
  DateTime _lastScan = DateTime.fromMillisecondsSinceEpoch(0);

  ButtonMapping get selectedButton {
    _ensureButtonList();
    _clampSelectedIndex();
    return buttons[selectedIndex];
  }

  String get remoteUrl => localAddresses.isEmpty
      ? 'Unavailable'
      : remoteUrlFor(localAddresses.first);

  bool get globalTagReady => globalTagUid != null && globalTagUid!.isNotEmpty;

  bool get canRemoveButtons => buttons.length > 1;

  bool get selectedTriggerReady => useGlobalTagLearning
      ? globalTagReady
      : buttonHasActiveNfc(selectedButton);

  String get selectedTriggerReadyTitle =>
      selectedTriggerReady ? 'Ready to scan' : 'Not ready to scan';

  String get selectedTriggerReadyDetail {
    if (useGlobalTagLearning) {
      return globalTagReady
          ? 'Scan the shared NFC tag to fire ${selectedButton.displayLabel}.'
          : 'Learn the shared NFC tag in Settings before scanning.';
    }

    return buttonHasActiveNfc(selectedButton)
        ? 'Scan the assigned NFC tag to fire ${selectedButton.displayLabel}.'
        : 'Assign an NFC tag to this trigger in Settings.';
  }

  bool buttonHasActiveNfc(ButtonMapping button) {
    return useGlobalTagLearning
        ? globalTagReady
        : button.tagUid != null && button.tagUid!.isNotEmpty;
  }

  String remoteUrlFor(String address) {
    final host = address.contains(':') ? '[$address]' : address;
    return 'http://$host:$webPort';
  }

  Future<void> initialize() async {
    await _load();
    await refreshNetworkAddresses(notify: false);
    await startOscListener();
    await startWebServer();
  }

  Future<void> disposeServices() async {
    _saveTimer?.cancel();
    _oscListener?.close();
    await _webServer?.close(force: true);
  }

  void selectButton(int index) {
    _ensureButtonList();
    final clamped = index.clamp(0, buttons.length - 1);
    if (selectedIndex == clamped) {
      return;
    }
    selectedIndex = clamped;
    _scheduleSave();
    notifyListeners();
  }

  void addButton() {
    final nextNumber = buttons.length + 1;
    buttons.add(
      ButtonMapping(label: 'Trigger $nextNumber', layer: 1, column: nextNumber),
    );
    selectedIndex = buttons.length - 1;
    statusMessage = 'Added Trigger $nextNumber.';
    _scheduleSave();
    notifyListeners();
  }

  void removeButton(int index) {
    if (!canRemoveButtons || index < 0 || index >= buttons.length) {
      return;
    }

    final removedLabel = buttons[index].displayLabel;
    buttons.removeAt(index);

    if (learningIndex == index) {
      learningIndex = null;
    } else if (learningIndex != null && learningIndex! > index) {
      learningIndex = learningIndex! - 1;
    }

    if (selectedIndex > index) {
      selectedIndex -= 1;
    }
    _ensureButtonList();
    _clampSelectedIndex();

    statusMessage = 'Removed $removedLabel.';
    _scheduleSave();
    notifyListeners();
  }

  void _ensureButtonList() {
    if (buttons.isEmpty) {
      buttons.add(ButtonMapping(label: 'Trigger 1', layer: 1, column: 1));
    }
  }

  void _clampSelectedIndex() {
    if (selectedIndex < 0) {
      selectedIndex = 0;
      return;
    }
    if (selectedIndex >= buttons.length) {
      selectedIndex = buttons.length - 1;
    }
  }

  void startLearning(int index) {
    if (index < 0 || index >= buttons.length) {
      return;
    }
    if (useGlobalTagLearning) {
      startGlobalLearning();
      return;
    }
    isLearningGlobalTag = false;
    learningIndex = index;
    statusMessage = 'Scan an NFC tag for ${buttons[index].displayLabel}.';
    notifyListeners();
  }

  void startGlobalLearning() {
    learningIndex = null;
    isLearningGlobalTag = true;
    statusMessage = 'Scan the one NFC tag that should work for all triggers.';
    notifyListeners();
  }

  Future<void> setUseGlobalTagLearning(bool enabled) async {
    if (useGlobalTagLearning == enabled) {
      return;
    }
    useGlobalTagLearning = enabled;
    learningIndex = null;
    isLearningGlobalTag = false;
    statusMessage = enabled
        ? (globalTagReady
              ? 'Shared NFC mode enabled.'
              : 'Shared NFC mode enabled. Learn a global tag.')
        : 'Per-trigger NFC mode enabled.';
    _scheduleSave();
    notifyListeners();
  }

  void clearGlobalTag() {
    if (!globalTagReady) {
      return;
    }
    globalTagUid = null;
    isLearningGlobalTag = false;
    statusMessage = 'Cleared the shared NFC tag.';
    _scheduleSave();
    notifyListeners();
  }

  void updateOscTargetHost(String value) {
    final next = value.trim();
    if (next == ip) {
      return;
    }
    ip = next;
    _scheduleSave();
    notifyListeners();
  }

  Future<void> updateOscTargetPort(String value) async {
    final parsed = int.tryParse(value);
    if (parsed == null || parsed == port) {
      return;
    }
    port = parsed;
    _scheduleSave();
    notifyListeners();
  }

  Future<void> updateListenPort(String value) async {
    final parsed = int.tryParse(value);
    if (parsed == null || parsed == listenPort) {
      return;
    }
    listenPort = parsed;
    _scheduleSave();
    notifyListeners();
    await startOscListener();
  }

  Future<void> updateWebPort(String value) async {
    final parsed = int.tryParse(value);
    if (parsed == null || parsed == webPort) {
      return;
    }
    webPort = parsed;
    _scheduleSave();
    notifyListeners();
    await startWebServer();
  }

  Future<void> setWebServerEnabled(bool enabled) async {
    if (enabled == webServerEnabled) {
      return;
    }
    webServerEnabled = enabled;
    _scheduleSave();
    notifyListeners();
    await startWebServer();
  }

  void updateButtonLabel(int index, String value) {
    if (buttons[index].label == value) {
      return;
    }
    buttons[index].label = value;
    _scheduleSave();
    notifyListeners();
  }

  void updateButtonLayer(int index, String value) {
    final parsed = int.tryParse(value);
    if (parsed == null || parsed == buttons[index].layer) {
      return;
    }
    buttons[index].layer = parsed;
    buttons[index].clipName = null;
    _scheduleSave();
    notifyListeners();
  }

  void updateButtonColumn(int index, String value) {
    final parsed = int.tryParse(value);
    if (parsed == null || parsed == buttons[index].column) {
      return;
    }
    buttons[index].column = parsed;
    buttons[index].clipName = null;
    _scheduleSave();
    notifyListeners();
  }

  void clearButtonTag(int index) {
    if (buttons[index].tagUid == null) {
      return;
    }
    buttons[index].tagUid = null;
    if (learningIndex == index) {
      learningIndex = null;
    }
    statusMessage = 'Cleared the NFC tag for ${buttons[index].displayLabel}.';
    _scheduleSave();
    notifyListeners();
  }

  Future<void> handleTagDiscovered(String uid) async {
    final now = DateTime.now();
    if (_lastUid == uid && now.difference(_lastScan).inMilliseconds < 1800) {
      return;
    }

    _lastUid = uid;
    _lastScan = now;
    lastScannedUid = uid;

    if (isLearningGlobalTag) {
      globalTagUid = uid;
      lastLearnedUid = uid;
      isLearningGlobalTag = false;
      statusMessage = 'Bound $uid as the shared NFC tag.';
      _scheduleSave();
      notifyListeners();
      return;
    }

    if (!useGlobalTagLearning && learningIndex != null) {
      final index = learningIndex!;
      buttons[index].tagUid = uid;
      lastLearnedUid = uid;
      learningIndex = null;
      statusMessage = 'Bound $uid to ${buttons[index].displayLabel}.';
      _scheduleSave();
      notifyListeners();
      return;
    }

    if (useGlobalTagLearning) {
      if (!globalTagReady) {
        statusMessage =
            'Shared NFC mode is enabled, but no global tag is learned yet.';
        notifyListeners();
        return;
      }
      if (uid != globalTagUid) {
        statusMessage = 'Scanned tag does not match the shared NFC tag.';
        notifyListeners();
        return;
      }
      await sendButton(selectedIndex, source: 'NFC');
      return;
    }

    final tagMatch = buttons.indexWhere((button) => button.tagUid == uid);
    if (tagMatch >= 0) {
      selectedIndex = tagMatch;
      await sendButton(tagMatch, source: 'NFC');
      return;
    }

    statusMessage = 'This tag is not assigned to any trigger.';
    notifyListeners();
  }

  Future<void> sendSelected({String source = 'Manual'}) async {
    await sendButton(selectedIndex, source: source);
  }

  Future<void> sendButton(int index, {String source = 'Manual'}) async {
    final button = buttons[index];

    try {
      final socket = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
      final destination =
          InternetAddress.tryParse(ip) ??
          (await InternetAddress.lookup(ip)).first;
      final message = OSCMessage(
        '/composition/layers/${button.layer}/clips/${button.column}/connect',
        arguments: [1],
      );

      socket.send(message.toBytes(), destination, port);
      socket.close();

      selectedIndex = index;
      lastTriggeredAt = DateTime.now();
      lastTriggeredSource = source;
      statusMessage =
          '${button.displayLabel} sent to layer ${button.layer}, clip ${button.column}.';
      _scheduleSave();
      notifyListeners();
    } catch (error) {
      statusMessage = 'OSC send failed: $error';
      notifyListeners();
    }
  }

  Future<void> refreshNetworkAddresses({bool notify = true}) async {
    final nextAddresses = <String>{};

    try {
      final interfaces = await NetworkInterface.list(includeLoopback: false);
      for (final network in interfaces) {
        for (final address in network.addresses) {
          final host = address.address;
          if (host.isEmpty || address.isLoopback) {
            continue;
          }
          if (address.type == InternetAddressType.IPv4 &&
              !host.startsWith('169.254.')) {
            nextAddresses.add(host);
          }
          if (address.type == InternetAddressType.IPv6 &&
              !host.toLowerCase().startsWith('fe80:') &&
              !host.contains('%')) {
            nextAddresses.add(host);
          }
        }
      }
    } catch (_) {
      // Leave the address list unchanged if interface enumeration is unavailable.
    }

    final next = nextAddresses.toList()
      ..sort((a, b) {
        final aV4 = !a.contains(':');
        final bV4 = !b.contains(':');
        if (aV4 != bV4) {
          return aV4 ? -1 : 1;
        }
        return a.compareTo(b);
      });

    final changed =
        next.length != localAddresses.length ||
        next.any((address) => !localAddresses.contains(address));
    if (changed) {
      localAddresses = next;
    }

    if (notify) {
      notifyListeners();
    }
  }

  Future<void> startOscListener() async {
    _oscListener?.close();
    oscListenerHealthy = false;

    try {
      final socket = await RawDatagramSocket.bind(
        InternetAddress.anyIPv4,
        listenPort,
      );
      _oscListener = socket;
      oscListenerHealthy = true;

      socket.listen((event) {
        if (event != RawSocketEvent.read) {
          return;
        }

        final packet = socket.receive();
        if (packet == null) {
          return;
        }

        final messages = _decodeIncomingOscMessages(packet.data);
        final updated = messages.any(
          (message) => _applyClipNameUpdate(message.address, message.arguments),
        );
        if (updated) {
          lastClipSyncAt = _formatTime(DateTime.now());
          statusMessage = 'Updated labels from Resolume OSC.';
          _scheduleSave();
          notifyListeners();
        }
      });
    } catch (error) {
      statusMessage = 'OSC listener failed on $listenPort: $error';
    }

    notifyListeners();
  }

  List<OSCMessage> _decodeIncomingOscMessages(List<int> bytes) {
    if (_isOscBundle(bytes)) {
      return _extractMessagesFromBundle(bytes);
    }

    try {
      return [OSCMessage.fromBytes(bytes)];
    } catch (_) {
      return const [];
    }
  }

  bool _isOscBundle(List<int> bytes) {
    const bundleHeader = [35, 98, 117, 110, 100, 108, 101, 0];
    if (bytes.length < bundleHeader.length) {
      return false;
    }

    for (var index = 0; index < bundleHeader.length; index++) {
      if (bytes[index] != bundleHeader[index]) {
        return false;
      }
    }

    return true;
  }

  List<OSCMessage> _extractMessagesFromBundle(List<int> bytes) {
    if (bytes.length < 16) {
      return const [];
    }

    final data = ByteData.sublistView(Uint8List.fromList(bytes));
    final messages = <OSCMessage>[];
    var offset = 16;

    while (offset + 4 <= bytes.length) {
      final elementSize = data.getInt32(offset, Endian.big);
      offset += 4;

      if (elementSize <= 0 || offset + elementSize > bytes.length) {
        break;
      }

      messages.addAll(
        _decodeIncomingOscMessages(bytes.sublist(offset, offset + elementSize)),
      );
      offset += elementSize;
    }

    return messages;
  }

  bool _applyClipNameUpdate(String address, List<Object> arguments) {
    final target = _extractClipTargetFromAddress(address);
    final clipName = _extractClipName(arguments);
    if (target == null || clipName == null) {
      return false;
    }

    var matched = false;
    for (final button in buttons) {
      if (button.layer == target.$1 && button.column == target.$2) {
        button.clipName = clipName;
        matched = true;
      }
    }
    return matched;
  }

  (int, int)? _extractClipTargetFromAddress(String address) {
    final normalized = address.toLowerCase();
    final isNameEvent =
        normalized.endsWith('/name') ||
        normalized.contains('/name/') ||
        normalized.endsWith('/clipname') ||
        normalized.contains('/clipname/');
    if (!isNameEvent) {
      return null;
    }

    final patterns = [
      RegExp(r'/layers/(\d+)/clips/(\d+)(?:/|$)'),
      RegExp(r'/layer(\d+)/clip(\d+)(?:/|$)'),
    ];

    for (final pattern in patterns) {
      final match = pattern.firstMatch(normalized);
      if (match == null) {
        continue;
      }
      final layer = int.tryParse(match.group(1) ?? '');
      final clip = int.tryParse(match.group(2) ?? '');
      if (layer != null && clip != null) {
        return (layer, clip);
      }
    }

    return null;
  }

  String? _extractClipName(List<Object> arguments) {
    for (final argument in arguments) {
      if (argument is String) {
        final trimmed = argument.trim();
        if (trimmed.isNotEmpty) {
          return trimmed;
        }
      }
    }
    return null;
  }

  Future<void> startWebServer() async {
    await _webServer?.close(force: true);
    webServerHealthy = false;

    if (!webServerEnabled) {
      statusMessage = 'Remote web control disabled.';
      notifyListeners();
      return;
    }

    try {
      final server = await HttpServer.bind(InternetAddress.anyIPv4, webPort);
      _webServer = server;
      webServerHealthy = true;
      await refreshNetworkAddresses(notify: false);

      server.listen((request) async {
        await _handleHttpRequest(request);
      });
    } catch (error) {
      statusMessage = 'Web server failed on $webPort: $error';
    }

    notifyListeners();
  }

  Future<void> _handleHttpRequest(HttpRequest request) async {
    request.response.headers
      ..set('Access-Control-Allow-Origin', '*')
      ..set('Access-Control-Allow-Methods', 'GET,POST,OPTIONS')
      ..set('Access-Control-Allow-Headers', 'Content-Type');

    if (request.method == 'OPTIONS') {
      request.response.statusCode = HttpStatus.noContent;
      await request.response.close();
      return;
    }

    final path = request.uri.path;
    final segments = request.uri.pathSegments;

    if (path == '/' || path == '/index.html') {
      request.response.headers.contentType = ContentType.html;
      request.response.write(_remoteHtml());
      await request.response.close();
      return;
    }

    if (path == '/api/state') {
      request.response.headers.contentType = ContentType.json;
      request.response.write(jsonEncode(toRemoteJson()));
      await request.response.close();
      return;
    }

    if (segments.length == 3 &&
        segments[0] == 'api' &&
        segments[1] == 'trigger' &&
        request.method == 'POST') {
      final index = int.tryParse(segments[2]);
      if (index != null && index >= 0 && index < buttons.length) {
        await sendButton(index, source: 'Web');
        request.response.statusCode = HttpStatus.noContent;
        await request.response.close();
        return;
      }
    }

    request.response.statusCode = HttpStatus.notFound;
    request.response.write('Not found');
    await request.response.close();
  }

  Map<String, dynamic> toRemoteJson() => {
    'title': 'NFC_2_OSC Remote',
    'statusMessage': statusMessage,
    'remoteUrls': [for (final address in localAddresses) remoteUrlFor(address)],
    'lastTriggeredAt': lastTriggeredAt?.toIso8601String(),
    'lastTriggeredSource': lastTriggeredSource,
    'buttons': [
      for (var index = 0; index < buttons.length; index++)
        {
          'index': index,
          'label': buttons[index].displayLabel,
          'fallbackLabel': buttons[index].label,
          'layer': buttons[index].layer,
          'column': buttons[index].column,
          'selected': index == selectedIndex,
        },
    ],
  };

  String _remoteHtml() => '''
<!doctype html>
<html lang="en">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width,initial-scale=1">
  <title>NFC_2_OSC Remote</title>
  <style>
    :root{color-scheme:light;font-family:"Segoe UI",Arial,sans-serif;}
    body{margin:0;background:#eef3f8;color:#102136;}
    .shell{max-width:980px;margin:0 auto;padding:24px;}
    .hero{background:linear-gradient(135deg,#102136,#1956a8);color:#fff;border-radius:22px;padding:24px;box-shadow:0 18px 48px rgba(16,33,54,.18);}
    .status{margin-top:12px;color:#dce8fb;font-size:14px}
    .grid{display:grid;grid-template-columns:repeat(auto-fit,minmax(180px,1fr));gap:14px;margin-top:22px}
    button{width:100%;border:0;border-radius:18px;background:#fff;color:#102136;padding:18px;text-align:left;box-shadow:0 10px 24px rgba(16,33,54,.08);cursor:pointer}
    button strong{display:block;font-size:18px;line-height:1.2;margin-bottom:6px}
    button span{display:block;color:#526173;font-size:13px}
    .selected{outline:3px solid #1956a8}
  </style>
</head>
<body>
  <div class="shell">
    <div class="hero">
      <h1 style="margin:0;font-size:28px">NFC_2_OSC Remote</h1>
      <p style="margin:10px 0 0;max-width:46ch">Backup browser control for Resolume triggers. Keep this page open on any device on the same network.</p>
      <div class="status" id="status">Loading...</div>
    </div>
    <div class="grid" id="grid"></div>
  </div>
  <script>
    async function loadState() {
      const response = await fetch('/api/state', {cache: 'no-store'});
      const data = await response.json();
      document.getElementById('status').textContent = data.statusMessage || 'Ready';
      const grid = document.getElementById('grid');
      grid.innerHTML = '';
      data.buttons.forEach((button) => {
        const el = document.createElement('button');
        if (button.selected) el.classList.add('selected');
        el.innerHTML = '<strong>' + button.label + '</strong><span>Layer ' + button.layer + ' | Clip ' + button.column + '</span>';
        el.onclick = async () => {
          await fetch('/api/trigger/' + button.index, {method: 'POST'});
          loadState();
        };
        grid.appendChild(el);
      });
    }
    loadState();
    setInterval(loadState, 2000);
  </script>
</body>
</html>
''';

  Future<void> _load() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_prefsKey);
    if (raw == null || raw.isEmpty) {
      _ensureButtonList();
      _clampSelectedIndex();
      return;
    }

    final json = jsonDecode(raw) as Map<String, dynamic>;
    ip = (json['ip'] as String?) ?? ip;
    port = (json['port'] as num?)?.toInt() ?? port;
    listenPort = (json['listenPort'] as num?)?.toInt() ?? listenPort;
    webPort = (json['webPort'] as num?)?.toInt() ?? webPort;
    webServerEnabled = (json['webServerEnabled'] as bool?) ?? webServerEnabled;
    useGlobalTagLearning =
        (json['useGlobalTagLearning'] as bool?) ?? useGlobalTagLearning;
    globalTagUid = json['globalTagUid'] as String?;

    final savedButtons = json['buttons'];
    buttons.clear();
    if (savedButtons is List) {
      final decoded = savedButtons
          .map((item) => ButtonMapping.fromJson(item as Map<String, dynamic>))
          .toList();
      buttons.addAll(decoded);
    }

    _ensureButtonList();

    final restoredSelected =
        (json['selectedIndex'] as num?)?.toInt() ?? selectedIndex;
    selectedIndex = restoredSelected;
    _clampSelectedIndex();
  }

  void _scheduleSave() {
    _saveTimer?.cancel();
    _saveTimer = Timer(const Duration(milliseconds: 250), _save);
  }

  Future<void> _save() async {
    final prefs = await SharedPreferences.getInstance();
    final payload = jsonEncode({
      'ip': ip,
      'port': port,
      'listenPort': listenPort,
      'webPort': webPort,
      'webServerEnabled': webServerEnabled,
      'useGlobalTagLearning': useGlobalTagLearning,
      'globalTagUid': globalTagUid,
      'selectedIndex': selectedIndex,
      'buttons': buttons.map((button) => button.toJson()).toList(),
    });
    await prefs.setString(_prefsKey, payload);
  }

  String _formatTime(DateTime time) {
    final hour = time.hour.toString().padLeft(2, '0');
    final minute = time.minute.toString().padLeft(2, '0');
    final second = time.second.toString().padLeft(2, '0');
    return '$hour:$minute:$second';
  }
}

class MyApp extends StatelessWidget {
  const MyApp({super.key, required this.state});

  final AppState state;

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      title: 'NFC_2_OSC',
      theme: ThemeData(
        useMaterial3: true,
        colorScheme: ColorScheme.fromSeed(seedColor: _brand).copyWith(
          primary: _brand,
          secondary: const Color(0xFF3D7FE0),
          surface: Colors.white,
        ),
        scaffoldBackgroundColor: _surface,
        fontFamily: 'Segoe UI',
        appBarTheme: const AppBarTheme(
          backgroundColor: _surface,
          foregroundColor: _ink,
          centerTitle: false,
        ),
        cardTheme: CardThemeData(
          color: Colors.white,
          elevation: 0,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(24),
            side: const BorderSide(color: Color(0xFFD6DFEC)),
          ),
        ),
        inputDecorationTheme: InputDecorationTheme(
          filled: true,
          fillColor: Colors.white,
          border: OutlineInputBorder(
            borderRadius: BorderRadius.circular(16),
            borderSide: const BorderSide(color: Color(0xFFD6DFEC)),
          ),
          enabledBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(16),
            borderSide: const BorderSide(color: Color(0xFFD6DFEC)),
          ),
          focusedBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(16),
            borderSide: const BorderSide(color: _brand, width: 1.5),
          ),
        ),
      ),
      home: AppShell(state: state),
    );
  }
}

enum _SecretCorner { bottomRight, topRight, topLeft, bottomLeft }

class AppShell extends StatefulWidget {
  const AppShell({super.key, required this.state});

  final AppState state;

  @override
  State<AppShell> createState() => _AppShellState();
}

class _AppShellState extends State<AppShell> with WidgetsBindingObserver {
  static const _deviceControlChannel = MethodChannel(
    'nfc_2_osc/device_control',
  );
  static const _secretSequence = [
    _SecretCorner.bottomRight,
    _SecretCorner.topRight,
    _SecretCorner.topLeft,
    _SecretCorner.bottomLeft,
  ];
  static const _secretWindow = Duration(seconds: 2);

  late final TextEditingController _ipController;
  late final TextEditingController _portController;
  late final TextEditingController _listenPortController;
  late final TextEditingController _webPortController;
  late final FocusNode _ipFocusNode;
  late final FocusNode _portFocusNode;
  late final FocusNode _listenPortFocusNode;
  late final FocusNode _webPortFocusNode;
  final Map<String, TextEditingController> _labelControllers = {};
  final Map<String, TextEditingController> _layerControllers = {};
  final Map<String, TextEditingController> _columnControllers = {};

  bool _settingsVisible = false;
  int _secretProgress = 0;
  DateTime? _secretStartedAt;
  bool _clientLockActive = false;
  bool _clientLockBusy = false;
  String _clientLockMessage =
      'Pin the app to keep the client on this control screen.';

  AppState get state => widget.state;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    state.addListener(_handleStateChanged);

    _ipController = TextEditingController(text: state.ip);
    _portController = TextEditingController(text: state.port.toString());
    _listenPortController = TextEditingController(
      text: state.listenPort.toString(),
    );
    _webPortController = TextEditingController(text: state.webPort.toString());
    _ipFocusNode = FocusNode();
    _portFocusNode = FocusNode();
    _listenPortFocusNode = FocusNode();
    _webPortFocusNode = FocusNode();
    _syncTriggerEditorControllers();

    WidgetsBinding.instance.addPostFrameCallback((_) {
      unawaited(_startNfcSession());
      unawaited(_refreshClientLockState());
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    state.removeListener(_handleStateChanged);
    _ipController.dispose();
    _portController.dispose();
    _listenPortController.dispose();
    _webPortController.dispose();
    _ipFocusNode.dispose();
    _portFocusNode.dispose();
    _listenPortFocusNode.dispose();
    _webPortFocusNode.dispose();
    for (final controller in [
      ..._labelControllers.values,
      ..._layerControllers.values,
      ..._columnControllers.values,
    ]) {
      controller.dispose();
    }
    unawaited(NfcManager.instance.stopSession());
    unawaited(state.disposeServices());
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState lifecycleState) {
    if (lifecycleState == AppLifecycleState.resumed) {
      unawaited(state.refreshNetworkAddresses());
      unawaited(_refreshClientLockState());
    }
  }

  void _handleStateChanged() {
    _syncStaticControllers();
    _syncTriggerEditorControllers();
    if (mounted) {
      setState(() {});
    }
  }

  void _syncStaticControllers() {
    _restoreControllerIfIdle(_ipController, _ipFocusNode, state.ip);
    _restoreControllerIfIdle(
      _portController,
      _portFocusNode,
      state.port.toString(),
    );
    _restoreControllerIfIdle(
      _listenPortController,
      _listenPortFocusNode,
      state.listenPort.toString(),
    );
    _restoreControllerIfIdle(
      _webPortController,
      _webPortFocusNode,
      state.webPort.toString(),
    );
  }

  void _syncTriggerEditorControllers() {
    final buttonsById = {for (final button in state.buttons) button.id: button};
    final activeIds = buttonsById.keys.toSet();

    _syncControllerMap(
      _labelControllers,
      buttonsById,
      activeIds,
      (button) => button.label,
    );
    _syncControllerMap(
      _layerControllers,
      buttonsById,
      activeIds,
      (button) => button.layer.toString(),
    );
    _syncControllerMap(
      _columnControllers,
      buttonsById,
      activeIds,
      (button) => button.column.toString(),
    );
  }

  void _syncControllerMap(
    Map<String, TextEditingController> controllers,
    Map<String, ButtonMapping> buttonsById,
    Set<String> activeIds,
    String Function(ButtonMapping button) initialValueFor,
  ) {
    for (final entry in controllers.entries.toList()) {
      if (!activeIds.contains(entry.key)) {
        entry.value.dispose();
        controllers.remove(entry.key);
      }
    }

    for (final id in activeIds) {
      controllers.putIfAbsent(
        id,
        () => TextEditingController(text: initialValueFor(buttonsById[id]!)),
      );
    }
  }

  TextEditingController _labelControllerFor(ButtonMapping button) =>
      _labelControllers[button.id]!;

  TextEditingController _layerControllerFor(ButtonMapping button) =>
      _layerControllers[button.id]!;

  TextEditingController _columnControllerFor(ButtonMapping button) =>
      _columnControllers[button.id]!;

  Future<void> _startNfcSession() async {
    final messenger = ScaffoldMessenger.of(context);

    if (!await NfcManager.instance.isAvailable()) {
      state.statusMessage = 'NFC is not available on this device.';
      if (mounted) {
        setState(() {});
      }
      return;
    }

    NfcManager.instance.startSession(
      onDiscovered: (tag) async {
        final identifier =
            (tag.data['nfca']?['identifier'] as List?) ??
            (tag.data['mifareultralight']?['identifier'] as List?) ??
            (tag.data['ndef']?['identifier'] as List?);
        if (identifier == null) {
          return;
        }

        final uid = identifier
            .cast<int>()
            .map((value) => value.toRadixString(16).padLeft(2, '0'))
            .join(':')
            .toUpperCase();

        await state.handleTagDiscovered(uid);
        if (!mounted) {
          return;
        }

        HapticFeedback.selectionClick();
        messenger
          ..hideCurrentSnackBar()
          ..showSnackBar(
            SnackBar(
              behavior: SnackBarBehavior.floating,
              content: Text('NFC tag $uid processed.'),
            ),
          );
      },
    );
  }

  Future<void> _commitOscPort() async {
    await state.updateOscTargetPort(_portController.text);
    _restoreController(_portController, state.port.toString());
  }

  Future<void> _commitListenPort() async {
    await state.updateListenPort(_listenPortController.text);
    _restoreController(_listenPortController, state.listenPort.toString());
  }

  Future<void> _commitWebPort() async {
    await state.updateWebPort(_webPortController.text);
    _restoreController(_webPortController, state.webPort.toString());
  }

  void _commitButtonLayer(int index, ButtonMapping button) {
    final controller = _layerControllerFor(button);
    state.updateButtonLayer(index, controller.text);
    _restoreController(controller, state.buttons[index].layer.toString());
  }

  void _commitButtonColumn(int index, ButtonMapping button) {
    final controller = _columnControllerFor(button);
    state.updateButtonColumn(index, controller.text);
    _restoreController(controller, state.buttons[index].column.toString());
  }

  void _restoreController(TextEditingController controller, String value) {
    if (controller.text == value) {
      return;
    }
    controller.value = TextEditingValue(
      text: value,
      selection: TextSelection.collapsed(offset: value.length),
    );
  }

  void _restoreControllerIfIdle(
    TextEditingController controller,
    FocusNode focusNode,
    String value,
  ) {
    if (focusNode.hasFocus) {
      return;
    }
    _restoreController(controller, value);
  }

  Future<void> _refreshClientLockState() async {
    try {
      final response = await _deviceControlChannel
          .invokeMapMethod<Object?, Object?>('getClientLockState');
      if (!mounted) {
        return;
      }

      final active = response?['isLocked'] == true;
      setState(() {
        _clientLockActive = active;
        _clientLockMessage = active
            ? 'Client lock is active. The app is pinned to the screen.'
            : 'Pin the app to keep the client on this control screen.';
      });
      await _applySystemUiMode();
    } catch (_) {
      if (!mounted) {
        return;
      }

      setState(() {
        _clientLockActive = false;
        _clientLockMessage =
            'Client lock is unavailable on this device right now.';
      });
      await _applySystemUiMode();
    }
  }

  Future<void> _setClientLockEnabled(bool enabled) async {
    if (_clientLockBusy) {
      return;
    }

    setState(() => _clientLockBusy = true);

    try {
      final method = enabled ? 'enableClientLock' : 'disableClientLock';
      final response = await _deviceControlChannel
          .invokeMapMethod<Object?, Object?>(method);
      if (!mounted) {
        return;
      }

      final active = response?['isLocked'] == true;
      setState(() {
        _clientLockActive = active;
        _clientLockMessage = enabled
            ? (active
                  ? 'Client lock is active. The app is pinned to the screen.'
                  : 'Android may ask you to confirm screen pinning on the device.')
            : 'Client lock is off. The app can be left normally again.';
      });
      await _applySystemUiMode();
    } catch (error) {
      if (!mounted) {
        return;
      }

      setState(() {
        _clientLockMessage = 'Unable to change client lock: $error';
      });
    } finally {
      if (mounted) {
        setState(() => _clientLockBusy = false);
      }
    }
  }

  Future<void> _applySystemUiMode() {
    return SystemChrome.setEnabledSystemUIMode(
      _clientLockActive
          ? SystemUiMode.immersiveSticky
          : SystemUiMode.edgeToEdge,
    );
  }

  void _setSettingsVisible(bool visible) {
    if (_settingsVisible == visible) {
      return;
    }
    setState(() => _settingsVisible = visible);
  }

  void _resetSecretSequence() {
    _secretProgress = 0;
    _secretStartedAt = null;
  }

  void _handleSecretTap(_SecretCorner corner) {
    final now = DateTime.now();

    if (_secretStartedAt != null &&
        now.difference(_secretStartedAt!) > _secretWindow) {
      _resetSecretSequence();
    }

    final expectedCorner = _secretSequence[_secretProgress];
    if (corner == expectedCorner) {
      _secretStartedAt ??= now;
      _secretProgress += 1;

      if (_secretProgress == _secretSequence.length) {
        _resetSecretSequence();
        HapticFeedback.mediumImpact();
        _setSettingsVisible(true);
      } else {
        HapticFeedback.selectionClick();
      }
      return;
    }

    if (corner == _secretSequence.first) {
      _secretStartedAt = now;
      _secretProgress = 1;
      HapticFeedback.selectionClick();
      return;
    }

    _resetSecretSequence();
  }

  void _handleScreenPointerDown(PointerDownEvent event) {
    if (_settingsVisible) {
      return;
    }

    final size = MediaQuery.sizeOf(context);
    final edgeSize = math.max(96.0, math.min(size.shortestSide * 0.22, 144.0));
    final position = event.localPosition;

    _SecretCorner? corner;
    if (position.dx >= size.width - edgeSize &&
        position.dy >= size.height - edgeSize) {
      corner = _SecretCorner.bottomRight;
    } else if (position.dx >= size.width - edgeSize &&
        position.dy <= edgeSize) {
      corner = _SecretCorner.topRight;
    } else if (position.dx <= edgeSize && position.dy <= edgeSize) {
      corner = _SecretCorner.topLeft;
    } else if (position.dx <= edgeSize &&
        position.dy >= size.height - edgeSize) {
      corner = _SecretCorner.bottomLeft;
    }

    if (corner != null) {
      _handleSecretTap(corner);
    }
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: !_settingsVisible,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && _settingsVisible) {
          _setSettingsVisible(false);
        }
      },
      child: Scaffold(
        body: Stack(
          children: [
            Positioned.fill(
              child: DecoratedBox(
                decoration: const BoxDecoration(
                  gradient: LinearGradient(
                    colors: [Color(0xFFF8FAFE), _surface],
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                  ),
                ),
              ),
            ),
            SafeArea(child: _buildControlPage()),
            if (!_settingsVisible) ...[
              Positioned.fill(
                child: Listener(
                  behavior: HitTestBehavior.translucent,
                  onPointerDown: _handleScreenPointerDown,
                  child: const SizedBox.expand(),
                ),
              ),
            ],
            Positioned.fill(
              child: IgnorePointer(
                ignoring: !_settingsVisible,
                child: AnimatedSlide(
                  offset: _settingsVisible
                      ? Offset.zero
                      : const Offset(0, 1.05),
                  duration: const Duration(milliseconds: 280),
                  curve: Curves.easeOutCubic,
                  child: _buildSettingsOverlay(),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildControlPage() {
    final button = state.selectedButton;
    return LayoutBuilder(
      builder: (context, constraints) {
        final horizontalPadding = constraints.maxWidth >= 720 ? 28.0 : 18.0;
        final verticalPadding = constraints.maxHeight < 720 ? 14.0 : 20.0;
        final compact = constraints.maxHeight < 760;
        final contentHeight = math.max(
          0.0,
          constraints.maxHeight - (verticalPadding * 2),
        );

        return Padding(
          padding: EdgeInsets.fromLTRB(
            horizontalPadding,
            verticalPadding,
            horizontalPadding,
            verticalPadding,
          ),
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 720),
              child: SizedBox(
                height: contentHeight,
                child: _buildPrimaryControlCard(button, compact: compact),
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _buildPrimaryControlCard(
    ButtonMapping button, {
    required bool compact,
  }) {
    final cardRadius = BorderRadius.circular(compact ? 28 : 32);
    final panelRadius = BorderRadius.circular(compact ? 20 : 24);
    final iconPanelRadius = BorderRadius.circular(compact ? 18 : 20);
    final ready = state.selectedTriggerReady;
    final statusGradient = ready
        ? const [Color(0xFF177D57), Color(0xFF25A778)]
        : const [Color(0xFFCE8A27), Color(0xFFAA6316)];
    final statusDetail = ready
        ? 'Scan the programmed tag to fire this clip.'
        : 'Finish setup in Settings before scanning.';

    return DecoratedBox(
      decoration: BoxDecoration(
        borderRadius: cardRadius,
        boxShadow: [
          BoxShadow(
            color: _ink.withValues(alpha: 0.16),
            blurRadius: 30,
            offset: const Offset(0, 16),
          ),
        ],
      ),
      child: ClipRRect(
        borderRadius: cardRadius,
        child: Container(
          height: double.infinity,
          decoration: BoxDecoration(
            borderRadius: cardRadius,
            gradient: const LinearGradient(
              colors: [Color(0xFF0F2239), Color(0xFF16406F), Color(0xFF1F5EA7)],
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
            ),
            border: Border.all(color: Colors.white.withValues(alpha: 0.12)),
          ),
          child: Stack(
            children: [
              Positioned(
                top: 0,
                left: 0,
                right: 0,
                child: Container(
                  height: 1,
                  color: Colors.white.withValues(alpha: 0.14),
                ),
              ),
              Padding(
                padding: EdgeInsets.all(compact ? 18 : 22),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.center,
                      children: [
                        Container(
                          height: compact ? 50 : 58,
                          width: compact ? 50 : 58,
                          decoration: BoxDecoration(
                            color: Colors.white.withValues(alpha: 0.12),
                            borderRadius: iconPanelRadius,
                            border: Border.all(
                              color: Colors.white.withValues(alpha: 0.14),
                            ),
                          ),
                          child: const Icon(
                            Icons.radio_button_checked_rounded,
                            color: Colors.white,
                          ),
                        ),
                        const SizedBox(width: 14),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                'Selected Clip',
                                style: TextStyle(
                                  color: Colors.white.withValues(alpha: 0.76),
                                  fontSize: compact ? 11 : 12,
                                  fontWeight: FontWeight.w700,
                                  letterSpacing: 0.9,
                                ),
                              ),
                              SizedBox(height: compact ? 4 : 6),
                              AnimatedSwitcher(
                                duration: const Duration(milliseconds: 240),
                                switchInCurve: Curves.easeOutCubic,
                                switchOutCurve: Curves.easeInCubic,
                                transitionBuilder: (child, animation) {
                                  final slide = Tween<Offset>(
                                    begin: const Offset(0.0, 0.10),
                                    end: Offset.zero,
                                  ).animate(animation);
                                  return FadeTransition(
                                    opacity: animation,
                                    child: SlideTransition(
                                      position: slide,
                                      child: child,
                                    ),
                                  );
                                },
                                child: Text(
                                  button.displayLabel,
                                  key: ValueKey(button.displayLabel),
                                  maxLines: 2,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    color: Colors.white,
                                    fontSize: compact ? 25 : 31,
                                    fontWeight: FontWeight.w800,
                                    height: 1.02,
                                    letterSpacing: -0.7,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                    SizedBox(height: compact ? 18 : 22),
                    Container(
                      padding: const EdgeInsets.fromLTRB(14, 12, 14, 10),
                      decoration: BoxDecoration(
                        color: Colors.white.withValues(alpha: 0.08),
                        borderRadius: panelRadius,
                        border: Border.all(
                          color: Colors.white.withValues(alpha: 0.14),
                        ),
                      ),
                      child: DropdownButtonFormField<int>(
                        initialValue: state.selectedIndex,
                        isExpanded: true,
                        dropdownColor: Colors.white,
                        style: TextStyle(
                          color: Colors.white.withValues(alpha: 0.94),
                          fontSize: compact ? 16 : 17,
                          fontWeight: FontWeight.w700,
                        ),
                        iconEnabledColor: Colors.white,
                        selectedItemBuilder: (context) {
                          return [
                            for (final mappedButton in state.buttons)
                              Align(
                                alignment: Alignment.centerLeft,
                                child: Text(
                                  mappedButton.displayLabel,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    color: Colors.white.withValues(alpha: 0.96),
                                    fontWeight: FontWeight.w700,
                                  ),
                                ),
                              ),
                          ];
                        },
                        decoration: InputDecoration(
                          labelText: 'Trigger',
                          labelStyle: TextStyle(
                            color: Colors.white.withValues(alpha: 0.74),
                            fontWeight: FontWeight.w600,
                          ),
                          prefixIcon: Icon(
                            Icons.playlist_play_rounded,
                            color: Colors.white.withValues(alpha: 0.78),
                          ),
                          filled: false,
                          contentPadding: EdgeInsets.symmetric(
                            horizontal: compact ? 10 : 12,
                            vertical: compact ? 14 : 16,
                          ),
                          enabledBorder: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(18),
                            borderSide: BorderSide(
                              color: Colors.white.withValues(alpha: 0.16),
                            ),
                          ),
                          focusedBorder: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(18),
                            borderSide: BorderSide(
                              color: Colors.white.withValues(alpha: 0.38),
                              width: 1.4,
                            ),
                          ),
                        ),
                        items: [
                          for (
                            var index = 0;
                            index < state.buttons.length;
                            index++
                          )
                            DropdownMenuItem(
                              value: index,
                              child: Text(
                                state.buttons[index].displayLabel,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  color: _ink,
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                            ),
                        ],
                        onChanged: (value) {
                          if (value != null) {
                            state.selectButton(value);
                          }
                        },
                      ),
                    ),
                    SizedBox(height: compact ? 14 : 18),
                    AnimatedContainer(
                      duration: const Duration(milliseconds: 220),
                      curve: Curves.easeOutCubic,
                      padding: EdgeInsets.all(compact ? 14 : 16),
                      decoration: BoxDecoration(
                        borderRadius: panelRadius,
                        gradient: LinearGradient(
                          colors: statusGradient,
                          begin: Alignment.topLeft,
                          end: Alignment.bottomRight,
                        ),
                        boxShadow: [
                          BoxShadow(
                            color: statusGradient.first.withValues(alpha: 0.28),
                            blurRadius: 20,
                            offset: const Offset(0, 10),
                          ),
                        ],
                      ),
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Container(
                            height: compact ? 38 : 42,
                            width: compact ? 38 : 42,
                            decoration: BoxDecoration(
                              color: Colors.white.withValues(alpha: 0.18),
                              shape: BoxShape.circle,
                            ),
                            child: Icon(
                              ready
                                  ? Icons.verified_rounded
                                  : Icons.priority_high_rounded,
                              color: Colors.white,
                              size: compact ? 20 : 22,
                            ),
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  state.selectedTriggerReadyTitle,
                                  style: TextStyle(
                                    color: Colors.white,
                                    fontWeight: FontWeight.w800,
                                    fontSize: compact ? 15 : 17,
                                  ),
                                ),
                                const SizedBox(height: 4),
                                Text(
                                  statusDetail,
                                  style: TextStyle(
                                    color: Colors.white.withValues(alpha: 0.92),
                                    height: 1.35,
                                    fontSize: compact ? 13 : 14,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                    const Spacer(),
                    SizedBox(height: compact ? 14 : 16),
                    DecoratedBox(
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(20),
                        boxShadow: [
                          BoxShadow(
                            color: Colors.black.withValues(alpha: 0.14),
                            blurRadius: 16,
                            offset: const Offset(0, 6),
                          ),
                        ],
                      ),
                      child: FilledButton.icon(
                        style: FilledButton.styleFrom(
                          backgroundColor: Colors.white,
                          foregroundColor: _ink,
                          minimumSize: Size.fromHeight(compact ? 58 : 64),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(20),
                          ),
                        ),
                        onPressed: () => state.sendSelected(source: 'Panic'),
                        icon: const Icon(Icons.bolt_rounded),
                        label: const Text(
                          'Trigger Now',
                          style: TextStyle(
                            fontSize: 18,
                            fontWeight: FontWeight.w800,
                          ),
                        ),
                      ),
                    ),
                    SizedBox(height: compact ? 6 : 8),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildSettingsOverlay() {
    return Material(
      color: _surface,
      child: SafeArea(
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(18, 16, 18, 12),
              child: Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Text(
                          'Settings',
                          style: TextStyle(
                            color: _ink,
                            fontSize: 26,
                            fontWeight: FontWeight.w800,
                            letterSpacing: -0.4,
                          ),
                        ),
                        const SizedBox(height: 4),
                        Text(
                          'System configuration, trigger setup, NFC learning, and backup web control.',
                          style: Theme.of(context).textTheme.bodyMedium
                              ?.copyWith(color: const Color(0xFF526173)),
                        ),
                      ],
                    ),
                  ),
                  IconButton.filledTonal(
                    onPressed: () => _setSettingsVisible(false),
                    icon: const Icon(Icons.close_rounded),
                  ),
                ],
              ),
            ),
            const Divider(height: 1),
            Expanded(child: _buildSettingsPage()),
          ],
        ),
      ),
    );
  }

  Widget _buildSettingsPage() {
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 16, 16, 28),
      children: [
        _buildSystemStatusCard(),
        const SizedBox(height: 16),
        _buildClientLockCard(),
        const SizedBox(height: 16),
        _buildNetworkCard(),
        const SizedBox(height: 16),
        _buildNfcModeCard(),
        const SizedBox(height: 16),
        _buildTriggersCard(),
      ],
    );
  }

  Widget _buildSystemStatusCard() {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(18),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const _SectionHeading(
              title: 'System Status',
              subtitle:
                  'Current health and recent activity for OSC, live clip naming, NFC, and the remote browser backup.',
            ),
            const SizedBox(height: 16),
            Wrap(
              spacing: 10,
              runSpacing: 10,
              children: [
                _StatusChip(
                  label: state.oscListenerHealthy
                      ? 'OSC listener live'
                      : 'OSC listener offline',
                  color: state.oscListenerHealthy ? _success : _warning,
                ),
                _StatusChip(
                  label: state.webServerHealthy
                      ? 'Web backup online'
                      : 'Web backup unavailable',
                  color: state.webServerHealthy ? _success : _warning,
                ),
                _StatusChip(
                  label: state.useGlobalTagLearning
                      ? 'Shared NFC mode'
                      : 'Per-trigger NFC mode',
                  color: _brandSoft,
                  textColor: _ink,
                ),
              ],
            ),
            _InfoRow(label: 'Current message', value: state.statusMessage),
            _InfoRow(
              label: 'Selected trigger readiness',
              value:
                  '${state.selectedTriggerReadyTitle} | ${state.selectedTriggerReadyDetail}',
            ),
            _InfoRow(
              label: 'Last trigger',
              value: state.lastTriggeredAt == null
                  ? 'No trigger yet'
                  : '${state.lastTriggeredSource ?? 'Unknown'} at ${_formatDateTime(state.lastTriggeredAt!)}',
            ),
            _InfoRow(
              label: 'Last scanned tag',
              value: state.lastScannedUid ?? 'None',
            ),
            _InfoRow(
              label: 'Last learned tag',
              value: state.lastLearnedUid ?? 'None',
            ),
            _InfoRow(
              label: 'Last clip-name sync',
              value: state.lastClipSyncAt ?? 'Waiting for Resolume OSC',
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildClientLockCard() {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(18),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const _SectionHeading(
              title: 'Client Lock',
              subtitle:
                  'Pins the app to the screen so the client cannot leave this control surface by mistake.',
            ),
            const SizedBox(height: 16),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(16),
              decoration: BoxDecoration(
                color: _clientLockActive
                    ? const Color(0xFFE8F5EF)
                    : const Color(0xFFF6F8FB),
                borderRadius: BorderRadius.circular(20),
                border: Border.all(
                  color: _clientLockActive
                      ? const Color(0xFFB6E3D0)
                      : const Color(0xFFD6DFEC),
                ),
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Icon(
                    _clientLockActive
                        ? Icons.lock_rounded
                        : Icons.lock_open_rounded,
                    color: _clientLockActive ? _success : _ink,
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          _clientLockActive
                              ? 'Client lock is enabled'
                              : 'Client lock is disabled',
                          style: TextStyle(
                            color: _clientLockActive ? _success : _ink,
                            fontWeight: FontWeight.w800,
                          ),
                        ),
                        const SizedBox(height: 4),
                        Text(
                          _clientLockMessage,
                          style: const TextStyle(
                            color: Color(0xFF526173),
                            height: 1.45,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 14),
            Row(
              children: [
                Expanded(
                  child: FilledButton.icon(
                    onPressed: _clientLockActive || _clientLockBusy
                        ? null
                        : () => _setClientLockEnabled(true),
                    icon: const Icon(Icons.lock_rounded),
                    label: Text(
                      _clientLockBusy ? 'Working...' : 'Enable Client Lock',
                    ),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: OutlinedButton.icon(
                    onPressed: !_clientLockActive || _clientLockBusy
                        ? null
                        : () => _setClientLockEnabled(false),
                    icon: const Icon(Icons.lock_open_rounded),
                    label: const Text('Disable Client Lock'),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            const Text(
              'If Android shows a screen pinning confirmation, accept it on the phone. You can still use the hidden Settings menu while pinned.',
              style: TextStyle(color: Color(0xFF526173), height: 1.5),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildNetworkCard() {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(18),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const _SectionHeading(
              title: 'Network And Remote',
              subtitle:
                  'Resolume output, incoming OSC for clip-name sync, and the browser backup control page.',
            ),
            const SizedBox(height: 16),
            TextField(
              controller: _ipController,
              focusNode: _ipFocusNode,
              decoration: const InputDecoration(
                labelText: 'Resolume OSC target IP',
              ),
              onChanged: state.updateOscTargetHost,
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _portController,
              focusNode: _portFocusNode,
              keyboardType: TextInputType.number,
              inputFormatters: [FilteringTextInputFormatter.digitsOnly],
              decoration: const InputDecoration(labelText: 'Resolume OSC port'),
              onSubmitted: (_) => _commitOscPort(),
              onTapOutside: (_) => _commitOscPort(),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _listenPortController,
              focusNode: _listenPortFocusNode,
              keyboardType: TextInputType.number,
              inputFormatters: [FilteringTextInputFormatter.digitsOnly],
              decoration: const InputDecoration(
                labelText: 'Incoming OSC listen port',
              ),
              onSubmitted: (_) => _commitListenPort(),
              onTapOutside: (_) => _commitListenPort(),
            ),
            const SizedBox(height: 12),
            SwitchListTile.adaptive(
              value: state.webServerEnabled,
              contentPadding: EdgeInsets.zero,
              title: const Text('Enable remote web control'),
              subtitle: const Text(
                'Hosts a backup browser control page on this device.',
              ),
              onChanged: (value) => state.setWebServerEnabled(value),
            ),
            const SizedBox(height: 8),
            TextField(
              controller: _webPortController,
              focusNode: _webPortFocusNode,
              keyboardType: TextInputType.number,
              inputFormatters: [FilteringTextInputFormatter.digitsOnly],
              decoration: const InputDecoration(labelText: 'Remote web port'),
              onSubmitted: (_) => _commitWebPort(),
              onTapOutside: (_) => _commitWebPort(),
            ),
            const SizedBox(height: 16),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(16),
              decoration: BoxDecoration(
                color: _brandSoft,
                borderRadius: BorderRadius.circular(20),
              ),
              child: SelectableText(
                _remoteAddressSummary(),
                style: const TextStyle(
                  color: _ink,
                  fontSize: 18,
                  fontWeight: FontWeight.w800,
                ),
              ),
            ),
            const SizedBox(height: 12),
            OutlinedButton.icon(
              onPressed: state.webServerEnabled
                  ? () => state.refreshNetworkAddresses()
                  : null,
              icon: const Icon(Icons.refresh_rounded),
              label: const Text('Refresh Remote Address'),
            ),
            if (state.localAddresses.isNotEmpty) ...[
              const SizedBox(height: 14),
              Wrap(
                spacing: 10,
                runSpacing: 10,
                children: [
                  for (final address in state.localAddresses)
                    Chip(
                      label: Text(state.remoteUrlFor(address)),
                      side: const BorderSide(color: Color(0xFFD6DFEC)),
                      backgroundColor: Colors.white,
                    ),
                ],
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildNfcModeCard() {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(18),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const _SectionHeading(
              title: 'NFC Mode',
              subtitle:
                  'Choose whether every trigger learns its own tag or one shared tag works for the selected trigger.',
            ),
            const SizedBox(height: 16),
            SwitchListTile.adaptive(
              value: state.useGlobalTagLearning,
              contentPadding: EdgeInsets.zero,
              title: const Text('Use one shared NFC tag for every trigger'),
              subtitle: Text(
                state.useGlobalTagLearning
                    ? 'The shared tag fires whichever trigger is selected on the control screen.'
                    : 'Each trigger stores its own NFC tag.',
              ),
              onChanged: (value) => state.setUseGlobalTagLearning(value),
            ),
            const SizedBox(height: 12),
            if (state.useGlobalTagLearning) ...[
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(16),
                decoration: BoxDecoration(
                  color: _brandSoft,
                  borderRadius: BorderRadius.circular(18),
                ),
                child: Text(
                  state.globalTagReady
                      ? 'Shared tag: ${state.globalTagUid}'
                      : 'No shared NFC tag learned yet.',
                  style: const TextStyle(
                    color: _ink,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
              const SizedBox(height: 12),
              Row(
                children: [
                  Expanded(
                    child: OutlinedButton.icon(
                      onPressed: state.startGlobalLearning,
                      icon: const Icon(Icons.nfc_rounded),
                      label: Text(
                        state.isLearningGlobalTag
                            ? 'Waiting for shared tag...'
                            : 'Learn Shared Tag',
                      ),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: TextButton(
                      onPressed: state.globalTagReady
                          ? state.clearGlobalTag
                          : null,
                      child: const Text('Clear Shared Tag'),
                    ),
                  ),
                ],
              ),
            ] else
              const Text(
                'Per-trigger learning is active. Each trigger below can learn and clear its own NFC tag.',
                style: TextStyle(color: Color(0xFF526173), height: 1.5),
              ),
          ],
        ),
      ),
    );
  }

  Widget _buildTriggersCard() {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(18),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Expanded(
                  child: _SectionHeading(
                    title: 'Triggers',
                    subtitle:
                        'Add or remove triggers, set their fallback names, map them to Resolume, and manage NFC learning.',
                  ),
                ),
                const SizedBox(width: 12),
                FilledButton.tonalIcon(
                  onPressed: state.addButton,
                  icon: const Icon(Icons.add_rounded),
                  label: const Text('Add Trigger'),
                ),
              ],
            ),
            const SizedBox(height: 16),
            for (var index = 0; index < state.buttons.length; index++) ...[
              _buildTriggerEditor(index),
              if (index != state.buttons.length - 1) const SizedBox(height: 12),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildTriggerEditor(int index) {
    final button = state.buttons[index];
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(22),
        border: Border.all(color: const Color(0xFFD6DFEC)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  'Trigger ${index + 1}',
                  style: const TextStyle(
                    color: _ink,
                    fontWeight: FontWeight.w800,
                    fontSize: 17,
                  ),
                ),
              ),
              IconButton(
                onPressed: state.canRemoveButtons
                    ? () => state.removeButton(index)
                    : null,
                tooltip: 'Remove trigger',
                icon: const Icon(Icons.delete_outline_rounded),
              ),
              if (button.clipName?.trim().isNotEmpty == true)
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 6,
                  ),
                  decoration: BoxDecoration(
                    color: const Color(0xFFE8F5EF),
                    borderRadius: BorderRadius.circular(999),
                  ),
                  child: const Text(
                    'Live clip name active',
                    style: TextStyle(
                      color: _success,
                      fontWeight: FontWeight.w700,
                      fontSize: 12,
                    ),
                  ),
                ),
            ],
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _labelControllerFor(button),
            decoration: const InputDecoration(
              labelText: 'Fallback label',
              helperText: 'Used until a live clip name arrives over OSC.',
            ),
            onChanged: (value) => state.updateButtonLabel(index, value),
          ),
          const SizedBox(height: 12),
          Row(
            children: [
              Expanded(
                child: TextField(
                  controller: _layerControllerFor(button),
                  keyboardType: TextInputType.number,
                  inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                  decoration: const InputDecoration(labelText: 'Layer'),
                  onSubmitted: (_) => _commitButtonLayer(index, button),
                  onTapOutside: (_) => _commitButtonLayer(index, button),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: TextField(
                  controller: _columnControllerFor(button),
                  keyboardType: TextInputType.number,
                  inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                  decoration: const InputDecoration(labelText: 'Clip'),
                  onSubmitted: (_) => _commitButtonColumn(index, button),
                  onTapOutside: (_) => _commitButtonColumn(index, button),
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          Row(
            children: [
              Expanded(
                child: Text(
                  state.useGlobalTagLearning
                      ? (state.globalTagReady
                            ? 'Shared tag mode is active for this trigger.'
                            : 'Shared tag mode is active. Learn the shared tag above.')
                      : (button.tagUid == null
                            ? 'No tag assigned'
                            : 'Tag: ${button.tagUid}'),
                  style: const TextStyle(
                    color: Color(0xFF526173),
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              TextButton.icon(
                onPressed: state.useGlobalTagLearning
                    ? null
                    : () => state.startLearning(index),
                icon: const Icon(Icons.nfc),
                label: Text(
                  state.learningIndex == index ? 'Waiting...' : 'Learn',
                ),
              ),
              TextButton(
                onPressed: state.useGlobalTagLearning || button.tagUid == null
                    ? null
                    : () => state.clearButtonTag(index),
                child: const Text('Clear'),
              ),
            ],
          ),
        ],
      ),
    );
  }

  String _remoteAddressSummary() {
    if (!state.webServerEnabled) {
      return 'Remote web control is disabled.';
    }
    if (!state.webServerHealthy) {
      return 'Remote web control is enabled but not currently available on port ${state.webPort}.';
    }
    if (state.localAddresses.isEmpty) {
      return 'No network address detected yet. Join Wi-Fi and tap refresh.';
    }
    return state.remoteUrl;
  }

  String _formatDateTime(DateTime value) {
    final month = value.month.toString().padLeft(2, '0');
    final day = value.day.toString().padLeft(2, '0');
    final hour = value.hour.toString().padLeft(2, '0');
    final minute = value.minute.toString().padLeft(2, '0');
    return '$day/$month $hour:$minute';
  }
}

class _SectionHeading extends StatelessWidget {
  const _SectionHeading({required this.title, required this.subtitle});

  final String title;
  final String subtitle;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          title,
          style: const TextStyle(
            color: _ink,
            fontWeight: FontWeight.w800,
            fontSize: 20,
          ),
        ),
        const SizedBox(height: 6),
        Text(
          subtitle,
          style: const TextStyle(color: Color(0xFF526173), height: 1.5),
        ),
      ],
    );
  }
}

class _StatusChip extends StatelessWidget {
  const _StatusChip({
    required this.label,
    required this.color,
    this.textColor = Colors.white,
  });

  final String label;
  final Color color;
  final Color textColor;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: color,
        borderRadius: BorderRadius.circular(999),
      ),
      child: Text(
        label,
        style: TextStyle(color: textColor, fontWeight: FontWeight.w700),
      ),
    );
  }
}

class _InfoRow extends StatelessWidget {
  const _InfoRow({required this.label, required this.value});

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(top: 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            label,
            style: const TextStyle(
              color: Color(0xFF526173),
              fontSize: 12,
              fontWeight: FontWeight.w700,
            ),
          ),
          const SizedBox(height: 4),
          Text(
            value,
            style: const TextStyle(color: _ink, fontWeight: FontWeight.w600),
          ),
        ],
      ),
    );
  }
}
