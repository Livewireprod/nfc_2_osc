import 'package:flutter/material.dart';
import 'package:nfc_manager/nfc_manager.dart';
import 'package:osc/osc.dart';
import 'dart:io';

void main() {
  runApp(const MyApp());
}

// =============================================================
// DATA MODEL
// =============================================================

/// One configurable slot on the 3×3 Stream Deck grid.
/// Maps a display label to a Resolume layer + clip column.
class ButtonMapping {
  String label;
  int layer;
  int column;

  ButtonMapping({
    required this.label,
    required this.layer,
    required this.column,
  });
}

// =============================================================
// APP STATE
// =============================================================

/// Single source of truth shared across all pages.
///
/// Intentionally simple — no persistence yet. All values reset on restart.
class AppState extends ChangeNotifier {
  // OSC target host
  String ip = "192.168.1.100";
  int port = 7000;

  // Index of the currently active button slot (0–8)
  int selectedIndex = 0;

  // 9 configurable slots matching a physical 3×3 Stream Deck layout
  List<ButtonMapping> buttons = List.generate(
    9,
    (i) => ButtonMapping(label: "BTN ${i + 1}", layer: 1, column: i + 1),
  );

  // When true, the next NFC scan stores the tag UID instead of firing OSC
  bool isLearning = false;
  String? learnedUid;

  // Debounce state — prevents the same tag firing OSC multiple times rapidly
  String? lastUid;
  DateTime lastScan = DateTime.now();

  ButtonMapping get selectedButton => buttons[selectedIndex];

  void selectButton(int index) {
    selectedIndex = index;
    notifyListeners();
  }
}

// =============================================================
// ROOT WIDGET
// =============================================================

class MyApp extends StatelessWidget {
  const MyApp({super.key});

  @override
  Widget build(BuildContext context) {
    return const MaterialApp(
      debugShowCheckedModeBanner: false,
      home: AppShell(),
    );
  }
}

// =============================================================
// APP SHELL
// =============================================================

class AppShell extends StatefulWidget {
  const AppShell({super.key});

  @override
  State<AppShell> createState() => _AppShellState();
}

class _AppShellState extends State<AppShell> {
  final AppState state = AppState();
  final PageController _pageController = PageController();

  // Current page index, kept in sync with both swipes and tab taps
  int _currentPage = 0;

  // --- Settings text field controllers ---
  // These MUST live here, not inside build(). If created inside build(),
  // every setState() call discards them and creates new ones with the
  // cursor at position 0 — causing characters to insert at the start,
  // making typed text appear in reverse order.
  late final TextEditingController _ipController;
  late final TextEditingController _portController;

  // Three controllers per button (label, layer, column) × 9 buttons
  late final List<TextEditingController> _labelControllers;
  late final List<TextEditingController> _layerControllers;
  late final List<TextEditingController> _columnControllers;

  // -----------------------------------------------------------
  // LIFECYCLE
  // -----------------------------------------------------------

  @override
  void initState() {
    super.initState();

    // Keep _currentPage in sync when the user swipes between pages
    _pageController.addListener(() {
      final page = _pageController.page?.round() ?? 0;
      if (page != _currentPage) setState(() => _currentPage = page);
    });

    // Initialise controllers once from the current state values
    _ipController = TextEditingController(text: state.ip);
    _portController = TextEditingController(text: state.port.toString());

    _labelControllers = List.generate(
      9,
      (i) => TextEditingController(text: state.buttons[i].label),
    );
    _layerControllers = List.generate(
      9,
      (i) => TextEditingController(text: state.buttons[i].layer.toString()),
    );
    _columnControllers = List.generate(
      9,
      (i) => TextEditingController(text: state.buttons[i].column.toString()),
    );

    startNFC();
  }

  @override
  void dispose() {
    _pageController.dispose();
    _ipController.dispose();
    _portController.dispose();
    for (final c in [
      ..._labelControllers,
      ..._layerControllers,
      ..._columnControllers,
    ]) {
      c.dispose();
    }
    super.dispose();
  }

  // -----------------------------------------------------------
  // OSC
  // Builds a Resolume clip-connect address from the active button's
  // layer/column and fires it over UDP.
  // -----------------------------------------------------------
  Future<void> sendOSC() async {
    try {
      final socket = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
      final btn = state.selectedButton;

      final message = OSCMessage(
        '/composition/layers/${btn.layer}/clips/${btn.column}/connect',
        arguments: [1],
      );

      socket.send(message.toBytes(), InternetAddress(state.ip), state.port);
      socket.close();
    } catch (e) {
      debugPrint("OSC error: $e");
    }
  }

  // -----------------------------------------------------------
  // NFC
  // Starts a persistent session at app launch so scanning works on
  // every page without needing to navigate to a dedicated scan screen.
  // -----------------------------------------------------------
  void startNFC() async {
    if (!await NfcManager.instance.isAvailable()) {
      debugPrint("NFC not available");
      return;
    }

    NfcManager.instance.startSession(
      onDiscovered: (tag) async {
        // Try the most common tag formats in order of specificity
        final List<int>? identifier =
            tag.data["nfca"]?["identifier"] ??
            tag.data["mifareultralight"]?["identifier"] ??
            tag.data["ndef"]?["identifier"];

        if (identifier == null) return;

        final uid = identifier
            .map((e) => e.toRadixString(16).padLeft(2, '0'))
            .join(':')
            .toUpperCase();

        // Debounce: ignore the same tag if seen within 2 seconds
        if (state.lastUid == uid &&
            DateTime.now().difference(state.lastScan).inSeconds < 2) {
          return;
        }

        state.lastUid = uid;
        state.lastScan = DateTime.now();

        if (state.isLearning) {
          // Store UID and exit learning mode — don't fire OSC
          setState(() {
            state.learnedUid = uid;
            state.isLearning = false;
          });
          return;
        }

        // Normal mode: fire the OSC clip-connect for the active button slot
        await sendOSC();
      },
    );
  }

  // =============================================================
  // BUILD
  // =============================================================

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text("NFC → OSC")),

      body: PageView(
        controller: _pageController,
        children: [
          buildGridPage(),
          buildOverridePage(),
          buildSettingsPage(),
        ],
      ),

      bottomNavigationBar: BottomNavigationBar(
        currentIndex: _currentPage,
        onTap: (index) {
          setState(() => _currentPage = index);
          _pageController.animateToPage(
            index,
            duration: const Duration(milliseconds: 250),
            curve: Curves.easeInOut,
          );
        },
        items: const [
          BottomNavigationBarItem(icon: Icon(Icons.grid_view), label: "Deck"),
          BottomNavigationBarItem(
              icon: Icon(Icons.play_arrow), label: "Trigger"),
          BottomNavigationBarItem(icon: Icon(Icons.settings), label: "Settings"),
        ],
      ),
    );
  }

  // =============================================================
  // PAGE 1 — STREAM DECK GRID
  // Tap a tile to set which OSC mapping NFC scans will trigger.
  // =============================================================
  Widget buildGridPage() {
    return GridView.builder(
      padding: const EdgeInsets.all(20),
      gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
        crossAxisCount: 3,
        crossAxisSpacing: 10,
        mainAxisSpacing: 10,
      ),
      itemCount: state.buttons.length,
      itemBuilder: (context, i) {
        final btn = state.buttons[i];
        final selected = i == state.selectedIndex;

        return GestureDetector(
          onTap: () => setState(() => state.selectButton(i)),
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 200),
            decoration: BoxDecoration(
              color: selected ? Colors.blue : Colors.grey[850],
              borderRadius: BorderRadius.circular(12),
              border: selected
                  ? Border.all(color: Colors.blueAccent, width: 2)
                  : null,
            ),
            child: Center(
              child: Text(
                btn.label,
                style: const TextStyle(color: Colors.white),
              ),
            ),
          ),
        );
      },
    );
  }

  // =============================================================
  // PAGE 2 — MANUAL TRIGGER
  // Sends OSC for the active button immediately, without an NFC scan.
  // =============================================================
  Widget buildOverridePage() {
    return Center(
      child: ElevatedButton(
        style: ElevatedButton.styleFrom(
          minimumSize: const Size(200, 200),
          shape:
              RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
        ),
        onPressed: sendOSC,
        child: const Text("SEND OSC"),
      ),
    );
  }

  // =============================================================
  // PAGE 3 — SETTINGS
  // OSC network config, NFC tag learning, per-button OSC mappings.
  // =============================================================
  Widget buildSettingsPage() {
    return Padding(
      padding: const EdgeInsets.all(20),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // -------------------------------------------------------
          // OSC SERVER
          // -------------------------------------------------------
          const Text(
            "OSC Settings",
            style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
          ),
          const SizedBox(height: 10),

          TextField(
            controller: _ipController,
            decoration: const InputDecoration(
              labelText: "OSC IP Address",
              border: OutlineInputBorder(),
            ),
            onChanged: (v) => state.ip = v,
          ),
          const SizedBox(height: 10),

          TextField(
            controller: _portController,
            keyboardType: TextInputType.number,
            decoration: const InputDecoration(
              labelText: "OSC Port",
              border: OutlineInputBorder(),
            ),
            onChanged: (v) => state.port = int.tryParse(v) ?? 7000,
          ),
          const SizedBox(height: 25),

          // -------------------------------------------------------
          // NFC TAG LEARNING
          // -------------------------------------------------------
          const Text(
            "NFC",
            style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
          ),
          const SizedBox(height: 10),

          ElevatedButton.icon(
            icon: const Icon(Icons.nfc),
            label: Text(
              state.isLearning ? "Tap NFC Tag to Learn..." : "Learn NFC Tag",
            ),
            style: ElevatedButton.styleFrom(
              padding: const EdgeInsets.all(16),
              backgroundColor: state.isLearning ? Colors.orange : Colors.blue,
            ),
            onPressed: () => setState(() => state.isLearning = true),
          ),
          const SizedBox(height: 10),

          if (state.learnedUid != null)
            Text(
              "Last learned tag:\n${state.learnedUid}",
              textAlign: TextAlign.center,
              style: const TextStyle(fontSize: 12),
            ),

          const SizedBox(height: 25),

          // -------------------------------------------------------
          // BUTTON MAPPINGS
          // Each card maps one grid slot to a Resolume layer + clip.
          // -------------------------------------------------------
          const Text(
            "Button Mappings",
            style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
          ),
          const SizedBox(height: 10),

          // Expanded + ListView so the cards scroll independently from
          // the fixed OSC/NFC sections above
          Expanded(
            child: ListView.builder(
              itemCount: state.buttons.length,
              itemBuilder: (context, i) {
                final btn = state.buttons[i];

                return Card(
                  margin: const EdgeInsets.symmetric(vertical: 6),
                  child: Padding(
                    padding: const EdgeInsets.all(10),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          "Button ${i + 1}",
                          style: const TextStyle(fontWeight: FontWeight.bold),
                        ),
                        const SizedBox(height: 8),

                        // Label — updates the grid tile name in real time
                        TextField(
                          controller: _labelControllers[i],
                          decoration:
                              const InputDecoration(labelText: "Label"),
                          onChanged: (v) {
                            btn.label = v;
                            setState(() {}); // refresh grid page tile
                          },
                        ),
                        const SizedBox(height: 8),

                        TextField(
                          controller: _layerControllers[i],
                          keyboardType: TextInputType.number,
                          decoration:
                              const InputDecoration(labelText: "Layer"),
                          onChanged: (v) => btn.layer = int.tryParse(v) ?? 1,
                        ),
                        const SizedBox(height: 8),

                        TextField(
                          controller: _columnControllers[i],
                          keyboardType: TextInputType.number,
                          decoration:
                              const InputDecoration(labelText: "Column"),
                          onChanged: (v) => btn.column = int.tryParse(v) ?? 1,
                        ),
                      ],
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
}
